import AppKit
import CoreAudio
import DictationCore
import os

/// Orchestrates the whole push-to-talk flow: permissions, audio capture, server
/// wake, transcription, and text insertion. Owns the mutable app config and
/// rebuilds the whisper client when the server URL changes.
@MainActor
final class DictationController {

    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "Dictation")

    private let store: UserDefaultsConfigStore
    private(set) var config: AppConfig

    let holdLog: HoldLog
    private var holds = HoldState()
    private let audio = AudioCapture()
    private let ducker = OutputDucker(control: CoreAudioOutputVolume(), store: UserDefaultsDuckMarkerStore())
    private let echo = EchoReferenceRecorder()
    private var client: WhisperClient?

    /// Fan-out of status changes to every UI surface that reflects it: the
    /// menu-bar icon, the on-screen overlay, and the settings window. A list
    /// (not a single closure) so all three stay in sync off one state model.
    private var statusObservers: [(AppStatus) -> Void] = []
    private(set) var status: AppStatus = .idle {
        didSet {
            if status != oldValue { holds.status(status) }
            statusObservers.forEach { $0(status) }
        }
    }

    /// Registers an observer for status changes and immediately delivers the
    /// current status so the caller can render its initial state.
    func observeStatus(_ observer: @escaping (AppStatus) -> Void) {
        statusObservers.append(observer)
        observer(status)
    }

    /// Drafts are overlay content only, never status changes or paste input.
    var onPreview: ((String?) -> Void)?
    private var preview: LivePreviewScheduler?
    private var transcribeTask: Task<Void, Never>?

    private static let invalidServer = "Invalid server URL. Check Settings."

    init(store: UserDefaultsConfigStore, config: AppConfig, holdLog: HoldLog) {
        self.holdLog = holdLog
        self.store = store
        self.config = config
        self.client = config.serverBaseURL.map { WhisperClient(baseURL: $0) }
        if client == nil { status = .error(Self.invalidServer) }
    }

    // MARK: - Recording lifecycle

    /// Hotkey pressed: begin recording and proactively warm the model.
    func beginRecording(hotkey: String, startedAt: Date) {
        guard let client else {
            if status.canBegin { status = .error(Self.invalidServer) }
            return
        }
        let defaultID = AudioCapture.defaultDeviceID()
        let outputID = AudioCapture.defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)
        let pressed = holdLog.enabled ? HoldTrace(hotkey: hotkey, baseURL: client.baseURL, startedAt: startedAt) {
            AudioCapture.device(defaultID)
        } : nil
        pressed?.routedTo { AudioCapture.device(outputID) }
        let press = status.resolvePress(microphone: Permissions.hasMicrophone,
                                        accessibility: Permissions.hasAccessibility)
        holds.press(pressed, busy: press == .busy ? status : nil, startedAt: startedAt)
        switch press {
        case .busy: return
        case .needsPermission(let name):
            pressed?.captureFailed("\(name) permission missing")
            status = .needsPermission(name)
        case .capture:
            let inputs = AudioCapture.inputDevices()
            let choice = config.inputPolicy.resolve(defaultID: defaultID, inputs: inputs)
            pressed?.chose(choice)
            let transport = choice.transport(in: inputs) ?? .other
            let silence = DigitalSilence.start(for: transport)
            startCapture(deviceID: choice.id, transport: transport, silence: silence, client: client, pressed: pressed)
        }
    }

    private func startCapture(deviceID: UInt32?, transport: InputDevice.Transport, silence: DigitalSilence,
                              client: WhisperClient, pressed: HoldTrace?) {
        do {
            try audio.start(deviceID: deviceID, transport: transport, silence: silence, trace: pressed)
        } catch {
            pressed?.captureFailed(String(describing: error))
            status = .error("Mic unavailable")
            log.error("audio.start failed: \(error.localizedDescription)")
            return
        }
        holds.started(client: client)
        status = .recording
        // After the status: lowering the call's playback must not delay "Recording...".
        pressed?.output(ducker.begin(exposure: audio.exposure))
        // Music cancellation decides and starts on its own queue, next to the running mic.
        echo.begin(enabled: config.cancelMusic) { [weak pressed] label in pressed?.echoReference(label) }

        // Observe the existing key-down request; never wait for it on release.
        Task { [client, weak pressed] in
            if let reply = try? await client.start() { pressed?.startReply(ready: reply.isReady) }
        }
        startPreviewIfEnabled()
    }

    private func startPreviewIfEnabled() {
        guard config.livePreview, let client = holds.recordingClient else { return }
        let pressed = holds.pressed
        let language = config.language
        preview = LivePreviewScheduler(
            trace: pressed,
            snapshot: { [audio] in audio.snapshot() },
            request: { [client, weak pressed] samples in
                await client.preview(samples: samples, language: language, trace: pressed)
            },
            display: { [weak self] text in self?.onPreview?(text) }
        )
        preview?.start(interval: config.previewInterval)
    }

    /// Hotkey released. `committed` is false for an accidental sub-debounce tap.
    func endRecording(committed: Bool, reason: String, endedAt: Date = Date()) {
        let currentPreview = preview
        preview = nil
        let (samples, stopped, changed, exposure, micStart) = audio.stop()
        let reference = echo.end()
        if let restore = ducker.end() { holds.pressed?.output(restore) }
        let release = holds.release(committed: committed, reason: reason, samples: samples, endedAt: endedAt,
                                    engineStopped: stopped, configurationChanged: changed, exposure: exposure)
        switch release {
        case .discard, .tooShortNoAudio, .failed:
            currentPreview?.stop()
            if let next = release.terminalStatus(from: status) { status = next }
            holdLog.submit(holds.pressed)
            holds.finishPress()
        case .transcribe(let client):
            transcribeTask = FinalTranscription.start(
                preview: currentPreview, samples: samples, client: client, language: config.language,
                trace: holds.processing,
                echo: EchoReferenceInput(micStartNanos: micStart) { await reference.value },
                status: { [weak self] in self?.apply(.progress($0)) },
                insert: { [weak self] in self?.apply(.reply($0)) },
                failure: { [weak self] error in
                    let message = (error as? WhisperError)?.userMessage ?? "Transcription failed"
                    self?.apply(.failed(message))
                    self?.log.error("transcribe failed: \(message)")
                }
            )
        }
    }

    private func apply(_ event: AppStatus.FinalEvent) {
        switch status.resolveFinal(event) {
        case .ignore: return
        case .release: finishProcessing()
        case .show(let next): status = next
        case .finish(let next):
            status = next
            finishProcessing()
        case .insert(let text):
            status = .inserting
            guard TextInserter.insert(text) else { return apply(.pasteFailed) }
            holds.processing?.inserted(text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.apply(.pasteSettled)
            }
        }
    }

    private func finishProcessing() {
        holdLog.submit(holds.processing)
        holds.finishProcessing()
    }

    func cancelForExit() {
        transcribeTask?.cancel()
        endRecording(committed: false, reason: "app_exit")
        finishProcessing()
    }

    /// A duck marker from a crash mid-hold: restore the volume unless the user changed it.
    func restoreOutputAfterLaunch() {
        guard let restore = ducker.restoreAfterLaunch() else { return }
        log.notice("Output volume after an interrupted hold: \(restore.label, privacy: .public)")
    }

    // MARK: - Health check

    /// Runs a `/health` probe and reports a human-readable line (used by the
    /// menu's "Check server" action).
    func checkServer() async -> String {
        guard let client else { return Self.invalidServer }
        do {
            let health = try await client.health()
            return "Server: \(health.state.rawValue)\(health.isReady ? " (ready)" : "") - \(health.model ?? "?")"
        } catch let error as WhisperError {
            return error.userMessage
        } catch {
            return "Server unreachable"
        }
    }

    // MARK: - Dictionary

    func fetchDictionary() async throws -> WhisperDictionary {
        guard let client else { throw WhisperError.unreachable(Self.invalidServer) }
        return try await client.fetchDictionary()
    }

    func saveDictionary(_ dictionary: WhisperDictionary) async throws -> WhisperDictionary {
        guard let client else { throw WhisperError.unreachable(Self.invalidServer) }
        return try await client.saveDictionary(dictionary)
    }

    // MARK: - Config mutation

    func updateConfig(_ mutate: (inout AppConfig) -> Void) {
        var updated = config
        mutate(&updated)
        let urlChanged = updated.serverBaseURLString != config.serverBaseURLString
        let previewChanged = updated.language != config.language
            || updated.livePreview != config.livePreview || updated.previewInterval != config.previewInterval
        if !updated.keepLocalLog { holds.discardTraces() }
        holdLog.enabled = updated.keepLocalLog
        config = updated
        store.save(updated)
        if urlChanged {
            client = updated.serverBaseURL.map { WhisperClient(baseURL: $0) }
            if status == .error(Self.invalidServer), client != nil { status = .idle }
        }
        if previewChanged, audio.isRecording {
            preview?.stop()
            preview = nil
            startPreviewIfEnabled()
        }
    }

    /// Reset a transient error back to idle (e.g. after the user acts on it).
    func clearError() {
        if status.canBegin, status != .idle { status = .idle }
    }

    /// Surface that the global hotkey cannot arm until Accessibility is granted.
    func beginNeedsAccessibility() {
        status = .needsPermission("Accessibility")
    }
}
