import AVFoundation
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
        case converterUnavailable
        case engineStartFailed(String)
    }

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var accumulated: [Int16] = []
    private let lock = NSLock()
    private(set) var isRecording = false
    private var configurationObserver: NSObjectProtocol?
    private var configurationChanged = false

    /// Run off the event-tap queue. Core Audio returns retained CF strings.
    static func defaultDevice() -> HoldTrace.Device {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         0, nil, &size, &id) == noErr, id != kAudioObjectUnknown else {
            return .init(name: nil, uid: nil)
        }
        func string(_ selector: AudioObjectPropertySelector) -> String? {
            address.mSelector = selector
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

    /// Begins capturing. Safe to call only after microphone permission is
    /// granted; otherwise the tap yields silence.
    func start() throws {
        lock.withLock {
            configurationChanged = false
            accumulated.removeAll(keepingCapacity: true)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.configurationChanged = true }
        }

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)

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
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineStartFailed(error.localizedDescription)
        }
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
        guard let configurationObserver else { return ([], false, false) }
        NotificationCenter.default.removeObserver(configurationObserver)
        self.configurationObserver = nil
        let changed = lock.withLock { configurationChanged }
        guard isRecording else { return ([], false, changed) }
        let stoppedUnexpectedly = !engine.isRunning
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
