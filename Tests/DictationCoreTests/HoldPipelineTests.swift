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
        ([.flagsChanged(flags: 0x880140, keyCode: 61), .flagsChanged(flags: 0x800100, keyCode: 61),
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

    enum End: Equatable { case discard, shortTap, fail(String), send }

    private static let silenceRows: [(Bool, Bool, Bool, PCM, Double, End)] = [
        (PCM.zeros(4000), false, End.fail("Microphone delivers silence")), // no server request
        (.zeros(16000), false, .fail("Microphone delivers silence")),     // zeros for the whole hold
        (.zeros(4000), true, .fail("Microphone stopped during recording")),
        (.then(.zeros(4000), .quiet(8000)), false, .send),                 // leading zeros, then speech
        (.then(.zeros(8000), .raw([1])), false, .send),                    // HFP warm-up, any signal counts
        (.then(.quiet(4000), .zeros(8000)), false, .send),                 // speech, then a dead route
        (.then(.zeros(3999), .raw([1])), false, .send),                    // one LSB: a live mic
        (.zeros(3999), false, .send),                                      // too short to judge
        (.quiet(8000), false, .send),                                      // quiet room, -60 dBFS
    ].map { pcm, stopped, end in (true, true, stopped, pcm, 1, end) }

    @Test(arguments: [
        (false, true, true, [Int16(1)], 1.0, End.discard), // no capture started
        (true, false, true, [], 0.2, .discard),            // cancel wins over a stopped engine
        (true, false, false, [1], 0.05, .discard),         // short tap with audio
        (true, true, true, [], 1, .fail("Microphone stopped during recording")),
        (true, true, true, [1], 1, .fail("Microphone stopped during recording")),
        (true, true, false, [], 1, .fail("No audio captured")),
        (true, true, false, [0], 1, .send),                // a changed device alone isn't a failure
        (true, true, false, [], 0.16, .shortTap),
        (true, true, false, [], 0.349, .shortTap),
        (true, true, false, [], 0.35, .fail("No audio captured")),
        (true, true, true, [], 0.2, .fail("Microphone stopped during recording")),
        (true, true, false, [1], 0.2, .send),
        (true, false, false, [], 0.2, .discard),
        (false, true, false, [], 0.2, .discard),
    ] + silenceRows, [true, false])
    @MainActor func releasePriority(row: (Bool, Bool, Bool, PCM, Double, End), logging: Bool) {
        let (started, committed, stopped, pcm, duration, expected) = row
        let samples = pcm.samples
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let client = WhisperClient(baseURL: URL(string: "https://example.test")!)
        let trace = logging ? HoldTrace(hotkey: "F13", baseURL: client.baseURL, startedAt: start) {
            .init(name: nil, uid: nil)
        } : nil
        var holds = HoldState()
        holds.press(trace, busy: nil, startedAt: start)
        if started { holds.started(client: client) }
        let result = holds.release(committed: committed, reason: "key_up", samples: samples,
                                   endedAt: start.addingTimeInterval(duration),
                                   engineStopped: stopped, configurationChanged: true)
        switch result {
        case .tooShortNoAudio:
            #expect(expected == .shortTap)
            #expect(result.terminalStatus(from: .recording) == .idle)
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
            #expect(trace.record.committed == committed)
            #expect(trace.record.endReason == (expected == .shortTap ? "too_short_no_audio" : "key_up"))
            #expect(trace.record.input.configurationChanged)
            #expect(trace.record.input.engineStopped == stopped)
            #expect(trace.samples == samples)
        }
    }

    /// A call holds the built-in mic: an all-zero hold names the call, not a dead route.
    @Test(arguments: [
        (PCM.zeros(4000), InputShape.Exposure.sharedWithCall, false, End.fail(InputShape.Exposure.callMessage)),
        (.zeros(16000), .sharedWithCall, false, .fail(InputShape.Exposure.callMessage)),
        (.zeros(4000), .normal, false, .fail("Microphone delivers silence")),
        (.then(.zeros(8000), .raw([1])), .sharedWithCall, false, .send),   // any signal still goes out
        (.quiet(8000), .sharedWithCall, false, .send),
        (.zeros(3999), .sharedWithCall, false, .send),                     // too short to judge
        (.zeros(4000), .sharedWithCall, true, .fail("Microphone stopped during recording")),
    ])
    @MainActor func callSilence(pcm: PCM, exposure: InputShape.Exposure, stopped: Bool, expected: End) {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let client = WhisperClient(baseURL: URL(string: "https://example.test")!)
        var holds = HoldState()
        holds.press(nil, busy: nil, startedAt: start)
        holds.started(client: client)
        let result = holds.release(committed: true, reason: "key_up", samples: pcm.samples,
                                   endedAt: start.addingTimeInterval(1), engineStopped: stopped, exposure: exposure)
        switch result {
        case .failed(let reason): #expect(expected == .fail(reason))
        case .transcribe: #expect(expected == .send)
        case .discard, .tooShortNoAudio: Issue.record("Committed hold with audio: \(result)")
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

    @Test(arguments: [
        (AppStatus.idle, false, false, AppStatus.Press.needsPermission("Microphone")),
        (.error("prior"), true, false, .needsPermission("Accessibility")),
        (.needsPermission("Microphone"), true, true, .capture), (.idle, true, true, .capture),
        (.recording, true, true, .busy), (.transcribing, false, false, .busy),
        (.warmingUp, true, true, .busy), (.inserting, true, true, .busy),
    ])
    func admission(phase: AppStatus, mic: Bool, access: Bool, expected: AppStatus.Press) {
        var probes: [String] = []
        func probe(_ name: String, _ granted: Bool) -> Bool { probes.append(name); return granted }
        let press = phase.resolvePress(microphone: probe("mic", mic), accessibility: probe("access", access))
        #expect(press == expected)
        #expect(probes == (expected == .busy ? [] : mic ? ["mic", "access"] : ["mic"]))
    }

    @Test(arguments: [
        (AppStatus.recording, HoldState.Release.discard, AppStatus.idle as AppStatus?),
        (.recording, .tooShortNoAudio, .idle),
        (.recording, .failed("stopped"), .error("stopped")),
        (.needsPermission("Microphone"), .discard, nil), (.error("Mic unavailable"), .discard, nil),
        (.transcribing, .discard, nil), (.warmingUp, .discard, nil), (.inserting, .discard, nil),
    ])
    func releaseStatus(phase: AppStatus, release: HoldState.Release, expected: AppStatus?) {
        #expect(release.terminalStatus(from: phase) == expected)
    }

    @Test(arguments: [
        (AppStatus.recording, AppStatus.FinalEvent.progress(.transcribing), AppStatus.FinalEffect.show(.transcribing)),
        (.transcribing, .progress(.warmingUp), .show(.warmingUp)),
        (.warmingUp, .progress(.transcribing), .show(.transcribing)),
        (.transcribing, .reply(" \n"), .finish(.error("No speech detected"))),
        (.transcribing, .reply("  One\nTwo \n"), .insert("One\nTwo")),
        (.transcribing, .failed("offline"), .finish(.error("offline"))),
        (.inserting, .pasteFailed, .finish(.error("Paste failed"))),
        (.inserting, .pasteSettled, .finish(.idle)),
        (.idle, .reply("late"), .ignore), (.recording, .reply("previous hold"), .ignore),
        (.inserting, .reply("duplicate"), .ignore), (.idle, .progress(.transcribing), .ignore),
        // A terminal callback still owns cleanup, not the current UI status.
        (.recording, .pasteSettled, .release), (.idle, .pasteSettled, .release),
        (.recording, .failed("offline"), .release), (.idle, .pasteFailed, .release),
        (.idle, .reply(""), .release), (.recording, .reply(" \n"), .release),
    ])
    func finalTransitions(phase: AppStatus, event: AppStatus.FinalEvent, expected: AppStatus.FinalEffect) {
        #expect(phase.resolveFinal(event) == expected)
    }
}
