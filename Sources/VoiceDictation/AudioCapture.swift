import AVFoundation
import AudioToolbox
import CoreAudio
import DictationCore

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
    private var recording: CaptureBuffers?
    var isRecording: Bool { recording != nil }

    static func defaultDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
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

    /// The trace and the engine use the same key-down snapshot of the system default.
    @MainActor func start(defaultDeviceID: AudioDeviceID?, trace: HoldTrace?) throws {
        let binding = CaptureBinding.resolve(lastDeviceID: last?.id, currentDefaultID: defaultDeviceID)
        do {
            try start(binding, trace: trace)
        } catch CaptureError.engineStartFailed(let message) {
            guard let retry = binding.retryAfterStartFailure else { throw CaptureError.engineStartFailed(message) }
            try start(retry, trace: trace)
        }
    }

    @MainActor private func start(_ binding: CaptureBinding, trace: HoldTrace?) throws {
        let engine: AVAudioEngine, id: AudioDeviceID
        switch binding {
        case .unavailable: throw CaptureError.inputUnavailable
        case .reuse(let device):
            guard let last else { throw CaptureError.inputUnavailable }
            (engine, id) = (last.engine, device)
        case .recreate(let device):
            (engine, id) = (AVAudioEngine(), device)
        }
        last = nil // Only a successful start makes this graph reusable.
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
        let buffers = CaptureBuffers(engine: engine, converter: converter)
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
        last = (engine, id)
        recording = buffers
    }

    func snapshot() -> [Int16] { recording?.snapshot() ?? [] }

    func stop() -> (samples: [Int16], engineStopped: Bool, configurationChanged: Bool) {
        guard let recording, let engine = last?.engine else { return ([], false, false) }
        let changed = recording.configurationChanged
        let stoppedUnexpectedly = !engine.isRunning
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.recording = nil
        return (recording.samples, stoppedUnexpectedly, changed)
    }
}

/// Even on a reused engine, late callbacks must only see their own hold's buffers.
private final class CaptureBuffers {
    private let converter: AVAudioConverter
    private let lock = NSLock()
    private var accumulated: [Int16] = []
    private var observation = CaptureObservation.bound
    private var observer: NSObjectProtocol?

    init(engine: AVAudioEngine, converter: AVAudioConverter) {
        self.converter = converter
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

    func snapshot() -> [Int16] {
        lock.withLock { WhisperClient.previewSnapshot(accumulated) }
    }

    func appendConverted(_ buffer: AVAudioPCMBuffer) {
        observe(.buffer)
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

        withExtendedLifetime(outBuffer) {
            let samples = UnsafeBufferPointer(start: channelData[0], count: frames)
            lock.withLock { accumulated.append(contentsOf: samples) }
        }
    }
}
