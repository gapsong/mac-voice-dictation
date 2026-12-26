import Foundation

/// Value snapshot. Only the writer touches PCM or serializes the record.
struct HoldRecord: Encodable, Sendable {
    let event = "hold"
    let holdId = UUID()
    let startedAt: Date
    var endedAt: Date?
    let pid: Int32
    let bundlePath: String
    let hotkey: String
    var committed = false
    var endReason = "key_up"
    var input = Input()
    var server: Server
    var preview = Preview()
    var final = Final()
    var timeline: [Transition] = []
    var audioFile: String?

    static let shortTapReason = "too_short_no_audio"
    var shouldSaveAudio: Bool { committed && !final.inserted && endReason != Self.shortTapReason }

    struct Input: Encodable, Sendable {
        var deviceName: String?
        var deviceUid: String?
        var captureDeviceName: String?
        var captureDeviceUid: String?
        var captureStartError: String?
        var captureReason: String?
        var outputDeviceName: String?
        var outputDuck: String?
        var engine: String?
        var recovered: String?
        var channels: UInt32?
        var layoutTag: String?
        var captureMode: String?
        /// Off reason, `captured`, `failed:<code>` or `server_unsupported`.
        var echoReference: String?
        var engineStopped = false
        var configurationChanged = false
        var sampleCount = 0
        var durationS = 0.0
        var peakDbfs = AudioLevel.silence
        var rmsDbfs = AudioLevel.silence
        var gainDb: Double?
    }

    struct Server: Encodable, Sendable {
        let hostPort: String
        var readyAtKeyDown = false
        var startReplyReceived = false
        var warmUpWaited = false
        var warmUpSeconds = 0.0
    }

    struct Preview: Encodable, Sendable {
        var requestsSent = 0
        var repliesShown = 0
        var skippedBusyTicks = 0
        var lastText: String?
        var maxLatencyMs = 0
    }

    struct Final: Encodable, Sendable {
        var requestSent = false
        var wavBytes = 0
        var attempts = 0
        var httpStatus: Int?
        var serverMs: Double?
        var echo: EchoReport?
        var clientLatencyMs: Int?
        var rawText: String?
        var filterVerdict: String?
        var matchedPattern: String?
        var error: String?
        var userMessage: String?
        var inserted = false
        var insertedCharCount = 0
    }

    struct Transition: Encodable, Sendable {
        let tMsSinceStart: Int
        let status: String
    }
}

/// One identity per key-down. Async callbacks capture this trace, never the
/// controller's current hold. A late draft cannot mutate a submitted snapshot.
@MainActor
public final class HoldTrace {
    public struct Device: Sendable {
        public let name: String?
        public let uid: String?

        public init(name: String?, uid: String?) {
            self.name = name
            self.uid = uid
        }
    }

    private(set) var record: HoldRecord
    private(set) var samples: [Int16] = []
    let device: Task<Device, Never>
    private(set) var captureDevice: Task<Device, Never>?
    private(set) var outputDevice: Task<Device, Never>?
    private let now: () -> TimeInterval
    private let start: TimeInterval
    private var gateStart: TimeInterval?
    private var finalStart: TimeInterval?

    public init(hotkey: String, baseURL: URL,
                pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                bundlePath: String = Bundle.main.bundlePath,
                startedAt: Date = Date(),
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                device: @escaping @Sendable () -> Device) {
        self.now = now
        start = now()
        let port = baseURL.port ?? (baseURL.scheme?.lowercased() == "https" ? 443 : 80)
        record = HoldRecord(startedAt: startedAt, pid: pid, bundlePath: bundlePath, hotkey: hotkey,
                            server: .init(hostPort: "\(baseURL.host ?? "unknown"):\(port)"))
        self.device = Task.detached(priority: .userInitiated, operation: device)
    }

    private func milliseconds(since instant: TimeInterval) -> Int {
        Int(((now() - instant) * 1000).rounded())
    }

    public func status(_ status: AppStatus) {
        record.timeline.append(.init(tMsSinceStart: milliseconds(since: start), status: status.menuText))
    }

    public func capturedBy(_ device: @escaping @Sendable () -> Device) {
        captureDevice = Task.detached(priority: .userInitiated, operation: device)
    }

    /// The default output at key-down: a route change there is invisible in the input fields.
    public func routedTo(_ output: @escaping @Sendable () -> Device) {
        outputDevice = Task.detached(priority: .userInitiated, operation: output)
    }

    public func chose(_ choice: InputPolicy.Choice) {
        guard case .device(_, let reason) = choice else { return }
        record.input.captureReason = reason.rawValue
    }

    public func engine(_ label: String) { record.input.engine = label }

    public func recovered(_ reason: EngineFreshness.Reason) { record.input.recovered = reason.rawValue }

    /// The input shape at key-down, and the mode the capture runs in.
    public func captured(_ shape: InputShape, mode: CaptureMode) {
        record.input.channels = shape.channels
        record.input.layoutTag = shape.layoutLabel
        record.input.captureMode = mode.rawValue
    }

    /// Key-down decision, then replaced by the restore result at hold end.
    public func output(_ duck: OutputDuck) { record.input.outputDuck = duck.label }
    public func output(_ restore: OutputRestore) { record.input.outputDuck = restore.label }

    func appliedGain(_ db: Double) { record.input.gainDb = db }

    /// Music cancellation: the key-down plan, then what the final request carried.
    public func echoReference(_ label: String) { record.input.echoReference = label }

    public func captureFailed(_ reason: String) { record.input.captureStartError = reason }

    public func release(committed: Bool, reason: String, samples: [Int16], endedAt: Date = Date(),
                        engineStopped: Bool = false, configurationChanged: Bool = false) {
        record.endedAt = endedAt
        record.committed = committed
        record.endReason = reason
        record.input.engineStopped = engineStopped
        record.input.configurationChanged = configurationChanged
        record.input.sampleCount = samples.count
        record.input.durationS = Double(samples.count) / Double(WavEncoder.defaultSampleRate)
        self.samples = samples
    }

    public func startReply(ready: Bool) {
        record.server.startReplyReceived = true
        record.server.readyAtKeyDown = ready
    }

    func beginGate() { gateStart = now() }

    func endGate(waited: Bool) {
        guard waited, let gateStart else { return }
        record.server.warmUpWaited = true
        record.server.warmUpSeconds = now() - gateStart
    }

    func previewBusy() { record.preview.skippedBusyTicks += 1 }

    func previewSent() -> TimeInterval? {
        guard !Task.isCancelled else { return nil }
        record.preview.requestsSent += 1
        return now()
    }

    func previewFinished(since sent: TimeInterval) {
        record.preview.maxLatencyMs = max(record.preview.maxLatencyMs, milliseconds(since: sent))
    }

    func previewShown(_ text: String) {
        record.preview.repliesShown += 1
        record.preview.lastText = text
    }

    func attempt(bytes: Int) {
        if finalStart == nil { finalStart = now() }
        record.final.requestSent = true
        record.final.wavBytes = bytes
        record.final.attempts += 1
        record.final.httpStatus = nil
    }

    func received(status: Int) { record.final.httpStatus = status }

    func decoded(_ response: TranscribeResponse, pattern: String?) {
        record.final.rawText = response.text
        record.final.serverMs = response.ms
        record.final.echo = response.echo
        record.final.filterVerdict = pattern == nil ? "accepted" : "rejected"
        record.final.matchedPattern = pattern
    }

    func completed(error: Error? = nil) {
        if let finalStart { record.final.clientLatencyMs = milliseconds(since: finalStart) }
        guard let error else { return }
        if let whisper = error as? WhisperError {
            record.final.error = whisper.caseName
            record.final.userMessage = whisper.userMessage
        } else {
            record.final.error = String(describing: type(of: error))
            record.final.userMessage = "Transcription failed"
        }
    }

    public func inserted(_ text: String) {
        record.final.inserted = true
        record.final.insertedCharCount = text.count
    }
}

private extension WhisperError {
    var caseName: String {
        switch self {
        case .backendDown: return "backendDown"
        case .notReady: return "notReady"
        case .emptyText: return "emptyText"
        case .httpStatus: return "httpStatus"
        case .decoding: return "decoding"
        case .unreachable: return "unreachable"
        }
    }
}

/// The key currently down can be a rejected press while an earlier hold is
/// still processing. Keep the recording destination independent of logging.
@MainActor
public struct HoldState {
    public private(set) var pressed: HoldTrace?
    public private(set) var processing: HoldTrace?
    public private(set) var recordingClient: WhisperClient?
    private var busyPress = false
    private var pressedAt = Date.distantPast // Key-down, independent of optional logging and capture startup.

    public init() {}

    public mutating func press(_ trace: HoldTrace?, busy: AppStatus?, startedAt: Date) {
        pressedAt = startedAt
        pressed = trace
        busyPress = busy != nil
        if let busy { trace?.captureFailed("Busy: " + busy.menuText) }
    }

    public func status(_ status: AppStatus) {
        if let processing { processing.status(status) }
        else if !busyPress { pressed?.status(status) }
    }

    public mutating func started(client: WhisperClient) {
        recordingClient = client
    }

    public enum Release {
        case discard, tooShortNoAudio
        case failed(String)
        case transcribe(WhisperClient)

        static func resolve(client: WhisperClient?, committed: Bool, engineStopped: Bool,
                            samples: [Int16], exposure: InputShape.Exposure, pressedAt: Date, endedAt: Date) -> Self {
            guard committed, let client else { return .discard }
            switch (engineStopped, samples.isEmpty, DigitalSilence.verdict(samples)) {
            case (true, _, _): return .failed("Microphone stopped during recording")
            case (false, true, _) where endedAt < pressedAt.addingTimeInterval(0.35): return .tooShortNoAudio
            case (false, true, _): return .failed("No audio captured")
            case (false, false, .silent): return .failed(exposure.silenceMessage)
            case (false, false, _): return .transcribe(client)
            }
        }

        func logReason(_ reason: String) -> String {
            guard case .tooShortNoAudio = self else { return reason }
            return HoldRecord.shortTapReason
        }

        // Releasing a busy or denied press must not clear somebody else's status.
        package func terminalStatus(from status: AppStatus) -> AppStatus? {
            switch self {
            case .discard, .tooShortNoAudio: return status == .recording ? .idle : nil
            case .failed(let reason): return .error(reason)
            case .transcribe: return nil
            }
        }
    }

    public mutating func release(committed: Bool, reason: String, samples: [Int16], endedAt: Date = Date(),
                                 engineStopped: Bool = false, configurationChanged: Bool = false,
                                 exposure: InputShape.Exposure = .normal) -> Release {
        let outcome = Release.resolve(client: recordingClient, committed: committed, engineStopped: engineStopped,
                                      samples: samples, exposure: exposure, pressedAt: pressedAt, endedAt: endedAt)
        pressed?.release(committed: committed, reason: outcome.logReason(reason), samples: samples, endedAt: endedAt,
                         engineStopped: engineStopped, configurationChanged: configurationChanged)
        recordingClient = nil
        if case .transcribe = outcome {
            processing = pressed
            pressed = nil
        }
        return outcome
    }

    public mutating func finishPress() { pressed = nil }
    public mutating func finishProcessing() { processing = nil }
    public mutating func discardTraces() {
        pressed = nil
        processing = nil
    }
}
