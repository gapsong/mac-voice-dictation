import CoreAudio
import Foundation
import Testing
@testable import DictationCore

/// Music cancellation: the key-down plan, the key-up upload and their pure helpers.
@Suite struct EchoReferenceTests {

    // MARK: Key-down plan

    @Test(arguments: [
        (false, OutputRoute.builtInSpeakers, SystemAudioTapSupport.available, SystemAudioPermission.granted,
         EchoReferencePlan.off(.disabled)),
        (false, .headphones, .tooOld, .denied, .off(.disabled)),
        (true, .headphones, .available, .granted, .off(.unsupportedOutput)),
        (true, .bluetooth, .available, .granted, .off(.unsupportedOutput)),
        (true, .airPlay, .available, .granted, .off(.unsupportedOutput)),
        (true, .usb, .available, .granted, .off(.unsupportedOutput)),
        (true, .display, .available, .granted, .off(.unsupportedOutput)),
        (true, .other, .available, .granted, .off(.unsupportedOutput)),
        (true, .headphones, .tooOld, .denied, .off(.unsupportedOutput)),
        (true, .builtInSpeakers, .tooOld, .granted, .off(.unsupportedOS)),
        (true, .builtInSpeakers, .tooOld, .denied, .off(.unsupportedOS)),
        (true, .builtInSpeakers, .available, .denied, .off(.permissionDenied)),
        (true, .builtInSpeakers, .available, .granted, .capture),
        (true, .builtInSpeakers, .available, .notDetermined, .capture),
        (true, .builtInSpeakers, .available, .unknown, .capture),
    ] as [(Bool, OutputRoute, SystemAudioTapSupport, SystemAudioPermission, EchoReferencePlan)])
    func keyDownPlan(enabled: Bool, output: OutputRoute, system: SystemAudioTapSupport,
                     permission: SystemAudioPermission, expected: EchoReferencePlan) {
        let environment = EchoEnvironment(output: output, system: system, permission: permission)
        #expect(EchoReferencePlan.resolve(enabled: enabled, environment: environment) == expected)
    }

    @Test func settingOffReadsNothingFromTheSystem() {
        var reads = 0
        func environment() -> EchoEnvironment {
            reads += 1
            return EchoEnvironment(output: .builtInSpeakers, system: .available, permission: .granted)
        }
        #expect(EchoReferencePlan.resolve(enabled: false, environment: environment()) == .off(.disabled))
        #expect(reads == 0)
        #expect(EchoReferencePlan.resolve(enabled: true, environment: environment()) == .capture)
        #expect(reads == 1)
    }

    static let ispk = OutputRoute.internalSpeaker, hdpn = OutputRoute.headphoneJack

    @Test(arguments: [
        (kAudioDeviceTransportTypeBuiltIn, ispk as UInt32?, OutputRoute.builtInSpeakers),
        (kAudioDeviceTransportTypeBuiltIn, hdpn, .headphones),
        (kAudioDeviceTransportTypeBuiltIn, nil, .other),
        (kAudioDeviceTransportTypeBuiltIn, 0x6C69_6E65, .other), // 'line'
        (kAudioDeviceTransportTypeBluetooth, nil, .bluetooth),
        (kAudioDeviceTransportTypeBluetoothLE, ispk, .bluetooth),
        (kAudioDeviceTransportTypeAirPlay, nil, .airPlay),
        (kAudioDeviceTransportTypeUSB, nil, .usb),
        (kAudioDeviceTransportTypeHDMI, nil, .display),
        (kAudioDeviceTransportTypeDisplayPort, nil, .display),
        (kAudioDeviceTransportTypeVirtual, ispk, .other),
        (kAudioDeviceTransportTypeAggregate, nil, .other),
        (0, ispk, .other),
    ] as [(UInt32, UInt32?, OutputRoute)])
    func outputRoute(transport: UInt32, dataSource: UInt32?, expected: OutputRoute) {
        #expect(OutputRoute(transport: transport, dataSource: dataSource) == expected)
    }

    @Test(arguments: [
        (0 as Int?, SystemAudioPermission.granted), (1, .denied), (2, .notDetermined),
        (nil, .unknown), (3, .unknown), (-1, .unknown),
    ] as [(Int?, SystemAudioPermission)])
    func permissionFromPreflight(result: Int?, expected: SystemAudioPermission) {
        #expect(SystemAudioPermission(preflight: result) == expected)
    }

    // MARK: Key-up upload

    /// One microphone sample at 16 kHz.
    static let sample: UInt64 = 62_500
    static let t0: UInt64 = 1_000_000_000

    static func track(_ samples: [Int16], at start: UInt64? = t0) -> EchoReferenceCapture {
        .captured(ReferenceTrack(samples: samples, startNanos: start))
    }

    @Test(arguments: [
        ("setting off", EchoReferenceCapture.off(.disabled), t0 as UInt64?, 4, EchoUpload.mono(label: "disabled")),
        ("headphones at key-down, speakers mid-hold: still off", .off(.unsupportedOutput), t0, 4,
         .mono(label: "unsupported_output")),
        ("old macOS", .off(.unsupportedOS), t0, 4, .mono(label: "unsupported_os")),
        ("permission denied", .off(.permissionDenied), t0, 4, .mono(label: "permission_denied")),
        ("tap failed", .failed("create_tap:-50"), t0, 4, .mono(label: "failed:create_tap:-50")),
        ("same start, same length", track([1, 2, 3, 4]), t0, 4, .withReference([1, 2, 3, 4])),
        ("speakers at key-down, headphones mid-hold: tap kept", track([5, 6, 7, 8]), t0, 4,
         .withReference([5, 6, 7, 8])),
        ("reference two samples late: leading zeros", track([1, 2, 3, 4], at: t0 + 2 * sample), t0, 4,
         .withReference([0, 0, 1, 2])),
        ("reference one sample early: lead cut", track([1, 2, 3, 4, 5], at: t0 - sample), t0, 4,
         .withReference([2, 3, 4, 5])),
        ("reference ends early: trailing zeros", track([1, 2]), t0, 4, .withReference([1, 2, 0, 0])),
        ("reference runs past key-up: tail cut", track([1, 2, 3, 4, 5, 6]), t0, 4, .withReference([1, 2, 3, 4])),
        ("0.4 samples late rounds to 0", track([1, 2, 3, 4], at: t0 + 25_000), t0, 4, .withReference([1, 2, 3, 4])),
        ("0.6 samples late rounds to 1", track([1, 2, 3, 4], at: t0 + 37_500), t0, 4, .withReference([0, 1, 2, 3])),
        ("reference over before the mic started", track([1, 2], at: t0 - 2 * sample), t0, 4,
         .mono(label: "failed:no_overlap")),
        ("reference starts after the mic ended", track([1, 2], at: t0 + 4 * sample), t0, 4,
         .mono(label: "failed:no_overlap")),
        ("tap delivered nothing", track([]), t0, 4, .mono(label: "failed:no_samples")),
        ("mic without host time", track([1, 2, 3, 4]), nil, 4, .mono(label: "failed:no_mic_time")),
        ("reference without host time", track([1, 2, 3, 4], at: nil), t0, 4, .mono(label: "failed:no_reference_time")),
    ] as [(String, EchoReferenceCapture, UInt64?, Int, EchoUpload)])
    func keyUpUpload(_ scenario: String, capture: EchoReferenceCapture, micStart: UInt64?, micCount: Int,
                     expected: EchoUpload) {
        let upload = EchoUpload.resolve(capture, micStartNanos: micStart, micCount: micCount)
        #expect(upload == expected, "\(scenario)")
        #expect(upload.label == expected.label)
        #expect(upload.reference.map(\.count) ?? micCount == micCount, "channel 1 matches the mic length")
    }

    // MARK: Mix and resample

    @Test(arguments: [
        ("stereo is averaged, not left only", [[0.5, -0.5], [1, 0]] as [[Float]], [0, 0.5] as [Float]),
        ("mono passes through", [[0.25], [-1]], [0.25, -1]),
        ("no frames", [], []),
    ] as [(String, [[Float]], [Float])])
    func mixToMono(_ scenario: String, frames: [[Float]], expected: [Float]) {
        let channels = frames.first?.count ?? 2
        #expect(EchoMix.mono(frames: frames.count, channels: channels) { frames[$0][$1] } == expected, "\(scenario)")
    }

    @Test func noChannelsMixToNothing() {
        #expect(EchoMix.mono(frames: 3, channels: 0) { _, _ in 1 } == [])
    }

    @Test func referenceResamplesWithTheMicConverter() throws {
        #expect(ReferenceConverter(sampleRate: 0) == nil)
        let converter = try #require(ReferenceConverter(sampleRate: 48_000))
        #expect(converter.convert([]) == nil)
        // One second in 10 ms IOProc blocks: 16,000 samples less the first block's filter tail.
        var pcm: [Int16] = []
        for block in 0..<100 {
            let sine = (0..<480).map { Float(0.5 * sin(2 * Double.pi * 440 * Double(block * 480 + $0) / 48_000)) }
            pcm += try #require(converter.convert(sine))
        }
        #expect(abs(pcm.count - 16_000) <= 16, "count \(pcm.count)")
        let peak = pcm.map { abs(Int($0)) }.max() ?? 0
        #expect(peak > 15_000 && peak < 17_500, "half scale in, half scale out: \(peak)")
    }

    // MARK: Wire format

    @Test func stereoWavInterleavesMicAndReference() throws {
        let data = try WavEncoder.encode(channels: [[1, 2, 3], [-1, -2, -3]])
        #expect(data.count == 44 + 3 * 2 * 2)
        #expect(u16(data, 22) == 2, "channels")
        #expect(u32(data, 24) == 16_000)
        #expect(u32(data, 28) == 64_000, "byte rate")
        #expect(u16(data, 32) == 4, "block align")
        #expect(u32(data, 40) == 12, "data bytes")
        #expect(u32(data, 4) == 36 + 12)
        let pcm = stride(from: 44, to: data.count, by: 2).map { Int16(bitPattern: u16(data, $0)) }
        #expect(pcm == [1, -1, 2, -2, 3, -3])
    }

    @Test(arguments: [[[Int16]](), [[1, 2], [1]]])
    func unevenChannelsAreRejected(channels: [[Int16]]) {
        #expect(throws: WavEncoder.WavError.unevenChannels) { try WavEncoder.encode(channels: channels) }
    }

    @Test func monoChannelEncodesLikeBefore() throws {
        #expect(try WavEncoder.encode(channels: [[1, -1]]) == WavEncoder.encode(samples: [1, -1]))
    }

    @Test func echoRequestCarriesTheHeaderAndStereoBody() throws {
        let base = URL(string: "https://whisper.example.com:9443")!
        let mono = try WavEncoder.encode(samples: [Int16](repeating: 1, count: 180 * 16_000))
        let stereo = try WavEncoder.encode(channels: [[Int16](repeating: 1, count: 180 * 16_000),
                                                      [Int16](repeating: 2, count: 180 * 16_000)])
        let echo = WhisperRequestFactory.transcribeRequest(
            baseURL: base, body: .withEchoReference(stereo: stereo, mono: mono), language: .de)
        let plain = WhisperRequestFactory.transcribeRequest(baseURL: base, body: .mono(mono), language: .de)
        #expect(echo.value(forHTTPHeaderField: "X-Echo-Reference") == "system-output")
        #expect(plain.value(forHTTPHeaderField: "X-Echo-Reference") == nil)
        #expect(echo.httpBody == stereo)
        #expect(echo.value(forHTTPHeaderField: "X-Language") == "de")
        #expect(echo.value(forHTTPHeaderField: "Content-Type") == "audio/wav")
        #expect(echo.timeoutInterval == plain.timeoutInterval, "same audio length, same budget")
    }

    static let stereo = Data([2]), mono = Data([1])

    @Test(arguments: [
        (TranscribeBody.withEchoReference(stereo: stereo, mono: mono), TranscribeBody.Reply.status(400),
         TranscribeBody.mono(mono) as TranscribeBody?),
        (.withEchoReference(stereo: stereo, mono: mono), .decoded(echo: false), .mono(mono)),
        (.withEchoReference(stereo: stereo, mono: mono), .decoded(echo: true), nil),
        (.withEchoReference(stereo: stereo, mono: mono), .status(200), nil),
        (.withEchoReference(stereo: stereo, mono: mono), .status(500), nil),
        (.withEchoReference(stereo: stereo, mono: mono), .status(503), nil),
        (.withEchoReference(stereo: stereo, mono: mono), .status(502), nil),
        (.withEchoReference(stereo: stereo, mono: mono), .status(422), nil),
        (.mono(mono), .status(400), nil),
        (.mono(mono), .decoded(echo: false), nil),
    ] as [(TranscribeBody, TranscribeBody.Reply, TranscribeBody?)])
    func oldServerFallback(body: TranscribeBody, reply: TranscribeBody.Reply, expected: TranscribeBody?) {
        #expect(body.fallback(after: reply) == expected)
    }

    @Test(arguments: [
        (#"{"text":"Hallo"}"#, nil as EchoReport?),
        (#"{"text":"Hallo","echo":{"applied":true,"reason":"cancelled","reduction_db":14.5,"lag_ms":42}}"#,
         EchoReport(applied: true, reason: "cancelled", reductionDb: 14.5, lagMs: 42)),
        (#"{"text":"Hallo","echo":{"applied":false,"reason":"not_sent"}}"#,
         EchoReport(applied: false, reason: "not_sent", reductionDb: nil, lagMs: nil)),
        (#"{"text":"Hallo","echo":{"applied":"yes","reduction_db":"x"}}"#, EchoReport.unreadable),
    ] as [(String, EchoReport?)])
    func echoReportDecodesWithoutRiskingTheText(json: String, expected: EchoReport?) throws {
        let response = try JSONDecoder().decode(TranscribeResponse.self, from: Data(json.utf8))
        #expect(response.text == "Hallo")
        #expect(response.echo == expected)
    }

    @Test @MainActor func holdLogKeepsTheEchoFieldsButNeverTheReferenceAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
        }
        let log = HoldLog(enabled: true, folder: folder)
        let hold = HoldTrace(hotkey: "F13", baseURL: URL(string: "http://127.0.0.1:9876")!) { .init(name: nil, uid: nil) }
        hold.echoReference("server_unsupported")
        hold.release(committed: true, reason: "key_up", samples: [1, 2, 3])
        hold.decoded(.init(text: "la", language: "de", ms: 5,
                           echo: EchoReport(applied: false, reason: "no_echo_found", reductionDb: 0.5, lagMs: 120)),
                     pattern: nil)
        log.submit(hold)
        await log.flush()
        let line = try Data(contentsOf: folder.appendingPathComponent("holds.jsonl"))
        let row = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        let input = try #require(row["input"] as? [String: Any])
        #expect(input["echo_reference"] as? String == "server_unsupported")
        let final = try #require(row["final"] as? [String: Any])
        let echo = try #require(final["echo"] as? [String: Any])
        #expect(echo["applied"] as? Bool == false)
        #expect(echo["reason"] as? String == "no_echo_found")
        #expect(echo["reduction_db"] as? Double == 0.5)
        #expect(echo["lag_ms"] as? Double == 120)
        // Not inserted, so the hold's WAV is kept: the microphone only, one channel.
        let audioFile = try #require(row["audio_file"] as? String)
        let wav = try Data(contentsOf: folder.appendingPathComponent(audioFile))
        #expect(u16(wav, 22) == 1)
        #expect(wav == (try WavEncoder.encode(samples: [1, 2, 3])))
    }

    private func u16(_ data: Data, _ offset: Int) -> UInt16 { UInt16(data[offset]) | UInt16(data[offset + 1]) << 8 }
    private func u32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[offset + $1]) << (8 * $1) }
    }
}

extension AppConfigTests {
    @Test(arguments: [
        (Stored.nothing, false),
        (.json("{\(AppConfigTests.base)}"), false),
        (.json("{\(AppConfigTests.base),\"keepLocalLog\":true}"), false),
        (.json("{\(AppConfigTests.base),\"cancelMusic\":true}"), true),
        (.json("{\(AppConfigTests.base),\"cancelMusic\":false}"), false),
    ] as [(Stored, Bool)])
    func cancelMusicIsOffUntilChosen(stored: Stored, expected: Bool) throws {
        let suiteName = "AppConfigTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        if case .json(let text) = stored { defaults.set(Data(text.utf8), forKey: "AppConfig") }
        var config = UserDefaultsConfigStore(defaults: defaults).load()
        #expect(config.cancelMusic == expected)
        config.cancelMusic.toggle()
        let encoded = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(AppConfig.self, from: encoded).cancelMusic == !expected)
    }
}
