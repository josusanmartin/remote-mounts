import AppKit
import SwiftUI
import UserNotifications

@main
struct RemoteMountsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var manager = MountManager.shared

    var body: some Scene {
        Settings {
            SettingsView().environmentObject(manager)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Server…") {
                    manager.showAddSheet = true
                    manager.showManagerWindow?()
                }
                .keyboardShortcut("n")
                Button("Send Files via Tailnet…") {
                    SendManager.shared.chooseFilesAndSend()
                }
                .keyboardShortcut("u")
            }
        }
    }
}

@MainActor
final class WindowCoordinator: NSObject, NSWindowDelegate {
    static let shared = WindowCoordinator()

    private var managerWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var transfersWindow: NSWindow?
    private var unlockWindow: NSWindow?
    private var sendWindow: NSPanel?

    func wire() {
        let m = MountManager.shared
        m.showManagerWindow = { [weak self] in
            StatusBarController.shared.closePopover()
            self?.openManager()
        }
        m.showSettingsWindow = { [weak self] in
            StatusBarController.shared.closePopover()
            self?.openSettings()
        }
        m.showUnlockWindow = { [weak self] in
            self?.openUnlock()
        }
        DownloadManager.shared.showWindow = { [weak self] in
            self?.openTransfers(activate: false)
        }
        SendManager.shared.showTransfersWindow = { [weak self] in
            self?.openTransfers(activate: false)
        }
        SendManager.shared.showSendWindow = { [weak self] anchor in
            StatusBarController.shared.closePopover()
            self?.openSend(near: anchor)
        }
        SendManager.shared.closeSendWindow = { [weak self] in
            self?.sendWindow?.orderOut(nil)
        }
    }

    func openManager() {
        let w = managerWindow ?? makeWindow(
            title: "Remote Mounts",
            size: NSSize(width: 860, height: 640),
            style: [.titled, .closable, .miniaturizable, .resizable],
            rootView: ManagerView().environmentObject(MountManager.shared)
        )
        managerWindow = w
        w.minSize = NSSize(width: 780, height: 560)
        w.delegate = self
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openSettings() {
        let w = settingsWindow ?? makeWindow(
            title: "Settings",
            size: NSSize(width: 480, height: 520),
            style: [.titled, .closable],
            rootView: SettingsView().environmentObject(MountManager.shared)
        )
        settingsWindow = w
        w.delegate = self
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openTransfers(activate: Bool) {
        let w = transfersWindow ?? makeWindow(
            title: "Transfers",
            size: NSSize(width: 440, height: 260),
            style: [.titled, .closable, .miniaturizable],
            rootView: DownloadsView()
        )
        if transfersWindow == nil {
            w.level = .floating
            w.hidesOnDeactivate = false
            positionTopRight(w)
            transfersWindow = w
        }
        w.orderFrontRegardless()
        if activate {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func openUnlock() {
        let w = unlockWindow ?? makeWindow(
            title: "Unlock SSH Key",
            size: NSSize(width: 440, height: 260),
            style: [.titled, .closable],
            rootView: UnlockKeyView().environmentObject(MountManager.shared)
        )
        if unlockWindow == nil {
            w.level = .floating
            w.hidesOnDeactivate = false
            w.center()
            unlockWindow = w
        }
        w.orderFrontRegardless()
        if NSApp.isActive { w.makeKey() }
    }

    func openSend(near anchor: NSRect?) {
        let panel: NSPanel
        if let existing = sendWindow {
            panel = existing
        } else {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 470, height: 540),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            p.title = "Send via Tailnet"
            p.isReleasedWhenClosed = false
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isFloatingPanel = true
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.contentViewController = NSHostingController(rootView: SendFilesView())
            sendWindow = p
            panel = p
        }

        if let anchor {
            positionBelowStatusItem(panel, anchor: anchor)
        } else if !panel.isVisible {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === managerWindow else { return }
        if !AppPrefs.showInDock {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func makeWindow<V: View>(title: String, size: NSSize, style: NSWindow.StyleMask, rootView: V) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        w.title = title
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: rootView)
        w.center()
        return w
    }

    private func positionTopRight(_ w: NSWindow) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { w.center(); return }
        let vf = screen.visibleFrame
        let x = vf.maxX - w.frame.width - 18
        let y = vf.maxY - w.frame.height - 18
        w.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func positionBelowStatusItem(_ w: NSWindow, anchor: NSRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = anchor.midX - w.frame.width / 2
        x = max(vf.minX + 12, min(x, vf.maxX - w.frame.width - 12))
        var y = anchor.minY - w.frame.height - 8
        y = max(vf.minY + 12, min(y, vf.maxY - w.frame.height - 8))
        w.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

enum AppPrefs {
    static var showInDock: Bool {
        UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Two copies would fight over the same mount folders
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let other = others.first {
            other.activate()
            exit(0)
        }
        NSApp.setActivationPolicy(AppPrefs.showInDock ? .regular : .accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(AppPrefs.showInDock ? .regular : .accessory)
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        WindowCoordinator.shared.wire()
        StatusBarController.shared.install()
        _ = TailscaleManager.shared

        // So Terminal's ssh finds keys unlocked earlier with "Remember in my Keychain" after a restart, too
        DispatchQueue.global(qos: .utility).async { SSHKeys.loadFromKeychain() }
        if ITermIntegration.isEnabled { ITermIntegration.linkScript() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MountManager.shared.reportForcedUnmountsFromLastQuit() }
        // remotemounts://download?path=… from rm-open. Installed here rather than through SwiftUI,
        // which would open a window for the URL
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))

        // A mount at launch may have asked for an SSH key passphrase before windows were wired
        if MountManager.shared.unlockRequest != nil { MountManager.shared.showUnlockWindow?() }

        if MountManager.shared.configs.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MountManager.shared.showAddSheet = true
                MountManager.shared.showManagerWindow?()
            }
        }
    }

    /// Files or folders dropped onto the Dock icon (or opened with Remote Mounts) open Send via Tailnet.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty {
            SendManager.shared.stageFiles(files, anchor: nil)
        }
        for u in urls where u.scheme == "remotemounts" {
            DownloadManager.shared.handle(u)
        }
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: s) else { return }
        DownloadManager.shared.handle(url)
    }

    /// Right-click menu on the Dock icon: quick Send Files, Transfers, and server actions.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let sendItem = NSMenuItem(title: "Send Files via Tailnet…", action: #selector(dockSendFiles), keyEquivalent: "")
        sendItem.target = self
        menu.addItem(sendItem)

        let transfersItem = NSMenuItem(title: "Transfers…", action: #selector(dockShowTransfers), keyEquivalent: "")
        transfersItem.target = self
        menu.addItem(transfersItem)

        let manageItem = NSMenuItem(title: "Manage Servers…", action: #selector(dockShowManager), keyEquivalent: "")
        manageItem.target = self
        menu.addItem(manageItem)

        let configs = MountManager.shared.configs
        if !configs.isEmpty {
            menu.addItem(.separator())
            for c in configs {
                let up = MountManager.shared.status(c.id).isUp
                let item = NSMenuItem(
                    title: up ? "Open \(c.displayName) in Finder" : "Mount & Open \(c.displayName)",
                    action: #selector(dockOpenServer(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = c.id
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func dockSendFiles() { SendManager.shared.chooseFilesAndSend() }
    @objc private func dockShowTransfers() { WindowCoordinator.shared.openTransfers(activate: true) }
    @objc private func dockShowManager() { MountManager.shared.showManagerWindow?() }
    @objc private func dockOpenServer(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            MountManager.shared.mountAndOpen(id)
        }
    }

    // Opening the app again (Finder, Spotlight, clicking Dock icon) shows the manager window
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MountManager.shared.showManagerWindow?()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var quitAlert: NSAlert?
    private var quitTimer: Timer?

    /// Quitting stops every mount, so pending uploads get to finish first. The prompt is a
    /// floating window rather than a modal alert: a modal returns at once when another app is in front.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let manager = MountManager.shared
        // Flush the Mac's buffered writes into rclone, then ask it directly: the polled
        // numbers can be a couple of seconds old and miss a file that was just saved
        System.flushWrites()
        let silent = manager.refreshStatsNow()
        let activeDirectUploads = SendManager.shared.activeUploads.count
        guard manager.totalPendingUploads > 0 || activeDirectUploads > 0 || !silent.isEmpty else { return .terminateNow }
        guard quitAlert == nil else { return .terminateLater }

        let alert = NSAlert()
        alert.messageText = "Finishing uploads"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Now")
        alert.buttons[0].target = self
        alert.buttons[0].action = #selector(cancelQuit)
        alert.buttons[1].target = self
        alert.buttons[1].action = #selector(quitNow)
        updateQuitText(alert, pending: max(manager.totalPendingUploads + activeDirectUploads, 1))
        // Alert panels hide while their app is inactive, and macOS won't bring a background app
        // forward, so keep it visible and floating above everything else
        alert.window.hidesOnDeactivate = false
        alert.window.level = .floating
        alert.window.center()
        quitAlert = alert
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        alert.window.orderFrontRegardless()
        alert.window.makeKey()

        // .common: while a reply is pending the run loop is in the modal-panel mode
        var emptyReadings = 0
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let alert = self.quitAlert else { return }
                let silent = manager.refreshStatsNow()
                let left = manager.totalPendingUploads + SendManager.shared.activeUploads.count
                // Two empty readings in a row, so a file between upload steps isn't missed
                emptyReadings = left == 0 && silent.isEmpty ? emptyReadings + 1 : 0
                if emptyReadings >= 2 {
                    self.finishQuit(true)
                } else if left > 0 {
                    self.updateQuitText(alert, pending: left)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        quitTimer = timer
        return .terminateLater
    }

    private func updateQuitText(_ alert: NSAlert, pending: Int) {
        alert.informativeText = "\(pending) transfer\(pending == 1 ? " is" : "s are") still uploading. "
            + "Remote Mounts will quit as soon as \(pending == 1 ? "it's" : "they're") done.\n\n"
            + "If you quit now, mount uploads resume the next time you mount."
        alert.layout()
    }

    @objc private func cancelQuit() { finishQuit(false) }
    @objc private func quitNow() { finishQuit(true) }

    private func finishQuit(_ quit: Bool) {
        quitTimer?.invalidate()
        quitTimer = nil
        quitAlert?.window.orderOut(nil)
        quitAlert = nil
        if !quit, !AppPrefs.showInDock,
           !NSApp.windows.contains(where: { $0.isVisible && $0.title == "Remote Mounts" }) {
            NSApp.setActivationPolicy(.accessory)
        }
        NSApp.reply(toApplicationShouldTerminate: quit)
    }

    func applicationWillTerminate(_ notification: Notification) {
        SendManager.shared.activeUploads.forEach { $0.cancel() }
        MountManager.shared.shutdown()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { MountManager.shared.showManagerWindow?() }
        completionHandler()
    }
}
