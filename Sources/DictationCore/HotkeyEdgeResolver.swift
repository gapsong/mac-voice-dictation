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
/// - Side modifiers use the reported key code and its device-specific bits.
///   Repeated snapshots never toggle a hold.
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
        return .end(committed: Self.commits(heldFor: duration, debounce: debounce))
    }

    package static func commits(heldFor duration: TimeInterval, debounce: TimeInterval) -> Bool {
        duration >= debounce
    }

    public mutating func resolve(_ event: Event, isDown: ((HotkeyTrigger) -> Bool)? = nil) -> Outcome {
        let previous = down
        switch event {
        case let .flagsChanged(flags, code):
            updateModifiers(flags: flags, code: code, isDown: isDown)
        case let .keyDown(code):
            let key = HotkeyTrigger.regularKey(keyCode: code)
            guard hotkeys.contains(where: { $0.trigger == key }) else { return .ignored }
            down.insert(key)
        case let .keyUp(code):
            down.remove(.regularKey(keyCode: code))
        }

        let (owner, edge) = resolveOwner(previous: previous)
        heldTrigger = owner
        return edge
    }

    // Only a fresh edge may acquire ownership. Releasing the owner never
    // transfers the hold, even if the event also raised a different flag.
    private func resolveOwner(previous: Set<HotkeyTrigger>) -> (HotkeyTrigger?, Outcome) {
        if let held = heldTrigger {
            return down.contains(held) ? (held, .ignored) : (nil, .ended)
        }
        let owner = hotkeys.first { down.contains($0.trigger) && !previous.contains($0.trigger) }
        return (owner?.trigger, owner == nil ? .ignored : .began)
    }

    // A queued snapshot describes that event, even when the next press is
    // already visible to HID. Only sample if the event cannot tell sides apart.
    private enum SideState {
        case up, down, sample

        static func resolve(code: UInt16, flags: UInt64) -> Self {
            // Virtual key codes; NX_DEVICE*KEYMASK bits from IOKit/hidsystem/IOLLEvent.h.
            let masks: (aggregate: UInt64, side: UInt64, sibling: UInt64)
            switch code {
            case 54: masks = (0x100000, 0x10, 0x08) // Right Command
            case 55: masks = (0x100000, 0x08, 0x10) // Left Command
            case 58: masks = (0x80000, 0x20, 0x40)   // Left Option
            case 61: masks = (0x80000, 0x40, 0x20)   // Right Option
            case 59: masks = (0x40000, 0x01, 0x2000) // Left Control
            case 62: masks = (0x40000, 0x2000, 0x01) // Right Control
            case 56: masks = (0x20000, 0x02, 0x04)   // Left Shift
            case 60: masks = (0x20000, 0x04, 0x02)   // Right Shift
            default: return .sample
            }
            guard flags & masks.aggregate != 0 else { return .up }
            guard flags & (masks.side | masks.sibling) != 0 else { return .sample }
            return flags & masks.side != 0 ? .down : .up
        }
    }

    private mutating func updateModifiers(flags: UInt64, code: UInt16,
                                          isDown: ((HotkeyTrigger) -> Bool)?) {
        let side = HotkeyTrigger.modifierKey(keyCode: code)
        switch SideState.resolve(code: code, flags: flags) {
        case .up: down.remove(side)
        case .down: down.insert(side)
        case .sample:
            if let isDown { set(side, pressed: isDown(side)) }
        }
        for mask in flagMasks {
            set(.modifierFlag(mask: mask), pressed: flags & mask != 0)
        }
    }

    private mutating func set(_ trigger: HotkeyTrigger, pressed: Bool) {
        if pressed { down.insert(trigger) } else { down.remove(trigger) }
    }
}
