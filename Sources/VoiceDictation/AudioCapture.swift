import AVFoundation
import AudioToolbox
import CoreAudio
import DictationCore
import os

/// Captures microphone audio via `AVAudioEngine` and converts it to the mono,
/// 16-bit PCM, 16 kHz stream the whisper backend requires.
///
/// The engine's input tap delivers float samples at the hardware sample rate
/// (typically 44.1/48 kHz). An `AVAudioConverter` down-mixes and resamples each
/// tap buffer to 16 kHz mono Int16, accumulating the result so `stop()` can
/// hand back the complete PCM buffer.
final class AudioCapture {

    enum CaptureError: Error {
        case inputUnavailable
        case devicePropertyFailed(OSStatus)
        case deviceMismatch
        case converterUnavailable
        case engineStartFailed(String)
    }

    private var last: (engine: AVAudioEngine, id: AudioDeviceID)?
    private let watch = EngineWatch()
    private var recording: CaptureBuffers?
    private weak var trace: HoldTrace?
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

    private static func currentDevice(_ input: AVAudioInputNode,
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
                                          kAudioUnitScope_Global, 0, &actual, &size)
        guard status == noErr else { throw CaptureError.devicePropertyFailed(status) }
        return actual
    }

    /// The trace and the engine use the same key-down choice of capture device.
    /// `silence` starts the in-hold guard for that device's transport.
    @MainActor func start(deviceID: AudioDeviceID?, silence: DigitalSilence, trace: HoldTrace?) throws {
        let freshness = watch.freshness
        let binding = CaptureBinding.resolve(engine: freshness, device: deviceID)
        trace?.engine(binding.engineLabel(freshness))
        self.trace = trace
        do {
            try start(binding, trace: trace, silence: silence)
        } catch CaptureError.engineStartFailed(let message) {
            guard let retry = binding.retryAfterStartFailure else { throw CaptureError.engineStartFailed(message) }
            try start(retry, trace: trace, silence: silence)
        }
    }

    @MainActor private func start(_ binding: CaptureBinding, trace: HoldTrace?, silence: DigitalSilence) throws {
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
        do {
            recording = try begin(engine, id: id, trace: trace, silence: silence)
        } catch {
            watch.observe(.startFailed, from: engine)
            throw error
        }
    }

    @MainActor private func begin(_ engine: AVAudioEngine, id: AudioDeviceID, trace: HoldTrace?,
                                  silence: DigitalSilence) throws -> CaptureBuffers {
        let input = engine.inputNode
        let bound = try Self.currentDevice(input, bindTo: id)
        guard bound == id else {
            trace?.capturedBy { Self.device(bound) }
            throw CaptureError.deviceMismatch
        }
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.inputUnavailable
        }

        guard
            let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(WavEncoder.defaultSampleRate),
                channels: 1,
                interleaved: true
            ),
            let converter = AVAudioConverter(from: inputFormat, to: outFormat)
        else {
            throw CaptureError.converterUnavailable
        }
        let buffers = CaptureBuffers(engine: engine, converter: converter, silence: silence) { [weak self] event in
            self?.observe(event, from: engine)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak buffers] buffer, _ in
            buffers?.appendConverted(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
            let actual = try Self.currentDevice(input)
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
            try start(.recreate(id), trace: trace, silence: silent.silence.resolve(.restarted))
            _ = silent.finish()
            trace?.recovered(.digitalSilence)
        } catch {
            log.error("Rebuild after digital silence failed: \(String(describing: error), privacy: .public)")
        }
    }

    func snapshot() -> [Int16] { recording?.snapshot() ?? [] }

    func stop() -> (samples: [Int16], engineStopped: Bool, configurationChanged: Bool) {
        trace = nil
        guard let recording else { return ([], false, false) }
        self.recording = nil
        let result = recording.finish()
        watch.observe(.stopped, from: recording.engine)
        return result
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
    private let converter: AVAudioConverter
    private let lock = NSLock()
    private var accumulated: [Int16] = []
    private var observation = CaptureObservation.bound
    private var guardState: DigitalSilence
    private var observer: NSObjectProtocol?
    private let report: (Event) -> Void

    init(engine: AVAudioEngine, converter: AVAudioConverter, silence: DigitalSilence,
         report: @escaping (Event) -> Void) {
        self.engine = engine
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
        let outputFormat = converter.outputFormat

        // Estimate output capacity from the sample-rate ratio.
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard capacity > 0,
              let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { return }

        var fed = false
        let inputBlock: AVAudioConverterInputBlock = { _, statusOut in
            if fed {
                statusOut.pointee = .noDataNow
                return nil
            }
            fed = true
            statusOut.pointee = .haveData
            return buffer
        }

        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error, withInputFrom: inputBlock)
        guard status != .error, error == nil,
              let channelData = outBuffer.int16ChannelData else { return }

        let frames = Int(outBuffer.frameLength)
        guard frames > 0 else { return }

        let samples = withExtendedLifetime(outBuffer) {
            Array(UnsafeBufferPointer(start: channelData[0], count: frames))
        }
        let (before, after) = lock.withLock {
            accumulated.append(contentsOf: samples)
            let before = guardState
            guardState = guardState.resolve(.samples(samples))
            return (before, guardState)
        }
        if before != after { report(.silence(after)) }
    }
}
