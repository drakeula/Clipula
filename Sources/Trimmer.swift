import AVKit

/// Built-in trimmer: AppKit's own QuickTime-style trim bar, then a lossless (passthrough) export.
@MainActor enum Trimmer {
    private static var window: NSWindow?

    static func open(_ url: URL) {
        window?.close()
        let item = AVPlayerItem(url: url)
        let view = AVPlayerView()
        view.player = AVPlayer(playerItem: item)
        view.controlsStyle = .inline
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Trim – " + url.deletingPathExtension().lastPathComponent
        w.contentView = view
        w.isReleasedWhenClosed = false
        w.center()
        window = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)

        Task {
            while item.status == .unknown { try? await Task.sleep(for: .milliseconds(50)) }
            guard item.status == .readyToPlay, view.canBeginTrimming else { return }
            view.beginTrimming { result in
                Task { @MainActor in
                    view.player?.pause()
                    guard result == .okButton else { w.close(); return }
                    await finish(url, item, w)
                }
            }
        }
    }

    private static func finish(_ url: URL, _ item: AVPlayerItem, _ w: NSWindow) async {
        let start = item.reversePlaybackEndTime.isValid ? item.reversePlaybackEndTime : .zero
        let end = item.forwardPlaybackEndTime.isValid ? item.forwardPlaybackEndTime : item.duration
        let alert = NSAlert()
        alert.messageText = "Save trimmed clip"
        alert.informativeText = "\(mmss(end.seconds - start.seconds)) long. Keep the original, or replace it?"
        alert.addButton(withTitle: "Save as New Clip")
        alert.addButton(withTitle: "Replace Original")
        alert.addButton(withTitle: "Cancel")
        let choice = await alert.beginSheetModal(for: w)
        guard choice != .alertThirdButtonReturn else { w.close(); return }

        let replace = choice == .alertSecondButtonReturn
        let dir = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent
        var out = dir.appendingPathComponent(replace ? ".\(UUID().uuidString).mp4" : "\(name) (trimmed).mp4")
        var n = 2
        while !replace, FileManager.default.fileExists(atPath: out.path) {
            out = dir.appendingPathComponent("\(name) (trimmed \(n)).mp4"); n += 1
        }
        do {
            guard let s = AVAssetExportSession(asset: item.asset, presetName: AVAssetExportPresetPassthrough) else {
                throw BufferWriter.ClipError.failed("Can't export this clip")
            }
            s.timeRange = CMTimeRange(start: start, end: end)
            try await s.export(to: out, as: .mp4)
            if replace { _ = try FileManager.default.replaceItemAt(url, withItemAt: out) }
            w.close()
            AppModel.shared.refreshRecents()
            NSWorkspace.shared.activateFileViewerSelecting([replace ? url : out])
        } catch {
            try? FileManager.default.removeItem(at: out)  // never leave a half-written file; the original is untouched
            let e = NSAlert(error: error)
            await e.beginSheetModal(for: w)
            w.close()
        }
    }
}
