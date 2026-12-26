import AppKit
import DictationCore
import os

/// The single set of user-facing settings mutations, shared by every UI surface
/// (the menu-bar menu and the status/settings window) so the two never drift or
/// duplicate the underlying calls into `DictationController`, `HotkeyMonitor`,
/// `Permissions`, and `LaunchAtLogin`.
@MainActor
final class DictationActions {

    let controller: DictationController
    private let hotkeyMonitor: HotkeyMonitor
    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "Settings")

    init(controller: DictationController, hotkeyMonitor: HotkeyMonitor) {
        self.controller = controller
        self.hotkeyMonitor = hotkeyMonitor
    }

    // MARK: - Permissions

    /// Requests Microphone; if denied, opens the System Settings pane so the
    /// user can flip it manually.
    func grantMicrophone() {
        Permissions.requestMicrophone { granted in
            if !granted { Permissions.openMicrophoneSettings() }
        }
    }

    /// Prompts for Accessibility and opens its System Settings pane (it must be
    /// granted out-of-band).
    func grantAccessibility() {
        Permissions.promptAccessibility()
        Permissions.openAccessibilitySettings()
    }

    func openKeyboardSettings() {
        Permissions.openKeyboardSettings()
    }

    // MARK: - Config mutations

    func setLocalLog(_ enabled: Bool) {
        controller.updateConfig { $0.keepLocalLog = enabled }
    }

    func setLivePreview(_ enabled: Bool) {
        controller.updateConfig { $0.livePreview = enabled }
    }

    func setAvoidBluetoothMicrophones(_ enabled: Bool) {
        controller.updateConfig { $0.avoidBluetoothMicrophones = enabled }
    }

    /// Turning it on asks for "System Audio Recording" right away, not during a hold.
    func setCancelMusic(_ enabled: Bool) {
        controller.updateConfig { $0.cancelMusic = enabled }
        guard enabled else { return }
        Permissions.requestSystemAudio { [log] granted in
            log.notice("System audio permission after request: \(granted ? "granted" : "denied", privacy: .public)")
        }
    }

    func toggleCancelMusic() {
        setCancelMusic(!controller.config.cancelMusic)
    }

    func setPreviewInterval(_ interval: PreviewInterval) {
        controller.updateConfig { $0.previewInterval = interval }
    }

    func setLanguage(_ language: WhisperLanguage) {
        controller.updateConfig { $0.language = language }
    }

    /// Arms or disarms one hold-to-talk hotkey and re-points the live event tap
    /// at the resulting set. Disarming the last remaining hotkey is refused by
    /// `AppConfig`, so the app always keeps a way to record.
    func setHotkey(_ hotkey: HotkeyConfig, enabled: Bool) {
        controller.updateConfig { $0.setHotkey(hotkey, enabled: enabled) }
        hotkeyMonitor.update(hotkeys: controller.config.hotkeys)
    }

    /// Flips one hotkey between armed and disarmed.
    func toggleHotkey(_ hotkey: HotkeyConfig) {
        setHotkey(hotkey, enabled: !controller.config.hotkeys.contains(hotkey))
    }

    func setServerURL(_ urlString: String) {
        let value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppConfig.serverURL(value) != nil else {
            let alert = NSAlert()
            alert.messageText = "Invalid server URL"
            alert.informativeText = "Enter a full HTTP or HTTPS base URL. The saved server has not changed."
            alert.runModal()
            return
        }
        controller.updateConfig { $0.serverBaseURLString = value }
    }

    /// Toggles launch-at-login, persisting the OS-confirmed result.
    func toggleLaunchAtLogin() {
        let desired = !controller.config.launchAtLogin
        let ok = LaunchAtLogin.set(desired)
        controller.updateConfig { $0.launchAtLogin = ok ? desired : LaunchAtLogin.isEnabled }
    }
}
