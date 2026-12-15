import AppKit
import DictationCore

/// A plain, normal-level AppKit window that gives the user a dependable way into
/// the app regardless of the menu-bar icon - the notch on 15" MacBook Airs can
/// hide the status item entirely. Shows live status, the two permission states
/// with Grant buttons, a server check, and the same hotkey / language / URL /
/// launch-at-login controls the menu exposes. All mutations go through the
/// shared `DictationActions`, so nothing is duplicated.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {

    private let controller: DictationController
    private let actions: DictationActions
    /// Called when the window closes so the app can drop back to `.accessory`
    /// (no permanent Dock icon).
    private let onClose: () -> Void

    private var window: NSWindow?

    // Live-updating views.
    private let statusValue = NSTextField(labelWithString: "")
    private let micRow = PermissionRow(title: "Microphone")
    private let axRow = PermissionRow(title: "Accessibility")
    private let serverField = NSTextField(string: "")
    private let serverResult = NSTextField(labelWithString: "")
    private let wordsTextView = SettingsWindowController.makePlainTextView()
    private let replacementsTextView = SettingsWindowController.makePlainTextView()
    private let dictionaryResult = NSTextField(labelWithString: "")
    private let languagePopup = NSPopUpButton()
    private let localLog = NSButton(checkboxWithTitle: "Keep a local dictation log", target: nil, action: nil)
    private let livePreview = NSButton(checkboxWithTitle: "Live preview", target: nil, action: nil)
    private let previewInterval = NSPopUpButton()
    /// One checkbox per preset, in `HotkeyConfig.presets` order - several
    /// hotkeys can be armed at once, so this is not a single-choice popup.
    private let hotkeyChecks: [NSButton] = HotkeyConfig.presets.map {
        NSButton(checkboxWithTitle: $0.displayName, target: nil, action: nil)
    }
    private let launchAtLogin = NSButton(checkboxWithTitle: "Launch at Login", target: nil, action: nil)
    private var permissionPollTimer: Timer?

    init(controller: DictationController, actions: DictationActions, onClose: @escaping () -> Void) {
        self.controller = controller
        self.actions = actions
        self.onClose = onClose
        super.init()

        controller.observeStatus { [weak self] status in
            self?.statusValue.stringValue = status.menuText
        }
    }

    // MARK: - Presentation

    /// Show (building lazily) and foreground the window.
    func show() {
        if window == nil { buildWindow() }
        refresh()
        startPermissionPolling()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth + 40, height: 0),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Voice Dictation"
        window.delegate = self
        window.isReleasedWhenClosed = false

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        content.translatesAutoresizingMaskIntoConstraints = false

        content.addArrangedSubview(headerRow())
        content.addArrangedSubview(separator())
        content.addArrangedSubview(sectionLabel("Permissions"))
        content.addArrangedSubview(configurePermissionRow(micRow, action: #selector(grantMicrophone)))
        content.addArrangedSubview(configurePermissionRow(axRow, action: #selector(grantAccessibility)))
        content.addArrangedSubview(separator())
        content.addArrangedSubview(sectionLabel("Server"))
        content.addArrangedSubview(serverRow())
        content.addArrangedSubview(serverResult)
        content.addArrangedSubview(separator())
        content.addArrangedSubview(dictionarySection())
        content.addArrangedSubview(separator())
        content.addArrangedSubview(sectionLabel("Settings"))
        content.addArrangedSubview(labeledRow("Language", languagePopup))
        content.addArrangedSubview(hotkeySection())
        content.addArrangedSubview(optionsRow())

        let root = NSView()
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: Self.contentWidth + 40),
        ])
        window.contentView = root
        self.window = window
    }

    // MARK: - Rows

    private func headerRow() -> NSView {
        let title = NSTextField(labelWithString: "Status:")
        title.font = .boldSystemFont(ofSize: 13)
        statusValue.font = .systemFont(ofSize: 13)
        return hStack([title, statusValue])
    }

    private func configurePermissionRow(_ row: PermissionRow, action: Selector) -> NSView {
        row.grantButton.target = self
        row.grantButton.action = action
        return row
    }

    /// The URL field takes whatever width the two buttons leave, so the row
    /// always ends at the window's content margin.
    private func serverRow() -> NSView {
        serverField.placeholderString = "http://127.0.0.1:9876"
        serverField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        serverField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let save = NSButton(title: "Save", target: self, action: #selector(saveServerURL))
        let check = NSButton(title: "Check Server", target: self, action: #selector(checkServer))
        serverResult.font = .systemFont(ofSize: 11)
        serverResult.textColor = .secondaryLabelColor
        showServerResult("")

        let row = hStack([serverField, save, check])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return row
    }

    /// An empty result line is hidden, so it takes no space in the stack.
    private func showServerResult(_ text: String) {
        serverResult.stringValue = text
        serverResult.isHidden = text.isEmpty
    }

    private func showDictionaryResult(_ text: String, isError: Bool = false) {
        dictionaryResult.stringValue = text
        dictionaryResult.textColor = isError ? .systemRed : .secondaryLabelColor
        dictionaryResult.isHidden = text.isEmpty
    }

    private func dictionarySection() -> NSView {
        dictionaryResult.font = .systemFont(ofSize: 11)
        dictionaryResult.textColor = .secondaryLabelColor
        dictionaryResult.lineBreakMode = .byWordWrapping
        dictionaryResult.maximumNumberOfLines = 2
        dictionaryResult.preferredMaxLayoutWidth = Self.contentWidth
        showDictionaryResult("")

        let save = NSButton(title: "Save Dictionary", target: self, action: #selector(saveDictionary))
        let reload = NSButton(title: "Reload", target: self, action: #selector(reloadDictionary))
        let buttons = hStack([save, reload])

        return vStack([
            sectionLabel("Dictionary"),
            hint("Words to recognise (one per line or comma-separated, e.g. Supabase):"),
            scrollableTextBox(wordsTextView, height: 64),
            hint("Optional exact fixes (one per line: wrong -> right, e.g. Super base -> Supabase):"),
            scrollableTextBox(replacementsTextView, height: 64),
            buttons,
            dictionaryResult,
        ], spacing: 6)
    }

    private static func makePlainTextView() -> NSTextView {
        let view = NSTextView()
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textContainerInset = NSSize(width: 4, height: 4)
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        return view
    }

    private func scrollableTextBox(_ textView: NSTextView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            scroll.heightAnchor.constraint(equalToConstant: height),
        ])
        return scroll
    }

    private func optionsRow() -> NSView {
        livePreview.target = self
        livePreview.action = #selector(toggleLivePreview)
        livePreview.toolTip = "Send audio so far to the configured server while recording. Only the final text is pasted."
        previewInterval.addItems(withTitles: PreviewInterval.allCases.map { "\($0.rawValue) s" })
        previewInterval.target = self
        previewInterval.action = #selector(selectPreviewInterval)
        previewInterval.setAccessibilityLabel("Live preview interval")
        launchAtLogin.target = self
        launchAtLogin.action = #selector(toggleLaunchAtLogin)
        localLog.target = self
        localLog.action = #selector(toggleLocalLog)
        localLog.toolTip = "Stores transcripts and the last 20 failed recordings in plain form on this Mac."
        return vStack([hStack([livePreview, previewInterval, launchAtLogin]), localLog], spacing: 4)
    }

    /// Hotkeys as checkboxes: arming several at once is the point, since fn
    /// only ever reaches macOS from an Apple keyboard and an external keyboard
    /// needs a trigger of its own. Modifier keys and F13-F19 sit in two columns
    /// so the window stays short enough for small screens.
    private func hotkeySection() -> NSView {
        for (index, button) in hotkeyChecks.enumerated() {
            button.target = self
            button.action = #selector(toggleHotkey(_:))
            button.tag = index
        }
        // hotkeyChecks follows HotkeyConfig.presets: the modifiers, then F13-F19.
        let modifierCount = HotkeyConfig.modifierPresets.count
        let columns = NSStackView(views: [
            vStack(Array(hotkeyChecks[..<modifierCount]), spacing: 4),
            vStack(Array(hotkeyChecks[modifierCount...]), spacing: 4),
        ])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.spacing = 40

        // F13-F19 needs a word of explanation: no real keyboard sends them
        // until the user remaps a key onto one.
        return vStack([
            sectionLabel("Hotkeys (hold any to dictate)"),
            columns,
            hint("For an external keyboard, remap one of its keys"),
            hint("onto F13-F19 in the keyboard's own configurator."),
        ], spacing: 4)
    }

    private func hint(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func labeledRow(_ title: String, _ control: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true
        return hStack([label, control])
    }

    // MARK: - State sync

    /// Populate every control from the current config and permission state.
    private func refresh() {
        statusValue.stringValue = controller.status.menuText
        micRow.update(granted: Permissions.hasMicrophone)
        axRow.update(granted: Permissions.hasAccessibility)

        serverField.stringValue = controller.config.serverBaseURLString

        languagePopup.removeAllItems()
        for language in WhisperLanguage.allCases {
            languagePopup.addItem(withTitle: language.displayName)
            languagePopup.lastItem?.representedObject = language.rawValue
        }
        languagePopup.target = self
        languagePopup.action = #selector(selectLanguage)
        if let index = WhisperLanguage.allCases.firstIndex(of: controller.config.language) {
            languagePopup.selectItem(at: index)
        }

        syncHotkeyChecks()
        localLog.state = controller.config.keepLocalLog ? .on : .off
        livePreview.state = controller.config.livePreview ? .on : .off
        previewInterval.isEnabled = controller.config.livePreview
        if let index = PreviewInterval.allCases.firstIndex(of: controller.config.previewInterval) {
            previewInterval.selectItem(at: index)
        }
        launchAtLogin.state = controller.config.launchAtLogin ? .on : .off
        loadDictionaryFromServer()
    }

    /// While the window is open, re-poll the two permission states (they are
    /// granted out-of-band in System Settings) so the rows update live.
    private func startPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.micRow.update(granted: Permissions.hasMicrophone)
                self.axRow.update(granted: Permissions.hasAccessibility)
            }
        }
    }

    // MARK: - Actions (all via the shared DictationActions)

    @objc private func grantMicrophone() { actions.grantMicrophone() }
    @objc private func grantAccessibility() { actions.grantAccessibility() }

    @objc private func saveServerURL() {
        actions.setServerURL(serverField.stringValue)
        showServerResult("")
        loadDictionaryFromServer()
    }

    @objc private func reloadDictionary() {
        loadDictionaryFromServer()
    }

    private func loadDictionaryFromServer() {
        showDictionaryResult("Loading…")
        Task { [weak self] in
            guard let self else { return }
            do {
                let dict = try await self.actions.fetchDictionary()
                self.wordsTextView.string = WhisperDictionary.formatWords(dict.words)
                self.replacementsTextView.string = WhisperDictionary.formatReplacements(dict.replacements)
                self.showDictionaryResult(Self.dictionarySummary(dict, prefix: "Loaded"))
            } catch let error as WhisperError {
                self.showDictionaryResult(Self.dictionaryErrorMessage(error), isError: true)
            } catch {
                self.showDictionaryResult("Could not load dictionary", isError: true)
            }
        }
    }

    @objc private func saveDictionary() {
        let words = WhisperDictionary.parseWords(wordsTextView.string)
        let parsed = WhisperDictionary.parseReplacements(replacementsTextView.string)
        if !parsed.invalidLines.isEmpty {
            let first = parsed.invalidLines[0]
            showDictionaryResult("Invalid replacement line (use wrong -> right): \(first)", isError: true)
            return
        }

        let payload = WhisperDictionary(words: words, replacements: parsed.replacements)
        showDictionaryResult("Saving…")
        Task { [weak self] in
            guard let self else { return }
            do {
                let saved = try await self.actions.saveDictionary(payload)
                self.wordsTextView.string = WhisperDictionary.formatWords(saved.words)
                self.replacementsTextView.string = WhisperDictionary.formatReplacements(saved.replacements)
                self.showDictionaryResult(Self.dictionarySummary(saved, prefix: "Saved"))
            } catch let error as WhisperError {
                self.showDictionaryResult(Self.dictionaryErrorMessage(error), isError: true)
            } catch {
                self.showDictionaryResult("Could not save dictionary", isError: true)
            }
        }
    }

    private static func dictionarySummary(_ dict: WhisperDictionary, prefix: String) -> String {
        let w = dict.words.count == 1 ? "1 word" : "\(dict.words.count) words"
        let r = dict.replacements.count == 1 ? "1 replacement" : "\(dict.replacements.count) replacements"
        return "\(prefix): \(w), \(r)"
    }

    private static func dictionaryErrorMessage(_ error: WhisperError) -> String {
        if case .httpStatus(404) = error {
            return "Server does not support /dictionary yet (update whisper-service)"
        }
        return error.userMessage
    }

    @objc private func checkServer() {
        showServerResult("Checking…")
        Task { [weak self] in
            guard let self else { return }
            let line = await self.actions.checkServer()
            self.showServerResult(line)
        }
    }

    @objc private func selectLanguage() {
        guard let raw = languagePopup.selectedItem?.representedObject as? String,
              let language = WhisperLanguage(rawValue: raw) else { return }
        actions.setLanguage(language)
    }

    @objc private func toggleHotkey(_ sender: NSButton) {
        let index = sender.tag
        guard HotkeyConfig.presets.indices.contains(index) else { return }
        actions.setHotkey(HotkeyConfig.presets[index], enabled: sender.state == .on)
        // Re-read the config rather than trusting the click: disarming the last
        // hotkey is refused, and the checkbox must snap back when it is.
        syncHotkeyChecks()
    }

    /// Mirror the armed set onto the checkboxes.
    private func syncHotkeyChecks() {
        let armed = controller.config.hotkeys
        for (index, button) in hotkeyChecks.enumerated() {
            button.state = armed.contains(HotkeyConfig.presets[index]) ? .on : .off
        }
    }

    @objc private func toggleLocalLog() {
        actions.setLocalLog(localLog.state == .on)
    }

    @objc private func toggleLivePreview() {
        actions.setLivePreview(livePreview.state == .on)
        previewInterval.isEnabled = controller.config.livePreview
    }

    @objc private func selectPreviewInterval() {
        let index = previewInterval.indexOfSelectedItem
        guard PreviewInterval.allCases.indices.contains(index) else { return }
        actions.setPreviewInterval(PreviewInterval.allCases[index])
    }

    @objc private func toggleLaunchAtLogin() {
        actions.toggleLaunchAtLogin()
        launchAtLogin.state = controller.config.launchAtLogin ? .on : .off
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        onClose()
    }

    // MARK: - Small view helpers

    /// Width of the content inside the window's 20 pt margins.
    private static let contentWidth: CGFloat = 380

    private func vStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func hStack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        return stack
    }

    private func sectionLabel(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return line
    }
}

/// One "<permission>: ✓ Granted / ✗ Missing [Grant]" row.
private final class PermissionRow: NSStackView {
    private let name: NSTextField
    private let state = NSTextField(labelWithString: "")
    let grantButton = NSButton(title: "Grant", target: nil, action: nil)

    init(title: String) {
        name = NSTextField(labelWithString: "\(title):")
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        alignment = .centerY

        name.translatesAutoresizingMaskIntoConstraints = false
        name.widthAnchor.constraint(equalToConstant: 110).isActive = true
        state.font = .systemFont(ofSize: 12)

        addArrangedSubview(name)
        addArrangedSubview(state)
        addArrangedSubview(grantButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(granted: Bool) {
        if granted {
            state.stringValue = "✓ Granted"
            state.textColor = .systemGreen
            grantButton.isHidden = true
        } else {
            state.stringValue = "✗ Missing"
            state.textColor = .systemRed
            grantButton.isHidden = false
        }
    }
}
