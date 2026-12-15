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

    /// The trigger currently holding the recording open, if any.
    public private(set) var heldTrigger: HotkeyTrigger?

    public var heldHotkey: HotkeyConfig? { hotkeys.first { $0.trigger == heldTrigger } }

    // A key can be down without owning the recording, even across a re-arm.
    private var down: Set<HotkeyTrigger> = []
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

    /// Abandon a hold immediately when event delivery stops.
    @discardableResult
    public mutating func reset() -> Bool {
        let cancelled = heldTrigger != nil
        heldTrigger = nil
        down.removeAll()
        return cancelled
    }

    /// Just before enabling the tap, suppress keys already physically down
    /// until their release. A missed key-up must not invert the next press.
    public mutating func synchronize(isDown: (HotkeyTrigger) -> Bool) {
        down = Set((HotkeyConfig.presets + hotkeys).map(\.trigger).filter(isDown))
    }

    public mutating func resolve(_ event: Event) -> Outcome {
        let previous = down
        switch event {
        case let .flagsChanged(flags, code):
            // Track side keys even while unarmed. Their sibling shares the
            // aggregate flag, so only events for this key code flip its state.
            let side = HotkeyTrigger.modifierKey(keyCode: code)
            if !down.insert(side).inserted { down.remove(side) }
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
