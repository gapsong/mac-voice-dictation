import AVFoundation
import AudioToolbox
import CoreAudio
import DictationCore
import os

/// Captures microphone audio via `AVAudioEngine` and converts it to the mono,
/// 16-bit PCM, 16 kHz stream the whisper backend requires.
///
/// The engine's input tap delivers float samples at the hardware sample rate
/// (typically 44.1/48 kHz). A `CaptureConverter` picks or mixes the channels and
/// resamples each tap buffer to 16 kHz mono Int16, accumulating the result so
/// `stop()` can hand back the complete PCM buffer.
final class AudioCapture {

    enum CaptureError: Error {
        case inputUnavailable
        case devicePropertyFailed(OSStatus)
        case deviceMismatch
        case converterUnavailable
        case voiceProcessingUnavailable(String)
        case engineStartFailed(String)
    }

    private var last: (engine: AVAudioEngine, id: AudioDeviceID)?
    private let watch = EngineWatch()
    private var recording: CaptureBuffers?
    private weak var trace: HoldTrace?
    private var route = CaptureRoute(transport: .other, isSystemDefault: false)
    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "Audio")
    var isRecording: Bool { recording != nil }

    static func defaultDeviceID(_ selector: AudioObjectPropertySelector = kAudioHardwarePropertyDefaultInputDevice)
        -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         0, nil, &size, &id) == noErr, id != kAudioObjectUnknown else {
            return nil
        }
        return id
    }

    /// Every device with an input stream, in Core Audio's order, with its transport.
    static func inputDevices() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(hasInput).map { InputDevice(id: $0, transport: .init(coreAudio: transport($0))) }
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func transport(_ id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    /// Run off the event-tap queue. Core Audio returns retained CF strings.
    static func device(_ id: AudioDeviceID?) -> HoldTrace.Device {
        guard let id else { return .init(name: nil, uid: nil) }
        func string(_ selector: AudioObjectPropertySelector) -> String? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
            )
            var value: Unmanaged<CFString>?
            var bytes = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &value) == noErr else { return nil }
            return value?.takeRetainedValue() as String?
        }
        return .init(name: string(kAudioObjectPropertyName), uid: string(kAudioDevicePropertyDeviceUID))
    }

    /// `element` 1 is the input side: a voice-processing unit reports the default output on 0.
    private static func currentDevice(_ input: AVAudioInputNode, element: UInt32 = 0,
                                      bindTo device: AudioDeviceID? = nil) throws -> AudioDeviceID {
        guard let unit = input.audioUnit else { throw CaptureError.inputUnavailable }
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        if var device {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                              kAudioUnitScope_Global, 0, &device, size)
            guard status == noErr else { throw CaptureError.devicePropertyFailed(status) }
        }
        var actual = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, element, &actual, &size)
        guard status == noErr else { throw CaptureError.devicePropertyFailed(status) }
        return actual
    }

    /// The trace and the engine use the same key-down choice of capture device.
    /// `silence` starts the in-hold guard for that device's transport.
    @MainActor func start(deviceID: AudioDeviceID?, route: CaptureRoute, silence: DigitalSilence,
                          trace: HoldTrace?) throws {
        let freshness = watch.freshness
        let binding = CaptureBinding.resolve(engine: freshness, device: deviceID)
        trace?.engine(binding.engineLabel(freshness))
        self.trace = trace
        self.route = route
        do {
            try start(binding, attempt: .first, trace: trace, silence: silence)
        } catch CaptureError.engineStartFailed(let message) {
            guard let retry = binding.retryAfterStartFailure else { throw CaptureError.engineStartFailed(message) }
            try start(retry, attempt: .first, trace: trace, silence: silence)
        }
    }

    @MainActor private func start(_ binding: CaptureBinding, attempt: CaptureAttempt, trace: HoldTrace?,
                                  silence: DigitalSilence) throws {
        let engine: AVAudioEngine, id: AudioDeviceID
        switch binding {
        case .unavailable: throw CaptureError.inputUnavailable
        case .reuse(let device):
            guard let last else { throw CaptureError.inputUnavailable }
            (engine, id) = (last.engine, device)
        case .recreate(let device):
            (engine, id) = (AVAudioEngine(), device)
        }
        last = (engine, id)
        watch.track(engine, binding: id)
        let shape: InputShape
        do {
            shape = try bind(engine.inputNode, to: id, trace: trace)
        } catch {
            watch.observe(.startFailed, from: engine)
            throw error
        }
        let plan = CapturePlan.resolve(shape, attempt: attempt)
        if let fresh = binding.hosting(plan.mode) {
            return try start(fresh, attempt: attempt, trace: trace, silence: silence)
        }
        watch.observe(.mode(plan.mode), from: engine)
        trace?.captured(shape, mode: plan.mode)
        do {
            recording = try begin(engine, id: id, plan: plan, exposure: shape.exposure, trace: trace, silence: silence)
        } catch {
            watch.observe(.startFailed, from: engine)
            guard let retry = plan.mode.retryAfterFailure else { throw error }
            log.error("Voice processing capture failed, using plain input: \(String(describing: error), privacy: .public)")
            try start(.recreate(id), attempt: retry, trace: trace, silence: silence)
        }
    }

    /// Binds the input unit to the chosen device and reads its plain shape.
    @MainActor private func bind(_ input: AVAudioInputNode, to id: AudioDeviceID,
                                 trace: HoldTrace?) throws -> InputShape {
        let bound = try Self.currentDevice(input, bindTo: id)
        guard bound == id else {
            trace?.capturedBy { Self.device(bound) }
            throw CaptureError.deviceMismatch
        }
        return InputShape(format: input.inputFormat(forBus: 0), route: route)
    }

    @MainActor private func begin(_ engine: AVAudioEngine, id: AudioDeviceID, plan: CapturePlan,
                                  exposure: InputShape.Exposure, trace: HoldTrace?,
                                  silence: DigitalSilence) throws -> CaptureBuffers {
        let input = engine.inputNode
        let inputFormat = try format(of: engine, for: plan.mode)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.inputUnavailable
        }
        guard let converter = CaptureConverter(input: inputFormat, gainDb: plan.gainDb) else {
            throw CaptureError.converterUnavailable
        }
        let buffers = CaptureBuffers(engine: engine, converter: converter, silence: silence,
                                     exposure: exposure) { [weak self] event in
            self?.observe(event, from: engine)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak buffers] buffer, _ in
            buffers?.appendConverted(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
            let actual = try Self.currentDevice(input, element: plan.mode.deviceElement)
            trace?.capturedBy { Self.device(actual) }
            guard actual == id else { throw CaptureError.deviceMismatch }
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            if let error = error as? CaptureError { throw error }
            throw CaptureError.engineStartFailed(error.localizedDescription)
        }
        return buffers
    }

    /// The tap format for this mode. Voice processing needs a running output path, or it
    /// delivers zeros; the mixer has no sources, so nothing is played.
    @MainActor private func format(of engine: AVAudioEngine, for mode: CaptureMode) throws -> AVAudioFormat {
        let input = engine.inputNode
        switch mode {
        case .plain, .plainFallback:
            return input.inputFormat(forBus: 0)
        case .voiceProcessing:
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                log.error("Enabling voice processing failed: \(String(describing: error), privacy: .public)")
                throw CaptureError.voiceProcessingUnavailable(String(describing: error))
            }
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = true
            input.isVoiceProcessingInputMuted = false
            if #available(macOS 14.0, *) {
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false,
                                                                            duckingLevel: .min)
            }
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
            return input.outputFormat(forBus: 0)
        }
    }

    /// Tap thread. Engine events update freshness; a silent first window rebuilds once.
    private func observe(_ event: CaptureBuffers.Event, from engine: AVAudioEngine) {
        switch event {
        case .firstBuffer: watch.observe(.firstBuffer, from: engine)
        case .silence(.restart):
            watch.observe(.digitalSilence, from: engine)
            Task { @MainActor [weak self] in self?.rebuild(after: engine) }
        case .silence(.silent): watch.observe(.digitalSilence, from: engine)
        case .silence: return
        }
    }

    /// Same hold, same device, new engine. The silent one keeps recording until the
    /// new one runs; a failed rebuild leaves the release verdict to decide.
    @MainActor private func rebuild(after engine: AVAudioEngine) {
        guard let silent = recording, silent.engine === engine, let id = last?.id else { return }
        do {
            try start(.recreate(id), attempt: .silenceRebuild, trace: trace, silence: silent.silence.resolve(.restarted))
            _ = silent.finish()
            trace?.recovered(.digitalSilence)
        } catch {
            log.error("Rebuild after digital silence failed: \(String(describing: error), privacy: .public)")
        }
    }

    func snapshot() -> [Int16] { recording?.snapshot() ?? [] }

    /// A stale engine is never reused, so it is released here: a retained voice-processing
    /// unit would keep the built-in mic in its quiet call mode.
    func stop() -> (samples: [Int16], engineStopped: Bool, configurationChanged: Bool,
                    exposure: InputShape.Exposure) {
        trace = nil
        guard let recording else { return ([], false, false, .normal) }
        self.recording = nil
        let result = recording.finish()
        watch.observe(.stopped, from: recording.engine)
        if !watch.freshness.retainsEngine { last = nil }
        return (result.samples, result.engineStopped, result.configurationChanged, recording.exposure)
    }
}

/// Engine notifications and default-device listeners feed one freshness value. They
/// arrive on arbitrary threads, also while no hold is running.
private final class EngineWatch {
    private let lock = NSLock()
    private var engine: ObjectIdentifier?
    private var state = EngineFreshness.absent
    private var observer: NSObjectProtocol?
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let queue = DispatchQueue(label: "VoiceDictation.routes")

    init() {
        listen(kAudioHardwarePropertyDefaultOutputDevice, .output)
        listen(kAudioHardwarePropertyDefaultInputDevice, .input)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        for (address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
    }

    private func listen(_ selector: AudioObjectPropertySelector, _ route: EngineFreshness.Route) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.observe(.routeChanged(route)) }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                  queue, block) == noErr else { return }
        listeners.append((address, block))
    }

    var freshness: EngineFreshness { lock.withLock { state } }

    /// Only the newest engine's notifications count; a replaced one is gone.
    func track(_ engine: AVAudioEngine, binding id: AudioDeviceID) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        lock.withLock {
            self.engine = ObjectIdentifier(engine)
            state = state.resolve(.binding(id))
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            guard let engine else { return }
            self?.observe(.configurationChanged, from: engine)
        }
    }

    func observe(_ event: EngineFreshness.Event, from engine: AVAudioEngine) {
        lock.withLock {
            guard self.engine == ObjectIdentifier(engine) else { return }
            state = state.resolve(event)
        }
    }

    private func observe(_ event: EngineFreshness.Event) {
        lock.withLock { state = state.resolve(event) }
    }
}

/// Even on a reused engine, late callbacks must only see their own hold's buffers.
private final class CaptureBuffers {
    enum Event { case firstBuffer, silence(DigitalSilence) }

    let engine: AVAudioEngine
    let exposure: InputShape.Exposure
    private let converter: CaptureConverter
    private let lock = NSLock()
    private var accumulated: [Int16] = []
    private var observation = CaptureObservation.bound
    private var guardState: DigitalSilence
    private var observer: NSObjectProtocol?
    private let report: (Event) -> Void

    init(engine: AVAudioEngine, converter: CaptureConverter, silence: DigitalSilence,
         exposure: InputShape.Exposure, report: @escaping (Event) -> Void) {
        self.engine = engine
        self.exposure = exposure
        self.converter = converter
        self.guardState = silence
        self.report = report
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.observe(.configurationChanged)
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func observe(_ event: CaptureObservation.Event) {
        lock.withLock { observation = observation.resolve(event) }
    }

    var configurationChanged: Bool { lock.withLock { observation == .changed } }
    var samples: [Int16] { lock.withLock { accumulated } }
    var silence: DigitalSilence { lock.withLock { guardState } }

    func snapshot() -> [Int16] {
        lock.withLock { WhisperClient.previewSnapshot(accumulated) }
    }

    /// Detach this capture from its engine. Returns what it recorded.
    func finish() -> (samples: [Int16], engineStopped: Bool, configurationChanged: Bool) {
        let stoppedUnexpectedly = !engine.isRunning
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return (samples, stoppedUnexpectedly, configurationChanged)
    }

    func appendConverted(_ buffer: AVAudioPCMBuffer) {
        let first = lock.withLock {
            defer { observation = observation.resolve(.buffer) }
            return observation == .bound
        }
        if first { report(.firstBuffer) }
        guard let samples = converter.convert(buffer) else { return }
        let (before, after) = lock.withLock {
            accumulated.append(contentsOf: samples)
            let before = guardState
            guardState = guardState.resolve(.samples(samples))
            return (before, guardState)
        }
        if before != after { report(.silence(after)) }
    }
}
