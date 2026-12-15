import Foundation

/// Headless presentation logic for the on-screen recording overlay. Maps an
/// `AppStatus` to what the floating HUD should show (label, accent, pulse) and
/// how long it should linger after the app returns to idle.
///
/// Kept free of AppKit so the mapping and the auto-hide timing policy are
/// unit-testable. The AppKit panel wiring lives in `Sources/VoiceDictation/`.
public enum OverlayViewModel {

    /// Visual emphasis for the overlay, mapped to a concrete colour by the panel.
    public enum Accent: Equatable, Sendable {
        /// Active recording - red, paired with a pulsing dot.
        case recording
        /// Working (transcribing / inserting) - neutral accent.
        case working
        /// Informational banner (e.g. the launch greeting).
        case info
        /// Something needs attention (error / missing permission).
        case warning
    }

    /// Everything the panel needs to render one overlay frame.
    public struct Presentation: Equatable, Sendable {
        public var label: String
        public var accent: Accent
        /// Whether to show the pulsing red recording dot.
        public var showsPulse: Bool

        public init(label: String, accent: Accent, showsPulse: Bool) {
            self.label = label
            self.accent = accent
            self.showsPulse = showsPulse
        }
    }

    /// Whether the overlay should be on-screen for a given status. Idle is the
    /// only state that hides it (after `idleHideDelay`); every active or
    /// attention state keeps it visible.
    public static func isVisible(for status: AppStatus) -> Bool {
        status != .idle
    }

    /// How the overlay should render for a given status. Returns `nil` for
    /// `.idle`, which has no visible presentation of its own (the panel fades
    /// out instead of rendering an idle frame).
    public static func presentation(for status: AppStatus) -> Presentation? {
        switch status {
        case .idle:
            return nil
        case .recording:
            return Presentation(label: "🎙 Recording…", accent: .recording, showsPulse: true)
        case .warmingUp:
            return Presentation(label: "⏳ Warming up server…", accent: .working, showsPulse: false)
        case .transcribing:
            return Presentation(label: "✍️ Transcribing…", accent: .working, showsPulse: false)
        case .inserting:
            return Presentation(label: "Inserting…", accent: .working, showsPulse: false)
        case .needsPermission(let what):
            return Presentation(label: "⚠ \(what) permission required", accent: .warning, showsPulse: false)
        case .error(let message):
            return Presentation(label: "⚠ \(message)", accent: .warning, showsPulse: false)
        }
    }

    /// Reserve the tallest draft for this hold; a cleared HUD starts at zero.
    public static func previewHeight(measured: CGFloat, previous: CGFloat) -> CGFloat {
        max(previous, measured)
    }

    static let previewCharacterLimit = 320

    /// Keep the newest words visible. Bound work for long dictations and
    /// cut by grapheme if the last token alone is wider than the whole HUD.
    public static func previewTail(_ text: String, fits: (String) -> Bool) -> String {
        let tail = text.suffix(previewCharacterLimit)
        if tail.startIndex == text.startIndex, fits(text) { return text }

        // Binary search keeps AppKit measurement cheap even for unbroken text.
        var low = 0
        var high = tail.count
        while low < high {
            let length = (low + high + 1) / 2
            if fits("… " + String(tail.suffix(length))) {
                low = length
            } else {
                high = length - 1
            }
        }
        guard low > 0 else { return "" }
        var visible = tail.suffix(low)
        if visible.startIndex > tail.startIndex,
           !tail[tail.index(before: visible.startIndex)].isWhitespace,
           let space = visible.firstIndex(where: { $0.isWhitespace }), space != visible.indices.last {
            visible = visible[visible.index(after: space)...]
        }
        return "… " + String(visible)
    }

    /// How long the overlay lingers on-screen after the app returns to idle
    /// before it fades out. Long enough to register the final "Inserting…", short
    /// enough not to nag.
    public static let idleHideDelay: TimeInterval = 1.2

    /// How long an attention banner (error / missing permission) stays before it
    /// dismisses itself. The controller never auto-leaves these terminal states,
    /// so without this the HUD - a floating panel that rides over every Space and
    /// full-screen app - would linger indefinitely after a failure.
    public static let attentionHideDelay: TimeInterval = 4.0

    /// How long the overlay should stay before auto-dismissing for a given
    /// status, or `nil` if it should remain until the next status change drives
    /// it away. Only the terminal attention states self-dismiss; the transient
    /// working states are always superseded by another status.
    public static func autoHideDelay(for status: AppStatus) -> TimeInterval? {
        switch status {
        case .error, .needsPermission:
            return attentionHideDelay
        default:
            return nil
        }
    }

    /// The fade-out animation duration once the linger delay elapses.
    public static let fadeDuration: TimeInterval = 0.35
}
