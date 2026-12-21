import ScreenCaptureKit
import AppKit

/// Drives ScreenCaptureKit: one stream for video, one for audio (so audio can use a different filter,
/// e.g. "whole screen" video but "all apps except Discord" audio). Everything feeds the BufferWriter.
@MainActor final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    enum Status: Equatable { case starting, recording, paused, waiting(String), needsPermission, error(String) }

    var onStatus: (Status) -> Void = { _ in }
    nonisolated let buffer: BufferWriter
    private var streams: [SCStream] = []
    private var loop: Task<Void, Never>?
    private var current: Prefs.Capture?
    private var windowID: CGWindowID?  // the captured window, in app mode
    private var exclusions: Task<Void, Never>?

    init(buffer: BufferWriter) {
        self.buffer = buffer
        super.init()
        buffer.onFailure = { [weak self] e in
            Task { @MainActor in
                guard let self, let c = self.current else { return }
                self.start(c, after: e)
            }
        }
        // macOS 27 no longer calls didStopWithError when the captured app quits, so watch for it ourselves.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let id = a.clipID
            MainActor.assumeIsolated {
                // Empty streams = already restarting (didStopWithError on older macOS) or waiting for launch.
                guard let self, !self.streams.isEmpty, let c = self.current, c.source == .app, c.appBundleID == id else { return }
                self.start(c)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            guard let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.clipID else { return }
            MainActor.assumeIsolated {
                guard let self, let c = self.current, c.excluded[id] != nil else { return }
                self.refreshExclusions(c)
            }
        }
    }

    /// (Re)starts capture. Keeps retrying (e.g. waiting for the chosen app to launch) until it records.
    /// After a failure, shows it for a moment first.
    func start(_ c: Prefs.Capture, after failure: Error? = nil) {
        current = c
        onStatus(failure.map { .error($0.localizedDescription) } ?? .starting)
        replaceLoop { [self] in
            if failure != nil { try? await Task.sleep(for: .seconds(2)) }
            while !Task.isCancelled {
                let s: Status
                do { s = try await begin(c) } catch { await teardown(); s = .error(error.localizedDescription) }
                guard !Task.isCancelled else { return }
                onStatus(s)
                if s == .recording { return await followWindow(c) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func pause() {
        current = nil
        onStatus(.paused)
        replaceLoop {}
    }

    /// Cancels the previous start/pause and waits for it to end before running `body`, so two can never overlap.
    private func replaceLoop(_ body: @escaping @MainActor () async -> Void) {
        let old = loop
        old?.cancel()
        loop = Task {
            await old?.value
            await teardown()
            guard !Task.isCancelled else { return }
            await body()
        }
    }

    private func teardown() async {
        exclusions?.cancel()
        let s = streams; streams = []
        for x in s { try? await x.stopCapture() }
        await buffer.finish()
    }

    /// Games may replace their window (fullscreen toggle, launcher → game). The stream then just goes quiet, with no error,
    /// so point it at the new window; the buffer carries on.
    private func followWindow(_ c: Prefs.Capture) async {
        guard c.source == .app, let id = c.appBundleID else { return }
        var candidate: CGWindowID?
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  !Task.isCancelled, let video = streams.first else { continue }
            let old = content.windows.first { $0.windowID == windowID }
            guard let w = Self.mainWindow(of: id, in: content.windows), w.isOnScreen, w.windowID != windowID,
                  !(old.map { $0.isOnScreen && $0.area >= w.area } ?? false) else { candidate = nil; continue }
            // Seen twice in a row: switching to a short-lived animation window would kill the stream (and the buffer).
            guard candidate == w.windowID else { candidate = w.windowID; continue }
            candidate = nil
            if (try? await video.updateContentFilter(SCContentFilter(desktopIndependentWindow: w))) != nil { windowID = w.windowID }
        }
    }

    /// The audio filter only knows the apps that were open when it was made, so remake it when an excluded app shows up.
    /// A new app can take a while to be listed; gives up after 30 s.
    private func refreshExclusions(_ c: Prefs.Capture) {
        exclusions?.cancel()
        guard c.systemAudio, c.excludeApps, !(c.source == .app && c.appAudioOnly) else { return }
        exclusions = Task {
            var applied: Set<pid_t> = []
            for _ in 0..<30 {
                let running = Set(NSWorkspace.shared.runningApplications.filter { $0.clipID.map { c.excluded[$0] != nil } ?? false }
                    .map(\.processIdentifier))
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                   !Task.isCancelled, streams.count == 2, let display = content.displays.first {
                    let skip = Self.skippedApps(c, content), pids = Set(skip.map(\.processID))
                    let filter = SCContentFilter(display: display, excludingApplications: skip, exceptingWindows: [])
                    if pids != applied, (try? await streams[1].updateContentFilter(filter)) != nil { applied = pids }
                    if running.isSubset(of: applied) { return }
                }
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
        }
    }

    /// Apps left out of system audio: Clipula itself, plus the ones excluded in Settings.
    private static func skippedApps(_ c: Prefs.Capture, _ content: SCShareableContent) -> [SCRunningApplication] {
        content.applications.filter { $0.processID == getpid() || (c.excludeApps && c.excluded[$0.clipID] != nil) }
    }

    /// The app's biggest visible window, or its biggest window if it's all hidden (tabbed out, other Space).
    private static func mainWindow(of id: String, in windows: [SCWindow]) -> SCWindow? {
        let mine = windows.filter { $0.windowLayer == 0 && $0.frame.height > 100 && $0.owningApplication?.clipID == id }
        let shown = mine.filter(\.isOnScreen)
        return (shown.isEmpty ? mine : shown).max { $0.area < $1.area }
    }

    private func begin(_ c: Prefs.Capture) async throws -> Status {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            return .needsPermission
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()  // paused or restarted meanwhile: keep the buffer
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }

        let display: SCDisplay
        let videoFilter: SCContentFilter
        var target: SCRunningApplication?
        if c.source == .app {
            guard let id = c.appBundleID,
                  let app = content.applications.first(where: { $0.clipID == id }),
                  let win = Self.mainWindow(of: id, in: content.windows)
            else { return .waiting(c.appName ?? "app") }
            guard let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: win.frame.midX, y: win.frame.midY)) })
                ?? content.displays.first else { throw BufferWriter.ClipError.failed("No display found") }
            display = d
            // The window itself, not "this display, only this app": that sends no frames while you're tabbed out.
            videoFilter = SCContentFilter(desktopIndependentWindow: win)
            windowID = win.windowID
            target = app
        } else {
            guard let d = content.displays.first(where: { $0.displayID == c.displayID }) ?? content.displays.first
            else { throw BufferWriter.ClipError.failed("No display found") }
            display = d
            videoFilter = SCContentFilter(display: d, excludingApplications: me, exceptingWindows: [])
        }

        let q = c.quality
        let height = q.height
        let width = Int(Double(height) * Double(display.width) / Double(display.height)) / 2 * 2
        let vc = SCStreamConfiguration()
        vc.width = width; vc.height = height
        vc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(q.fps))
        vc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        vc.queueDepth = 6
        vc.showsCursor = true
        vc.scalesToFit = true  // window smaller than the video: enlarge it (keeps its shape)

        try buffer.start(.init(width: width, height: height, fps: q.fps, bitrate: c.bitrate,
                               hevc: !c.h264, systemAudio: c.systemAudio, mic: c.micOn))
        let vs = SCStream(filter: videoFilter, configuration: vc, delegate: self)
        try vs.addStreamOutput(self, type: .screen, sampleHandlerQueue: buffer.queue)
        streams = [vs]

        if c.systemAudio || c.micOn {
            let audioFilter: SCContentFilter
            if let target, c.appAudioOnly {
                audioFilter = SCContentFilter(display: display, including: [target], exceptingWindows: [])
            } else {
                audioFilter = SCContentFilter(display: display, excludingApplications: Self.skippedApps(c, content), exceptingWindows: [])
            }
            let ac = SCStreamConfiguration()
            ac.width = 2; ac.height = 2  // audio-only stream; video here is discarded
            ac.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            ac.capturesAudio = c.systemAudio
            ac.sampleRate = 48_000; ac.channelCount = 2
            ac.excludesCurrentProcessAudio = true
            if c.micOn { ac.captureMicrophone = true; ac.microphoneCaptureDeviceID = c.micID }
            let s = SCStream(filter: audioFilter, configuration: ac, delegate: self)
            if c.systemAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: buffer.queue) }
            if c.micOn { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: buffer.queue) }
            streams.append(s)
        }
        for s in streams { try await s.startCapture() }
        refreshExclusions(c)  // catches apps that opened while starting
        return .recording
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            guard let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let pb = sb.imageBuffer else { return }
            buffer.appendVideo(pb, at: sb.presentationTimeStamp)
        case .audio: buffer.appendAudio(sb, mic: false)
        case .microphone: buffer.appendAudio(sb, mic: true)
        @unknown default: break
        }
    }

    /// The app quit, a display went away, etc. Flush what we have (still saveable) and try again.
    /// The buffer is only cleared once recording actually restarts.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.streams.contains(stream), let c = self.current else { return }
            self.start(c)
        }
    }
}

extension NSRunningApplication {
    /// Bundle ID, or the program's path for bare executables with none (e.g. PokeMMO).
    var clipID: String? { bundleIdentifier ?? executableURL?.path }
}

extension SCWindow {
    var area: CGFloat { frame.width * frame.height }
}

extension SCRunningApplication {
    /// Same id as `NSRunningApplication.clipID`.
    var clipID: String {
        bundleIdentifier.isEmpty ? NSRunningApplication(processIdentifier: processID)?.executableURL?.path ?? "" : bundleIdentifier
    }
}
