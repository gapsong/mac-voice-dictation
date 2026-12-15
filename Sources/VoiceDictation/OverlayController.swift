import AppKit
import DictationCore

/// A non-activating floating panel that never becomes key or main. This is the
/// linchpin of the overlay's correctness: the app is an `.accessory` that pastes
/// into whatever app is frontmost via synthetic Cmd+V, so the HUD must never
/// steal focus or the paste lands in the wrong place. We show it with
/// `orderFrontRegardless()`, never `makeKeyAndOrderFront`.
private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The on-screen recording HUD. Appears at bottom-centre of the screen under the
/// mouse whenever the app is recording / transcribing / inserting (or needs
/// attention), and fades out shortly after returning to idle. Driven off the
/// single `DictationController` status stream so it stays in lockstep with the
/// menu-bar icon.
@MainActor
final class OverlayController {

    private let panel: OverlayPanel
    private let container: NSVisualEffectView
    private let dot: PulsingDot
    private let label: NSTextField
    private let preview = NSTextField(wrappingLabelWithString: "")
    private var reveal = PreviewReveal()
    private var draft = NSAttributedString(string: "")
    private var stopFrames: (() -> Void)?

    /// Pending fade-out after the app returns to idle (cancelled if a new active
    /// state arrives first).
    private var hideWorkItem: DispatchWorkItem?
    /// Pending auto-hide for a transient banner (the launch greeting).
    private var bannerWorkItem: DispatchWorkItem?
    /// Bumped on every show / fade so a stale fade-out completion (whose 0.35s
    /// animation is still in flight when a new active state re-shows the panel)
    /// knows it has been superseded and must not order the panel out.
    private var visibilityGeneration = 0

    private let horizontalPadding: CGFloat = 18
    private let verticalPadding: CGFloat = 12
    private let dotSize: CGFloat = 10
    private let dotGap: CGFloat = 10
    /// Margin above the Dock / bottom of the usable screen.
    private let bottomMargin: CGFloat = 84

    init() {
        panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.alphaValue = 0

        // Rounded, translucent HUD chrome that follows light/dark automatically.
        container = NSVisualEffectView()
        container.material = .hudWindow
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true

        dot = PulsingDot(diameter: dotSize)

        label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .left
        label.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false

        preview.font = PreviewText.font
        preview.textColor = .systemBlue
        preview.lineBreakMode = .byWordWrapping
        preview.maximumNumberOfLines = 0
        preview.isHidden = true
        container.addSubview(preview)
        container.addSubview(dot)
        container.addSubview(label)
        panel.contentView = container

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: horizontalPadding),
            dot.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: dotSize),
            dot.heightAnchor.constraint(equalToConstant: dotSize),

            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: dotGap),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -horizontalPadding),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: verticalPadding),
        ])
    }

    // MARK: - Status driven

    /// Update the overlay for a new app status. Called on every status change.
    func apply(status: AppStatus) {
        bannerWorkItem?.cancel()
        bannerWorkItem = nil

        guard let presentation = OverlayViewModel.presentation(for: status) else {
            // Idle: linger briefly, then fade out.
            scheduleHide(after: OverlayViewModel.idleHideDelay)
            return
        }
        hideWorkItem?.cancel()
        hideWorkItem = nil
        render(presentation)
        show()

        // Terminal attention states (error / missing permission) are never
        // driven back to idle by the controller, so dismiss them on a timer
        // rather than let the banner ride over every Space indefinitely.
        if let delay = OverlayViewModel.autoHideDelay(for: status) {
            scheduleHide(after: delay)
        }
    }

    /// Resize in place without re-showing the panel or restarting the pulse.
    func applyPreview(_ text: String?) {
        guard let text, !text.isEmpty else { return clearPreview() }
        let width = min(460, screenUnderMouse().visibleFrame.width * 0.8)
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        guard let sizingCell = preview.cell?.copy() as? NSTextFieldCell else { return }
        func measure(_ candidate: String) -> CGFloat {
            sizingCell.attributedStringValue = PreviewText.base(candidate)
            return ceil(sizingCell.cellSize(forBounds: bounds).height)
        }
        let tail = OverlayViewModel.previewTail(text) { measure($0) <= 88 }
        guard !tail.isEmpty else { return clearPreview() }
        let height = OverlayViewModel.previewHeight(
            measured: measure(tail), previous: preview.isHidden ? 0 : preview.frame.height
        )
        draft = PreviewText.base(tail)
        let now = CACurrentMediaTime()
        reveal.update(tail, at: now, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        preview.frame = NSRect(x: horizontalPadding, y: verticalPadding, width: width, height: height)
        preview.isHidden = false
        drawPreview(at: now)
        layoutToFit()
    }

    private func clearPreview() {
        guard !preview.isHidden else { return }
        stopFrames?()
        stopFrames = nil
        reveal = PreviewReveal()
        draft = NSAttributedString(string: "")
        preview.attributedStringValue = draft
        preview.isHidden = true
        layoutToFit()
    }

    @objc private func previewTick(_ sender: Any) {
        drawPreview(at: CACurrentMediaTime())
    }

    private func drawPreview(at now: TimeInterval) {
        let frame = reveal.frame(at: now)
        preview.attributedStringValue = PreviewText.render(draft, words: frame.words)
        guard frame.animating else {
            stopFrames?()
            stopFrames = nil
            return
        }
        guard stopFrames == nil else { return }
        let tick = #selector(previewTick(_:))
        if #available(macOS 14, *) {
            let link = preview.displayLink(target: self, selector: tick)
            link.add(to: .main, forMode: .common)
            stopFrames = { link.invalidate() }
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, target: self, selector: tick, userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            stopFrames = { timer.invalidate() }
        }
    }

    /// Show a transient informational banner (e.g. the launch greeting) that is
    /// not tied to an app status, then auto-dismiss it.
    func showBanner(_ text: String, duration: TimeInterval) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        render(OverlayViewModel.Presentation(label: text, accent: .info, showsPulse: false))
        show()

        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        bannerWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    // MARK: - Rendering

    private func render(_ presentation: OverlayViewModel.Presentation) {
        label.stringValue = presentation.label
        // The dot is the accent surface for every state, not just recording: a
        // static tinted dot for working/info/warning, a pulsing red one while
        // recording. Without this the working/warning accents never appear.
        dot.isHidden = false
        dot.color = color(for: presentation.accent)
        if presentation.showsPulse {
            dot.startPulsing()
        } else {
            dot.stopPulsing()
        }
        layoutToFit()
    }

    private func color(for accent: OverlayViewModel.Accent) -> NSColor {
        switch accent {
        case .recording: return .systemRed
        case .working: return .systemBlue
        case .info: return .systemGreen
        case .warning: return .systemOrange
        }
    }

    /// Size the panel to its content and position it bottom-centre on the screen
    /// under the mouse, comfortably above the Dock.
    private func layoutToFit() {
        container.layoutSubtreeIfNeeded()
        let labelSize = label.intrinsicContentSize
        let dotWidth = dot.isHidden ? 0 : (dotSize + dotGap)
        let previewWidth = preview.isHidden ? 0 : preview.frame.width
        let previewHeight = preview.isHidden ? 0 : preview.frame.height + 8
        let width = 2 * horizontalPadding + max(dotWidth + labelSize.width, previewWidth)
        let height = 2 * verticalPadding + max(labelSize.height, dotSize) + previewHeight

        let screen = screenUnderMouse()
        let visible = screen.visibleFrame
        let x = visible.midX - width / 2
        let y = visible.minY + bottomMargin
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func screenUnderMouse() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first!
    }

    // MARK: - Show / hide (never activating)

    private func show() {
        visibilityGeneration &+= 1
        // CRITICAL: order front WITHOUT taking key/main focus so the frontmost
        // app - the paste target - does not change.
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1
        }
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fadeOut() {
        clearPreview()
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = OverlayViewModel.fadeDuration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // AppKit runs this handler on the main thread, but the SDK types it
            // as a plain Sendable closure; state that isolation explicitly.
            MainActor.assumeIsolated {
                guard let self, self.visibilityGeneration == generation else { return }
                self.dot.stopPulsing()
                self.panel.orderOut(nil)
            }
        })
    }
}

/// Reserve every glyph up front. Only colours change between display ticks.
@MainActor
private enum PreviewText {
    static let font = NSFont.systemFont(ofSize: 16, weight: .medium)

    static func base(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.systemBlue])
    }

    static func render(_ draft: NSAttributedString, words: [PreviewReveal.Word]) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: draft)
        for word in words {
            if word.alpha < 1 {
                result.addAttribute(.foregroundColor, value: NSColor.systemBlue.withAlphaComponent(word.alpha),
                                    range: word.range)
            }
            if word.highlight > 0 {
                result.addAttribute(.backgroundColor, value: NSColor.systemBlue.withAlphaComponent(0.24 * word.highlight),
                                    range: word.range)
            }
        }
        return result
    }
}

/// A small filled circle that pulses its opacity while recording. Pure Core
/// Animation so it costs nothing when idle.
private final class PulsingDot: NSView {
    private let circle = CALayer()

    var color: NSColor = .systemRed {
        didSet { circle.backgroundColor = color.cgColor }
    }

    init(diameter: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        circle.frame = bounds
        circle.cornerRadius = diameter / 2
        circle.backgroundColor = color.cgColor
        layer?.addSublayer(circle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        circle.frame = bounds
        circle.cornerRadius = bounds.width / 2
    }

    func startPulsing() {
        guard circle.animation(forKey: "pulse") == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.25
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        circle.add(pulse, forKey: "pulse")
    }

    func stopPulsing() {
        circle.removeAnimation(forKey: "pulse")
    }
}
