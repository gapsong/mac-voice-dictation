import CoreAudio
import Foundation
import Testing
@testable import DictationCore

@Suite @MainActor struct HoldLogTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { folder.appendingPathComponent("holds.jsonl") }
    private var audio: URL { folder.appendingPathComponent("audio") }
    private func clean() { try? FileManager.default.removeItem(at: folder) }

    private func trace(now: @escaping () -> TimeInterval = { 0 }) -> HoldTrace {
        HoldTrace(hotkey: "F13", baseURL: URL(string: "http://127.0.0.1:9876")!,
                  pid: 123, bundlePath: "/tmp/Test.app",
                  startedAt: Date(timeIntervalSince1970: now()), now: now,
                  device: { .init(name: "Test input", uid: "input-1") })
    }

    private func rows(_ url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        #expect(data.last == 10)
        return try data.split(separator: 10).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        }
    }

    @Test func levelsAreFiniteAndScaleInt16BeforeSquaring() {
        for input in [[], [Int16](repeating: 0, count: 16000)] {
            let levels = AudioLevel(input)
            #expect(levels.peak == -120)
            #expect(levels.rms == -120)
        }
        let wave = (0..<16000).map { Int16(32767 * sin(Double($0) * .pi / 8)) }
        let levels = AudioLevel(wave)
        #expect(abs(levels.peak) < 0.01)
        #expect(abs(levels.rms + 3.01) < 0.01)
        #expect(AudioLevel([.min]).peak == 0)
    }

    @Test func namesDoNotChangeDecisions() {
        let credit = "Subtitles by the community."
        let speech = "Please turn on the subtitles."
        #expect(SilenceArtifactFilter.matchingPattern(credit) == "subtitle_credit_en")
        #expect(SilenceArtifactFilter.isArtifact(credit))
        #expect(SilenceArtifactFilter.matchingPattern(speech) == nil)
        #expect(!SilenceArtifactFilter.isArtifact(speech))
        #expect(SilenceArtifactFilter.matchingPattern("  ") == "empty_normalized")
    }

    @Test func oldSettingsOptInAndExplicitOptOutRoundTrips() throws {
        let old = Data(#"{"serverBaseURLString":"http://localhost","language":"auto","launchAtLogin":false}"#.utf8)
        var config = try JSONDecoder().decode(AppConfig.self, from: old)
        #expect(config.keepLocalLog)
        config.keepLocalLog = false
        let encoded = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(AppConfig.self, from: encoded) == config)
    }

    @Test func showingTheLogBeforeLoggingCreatesOnlyAPrivateFolder() throws {
        defer { clean() }
        let nested = folder.appendingPathComponent("Logs/VoiceDictation", isDirectory: true)
        #expect(try HoldLog.revealableFolder(nested) == nested)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: nested.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        let mode = try FileManager.default.attributesOfItem(atPath: nested.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: nested.path).isEmpty)
        // Showing an existing log leaves it alone.
        try Data("x\n".utf8).write(to: nested.appendingPathComponent("holds.jsonl"))
        #expect(try HoldLog.revealableFolder(nested) == nested)
        #expect(try FileManager.default.contentsOfDirectory(atPath: nested.path) == ["holds.jsonl"])
    }

    @Test func holdSnapshotUsesKeyUpTimeAndIncludesFinalOutcome() async throws {
        defer { clean() }
        let log = HoldLog(enabled: true, folder: folder)
        var time = 0.125
        let hold = trace { time }
        hold.capturedBy { .init(name: "Other input", uid: "input-2") }
        hold.routedTo { .init(name: "Test output", uid: "output-1") }
        hold.chose(.device(2, .bluetoothAvoided))
        hold.engine("output_route_changed")
        hold.recovered(.digitalSilence)
        hold.captured(.init(channels: 3, layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3, transport: .builtIn),
                      mode: .callBoost)
        hold.output(OutputDuck.duck(from: 0.8, to: 0.24))
        hold.output(OutputRestore.keepUserChange)
        hold.appliedGain(0)
        let pcm = [Int16](repeating: 0, count: 32000)
        hold.status(.recording)
        hold.startReply(ready: true)
        time += 1
        let start = try #require(hold.previewSent())
        hold.previewBusy()
        time += 0.25
        hold.previewFinished(since: start)
        hold.previewShown("Draft")
        time += 0.75
        hold.release(committed: true, reason: "key_up", samples: pcm,
                     endedAt: Date(timeIntervalSince1970: time), configurationChanged: true)
        hold.status(.transcribing)
        hold.beginGate()
        hold.status(.warmingUp)
        time += 0.5
        hold.endGate(waited: true)
        hold.status(.transcribing)
        hold.attempt(bytes: 64044)
        time += 0.125
        hold.received(status: 200)
        hold.decoded(.init(text: "  Final.\n", language: "en", ms: 80), pattern: nil)
        hold.completed()
        hold.status(.inserting)
        hold.inserted("Final.")
        time += 0.25
        hold.status(.idle)
        log.submit(hold)
        hold.previewShown("late")
        await log.flush()

        let lines = try rows(file)
        try #require(lines.count == 1)
        let row = lines[0]
        #expect(row["event"] as? String == "hold")
        #expect(row["hold_id"] as? String == hold.record.holdId.uuidString)
        #expect(row["started_at"] as? String == "1970-01-01T00:00:00.125Z")
        #expect(row["ended_at"] as? String == "1970-01-01T00:00:02.125Z")
        #expect(row["bundle_path"] as? String == "/tmp/Test.app")
        #expect(row["hotkey"] as? String == "F13")
        let input = try #require(row["input"] as? [String: Any])
        #expect(input["device_uid"] as? String == "input-1")
        #expect(input["capture_device_uid"] as? String == "input-2")
        #expect(input["capture_device_name"] as? String == "Other input")
        #expect(input["output_device_name"] as? String == "Test output")
        #expect(input["capture_reason"] as? String == "bluetooth_avoided")
        #expect(input["engine"] as? String == "output_route_changed")
        #expect(input["recovered"] as? String == "digital_silence")
        #expect(input["channels"] as? Int == 3)
        #expect(input["layout_tag"] as? String == "0x00930003")
        #expect(input["capture_mode"] as? String == "call_boost")
        #expect(input["output_duck"] as? String == "kept_user_change")
        #expect(input["gain_db"] as? Double == 0)
        #expect(input["configuration_changed"] as? Bool == true)
        #expect(input["peak_dbfs"] as? Double == -120)
        #expect(input["duration_s"] as? Double == 2)
        let server = try #require(row["server"] as? [String: Any])
        #expect(server["host_port"] as? String == "127.0.0.1:9876")
        #expect(server["warm_up_seconds"] as? Double == 0.5)
        let preview = try #require(row["preview"] as? [String: Any])
        #expect(preview["last_text"] as? String == "Draft")
        #expect(preview["max_latency_ms"] as? Int == 250)
        #expect(preview["skipped_busy_ticks"] as? Int == 1)
        let final = try #require(row["final"] as? [String: Any])
        #expect(final["raw_text"] as? String == "  Final.\n")
        #expect(final["inserted_char_count"] as? Int == 6)
        #expect(final["client_latency_ms"] as? Int == 125)
        let timeline = try #require(row["timeline"] as? [[String: Any]])
        #expect(timeline.compactMap { $0["t_ms_since_start"] as? Int } == [0, 2000, 2000, 2500, 2625, 2875])
        #expect(timeline.last?["status"] as? String == AppStatus.idle.menuText)
        #expect(row["audio_file"] == nil)
        #expect(!FileManager.default.fileExists(atPath: audio.path))
    }

    @Test func onlyCommittedFailuresSaveTheNewestTwentyWavs() async throws {
        defer { clean() }
        let log = HoldLog(enabled: true, folder: folder)
        let tap = trace()
        tap.release(committed: false, reason: "key_up", samples: [1])
        log.submit(tap)
        let cancel = trace()
        cancel.release(committed: false, reason: "cancel", samples: [2])
        log.submit(cancel)
        await log.flush()
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        var names: [String] = []
        for index in 0...20 {
            let hold = trace()
            let samples = [Int16(index), -1]
            hold.release(committed: true, reason: "key_up", samples: samples)
            hold.completed(error: WhisperError.emptyText)
            log.submit(hold)
            await log.flush()
            let name = hold.record.holdId.uuidString + ".wav"
            names.append(name)
            let wav = audio.appendingPathComponent(name)
            #expect(try Data(contentsOf: wav) == WavEncoder.encode(samples: samples))
            // Deliberately separate mtimes without sleeping or relying on directory order.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index + 1))],
                                                  ofItemAtPath: wav.path)
        }
        let kept = try FileManager.default.contentsOfDirectory(atPath: audio.path)
        #expect(Set(kept) == Set(names.suffix(20)))
        let lines = try rows(file)
        #expect(lines.count == 23)
        #expect(lines.last?["audio_file"] as? String == "audio/" + names[20])
    }

    @Test func rotatesWholeLinesAndReplacesOnlyBackup() async throws {
        defer { clean() }
        let first = trace()
        first.release(committed: false, reason: "key_up", samples: [])
        let initial = HoldLog(enabled: true, folder: folder)
        initial.submit(first)
        await initial.flush()
        let bytes = try Data(contentsOf: file).count
        let log = HoldLog(enabled: true, folder: folder, sizeLimit: bytes * 2)
        var ids = [first.record.holdId.uuidString]
        for _ in 0..<4 {
            let hold = trace()
            hold.release(committed: false, reason: "key_up", samples: [])
            ids.append(hold.record.holdId.uuidString)
            log.submit(hold)
        }
        await log.flush()
        let current = try rows(file)
        let backup = try rows(file.appendingPathExtension("1"))
        #expect(current.compactMap { $0["hold_id"] as? String } == [ids[4]])
        #expect(backup.compactMap { $0["hold_id"] as? String } == [ids[2], ids[3]])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.filter { $0.hasPrefix("holds") }.count == 2)
    }

    @Test func disabledWritesNothingIncludingLifecycleAndQueuedWork() async {
        defer { clean() }
        let log = HoldLog(enabled: false, folder: folder)
        let hold = trace()
        hold.release(committed: true, reason: "key_up", samples: [1])
        log.launch(otherInstances: [])
        log.submit(hold)
        await log.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        log.enabled = true
        log.submit(hold)
        log.enabled = false
        await log.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func duplicateLaunchRecordsBothEventsInOrder() async throws {
        defer { clean() }
        let log = HoldLog(enabled: true, folder: folder)
        log.launch(otherInstances: [.init(pid: 42, bundlePath: "/tmp/Other.app")])
        await log.flush()
        let events = try rows(file)
        #expect(events.compactMap { $0["event"] as? String } == ["app_start", "app_exit_duplicate"])
        let others = try #require(events.first?["other_instances"] as? [[String: Any]])
        #expect(others.first?["pid"] as? Int == 42)
        #expect(others.first?["bundle_path"] as? String == "/tmp/Other.app")
    }

    @Test(arguments: [true, false])
    func blockedLogPathReportsOnceAndCanRecover(enabled: Bool) async throws {
        try Data().write(to: folder) // Not a directory. No dependency on filesystem permissions.
        defer { clean() }
        var errors = 0
        let log = HoldLog(enabled: enabled, folder: folder, report: { _ in errors += 1 })
        log.submit(trace())
        log.submit(trace())
        await log.flush()
        #expect(errors == (enabled ? 1 : 0))
        try FileManager.default.removeItem(at: folder)
        log.enabled = true
        log.submit(trace())
        await log.flush()
        #expect(try rows(file).count == 1)
    }

    @Test func audioErrorsAreReportedOnceWithoutLosingRecords() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: audio) // not a directory
        var errors = 0
        let log = HoldLog(enabled: true, folder: folder, report: { _ in errors += 1 })
        for _ in 0..<2 {
            let hold = trace()
            hold.release(committed: true, reason: "key_up", samples: [0])
            log.submit(hold)
        }
        await log.flush()
        #expect(errors == 1)
        #expect(try rows(file).count == 2)
    }
}
