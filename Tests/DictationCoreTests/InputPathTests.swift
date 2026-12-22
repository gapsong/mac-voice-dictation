import Foundation
import Testing
@testable import DictationCore

@Suite struct InputPathTests {
    private let optionDown = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x80140, keyCode: 61)
    private let optionUp = HotkeyEdgeResolver.Event.flagsChanged(flags: 0x100, keyCode: 61)

    @Test func secondModifierReleaseDoesNotRecord() {
        var keys = HotkeyEdgeResolver(hotkeys: [.f13, .rightOption])
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .began)
        #expect(keys.resolve(optionDown) == .ignored)
        #expect(keys.resolve(.keyUp(keyCode: 105)) == .ended)
        #expect(keys.resolve(optionUp) == .ignored)
        #expect(keys.resolve(optionDown) == .began)
        #expect(keys.resolve(optionUp) == .ended)
    }

    @Test func rearmingDoesNotTurnModifierReleaseIntoPress() {
        var keys = HotkeyEdgeResolver(hotkeys: [.rightOption])
        #expect(keys.resolve(optionDown) == .began)
        #expect(keys.update(hotkeys: [.f13, .rightOption]) == true)
        #expect(keys.resolve(optionUp) == .ignored)
        #expect(keys.resolve(optionDown) == .began)
    }

    @Test func heldFnAndRegularRepeatCannotTakeOver() {
        var keys = HotkeyEdgeResolver(hotkeys: [.fnGlobe, .f13, .rightOption])
        #expect(keys.resolve(optionDown) == .began)
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .ignored)
        #expect(keys.resolve(.flagsChanged(flags: 0x880140, keyCode: 63)) == .ignored)
        #expect(keys.resolve(.flagsChanged(flags: 0x800100, keyCode: 61)) == .ended)
        #expect(keys.resolve(.flagsChanged(flags: 0x820100, keyCode: 56)) == .ignored)
        #expect(keys.resolve(.flagsChanged(flags: 0x100, keyCode: 63)) == .ignored)
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .ignored)
        #expect(keys.resolve(.keyUp(keyCode: 105)) == .ignored)
    }

    @Test func newlyArmedFnAlreadyHeldDoesNotRecordOnShift() {
        var keys = HotkeyEdgeResolver(hotkeys: [.f13])
        #expect(keys.resolve(.flagsChanged(flags: 0x800100, keyCode: 63)) == .ignored)
        #expect(keys.update(hotkeys: [.fnGlobe]) == false)
        #expect(keys.resolve(.flagsChanged(flags: 0x820100, keyCode: 56)) == .ignored)
        #expect(keys.resolve(.flagsChanged(flags: 0x20000, keyCode: 63)) == .ignored)
        #expect(keys.resolve(.flagsChanged(flags: 0x820100, keyCode: 63)) == .began)
    }

    @Test func malformedIntervalPreservesOptOuts() throws {
        let data = Data(#"{"serverBaseURLString":"https://example.test","language":"de","launchAtLogin":true,"livePreview":false,"keepLocalLog":false,"previewInterval":"2"}"#.utf8)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(config.previewInterval == .standard)
        #expect(!config.keepLocalLog && !config.livePreview)
        #expect(config.language == .de && config.launchAtLogin)
    }

    @Test func brokenSettingsFailClosed() {
        let name = "InputPathTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = UserDefaultsConfigStore(defaults: defaults)
        #expect(store.load() == .default)
        #expect(!store.loadFailed)
        let nullFlag = Data(#"{"serverBaseURLString":"https://example.test","language":"de","launchAtLogin":false,"keepLocalLog":null}"#.utf8)
        for value in [Data("{bad".utf8), "not data", nullFlag] as [Any] {
            defaults.set(value, forKey: "AppConfig")
            let config = store.load()
            #expect(store.loadFailed)
            #expect(!config.keepLocalLog)
            #expect(!config.livePreview)
        }
    }

    @Test(arguments: ["server.example:9876", "file:///tmp", "ftp://example.test", "http://:9876",
                      "https://example.test:65536", "http://example.test:0", "https://example.test?x=1",
                      "https://example.test:9999999999999999999999999"])
    func rejectsInvalidServerBases(address: String) {
        var config = AppConfig.default
        config.serverBaseURLString = address
        #expect(config.serverBaseURL == nil)
    }

    @Test func tapResetCancelsOnceAndReconcilesPhysicalState() {
        var keys = HotkeyEdgeResolver(hotkeys: [.rightOption])
        #expect(keys.resolve(optionDown) == .began)
        #expect(keys.reset() == true)
        keys.synchronize { $0 == HotkeyConfig.rightOption.trigger }
        #expect(keys.heldTrigger == nil)
        #expect(keys.resolve(optionUp) == .ignored)
        #expect(keys.reset() == false)
        #expect(keys.resolve(optionDown) == .began)
        #expect(keys.reset() == true)
        keys.synchronize { _ in false } // key-up was missed while the tap was off
        #expect(keys.resolve(optionDown) == .began)
    }

    @Test func tapRecoveryKeepsOwnerUntilItsRealRelease() {
        var keys = HotkeyEdgeResolver(hotkeys: [.f13, .rightOption])
        #expect(keys.resolve(optionDown) == .began)
        for duration in [0.01, 1.0] {
            let result = keys.recoverTap(heldFor: duration, debounce: 0.08) { $0 == HotkeyConfig.rightOption.trigger }
            #expect(result == .keepHolding)
            #expect(keys.heldHotkey == .rightOption)
        }
        #expect(keys.resolve(optionUp) == .ended)
        #expect(keys.heldTrigger == nil)
    }

    @Test(arguments: [0.08, 1.0])
    func tapRecoveryCommitsLostReleaseExactlyOnce(duration: TimeInterval) {
        var keys = HotkeyEdgeResolver(hotkeys: [.f13, .rightOption])
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .began)
        let result = keys.recoverTap(heldFor: duration, debounce: 0.08) { $0 == HotkeyConfig.rightOption.trigger }
        #expect(result == .end(committed: true))
        #expect(keys.heldTrigger == nil)
        let repeated = keys.recoverTap(heldFor: 2, debounce: 0.08) { $0 == HotkeyConfig.rightOption.trigger }
        #expect(repeated == nil)
        #expect(keys.resolve(.keyUp(keyCode: 105)) == .ignored)
        #expect(keys.resolve(optionUp) == .ignored)
        #expect(keys.resolve(.keyDown(keyCode: 105)) == .began)
    }

    @Test func tapRecoveryDebouncesLostShortPress() {
        var keys = HotkeyEdgeResolver(hotkeys: [.fnGlobe])
        #expect(keys.resolve(.flagsChanged(flags: HotkeyConfig.fnFlagMask, keyCode: 63)) == .began)
        let result = keys.recoverTap(heldFor: 0.079, debounce: 0.08) { _ in false }
        #expect(result == .end(committed: false))
        #expect(keys.heldTrigger == nil)
    }

    @Test(arguments: [true, false])
    func recoveredModifierDistinguishesQueuedReleaseFromNextPress(queuedRelease: Bool) {
        var keys = HotkeyEdgeResolver(hotkeys: [.rightOption])
        #expect(keys.resolve(optionDown) == .began)
        let result = keys.recoverTap(heldFor: 1, debounce: 0.08) { _ in false }
        #expect(result == .end(committed: true))
        if queuedRelease {
            #expect(keys.resolve(optionUp, isDown: { _ in false }) == .ignored)
            #expect(keys.heldTrigger == nil)
        }
        #expect(keys.resolve(optionDown, isDown: { _ in true }) == .began)
        #expect(keys.resolve(optionUp) == .ended)
    }

    @Test func hintUsesFirstArmedKey() {
        var config = AppConfig.default
        config.setHotkey(.fnGlobe, enabled: false)
        #expect(config.launchHint.hasSuffix("hold F13 to dictate"))
        config.hotkeys = [.rightOption, .f13]
        #expect(config.launchHint.hasSuffix("hold Right Option to dictate"))
    }

    @MainActor private func trace() -> HoldTrace {
        HoldTrace(hotkey: "F13", baseURL: AppConfig.default.serverBaseURL!) {
            .init(name: nil, uid: nil)
        }
    }

    @Test @MainActor func interruptedAndEmptyCapturesKeepOnlyFailedAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = HoldLog(enabled: true, folder: folder)
        var holds = HoldState()
        for (samples, stopped) in [([Int16(23), 12], true), ([], false), ([Int16](repeating: 0, count: 4000), false)] {
            let trace = trace()
            holds.press(trace, busy: nil, startedAt: trace.record.startedAt)
            holds.started(client: WhisperClient(baseURL: AppConfig.default.serverBaseURL!))
            let result = holds.release(committed: true, reason: "key_up", samples: samples,
                                       endedAt: trace.record.startedAt.addingTimeInterval(1), engineStopped: stopped)
            guard case let .failed(message) = result else { Issue.record("Expected capture error"); return }
            #expect(!message.isEmpty)
            #expect(holds.recordingClient == nil)
            log.submit(holds.pressed)
            holds.finishPress()
            await log.flush()
            let wav = folder.appendingPathComponent("audio/\(trace.record.holdId).wav")
            #expect(try Data(contentsOf: wav) == WavEncoder.encode(samples: samples))
        }
        try FileManager.default.removeItem(at: folder)
    }

    @Test @MainActor func shortEmptyHoldLogsWithoutFailedWAV() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = HoldLog(enabled: true, folder: folder)
        var holds = HoldState()
        let trace = trace()
        holds.press(trace, busy: nil, startedAt: trace.record.startedAt)
        holds.started(client: WhisperClient(baseURL: AppConfig.default.serverBaseURL!))
        _ = holds.release(committed: true, reason: "key_up", samples: [],
                          endedAt: trace.record.startedAt.addingTimeInterval(0.24))
        log.submit(holds.pressed)
        await log.flush()
        let line = try Data(contentsOf: folder.appendingPathComponent("holds.jsonl"))
        let entry = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(entry["end_reason"] as? String == "too_short_no_audio")
        #expect(entry["audio_file"] == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio").path))
        try FileManager.default.removeItem(at: folder)
    }

    @Test @MainActor func cancellationAndRejectedPressDoNotReportCaptureErrors() {
        var holds = HoldState()
        holds.started(client: WhisperClient(baseURL: AppConfig.default.serverBaseURL!))
        guard case .discard = holds.release(committed: false, reason: "cancel", samples: [], engineStopped: true)
        else { Issue.record("A cancellation cannot be a capture failure"); return }
        guard case .discard = holds.release(committed: true, reason: "key_up", samples: [])
        else { Issue.record("No capture was started"); return }
    }

    @Test @MainActor func busyPressNeverGetsPreviousInsertion() {
        let first = trace(), busy = trace()
        var holds = HoldState()
        holds.press(first, busy: nil, startedAt: first.record.startedAt)
        holds.started(client: WhisperClient(baseURL: AppConfig.default.serverBaseURL!))
        _ = holds.release(committed: true, reason: "key_up", samples: [1])
        holds.press(busy, busy: .transcribing, startedAt: busy.record.startedAt)
        holds.status(.inserting)
        holds.status(.idle)
        holds.finishProcessing()
        #expect(first.record.timeline.map(\.status) == [AppStatus.inserting.menuText, AppStatus.idle.menuText])
        #expect(busy.record.input.captureStartError == "Busy: " + AppStatus.transcribing.menuText)
        #expect(busy.record.timeline.isEmpty)
    }

    @Test @MainActor func previewAndFinalKeepKeyDownClientEvenWithoutLogging() {
        let first = WhisperClient(baseURL: URL(string: "https://a.test")!)
        var selected = first
        var holds = HoldState()
        holds.press(trace(), busy: nil, startedAt: Date())
        holds.started(client: selected)
        selected = WhisperClient(baseURL: URL(string: "https://b.test")!)
        holds.discardTraces()
        #expect(holds.recordingClient === first)
        guard case let .transcribe(client) = holds.release(committed: true, reason: "key_up", samples: [1])
        else { Issue.record("Expected final transcription"); return }
        #expect(client === first)
        #expect(holds.recordingClient == nil)
        holds.finishProcessing()
        holds.started(client: selected)
        #expect(holds.recordingClient === selected)
    }
}
