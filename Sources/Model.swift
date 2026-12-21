import AppKit
import AVFoundation
import Carbon.HIToolbox
import ServiceManagement
import UserNotifications

enum Quality: String, Codable, CaseIterable, Identifiable {
    case high, balanced, small, tiny
    var id: Self { self }
    var name: String { rawValue.capitalized }
    var height: Int { self == .tiny ? 720 : 1080 }
    var fps: Int { self == .high || self == .balanced ? 60 : 30 }
    var mbps: Double { switch self { case .high: 10; case .balanced: 6; case .small: 3.5; case .tiny: 2 } }
    var spec: String { "\(height)p\(fps)" }
}

struct Hotkey: Codable, Equatable {
    var keyCode: UInt32, modifiers: UInt32, display: String

    static func ctrlOpt(_ n: Int) -> Hotkey {
        Hotkey(keyCode: UInt32([kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3][n - 1]), modifiers: UInt32(controlKey | optionKey), display: "⌃⌥\(n)")
    }

    /// From a key press in the hotkey recorder. Plain keys (no modifier) are only allowed for F-keys.
    init?(event e: NSEvent) {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var m = 0, s = ""
        if f.contains(.control) { m |= controlKey; s += "⌃" }
        if f.contains(.option) { m |= optionKey; s += "⌥" }
        if f.contains(.shift) { m |= shiftKey; s += "⇧" }
        if f.contains(.command) { m |= cmdKey; s += "⌘" }
        let fkeys: [UInt16: String] = [122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
                                       101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
                                       106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"]
        let named: [UInt16: String] = [49: "Space", 36: "↩", 48: "⇥", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        let key: String
        if let k = fkeys[e.keyCode] { key = k }
        else if m == 0 { return nil }
        else if let k = named[e.keyCode] { key = k }
        else if let c = e.characters(byApplyingModifiers: [])?.uppercased(), !c.isEmpty { key = c }
        else { return nil }
        self.init(keyCode: UInt32(e.keyCode), modifiers: UInt32(m), display: s + key)
    }

    init(keyCode: UInt32, modifiers: UInt32, display: String) {
        self.keyCode = keyCode; self.modifiers = modifiers; self.display = display
    }
}

struct ClipPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var minutes: Int
    var hotkey: Hotkey? = nil
}

struct Prefs: Codable, Equatable {
    enum DockMode: String, Codable, CaseIterable { case menuBar = "Menu bar only", dock = "Dock only", both = "Both" }
    enum Source: String, Codable { case screen, app }

    /// Anything in here restarts capture when changed.
    struct Capture: Codable, Equatable {
        var source = Source.screen
        var displayID: UInt32? = nil
        var appBundleID: String? = nil
        var appName: String? = nil
        var appAudioOnly = true
        var quality = Quality.balanced
        var h264 = false
        var systemAudio = true
        var excludeApps = false
        var excluded: [String: String] = [:]  // bundle ID → name
        var micOn = false
        var micID: String? = nil
        var bitrate: Int { Int(quality.mbps * (h264 ? 1.5 : 1) * 1_000_000) }
    }

    var folder = NSHomeDirectory() + "/Movies/Clips"
    var autoStart = true
    var launchAtLogin = false
    var notify = true
    var dockMode = DockMode.menuBar
    var capture = Capture()
    var presets = [ClipPreset(minutes: 5, hotkey: .ctrlOpt(1)),
                   ClipPreset(minutes: 10, hotkey: .ctrlOpt(2)),
                   ClipPreset(minutes: 15, hotkey: .ctrlOpt(3))]

    var bufferMinutes: Int { presets.map(\.minutes).max() ?? 5 }

    // ponytail: a settings shape change resets to defaults; add per-key decoding if that ever bites.
    static func load() -> Prefs {
        UserDefaults.standard.data(forKey: "prefs").flatMap { try? JSONDecoder().decode(Prefs.self, from: $0) } ?? Prefs()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "prefs") }
}

/// Estimated disk use of `minutes` of recording.
func sizeLabel(mbps: Double, minutes: Int) -> String {
    let mb = mbps * Double(minutes) * 60 / 8 + Double(minutes) * 1.2  // + audio
    return mb >= 1000 ? String(format: "%.1f GB", mb / 1000) : "\(Int(mb.rounded())) MB"
}

func mmss(_ s: Double) -> String { let t = Int(s); return String(format: "%d:%02d", t / 60, t % 60) }

// MARK: - Global hotkeys (Carbon: only our own combos are delivered; no keystroke monitoring, no Accessibility permission)

final class Hotkeys {
    static let shared = Hotkeys()
    var onPress: (Int) -> Void = { _ in }
    private var refs: [EventHotKeyRef] = []

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            Hotkeys.shared.onPress(Int(id.id))
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Registers one hotkey per preset index. Returns a warning per index that couldn't be used.
    func register(_ keys: [Hotkey?]) -> [Int: String] {
        unregisterAll()
        var problems: [Int: String] = [:]
        let system = Self.systemShortcuts()
        for (i, k) in keys.enumerated() {
            guard let k else { continue }
            if keys[..<i].contains(k) { problems[i] = "Same as another clip"; continue }
            if system.contains(where: { $0 == (k.keyCode, k.modifiers) }) { problems[i] = "Used by a macOS shortcut"; continue }
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(k.keyCode, k.modifiers, EventHotKeyID(signature: OSType(0x434C_5052), id: UInt32(i)),
                                         GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let ref { refs.append(ref) } else { problems[i] = "In use by another app" }
        }
        return problems
    }

    func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
    }

    private static func systemShortcuts() -> [(UInt32, UInt32)] {
        var arr: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&arr) == noErr, let list = arr?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let mask = UInt32(cmdKey | shiftKey | optionKey | controlKey)
        return list.compactMap { d in
            guard (d["kHISymbolicHotKeyEnabled"] as? Bool) == true,
                  let c = d["kHISymbolicHotKeyCode"] as? Int, let m = d["kHISymbolicHotKeyModifiers"] as? Int else { return nil }
            return (UInt32(c), UInt32(m) & mask)
        }
    }
}

// MARK: - App state

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()

    struct Clip: Identifiable { let url: URL; let size: Int64; let date: Date; var duration: Double = 0; var id: URL { url } }

    @Published var prefs = Prefs.load() { didSet { prefsChanged(from: oldValue) } }
    @Published private(set) var status: Recorder.Status = .starting
    @Published private(set) var buffered: Double = 0
    @Published private(set) var recents: [Clip] = []
    @Published private(set) var saving = false
    @Published private(set) var hotkeyProblems: [Int: String] = [:]

    /// The AppDelegate refreshes the menu bar icon / Dock from this.
    var onChromeChange: () -> Void = {}

    let buffer: BufferWriter
    let recorder: Recorder

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        buffer = BufferWriter(dir: caches.appendingPathComponent("Clipula/buffer"))
        recorder = Recorder(buffer: buffer)
        buffer.maxSeconds = Double(prefs.bufferMinutes * 60)
        recorder.onStatus = { [weak self] s in self?.status = s; self?.onChromeChange() }
        Hotkeys.shared.onPress = { i in MainActor.assumeIsolated { AppModel.shared.saveClip(i) } }
        registerHotkeys()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let m = AppModel.shared, b = m.buffer
                if m.buffered != b.bufferedSeconds { m.buffered = b.bufferedSeconds }
                b.queue.async { b.repeatFrameIfStill() }
            }
        }
        refreshRecents()
    }

    var isActive: Bool { status != .paused }

    func launch() {
        if prefs.autoStart { resume() } else { status = .paused; onChromeChange() }
    }
    func resume() { recorder.start(prefs.capture) }
    func pause() { recorder.pause() }

    private func prefsChanged(from old: Prefs) {
        prefs.save()
        buffer.maxSeconds = Double(prefs.bufferMinutes * 60)
        if prefs.capture != old.capture, isActive { resume() }
        if prefs.presets.map(\.hotkey) != old.presets.map(\.hotkey) { registerHotkeys() }
        if prefs.dockMode != old.dockMode { onChromeChange() }
        if prefs.folder != old.folder { refreshRecents() }
        if prefs.launchAtLogin != old.launchAtLogin {
            if prefs.launchAtLogin { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        }
    }

    func registerHotkeys() { hotkeyProblems = Hotkeys.shared.register(prefs.presets.map(\.hotkey)) }

    func setMic(_ on: Bool) {
        guard on else { prefs.capture.micOn = false; return }
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            Task { @MainActor in AppModel.shared.prefs.capture.micOn = ok }
        }
    }

    func saveClip(_ i: Int) {
        guard prefs.presets.indices.contains(i), !saving else { return }
        let minutes = prefs.presets[i].minutes
        let folder = URL(fileURLWithPath: prefs.folder)
        saving = true
        Task {
            defer { saving = false }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
                let url = folder.appendingPathComponent("Clip \(f.string(from: Date())).mp4")
                try await buffer.saveClip(seconds: Double(minutes * 60), to: url)
                refreshRecents()
                notify("Clip saved", "\(url.lastPathComponent) — last \(minutes) min", url)
            } catch {
                notify("Couldn't save clip", error.localizedDescription, nil)
            }
        }
    }

    func refreshRecents() {
        let folder = URL(fileURLWithPath: prefs.folder)
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        recents = files.filter { $0.pathExtension.lowercased() == "mp4" }
            .map { u in
                let v = try? u.resourceValues(forKeys: Set(keys))
                return Clip(url: u, size: Int64(v?.fileSize ?? 0), date: v?.creationDate ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
            .prefix(5).map { $0 }
        let snapshot = recents
        Task {
            for c in snapshot {
                guard let d = try? await AVURLAsset(url: c.url).load(.duration).seconds,
                      let i = recents.firstIndex(where: { $0.url == c.url }) else { continue }
                recents[i].duration = d
            }
        }
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Choose"; p.message = "Choose where clips are saved"
        p.directoryURL = URL(fileURLWithPath: prefs.folder)
        NSApp.activate()
        if p.runModal() == .OK, let u = p.url { prefs.folder = u.path }
    }

    func openFolder() {
        let u = URL(fileURLWithPath: prefs.folder)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        NSWorkspace.shared.open(u)
    }

    private func notify(_ title: String, _ body: String, _ url: URL?) {
        guard prefs.notify || url == nil else { return }  // failures always show
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        if let url { c.userInfo = ["path": url.path] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

/// Regular apps the user could pick, plus anything already saved in prefs.
func pickableApps(including saved: [String: String] = [:]) -> [(id: String, name: String)] {
    var all = saved
    for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
        if let id = a.clipID, id != Bundle.main.bundleIdentifier { all[id] = a.localizedName ?? id }
    }
    return all.map { (id: $0.key, name: $0.value) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}
