import AVFoundation
import CoreAudio
import DictationCore
import os

/// Executes `EchoReferencePlan` for one hold. Everything runs on its own serial queue:
/// creating a tap and an aggregate device takes time, and the microphone and
/// "Recording..." never wait for it. Key-down decides once; nothing here reacts to a
/// route change mid-hold.
final class EchoReferenceRecorder: @unchecked Sendable {
    private enum State {
        case idle
        case off(EchoReferencePlan.Reason)
        case failed(String)
        case running(ReferenceTap)

        var label: String {
            switch self {
            case .idle: return "idle"
            case .off(let reason): return reason.rawValue
            case .failed(let code): return "failed:" + code
            case .running: return EchoUpload.capturedLabel
            }
        }
    }

    private let queue = DispatchQueue(label: "VoiceDictation.echoReference", qos: .userInitiated)
    /// Only touched on `queue`.
    private var state = State.idle
    private static let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "EchoReference")

    /// After the microphone started. `report` gets the hold-log label on the main actor.
    func begin(enabled: Bool, report: @escaping @MainActor (String) -> Void) {
        queue.async { [self] in
            let plan = EchoReferencePlan.resolve(enabled: enabled, environment: Self.environment())
            state = Self.start(plan)
            let label = state.label
            Task { @MainActor in report(label) }
        }
    }

    /// Key-up: the stop is queued now, the capture arrives when the teardown is done.
    func end() -> Task<EchoReferenceCapture, Never> {
        let (stream, continuation) = AsyncStream<EchoReferenceCapture>.makeStream()
        queue.async { [self] in
            continuation.yield(finish())
            continuation.finish()
        }
        return Task {
            for await capture in stream { return capture }
            return .failed("not_started")
        }
    }

    private func finish() -> EchoReferenceCapture {
        defer { state = .idle }
        switch state {
        case .idle: return .failed("not_started")
        case .off(let reason): return .off(reason)
        case .failed(let code): return .failed(code)
        case .running(let tap): return tap.finish()
        }
    }

    private static func start(_ plan: EchoReferencePlan) -> State {
        switch plan {
        case .off(let reason): return .off(reason)
        case .capture:
            guard #available(macOS 14.2, *) else { return .off(.unsupportedOS) }
            do {
                return .running(try SystemAudioTap(outputUID: defaultOutputUID()))
            } catch let failure as SystemAudioTapFailure {
                log.error("System audio tap failed: \(failure.code, privacy: .public)")
                return .failed(failure.code)
            } catch {
                log.error("System audio tap failed: \(String(describing: error), privacy: .public)")
                return .failed("unexpected")
            }
        }
    }

    private static func environment() -> EchoEnvironment {
        let support: SystemAudioTapSupport
        if #available(macOS 14.2, *) { support = .available } else { support = .tooOld }
        return EchoEnvironment(output: defaultOutputRoute(), system: support, permission: Permissions.systemAudio)
    }

    private static func defaultOutputID() -> AudioDeviceID? {
        AudioCapture.defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)
    }

    private static func defaultOutputUID() -> String? {
        defaultOutputID().flatMap { AudioCapture.device($0).uid }
    }

    private static func defaultOutputRoute() -> OutputRoute {
        guard let id = defaultOutputID() else { return .other }
        return OutputRoute(transport: property(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) ?? 0,
                           dataSource: property(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput))
    }

    private static func property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 _ scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}

private protocol ReferenceTap: AnyObject {
    /// Stops and destroys the tap; returns everything it recorded.
    func finish() -> EchoReferenceCapture
}

/// A failed Core Audio step, e.g. `create_tap:-50`, for the hold log.
private struct SystemAudioTapFailure: Error {
    let code: String

    init(_ step: String, _ status: OSStatus) { code = "\(step):\(status)" }
    init(_ step: String) { code = step }
}

/// A global stereo tap of everything this Mac plays except this app, in a private
/// aggregate device clocked by the default output, read by an IOProc. The tap leaves
/// the audio unmuted; the user hears no difference.
@available(macOS 14.2, *)
private final class SystemAudioTap: ReferenceTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private var converter: ReferenceConverter?
    private let ioQueue = DispatchQueue(label: "VoiceDictation.echoReference.io", qos: .userInteractive)
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var started = false
    private var startNanos: UInt64?
    private static let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "EchoReference")

    init(outputUID: String?) throws {
        do {
            try start(outputUID: outputUID)
        } catch {
            teardown()
            throw error
        }
    }

    deinit { teardown() }

    private func start(outputUID: String?) throws {
        guard let outputUID else { throw SystemAudioTapFailure("output_uid") }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcess())
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check("create_tap", AudioHardwareCreateProcessTap(description, &tapID))

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check("tap_format", AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &stream))
        guard let format = AVAudioFormat(streamDescription: &stream), format.channelCount > 0,
              let converter = ReferenceConverter(sampleRate: format.sampleRate) else {
            throw SystemAudioTapFailure("tap_format")
        }
        self.format = format
        self.converter = converter

        // Auto-start off: the device runs from the start even while nothing plays, so the
        // first sample's host time is the hold's start, not the first note.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VoiceDictation Echo Reference",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check("aggregate", AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID))
        // The first use shows the "System Audio Recording" prompt and blocks here meanwhile.
        try check("io_proc", AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) {
            [weak self] _, input, inputTime, _, _ in
            self?.receive(input, at: inputTime.pointee)
        })
        try check("device_start", AudioDeviceStart(aggregateID, procID))
    }

    private func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else { throw SystemAudioTapFailure(step, status) }
    }

    /// Our own process, so nothing the app plays ends up in the reference.
    private static func ownProcess() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != kAudioObjectUnknown else {
            log.notice("Own audio process object unavailable (\(status, privacy: .public)); tapping every process")
            return []
        }
        return [object]
    }

    /// IOProc queue. Same conventions as the microphone: the first buffer's host time
    /// anchors the track, the converter makes 16 kHz Int16.
    private func receive(_ input: UnsafePointer<AudioBufferList>, at time: AudioTimeStamp) {
        lock.withLock {
            guard !started else { return }
            started = true
            startNanos = time.mFlags.contains(.hostTimeValid) ? AudioConvertHostTimeToNanos(time.mHostTime) : nil
        }
        guard let format, let converter,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
              let data = buffer.floatChannelData else { return }
        let interleaved = format.isInterleaved, stride = buffer.stride
        let mono = EchoMix.mono(frames: Int(buffer.frameLength), channels: Int(format.channelCount)) { frame, channel in
            interleaved ? data[0][frame * stride + channel] : data[channel][frame]
        }
        guard let converted = converter.convert(mono) else { return }
        lock.withLock { samples.append(contentsOf: converted) }
    }

    func finish() -> EchoReferenceCapture {
        teardown()
        ioQueue.sync {} // A buffer already queued lands before the samples are read.
        return lock.withLock { .captured(ReferenceTrack(samples: samples, startNanos: startNanos)) }
    }

    private func teardown() {
        if let procID {
            report("device_stop", AudioDeviceStop(aggregateID, procID))
            report("destroy_io_proc", AudioDeviceDestroyIOProcID(aggregateID, procID))
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            report("destroy_aggregate", AudioHardwareDestroyAggregateDevice(aggregateID))
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            report("destroy_tap", AudioHardwareDestroyProcessTap(tapID))
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func report(_ step: String, _ status: OSStatus) {
        guard status != noErr else { return }
        Self.log.error("System audio tap teardown \(step, privacy: .public) failed: \(status, privacy: .public)")
    }
}
