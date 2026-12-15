import Foundation

/// Decides when a hold-to-talk press begins and ends, for a set of hotkeys
/// armed at once.
///
/// This is the part of the hotkey path worth testing, so it is pure Foundation
/// and knows nothing about CGEvent: `HotkeyMonitor` translates real events into
/// `Event` values and feeds them in. The rules it encodes:
///
/// - A hold is owned by the trigger that started it. Until that key is released
///   the other armed hotkeys are ignored, so pressing a second one mid-recording
///   can neither nest a hold nor end the recording early.
/// - fn/Globe carries no reliable key code, so its state is read straight off
///   the modifier flag. Unrelated `flagsChanged` events (Shift pressed while fn
///   is held) therefore resolve to "still down" rather than a release.
/// - Left/right modifiers share a flag bit, so they are matched by key code and
///   alternate press/release.
/// - Regular keys use key down/up, and their auto-repeat is absorbed by the
///   ownership rule above.
public struct HotkeyEdgeResolver: Equatable, Sendable {

    /// A keyboard event, reduced to what the decision actually needs.
    public enum Event: Equatable, Sendable {
        /// Modifier state changed. `flags` is the full `CGEventFlags` bitfield.
        case flagsChanged(flags: UInt64, keyCode: UInt16)
        case keyDown(keyCode: UInt16)
        case keyUp(keyCode: UInt16)
    }

    public enum Outcome: Equatable, Sendable {
        case began
        case ended
        case ignored
    }

    public enum TapRecovery: Equatable, Sendable {
        case keepHolding
        case end(committed: Bool)
    }

    /// The trigger currently holding the recording open, if any.
    public private(set) var heldTrigger: HotkeyTrigger?

    public var heldHotkey: HotkeyConfig? { hotkeys.first { $0.trigger == heldTrigger } }

    // A key can be down without owning the recording, even across a re-arm.
    private var down: Set<HotkeyTrigger> = []
    private var recoveredModifier: HotkeyTrigger?
    private var hotkeys: [HotkeyConfig]
    private var flagMasks: Set<UInt64> = []

    public init(hotkeys: [HotkeyConfig]) {
        self.hotkeys = hotkeys
        trackFlags()
    }

    private mutating func trackFlags() {
        // Observe fn even when unarmed: enabling it while held isn't a press.
        flagMasks = [HotkeyConfig.fnFlagMask]
        for key in hotkeys {
            if case let .modifierFlag(mask) = key.trigger { flagMasks.insert(mask) }
        }
    }

    /// Swap the armed set. Returns true when a hold in progress was abandoned:
    /// its key may no longer be watched, in which case its release would never
    /// arrive and the recording would hang open.
    public mutating func update(hotkeys: [HotkeyConfig]) -> Bool {
        self.hotkeys = hotkeys
        trackFlags()
        guard heldTrigger != nil else { return false }
        heldTrigger = nil
        return true
    }

    /// Abandon a hold when the monitor is torn down.
    @discardableResult
    public mutating func reset() -> Bool {
        let cancelled = heldTrigger != nil
        heldTrigger = nil
        recoveredModifier = nil
        down.removeAll()
        return cancelled
    }

    /// Sample each trigger once, even if it is both a preset and armed.
    public mutating func synchronize(isDown: (HotkeyTrigger) -> Bool) {
        down = Set((HotkeyConfig.presets + hotkeys).map(\.trigger)).filter(isDown)
    }

    /// After re-enabling delivery, reconcile the original owner against the
    /// physical snapshot. No owner means there is no release to report.
    public mutating func recoverTap(heldFor duration: TimeInterval, debounce: TimeInterval,
                                    isDown: (HotkeyTrigger) -> Bool) -> TapRecovery? {
        synchronize(isDown: isDown)
        guard let held = heldTrigger else { return nil }
        if down.contains(held) { return .keepHolding }
        heldTrigger = nil
        if case .modifierKey = held { recoveredModifier = held }
        return .end(committed: duration >= debounce)
    }

    public mutating func resolve(_ event: Event, isDown: ((HotkeyTrigger) -> Bool)? = nil) -> Outcome {
        let previous = down
        switch event {
        case let .flagsChanged(flags, code):
            // Track side keys even while unarmed. Their sibling shares the
            // aggregate flag, so only events for this key code flip its state.
            let side = HotkeyTrigger.modifierKey(keyCode: code)
            // A release between re-enable and sampling may also be queued.
            // Don't toggle that duplicate release into a new recording.
            if recoveredModifier == side, let isDown {
                recoveredModifier = nil
                if isDown(side) { down.insert(side) } else { down.remove(side) }
            } else if !down.insert(side).inserted {
                down.remove(side)
            }
            for mask in flagMasks {
                if flags & mask == 0 { down.remove(.modifierFlag(mask: mask)) }
                else { down.insert(.modifierFlag(mask: mask)) }
            }
        case let .keyDown(code):
            let key = HotkeyTrigger.regularKey(keyCode: code)
            guard hotkeys.contains(where: { $0.trigger == key }) else { return .ignored }
            down.insert(key)
        case let .keyUp(code):
            down.remove(.regularKey(keyCode: code))
        }

        if let held = heldTrigger {
            guard !down.contains(held) else { return .ignored }
            heldTrigger = nil
            return .ended
        }
        for key in hotkeys where down.contains(key.trigger) && !previous.contains(key.trigger) {
            heldTrigger = key.trigger
            return .began
        }
        return .ignored
    }
}
