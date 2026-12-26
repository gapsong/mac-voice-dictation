import AppKit
import DictationCore
import os

/// Owns the menu-bar `NSStatusItem`: its icon reflects `AppStatus`, and its menu
/// exposes every configurable setting plus permission guidance.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {

    static let serverChanged = Notification.Name("VoiceDictation.menuServerChanged")
    private static let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "HoldLog")

    private let statusItem: NSStatusItem
    private let controller: DictationController
    private let actions: DictationActions
    /// Opens/foregrounds the status/settings window from the menu.
    private let openSettings: () -> Void

    /// Latest health line from a "Check server" action, shown in the menu.
    private var lastServerLine: String?

    init(controller: DictationController, actions: DictationActions, openSettings: @escaping () -> Void) {
        self.controller = controller
        self.actions = actions
        self.openSettings = openSettings
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        controller.observeStatus { [weak self] status in
            self?.apply(status: status)
        }
    }

    // MARK: - Icon

    private func apply(status: AppStatus) {
        guard let button = statusItem.button else { return }
        let image = NSImage(
            systemSymbolName: status.symbolName,
            accessibilityDescription: status.menuText
        )
        image?.isTemplate = true
        button.image = image
        button.toolTip = "Voice Dictation - \(status.menuText)"
    }

    // MARK: - Menu construction (rebuilt each time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // Status line.
        menu.addItem(disabledItem(controller.status.menuText))

        // Permission guidance, only when something is missing.
        addPermissionItems(to: menu)

        menu.addItem(.separator())

        // Always-reachable window (the dependable entry point when the notch
        // hides this very status item).
        let window = NSMenuItem(title: "Open Status Window…", action: #selector(openStatusWindow), keyEquivalent: "")
        window.target = self
        menu.addItem(window)

        let dictionary = NSMenuItem(title: "Edit Dictionary…", action: #selector(openStatusWindow), keyEquivalent: "")
        dictionary.target = self
        menu.addItem(dictionary)
        let log = NSMenuItem(title: "Show Dictation Log", action: #selector(showLog), keyEquivalent: "")
        log.target = self
        menu.addItem(log)

        menu.addItem(.separator())

        // Server health check + last result.
        let check = NSMenuItem(title: "Check Server", action: #selector(checkServer), keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        if let line = lastServerLine {
            menu.addItem(disabledItem(line))
        }
        let urlItem = NSMenuItem(title: "Set Server URL...", action: #selector(editServerURL), keyEquivalent: "")
        urlItem.target = self
        menu.addItem(urlItem)
        menu.addItem(disabledItem(controller.config.serverBaseURLString))

        menu.addItem(.separator())

        // Language submenu.
        menu.addItem(languageMenu())

        // Hotkey submenu.
        menu.addItem(hotkeyMenu())

        // Launch at login toggle.
        let launch = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launch.target = self
        launch.state = controller.config.launchAtLogin ? .on : .off
        menu.addItem(launch)

        let music = NSMenuItem(title: "Remove Music from Speakers", action: #selector(toggleCancelMusic), keyEquivalent: "")
        music.target = self
        music.state = controller.config.cancelMusic ? .on : .off
        music.toolTip = SettingsWindowController.cancelMusicHelp
        menu.addItem(music)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func addPermissionItems(to menu: NSMenu) {
        if !Permissions.hasMicrophone {
            let item = NSMenuItem(title: "⚠ Grant Microphone access", action: #selector(fixMicrophone), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !Permissions.hasAccessibility {
            let item = NSMenuItem(title: "⚠ Grant Accessibility access", action: #selector(fixAccessibility), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
    }

    private func languageMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for language in WhisperLanguage.allCases {
            let item = NSMenuItem(title: language.displayName, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.rawValue
            item.state = controller.config.language == language ? .on : .off
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    /// Hotkeys are checkboxes, not a single choice: several can be armed at
    /// once so one setting covers keyboards with different capabilities.
    private func hotkeyMenu() -> NSMenuItem {
        let config = controller.config
        let parent = NSMenuItem(title: "Hotkeys: \(config.hotkeysSummary)", action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        submenu.addItem(disabledItem("Hold any armed key to dictate."))
        submenu.addItem(.separator())

        addHotkeyItems(HotkeyConfig.modifierPresets, to: submenu)

        submenu.addItem(.separator())
        submenu.addItem(disabledItem("For external keyboards - remap a key"))
        submenu.addItem(disabledItem("onto one of these in its configurator:"))
        addHotkeyItems(HotkeyConfig.functionKeys, to: submenu)

        // Guidance for fn/Globe: without this the Globe key also fires emoji /
        // input switching while dictating.
        if config.hotkeys.contains(where: { if case .modifierFlag = $0.trigger { return true } else { return false } }) {
            submenu.addItem(.separator())
            submenu.addItem(disabledItem("Set Globe key → \"Do Nothing\" so fn"))
            submenu.addItem(disabledItem("doesn't also switch input / emoji:"))
            let fix = NSMenuItem(title: "Open Keyboard Settings...", action: #selector(openKeyboardSettings), keyEquivalent: "")
            fix.target = self
            submenu.addItem(fix)
        }

        parent.submenu = submenu
        return parent
    }

    private func addHotkeyItems(_ presets: [HotkeyConfig], to submenu: NSMenu) {
        for preset in presets {
            guard let index = HotkeyConfig.presets.firstIndex(of: preset) else { continue }
            let item = NSMenuItem(title: "Hold \(preset.displayName)", action: #selector(toggleHotkey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = index
            item.state = controller.config.hotkeys.contains(preset) ? .on : .off
            submenu.addItem(item)
        }
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: - Actions

    @objc private func openStatusWindow() {
        openSettings()
    }

    @objc private func showLog() {
        // With logging off the folder may not exist yet, and Finder ignores a missing path.
        do {
            let folder = try HoldLog.revealableFolder()
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        } catch {
            Self.log.error("Could not create the log folder: \(error.localizedDescription, privacy: .public)")
            NSWorkspace.shared.activateFileViewerSelecting([HoldLog.folder])
        }
    }

    @objc private func checkServer() {
        lastServerLine = "Checking..."
        Task {
            let line = await controller.checkServer()
            self.lastServerLine = line
        }
    }

    @objc private func editServerURL() {
        let alert = NSAlert()
        alert.messageText = "Whisper Server URL"
        alert.informativeText = "Base URL of the whisper service (default: the local whisper-service, http://127.0.0.1:9876)."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = controller.config.serverBaseURLString
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            let previous = controller.config.serverBaseURLString
            actions.setServerURL(value)
            lastServerLine = nil
            if previous != controller.config.serverBaseURLString {
                NotificationCenter.default.post(name: Self.serverChanged, object: controller)
            }
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let language = WhisperLanguage(rawValue: raw) else { return }
        actions.setLanguage(language)
    }

    @objc private func toggleHotkey(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int,
              HotkeyConfig.presets.indices.contains(index) else { return }
        actions.toggleHotkey(HotkeyConfig.presets[index])
    }

    @objc private func toggleLaunchAtLogin() {
        actions.toggleLaunchAtLogin()
    }

    @objc private func toggleCancelMusic() {
        actions.toggleCancelMusic()
    }

    @objc private func openKeyboardSettings() {
        actions.openKeyboardSettings()
    }

    @objc private func fixMicrophone() {
        actions.grantMicrophone()
    }

    @objc private func fixAccessibility() {
        actions.grantAccessibility()
    }
}
