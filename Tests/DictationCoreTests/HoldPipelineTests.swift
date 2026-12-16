import Foundation
import Testing
@testable import DictationCore

@Suite struct HoldPipelineTests {
    typealias Key = HotkeyEdgeResolver.Event
    typealias Edge = HotkeyEdgeResolver.Outcome

    @Test(arguments: [
        ([Key.keyUp(keyCode: 105)], [Edge.ignored]),
        ([.keyDown(keyCode: 105), .keyDown(keyCode: 105), .keyUp(keyCode: 105)], [.began, .ignored, .ended]),
        ([.keyDown(keyCode: 105), .flagsChanged(flags: 0x800000, keyCode: 63), .keyUp(keyCode: 105),
          .flagsChanged(flags: 0x800000, keyCode: 56), .flagsChanged(flags: 0, keyCode: 63)],
         [.began, .ignored, .ended, .ignored, .ignored]),
        // Both rose together: configured order wins, and the other key cannot take over.
        ([.flagsChanged(flags: 0x800000, keyCode: 61), .flagsChanged(flags: 0x800000, keyCode: 61),
          .flagsChanged(flags: 0, keyCode: 63)], [.began, .ended, .ignored]),
    ])
    func ownerEdges(events: [Key], expected: [Edge]) {
        var keys = HotkeyEdgeResolver(hotkeys: [.rightOption, .fnGlobe, .f13])
        let edges = events.map { keys.resolve($0) }
        #expect(edges == expected)
        #expect(keys.heldTrigger == nil)
    }

    @Test(arguments: [
        (true, 0.079, HotkeyEdgeResolver.TapRecovery.keepHolding),
        (false, 0.079, .end(committed: false)),
        (false, 0.08, .end(committed: true)),
    ])
    func disabledTap(down: Bool, duration: Double, expected: HotkeyEdgeResolver.TapRecovery) {
        var keys = HotkeyEdgeResolver(hotkeys: [.f13])
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .began)
        let result = keys.recoverTap(heldFor: duration, debounce: 0.08) { _ in down }
        #expect(result == expected)
        #expect(keys.resolve(.keyUp(keyCode: 105)) == (down ? .ended : .ignored))
        let afterRelease = keys.recoverTap(heldFor: 1, debounce: 0.08) { _ in false }
        #expect(afterRelease == nil)
    }

    enum End: Equatable { case discard, fail(String), send }

    @Test(arguments: [
        (false, true, true, [Int16(1)], End.discard), // no capture started
        (true, false, true, [], .discard),            // cancel wins over a stopped engine
        (true, false, false, [1], .discard),          // short tap with audio
        (true, true, true, [], .fail("Microphone stopped during recording")),
        (true, true, true, [1], .fail("Microphone stopped during recording")),
        (true, true, false, [], .fail("No audio captured")),
        (true, true, false, [0], .send),              // a changed device alone isn't a failure
    ], [true, false])
    @MainActor func releasePriority(row: (Bool, Bool, Bool, [Int16], End), logging: Bool) {
        let (started, committed, stopped, samples, expected) = row
        let client = WhisperClient(baseURL: URL(string: "https://example.test")!)
        let trace = logging ? HoldTrace(hotkey: "F13", baseURL: client.baseURL) { .init(name: nil, uid: nil) } : nil
        var holds = HoldState()
        holds.press(trace, busy: nil)
        if started { holds.started(client: client) }
        let result = holds.release(committed: committed, reason: "key_up", samples: samples,
                                   engineStopped: stopped, configurationChanged: true)
        switch result {
        case .discard: #expect(expected == .discard)
        case .failed(let reason): #expect(expected == .fail(reason))
        case .transcribe(let destination):
            #expect(expected == .send)
            #expect(destination === client)
        }
        #expect(holds.recordingClient == nil)
        #expect(holds.processing === (expected == .send ? trace : nil))
        #expect(holds.pressed === (expected == .send ? nil : trace))
        if let trace {
            #expect(trace.record.input.configurationChanged)
            #expect(trace.record.input.engineStopped == stopped)
            #expect(trace.samples == samples)
        }
    }

    @Test(arguments: [12_799, 12_800, 12_801])
    @MainActor func releaseBeforeDraftRuns(count: Int) async {
        var displayed: [String?] = []
        let preview = LivePreviewScheduler(
            snapshot: { Array(repeating: 1, count: count) },
            request: { _ in Issue.record("Already stopped"); return "stale" },
            display: { displayed.append($0) }
        )
        preview.start(interval: .three)
        let pending = preview.tick()
        preview.stop() // Same actor turn: no request has had a chance to start.
        await pending?.value
        #expect(pending?.isCancelled == (count >= 12_800 ? true : nil))
        #expect(displayed == [nil])
    }
}
