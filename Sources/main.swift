import AppKit
import SwiftUI
import UserNotifications

if CommandLine.arguments.contains("--selftest") { SelfTest.run(); exit(0) }

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    static var shared: AppDelegate!
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var model: AppModel { .shared }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)

        let host = NSHostingController(rootView: PanelView())
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient

        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        model.onChromeChange = { [weak self] in self?.refreshChrome() }
        refreshChrome()
        model.launch()
    }

    /// Menu bar icon, Dock visibility and the Dock's recording badge.
    func refreshChrome() {
        let mode = model.prefs.dockMode
        let policy: NSApplication.ActivationPolicy = mode == .menuBar ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
        statusItem.isVisible = mode != .dock

        let symbol = switch model.status {
        case .recording, .starting: "record.circle"
        case .paused: "pause.circle"
        case .waiting: "hourglass.circle"
        case .needsPermission, .error: "exclamationmark.circle"
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Clipula")
        NSApp.dockTile.badgeLabel = model.status == .recording ? "●" : nil
    }

    @objc func togglePopover() {
        guard let b = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.refreshRecents()
        NSApp.activate()
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }


    // MARK: Dock

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        for (i, p) in model.prefs.presets.enumerated() {
            let item = NSMenuItem(title: "Save last \(p.minutes) min", action: #selector(dockSave(_:)), keyEquivalent: "")
            item.tag = i; item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let pause = NSMenuItem(title: model.isActive ? "Pause" : "Resume", action: #selector(dockPause), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        return menu
    }

    @objc private func dockSave(_ item: NSMenuItem) { model.saveClip(item.tag) }
    @objc private func dockPause() { model.isActive ? model.pause() : model.resume() }

    // MARK: Windows

    func showMain() {
        model.refreshRecents()
        mainWindow = mainWindow ?? makeWindow("Clipula", PanelView())
        present(mainWindow!)
    }

    func showTrimmer(_ url: URL) {
        popover.performClose(nil)
        Trimmer.open(url)
    }

    @objc func showSettings() {
        popover.performClose(nil)
        settingsWindow = settingsWindow ?? makeWindow("Clipula Settings", SettingsView())
        settingsWindow!.delegate = self
        present(settingsWindow!)
    }

    /// Closing a window doesn't trigger SwiftUI's onDisappear; removing its content does (stops the mic meter, restores hotkeys).
    func windowWillClose(_ n: Notification) {
        settingsWindow?.contentViewController = nil
        settingsWindow = nil
    }

    private func makeWindow(_ title: String, _ view: some View) -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = title
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.center()
        return w
    }

    private func present(_ w: NSWindow) {
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner])
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        if let p = r.notification.request.content.userInfo["path"] as? String {
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
        }
        done()
    }
}

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    AppDelegate.shared = delegate
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
