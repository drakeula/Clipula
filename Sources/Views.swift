import SwiftUI
import AVFoundation

// MARK: - Main panel (menu bar popover and Dock window)

struct PanelView: View {
    @ObservedObject var m = AppModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            ProgressView(value: min(m.buffered, total), total: total).tint(.red)

            HStack(spacing: 8) {
                ForEach(Array(m.prefs.presets.enumerated()), id: \.element.id) { i, p in
                    Button { m.saveClip(i) } label: {
                        VStack(spacing: 2) {
                            Text("\(p.minutes) min").font(.system(size: 13, weight: .semibold))
                            Text(p.hotkey?.display ?? "no hotkey").font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .disabled(m.saving || m.buffered < 1)
                }
            }
            if m.saving {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Saving clip…").foregroundStyle(.secondary) }
                    .font(.callout)
            }

            Divider()
            HStack {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(abbreviated(m.prefs.folder)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Open") { m.openFolder() }.controlSize(.small)
                    .disabled(m.prefs.folder.isEmpty || !FileManager.default.fileExists(atPath: m.prefs.folder))
                Button("Change…") { m.chooseFolder() }.controlSize(.small)
            }
            .font(.callout)
            HStack(spacing: 18) {
                Toggle("Mic", isOn: Binding(get: { m.prefs.capture.micOn }, set: { m.setMic($0) }))
                Toggle("System audio", isOn: $m.prefs.capture.systemAudio)
            }
            .toggleStyle(.switch).controlSize(.mini).font(.callout)

            Divider()
            Text("RECENT").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            if m.recents.isEmpty {
                Text("No clips yet").font(.callout).foregroundStyle(.tertiary)
            }
            VStack(spacing: 2) { ForEach(m.recents) { ClipRow(clip: $0) } }

            Divider()
            HStack {
                Button { m.isActive ? m.pause() : m.resume() } label: {
                    Label(m.isActive ? "Pause" : "Resume", systemImage: m.isActive ? "pause.fill" : "play.fill")
                }
                Spacer()
                Button("Settings…") { AppDelegate.shared.showSettings() }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 340)
    }

    private var total: Double { Double(m.prefs.bufferMinutes * 60) }

    @ViewBuilder private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(dot).frame(width: 9, height: 9)
            Text(title).font(.headline)
            Spacer()
            Text("\(mmss(min(m.buffered, total))) / \(m.prefs.bufferMinutes):00")
                .monospacedDigit().font(.callout).foregroundStyle(.secondary)
        }
        switch m.status {
        case .needsPermission:
            VStack(alignment: .leading, spacing: 6) {
                Text("Clipula needs Screen Recording permission. Turn it on, then reopen the app.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            }
        case .error(let msg):
            Text(msg).font(.callout).foregroundStyle(.orange)
        default: EmptyView()
        }
    }

    private var title: String {
        switch m.status {
        case .starting: "Starting…"
        case .recording: "Recording"
        case .paused: "Paused"
        case .waiting(let app): "Waiting for \(app)…"
        case .needsPermission: "Permission needed"
        case .error: "Not recording"
        }
    }

    private var dot: Color {
        switch m.status {
        case .recording: .red
        case .waiting, .starting: .yellow
        default: .gray
        }
    }
}

struct ClipRow: View {
    let clip: AppModel.Clip
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "film").foregroundStyle(.secondary)
            Text(clip.url.deletingPathExtension().lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer()
            if clip.duration > 0 { Text(mmss(clip.duration)).monospacedDigit().foregroundStyle(.secondary) }
            Text(ByteCountFormatter.string(fromByteCount: clip.size, countStyle: .file))
                .foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
            Button { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) } label: { Image(systemName: "magnifyingglass") }
                .controlSize(.small).help("Show in Finder")
            Button { AppDelegate.shared.showTrimmer(clip.url) } label: { Image(systemName: "scissors") }
                .controlSize(.small).help("Trim")
        }
        .font(.callout)
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.white.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(clip.url) }
        .help("Double-click to open")
    }
}

func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

// MARK: - Settings

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
            CaptureTab().tabItem { Label("Capture", systemImage: "display") }
            AudioTab().tabItem { Label("Audio", systemImage: "speaker.wave.2") }
            ClipsTab().tabItem { Label("Clips", systemImage: "scissors") }
        }
        .frame(width: 540, height: 460)
    }
}

private struct Footnote: View {
    let text: String
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary) }
}

struct GeneralTab: View {
    @ObservedObject var m = AppModel.shared

    var body: some View {
        Form {
            Section("Save location") {
                LabeledContent("Save clips to") {
                    HStack {
                        Text(abbreviated(m.prefs.folder)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Choose…") { m.chooseFolder() }
                        Button("Open") { m.openFolder() }
                    }
                }
            }
            Section("Behavior") {
                Toggle("Start recording when the app opens", isOn: $m.prefs.autoStart)
                Toggle("Launch at login", isOn: $m.prefs.launchAtLogin)
                Toggle("Show a notification when a clip is saved", isOn: $m.prefs.notify)
                Picker("Show app in", selection: $m.prefs.dockMode) {
                    ForEach(Prefs.DockMode.allCases, id: \.self) { Text($0.rawValue) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct CaptureTab: View {
    @ObservedObject var m = AppModel.shared
    @State private var apps: [(id: String, name: String)] = []

    private var screens: [(id: UInt32, name: String)] {
        NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s.localizedName) }
        }
    }

    var body: some View {
        Form {
            Section("Source") {
                Picker("Record", selection: $m.prefs.capture.source) {
                    Text("Whole screen").tag(Prefs.Source.screen)
                    Text("Specific app").tag(Prefs.Source.app)
                }
                .pickerStyle(.radioGroup)
                if m.prefs.capture.source == .screen {
                    Picker("Display", selection: $m.prefs.capture.displayID) {
                        Text("Main display").tag(UInt32?.none)
                        ForEach(screens, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                    }
                } else {
                    Picker("App", selection: Binding(get: { m.prefs.capture.appBundleID }, set: { id in
                        var c = m.prefs.capture
                        c.appBundleID = id; c.appName = apps.first { $0.id == id }?.name
                        m.prefs.capture = c
                    })) {
                        Text("Choose an app…").tag(String?.none)
                        ForEach(apps, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Toggle("Audio from this app only", isOn: $m.prefs.capture.appAudioOnly)
                    Footnote(text: "Only this app's main window is recorded, even while you're tabbed out, so notifications and other windows stay out of clips. If the app isn't open, Clipula waits and starts when it launches.")
                }
            }
            Section("Quality") {
                Picker("Quality", selection: $m.prefs.capture.quality) {
                    ForEach(Quality.allCases) { q in
                        Text("\(q.name) — \(q.spec), ~\(sizeLabel(mbps: q.mbps * (m.prefs.capture.h264 ? 1.5 : 1), minutes: 15)) per 15 min").tag(q)
                    }
                }
                Toggle("H.264 (plays everywhere, larger files)", isOn: $m.prefs.capture.h264)
            }
            Section { Footnote(text: "Changing these restarts recording and clears the buffer.") }
        }
        .formStyle(.grouped)
        .onAppear { apps = pickableApps(including: savedApp) }
    }

    private var savedApp: [String: String] {
        guard let id = m.prefs.capture.appBundleID else { return [:] }
        return [id: m.prefs.capture.appName ?? id]
    }
}

struct AudioTab: View {
    @ObservedObject var m = AppModel.shared
    @State private var meter = MicMeter()  // not observed here: redrawing the whole tab per level change leaked ~700 MB/hour
    @State private var apps: [(id: String, name: String)] = []
    @State private var mics: [AVCaptureDevice] = []

    var body: some View {
        Form {
            Section("System audio") {
                Toggle("Record system audio", isOn: $m.prefs.capture.systemAudio)
                if m.prefs.capture.systemAudio {
                    Picker("Record from", selection: $m.prefs.capture.excludeApps) {
                        Text("All apps").tag(false)
                        Text("All apps except…").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    if m.prefs.capture.excludeApps {
                        ForEach(apps, id: \.id) { a in
                            Toggle(a.name, isOn: Binding(
                                get: { m.prefs.capture.excluded[a.id] != nil },
                                set: { m.prefs.capture.excluded[a.id] = $0 ? a.name : nil }))
                        }
                    }
                }
                if m.prefs.capture.source == .app && m.prefs.capture.appAudioOnly {
                    Footnote(text: "Capture is set to “Audio from this app only”, so only that app is heard. These options apply when that's off.")
                }
            }
            Section("Microphone") {
                Toggle("Record microphone", isOn: Binding(get: { m.prefs.capture.micOn }, set: { m.setMic($0); meter.start(m.prefs.capture.micID) }))
                Picker("Input device", selection: $m.prefs.capture.micID) {
                    Text("System default").tag(String?.none)
                    ForEach(mics, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
                }
                LabeledContent("Level") { MicLevel(meter: meter) }
            }
            Section { Footnote(text: "Your voice is mixed into the clip's soundtrack. Changing these restarts recording and clears the buffer.") }
        }
        .formStyle(.grouped)
        .onAppear { refresh(); meter.start(m.prefs.capture.micID) }
        .onDisappear { meter.stop() }
        .onChange(of: m.prefs.capture.micID) { _, id in meter.start(id) }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refresh() }
    }

    private func refresh() {
        apps = pickableApps(including: m.prefs.capture.excluded)
        mics = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }
}

private struct MicLevel: View {
    @ObservedObject var meter: MicMeter

    var body: some View {
        if meter.available {
            ProgressView(value: meter.level).tint(.green).frame(width: 200)
        } else {
            Text("Turn on the mic to test it").foregroundStyle(.secondary)
        }
    }
}

/// Live input level for the selected mic (only while the Audio tab is open).
final class MicMeter: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    @Published var level = 0.0
    @Published var available = false
    private var session: AVCaptureSession?
    private let q = DispatchQueue(label: "clipula.meter")
    private var lastUpdate = 0.0  // only touched on `q`

    func start(_ id: String?) {
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let dev = id.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        let s = AVCaptureSession(), out = AVCaptureAudioDataOutput()
        out.setSampleBufferDelegate(self, queue: q)
        guard s.canAddInput(input), s.canAddOutput(out) else { return }
        s.addInput(input); s.addOutput(out)
        session = s; available = true
        q.async { s.startRunning() }
    }

    func stop() {
        let s = session
        session = nil; available = false; level = 0
        q.async { s?.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Audio arrives ~90 times a second; 10 updates are plenty for a level bar.
        let now = CACurrentMediaTime()
        guard now - lastUpdate >= 0.1 else { return }
        lastUpdate = now
        let db = connection.audioChannels.first?.averagePowerLevel ?? -100
        let v = max(0, min(1, Double(db + 60) / 60))
        DispatchQueue.main.async { self.level = v }
    }
}

struct ClipsTab: View {
    @ObservedObject var m = AppModel.shared
    private let lengths = [1, 2, 3, 5, 10, 15, 20, 25, 30]

    var body: some View {
        Form {
            Section("Clip lengths and hotkeys") {
                ForEach($m.prefs.presets) { $p in
                    let i = m.prefs.presets.firstIndex { $0.id == p.id } ?? 0
                    HStack(spacing: 10) {
                        Picker("Length", selection: $p.minutes) {
                            ForEach(lengths, id: \.self) { Text("\($0) min").tag($0) }
                        }
                        .labelsHidden().frame(width: 96)
                        HotkeyField(hotkey: $p.hotkey)
                        if let w = m.hotkeyProblems[i] {
                            Label(w, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.yellow)
                        }
                        Spacer()
                        Button { m.prefs.presets.removeAll { $0.id == p.id } } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                            .disabled(m.prefs.presets.count == 1).help("Remove")
                    }
                }
                if m.prefs.presets.count < 5 {
                    Button { m.prefs.presets.append(ClipPreset(minutes: 5)) } label: { Label("Add clip length", systemImage: "plus") }
                        .buttonStyle(.borderless)
                }
            }
            Section {
                let c = m.prefs.capture
                LabeledContent("Buffer", value: "\(m.prefs.bufferMinutes) min · uses ~\(sizeLabel(mbps: Double(c.bitrate) / 1_000_000, minutes: m.prefs.bufferMinutes)) of disk")
                Footnote(text: "The buffer follows your longest clip. Click a hotkey box, then press a key combo. Esc cancels, Delete clears. On a MacBook keyboard, F-keys need fn held.")
            }
        }
        .formStyle(.grouped)
    }
}

struct HotkeyField: View {
    @Binding var hotkey: Hotkey?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button { recording ? finish() : begin() } label: {
            Text(recording ? "Press keys…" : (hotkey?.display ?? "None")).frame(width: 100)
        }
        .buttonStyle(.bordered)
        .tint(recording ? .accentColor : nil)
        .onDisappear { finish() }
    }

    private func begin() {
        recording = true
        Hotkeys.shared.unregisterAll()  // so pressing a combo already in use gets captured here
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            switch e.keyCode {
            case 53: break                    // Esc: cancel
            case 51, 117: hotkey = nil        // Delete: clear
            default:
                guard let k = Hotkey(event: e) else { NSSound.beep(); return nil }
                hotkey = k
            }
            finish()
            return nil
        }
    }

    private func finish() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { recording = false; AppModel.shared.registerHotkeys() }
    }
}
