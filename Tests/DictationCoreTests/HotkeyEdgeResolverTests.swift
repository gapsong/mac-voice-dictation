import Testing
@testable import DictationCore

/// The hold-to-talk state machine, exercised with the event shapes a real
/// keyboard produces. `HotkeyMonitor` is a thin CGEvent adapter over this, so
/// these tests cover the part that can actually be wrong.
@Suite struct HotkeyEdgeResolverTests {

    private static let fnMask = HotkeyConfig.fnFlagMask
    private static let shiftMask: UInt64 = 0x20000
    private static let rightOptionCode: UInt16 = 61
    private static let f13Code: UInt16 = 105

    private func resolver(
        _ hotkeys: [HotkeyConfig] = AppConfig.defaultHotkeys
    ) -> HotkeyEdgeResolver {
        HotkeyEdgeResolver(hotkeys: hotkeys)
    }

    // MARK: - fn / Globe

    @Test func shiftPressedWhileFnHeldDoesNotEndTheHold() {
        // The real reason fn reads its flag instead of alternating: any other
        // modifier moving produces a flagsChanged while fn is still down.
        var r = resolver()
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask, keyCode: 63)) == .began)
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask | Self.shiftMask, keyCode: 56)) == .ignored)
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask, keyCode: 56)) == .ignored)
        #expect(r.resolve(.flagsChanged(flags: 0, keyCode: 63)) == .ended)
    }

    @Test func flagsClearingWhileNothingHeldIsIgnored() {
        var r = resolver()
        #expect(r.resolve(.flagsChanged(flags: 0, keyCode: 63)) == .ignored)
        #expect(r.heldTrigger == nil)
    }

    // MARK: - Regular keys (the external-keyboard path)

    @Test func f13DownBeginsAndUpEnds() {
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ended)
    }

    @Test func autoRepeatWhileHoldingF13DoesNotRestartTheHold() {
        // Holding a regular key produces repeated keyDown events.
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .ignored)
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .ignored)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ended)
    }

    @Test func unrelatedTypingIsIgnored() {
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: 0)) == .ignored)
        #expect(r.resolve(.keyUp(keyCode: 0)) == .ignored)
        #expect(r.heldTrigger == nil)
    }

    @Test func typingWhileF13IsHeldDoesNotEndTheHold() {
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.resolve(.keyDown(keyCode: 0)) == .ignored)
        #expect(r.resolve(.keyUp(keyCode: 0)) == .ignored)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ended)
    }

    // MARK: - Side-specific modifiers

    private enum Step {
        case event(HotkeyEdgeResolver.Event, HotkeyEdgeResolver.Outcome, sample: Bool? = nil)
        case recover(Bool, HotkeyEdgeResolver.TapRecovery)
    }

    private static func side(_ code: UInt16) -> HotkeyConfig {
        HotkeyConfig(trigger: .modifierKey(keyCode: code), displayName: "Side \(code)")
    }

    private static let commandDown = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x100110, keyCode: 54)
    private static let commandUp = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x100, keyCode: 54)
    private static let commandOnly = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x100100, keyCode: 54)

    private static let scenarios: [(String, [HotkeyConfig], [Step])] = [
        ("release repeated during transcription", [side(54)], [
            .event(commandDown, .began), .event(commandUp, .ended), .event(commandUp, .ignored),
            .event(commandDown, .began), .event(commandUp, .ended),
        ]),
        ("first event after restart is a release", [side(54)], [
            .event(commandUp, .ignored), .event(commandDown, .began), .event(commandUp, .ended),
        ]),
        ("both commands, right released first", [side(54), side(55)], [
            .event(commandDown, .began), .event(.flagsChanged(flags: 0x100118, keyCode: 55), .ignored),
            .event(.flagsChanged(flags: 0x100108, keyCode: 54), .ended),
            .event(.flagsChanged(flags: 0x100108, keyCode: 55), .ignored),
            .event(.flagsChanged(flags: 0x100, keyCode: 55), .ignored),
        ]),
        ("synthetic Cmd+V after release, no physical Command", [side(54)], [
            .event(commandDown, .began), .event(commandUp, .ended),
            .event(commandOnly, .ignored, sample: false), .event(.keyDown(keyCode: 9), .ignored),
            .event(.keyUp(keyCode: 9), .ignored), .event(commandUp, .ignored),
        ]),
        ("missing side bits, sample the reported key", [side(54)], [
            .event(commandOnly, .began, sample: true), .event(commandOnly, .ignored, sample: true),
            .event(commandOnly, .ended, sample: false),
        ]),
        ("tap disabled, missed release then queued duplicates", [side(54)], [
            .event(commandDown, .began), .recover(true, .keepHolding), .recover(false, .end(committed: true)),
            .event(commandUp, .ignored, sample: false), .event(commandUp, .ignored, sample: false),
            .event(commandDown, .began), .event(commandUp, .ended),
        ]),
        ("queued release precedes a fresh press already visible to HID", [side(54)], [
            .event(commandDown, .began), .recover(false, .end(committed: true)),
            .event(commandUp, .ignored, sample: true), .event(commandDown, .began), .event(commandUp, .ended),
        ]),
        ("F13", [.f13], [
            .event(.keyDown(keyCode: 105), .began), .event(.keyDown(keyCode: 105), .ignored),
            .event(.keyUp(keyCode: 105), .ended),
        ]),
        ("fn / Globe", [.fnGlobe], [
            .event(.flagsChanged(flags: fnMask, keyCode: 63), .began),
            .event(.flagsChanged(flags: fnMask | shiftMask, keyCode: 56), .ignored),
            .event(.flagsChanged(flags: shiftMask, keyCode: 63), .ended),
        ]),
    ]

    @Test(arguments: scenarios)
    private func physicalEdges(name: String, hotkeys: [HotkeyConfig], steps: [Step]) {
        var keys = resolver(hotkeys)
        for step in steps {
            switch step {
            case let .event(event, expected, sample):
                let edge = keys.resolve(event, isDown: sample.map { down in { _ in down } })
                #expect(edge == expected, "\(name): \(event)")
            case let .recover(down, expected):
                let result = keys.recoverTap(heldFor: 1, debounce: 0.08) { _ in down }
                #expect(result == expected, "\(name)")
            }
        }
        #expect(keys.heldTrigger == nil)
    }

    @Test(arguments: [
        (UInt16(54), UInt64(0x100110)), (55, 0x100108), // Command
        (58, 0x80120), (61, 0x80140),                  // Option
        (59, 0x40101), (62, 0x42100),                  // Control
        (56, 0x20102), (60, 0x20104),                  // Shift
    ])
    func modifierSnapshots(code: UInt16, flags: UInt64) {
        var keys = resolver([Self.side(code)])
        let press = HotkeyEdgeResolver.Event.flagsChanged(flags: flags, keyCode: code)
        let release = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x100, keyCode: code)
        let edges = [press, press, release, release].map { keys.resolve($0) }
        #expect(edges == [.began, .ignored, .ended, .ignored])
    }

    @Test func rightOptionPressAndRelease() {
        var r = resolver([.rightOption])
        #expect(r.resolve(.flagsChanged(flags: 0x80140, keyCode: Self.rightOptionCode)) == .began)
        #expect(r.resolve(.flagsChanged(flags: 0x100, keyCode: Self.rightOptionCode)) == .ended)
    }

    @Test func leftOptionDoesNotDriveARightOptionHotkey() {
        // Left Option shares the aggregate flag but not the right-side bit.
        var r = resolver([.rightOption])
        #expect(r.resolve(.flagsChanged(flags: 0x80120, keyCode: 58)) == .ignored)
        #expect(r.heldTrigger == nil)
    }

    // MARK: - Several hotkeys armed at once

    @Test func eitherArmedHotkeyCanStartAHold() {
        var r = resolver()
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask, keyCode: 63)) == .began)
        #expect(r.resolve(.flagsChanged(flags: 0, keyCode: 63)) == .ended)

        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ended)
    }

    @Test func aSecondHotkeyPressedMidHoldCannotEndItEarly() {
        // The hold belongs to the key that started it: releasing the other one
        // must not stop the recording.
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask, keyCode: 63)) == .ignored)
        #expect(r.resolve(.flagsChanged(flags: 0, keyCode: 63)) == .ignored)
        #expect(r.heldTrigger == .regularKey(keyCode: Self.f13Code))
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ended)
    }

    @Test func holdSurvivesFnFlagTrafficFromTheOtherKeyboard() {
        // Both keyboards are live at once: fn moving on the built-in keyboard
        // while F13 is held on the external one must not disturb the hold.
        var r = resolver()
        #expect(r.resolve(.flagsChanged(flags: Self.fnMask, keyCode: 63)) == .began)
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .ignored)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ignored)
        #expect(r.resolve(.flagsChanged(flags: 0, keyCode: 63)) == .ended)
    }

    // MARK: - Re-arming

    @Test func changingTheArmedSetMidHoldAbandonsTheHold() {
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        #expect(r.update(hotkeys: [.fnGlobe]) == true)
        #expect(r.heldTrigger == nil)
        // The now-unwatched release must not be read as a second end.
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ignored)
    }

    @Test func changingTheArmedSetWithNoHoldReportsNothingToCancel() {
        var r = resolver()
        #expect(r.update(hotkeys: [.fnGlobe]) == false)
    }

    @Test func newlyArmedHotkeyWorksImmediately() {
        var r = resolver([.fnGlobe])
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .ignored)
        _ = r.update(hotkeys: [.fnGlobe, .f13])
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
    }

    @Test func disarmedHotkeyStopsFiring() {
        var r = resolver()
        _ = r.update(hotkeys: [.fnGlobe])
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .ignored)
    }

    @Test func resetDropsTheHold() {
        var r = resolver()
        #expect(r.resolve(.keyDown(keyCode: Self.f13Code)) == .began)
        r.reset()
        #expect(r.heldTrigger == nil)
        #expect(r.resolve(.keyUp(keyCode: Self.f13Code)) == .ignored)
    }
}
