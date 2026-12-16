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

    private var engine: AVAudioEngine?
    private var lastDeviceID: AudioDeviceID?
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var accumulated: [Int16] = []
    private let lock = NSLock()
    private(set) var isRecording = false
    private var configurationObserver: NSObjectProtocol?
    private var configurationChanged = false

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

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    private func prepareInput(_ defaultID: AudioDeviceID?) throws -> (AVAudioEngine, AudioDeviceID) {
        let binding = CaptureBinding.resolve(lastDeviceID: lastDeviceID, currentDefaultID: defaultID,
                                             configurationChanged: lock.withLock { configurationChanged })
        lastDeviceID = nil // Only a successful start makes this graph reusable.
        switch binding {
        case .unavailable:
            throw CaptureError.inputUnavailable
        case .reuse(let id):
            guard let engine else { throw CaptureError.inputUnavailable }
            return (engine, id)
        case .recreate(let id):
            return (replaceEngine(), id)
        }
    }

    /// Keep observing while idle: a format change may arrive between two holds.
    private func replaceEngine() -> AVAudioEngine {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        let engine = AVAudioEngine()
        self.engine = engine
        lock.withLock { configurationChanged = false }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.configurationChanged = true }
        }
        return engine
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
        let (engine, id) = try prepareInput(defaultDeviceID)
        lock.withLock { accumulated.removeAll(keepingCapacity: true) }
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
        self.outputFormat = outFormat
        self.converter = converter

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.appendConverted(buffer)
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
        lastDeviceID = id
        isRecording = true
    }

    /// Copy on the caller's thread, not via a copy-on-write allocation on
    /// the next audio tap. WAV encoding and network I/O happen outside the lock.
    func snapshot() -> [Int16] {
        lock.withLock { WhisperClient.previewSnapshot(accumulated) }
    }

    /// Transfer the buffer under the tap lock; encoding belongs to the final task.
    func stop() -> (samples: [Int16], engineStopped: Bool, configurationChanged: Bool) {
        // A busy press or missing permission did not start a capture. Never
        // borrow engine observations from the previous recording.
        guard isRecording, let engine else { return ([], false, false) }
        let changed = lock.withLock { configurationChanged }
        let stoppedUnexpectedly = !engine.isRunning
        if stoppedUnexpectedly { lastDeviceID = nil }
        isRecording = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        return lock.withLock {
            defer { accumulated = [] }
            return (accumulated, stoppedUnexpectedly, changed)
        }
    }

    // MARK: - Conversion

    private func appendConverted(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let outputFormat else { return }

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
