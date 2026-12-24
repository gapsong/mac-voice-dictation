import AppKit
import DictationCore

/// Wires the app together at launch: config, controller, global hotkey, the
/// menu-bar status item, the on-screen overlay, and the status/settings window.
/// Also drives first-run permission requests and re-arms the event tap once
/// Accessibility is granted.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var controller: DictationController!
    private var hotkeyMonitor: HotkeyMonitor!
    private var actions: DictationActions!
    private var statusItemController: StatusItemController!
    private var overlay: OverlayController!
    private var settingsWindow: SettingsWindowController!
    private var accessibilityPollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A second bundle (e.g. a development build) must not arm a second tap.
        let store = UserDefaultsConfigStore()
        let config = store.load()
        let holdLog = HoldLog(enabled: config.keepLocalLog)
        let others = Bundle.main.bundleIdentifier.map { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
        } ?? []
        holdLog.launch(otherInstances: others.map {
            AppInstance(pid: $0.processIdentifier, bundlePath: $0.bundleURL?.path ?? "unknown")
        })
        if let existing = others.first {
            existing.activate(options: [])
            Task {
                await holdLog.flush()
                NSApp.terminate(nil)
            }
            return
        }
        installEditMenu()

        controller = DictationController(store: store, config: config, holdLog: holdLog)
        controller.restoreOutputAfterLaunch()

        hotkeyMonitor = HotkeyMonitor(hotkeys: controller.config.hotkeys)
        hotkeyMonitor.onPressStart = { [weak self] key, start in
            self?.controller.beginRecording(hotkey: key, startedAt: start)
        }
        hotkeyMonitor.onPressEnd = { [weak self] committed, reason, end in
            self?.controller.endRecording(committed: committed, reason: reason, endedAt: end)
        }

        actions = DictationActions(controller: controller, hotkeyMonitor: hotkeyMonitor)

        // On-screen HUD: presence and recording feedback that never depends on
        // the (notch-hideable) menu-bar icon.
        overlay = OverlayController()
        controller.observeStatus { [weak self] status in
            self?.overlay.apply(status: status)
        }

        controller.onPreview = { [weak self] text in
            self?.overlay.applyPreview(text)
        }

        settingsWindow = SettingsWindowController(
            controller: controller,
            actions: actions,
            onClose: { [weak self] in self?.returnToAccessory() }
        )

        statusItemController = StatusItemController(
            controller: controller,
            actions: actions,
            openSettings: { [weak self] in self?.showSettingsWindow() }
        )

        // Keep the persisted launch-at-login preference in sync with the OS.
        if store.loadFailed {
            let alert = NSAlert()
            alert.messageText = "Could not read saved settings"
            alert.informativeText = "Local logging and live preview are off. Review your settings before dictating."
            alert.runModal()
        } else {
            _ = LaunchAtLogin.set(config.launchAtLogin)
        }

        // Window first, then the permission prompts: the system's Accessibility
        // prompt must end up on top of the window, not hidden behind it.
        surfacePresenceOnFirstLaunch()
        requestPermissionsAndArm()
    }

    /// Requests Microphone up front and arms the hotkey tap. Because the tap
    /// needs Accessibility (which the user grants out-of-band in System
    /// Settings), we poll until it is granted and then start the tap.
    private func requestPermissionsAndArm() {
        Permissions.requestMicrophone { _ in }

        if !armHotkey() {
            controller.beginNeedsAccessibility()
            Permissions.promptAccessibility()
            startAccessibilityPolling()
        }
    }

    /// First-launch presence: if a permission is missing, open the status window
    /// to guide the user; otherwise flash a brief non-intrusive greeting overlay
    /// so the user knows the (icon-only) app actually started.
    private func surfacePresenceOnFirstLaunch() {
        if !Permissions.hasMicrophone || !Permissions.hasAccessibility {
            showSettingsWindow()
        } else if controller.status == .idle {
            overlay.showBanner(controller.config.launchHint, duration: 2.0)
        }
    }

    @discardableResult
    private func armHotkey() -> Bool {
        guard Permissions.hasAccessibility else { return false }
        return hotkeyMonitor.start()
    }

    private func startAccessibilityPolling() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                if self.armHotkey() {
                    timer.invalidate()
                    self.accessibilityPollTimer = nil
                    self.controller.clearError()
                }
            }
        }
    }

    // MARK: - Status/settings window

    /// The dependable entry point when the menu-bar icon is hidden. Briefly
    /// becomes a `.regular` app so the window can come to the front, then drops
    /// back to `.accessory` when it closes (no permanent Dock icon).
    private func showSettingsWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow.show()
    }

    private func returnToAccessory() {
        NSApp.setActivationPolicy(.accessory)
    }

    /// Re-launching the app (or clicking it in the Dock/Finder) while it is
    /// already running opens the status window - the "click the app again to get
    /// its window" behaviour that makes the app reachable past the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if settingsWindow != nil { showSettingsWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow } // duplicate launch
        hotkeyMonitor.stop()
        controller.cancelForExit()
        Task {
            await controller.holdLog.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// SPM apps have no MainMenu.nib, so standard Cmd+C/V/X/A/Z/W shortcuts in
    /// the settings window only work once we attach a minimal main menu.
    private func installEditMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit Voice Dictation", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }
}
