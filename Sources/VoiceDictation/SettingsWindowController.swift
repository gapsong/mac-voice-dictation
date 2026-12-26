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
    private var isOpen = false

    // Live-updating views.
    private let statusValue = NSTextField(labelWithString: "")
    private let micRow = PermissionRow(title: "Microphone")
    private let axRow = PermissionRow(title: "Accessibility")
    private let serverField = NSTextField(string: "")
    private let serverResult = NSTextField(labelWithString: "")
    private lazy var dictionary = DictionarySection(controller: controller)
    private let languagePopup = NSPopUpButton()
    private let localLog = NSButton(checkboxWithTitle: "Keep a local dictation log", target: nil, action: nil)
    private let livePreview = NSButton(checkboxWithTitle: "Live preview", target: nil, action: nil)
    private let previewInterval = NSPopUpButton()
    private let avoidBluetooth = NSButton(checkboxWithTitle: "Avoid Bluetooth microphones", target: nil, action: nil)
    private let cancelMusic = NSButton(checkboxWithTitle: "Remove music from speakers", target: nil, action: nil)
    static let cancelMusicHelp = "While you hold the key, also record what this Mac plays through its built-in speakers, "
        + "so the server can remove it from your dictation. Needs System Audio Recording permission. Sent only to your "
        + "dictation server, never saved."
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

        NotificationCenter.default.addObserver(
            self, selector: #selector(menuServerChanged(_:)), name: StatusItemController.serverChanged, object: controller
        )
        controller.observeStatus { [weak self] status in
            self?.statusValue.stringValue = status.menuText
        }
    }

    // MARK: - Presentation

    /// Show (building lazily) and foreground the window.
    func show() {
        if window == nil { buildWindow() }
        refresh()
        if !isOpen { dictionary.reload() }
        isOpen = true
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

    private func dictionarySection() -> NSView {
        dictionary.result.preferredMaxLayoutWidth = Self.contentWidth
        return vStack([
            sectionLabel("Dictionary"),
            hint("Words to recognise (one per line or comma-separated):"),
            scrollableTextBox(dictionary.words, height: 64),
            hint("Optional exact fixes (one per line: wrong -> right):"),
            scrollableTextBox(dictionary.replacements, height: 64),
            hStack([dictionary.saveButton, dictionary.reloadButton]),
            dictionary.result,
        ], spacing: 6)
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
        avoidBluetooth.target = self
        avoidBluetooth.action = #selector(toggleAvoidBluetooth)
        avoidBluetooth.toolTip = "Record from another microphone when the system input is a Bluetooth headset. The system setting stays unchanged."
        cancelMusic.target = self
        cancelMusic.action = #selector(toggleCancelMusic)
        cancelMusic.toolTip = Self.cancelMusicHelp
        return vStack([hStack([livePreview, previewInterval, launchAtLogin]), localLog, avoidBluetooth, cancelMusic],
                      spacing: 4)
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
        avoidBluetooth.state = controller.config.avoidBluetoothMicrophones ? .on : .off
        cancelMusic.state = controller.config.cancelMusic ? .on : .off
        previewInterval.isEnabled = controller.config.livePreview
        if let index = PreviewInterval.allCases.firstIndex(of: controller.config.previewInterval) {
            previewInterval.selectItem(at: index)
        }
        launchAtLogin.state = controller.config.launchAtLogin ? .on : .off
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
        let previous = controller.config.serverBaseURLString
        actions.setServerURL(serverField.stringValue)
        if previous != controller.config.serverBaseURLString { refreshServer() }
    }

    @objc private func menuServerChanged(_ notification: Notification) {
        if isOpen { refreshServer() }
    }

    private func refreshServer() {
        serverField.stringValue = controller.config.serverBaseURLString
        showServerResult("")
        dictionary.reload()
    }

    @objc private func checkServer() {
        showServerResult("Checking…")
        Task { [weak self] in
            guard let self else { return }
            let line = await self.controller.checkServer()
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

    @objc private func toggleAvoidBluetooth() {
        actions.setAvoidBluetoothMicrophones(avoidBluetooth.state == .on)
    }

    @objc private func toggleCancelMusic() {
        actions.setCancelMusic(cancelMusic.state == .on)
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
        isOpen = false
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

/// Owns the editable controls and the single request/reply path for GET and PUT.
@MainActor
private final class DictionarySection: NSObject, NSTextViewDelegate {
    private let controller: DictationController
    private var editor = DictionaryEditor()
    private let undo = UndoManager()
    let words = DictionarySection.makePlainTextView()
    let replacements = DictionarySection.makePlainTextView()
    let result = NSTextField(labelWithString: "")
    lazy var saveButton = NSButton(title: "Save Dictionary", target: self, action: #selector(save))
    lazy var reloadButton = NSButton(title: "Reload", target: self, action: #selector(reload))

    init(controller: DictationController) {
        self.controller = controller
        super.init()
        words.delegate = self
        replacements.delegate = self
        result.font = .systemFont(ofSize: 11)
        result.lineBreakMode = .byWordWrapping
        result.maximumNumberOfLines = 2
        render()
    }

    private var server: String { controller.config.serverBaseURLString }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        editor.edit(words: words.string, replacements: replacements.string)
    }

    @objc func reload() {
        // Undo must not reintroduce a previous server's terms either.
        undo.removeAllActions()
        let request = editor.load(from: server)
        run(request)
    }

    @objc private func save() {
        guard let request = editor.save(to: server) else {
            render()
            return
        }
        run(request)
    }

    private func run(_ request: DictionaryEditor.Request) {
        render()
        Task { [weak self] in
            guard let self, editor.isCurrent(request, on: server) else { return }
            let reply: Result<WhisperDictionary, Error>
            do {
                if let payload = request.payload {
                    reply = .success(try await controller.saveDictionary(payload))
                } else {
                    reply = .success(try await controller.fetchDictionary())
                }
            } catch {
                reply = .failure(error)
            }
            editor.finish(request, on: server, with: reply)
            render()
        }
    }

    private func render() {
        words.isEditable = editor.canEdit
        replacements.isEditable = editor.canEdit
        saveButton.isEnabled = editor.canSave
        reloadButton.isEnabled = !editor.canEdit || editor.canSave
        if words.string != editor.words { words.string = editor.words }
        if replacements.string != editor.replacements { replacements.string = editor.replacements }
        result.stringValue = editor.message
        result.textColor = editor.isError ? .systemRed : .secondaryLabelColor
        result.isHidden = editor.message.isEmpty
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
