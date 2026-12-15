import AppKit
import DictationCore
import os

/// Orchestrates the whole push-to-talk flow: permissions, audio capture, server
/// wake, transcription, and text insertion. Owns the mutable app config and
/// rebuilds the whisper client when the server URL changes.
@MainActor
final class DictationController {

    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "Dictation")

    private let store: ConfigStore
    private(set) var config: AppConfig

    let holdLog: HoldLog
    // A new press can arrive while a released hold is still transcribing.
    private var pressed: HoldTrace?
    private var processing: HoldTrace?
    private let audio = AudioCapture()
    private var client: WhisperClient

    /// Fan-out of status changes to every UI surface that reflects it: the
    /// menu-bar icon, the on-screen overlay, and the settings window. A list
    /// (not a single closure) so all three stay in sync off one state model.
    private var statusObservers: [(AppStatus) -> Void] = []
    private(set) var status: AppStatus = .idle {
        didSet {
            if status != oldValue {
                pressed?.status(status)
                processing?.status(status)
            }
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

    init(store: ConfigStore, holdLog: HoldLog) {
        self.holdLog = holdLog
        self.store = store
        let config = store.load()
        self.config = config
        self.client = DictationController.makeClient(for: config)
    }

    private static func makeClient(for config: AppConfig) -> WhisperClient {
        let url = config.serverBaseURL ?? URL(string: AppConfig.defaultServerURL)!
        return WhisperClient(baseURL: url)
    }

    // MARK: - Recording lifecycle

    /// Hotkey pressed: begin recording and proactively warm the model.
    func beginRecording(hotkey: String, startedAt: Date) {
        if holdLog.enabled {
            pressed = HoldTrace(hotkey: hotkey, baseURL: client.baseURL, startedAt: startedAt) {
                AudioCapture.defaultDevice()
            }
        }
        guard status == .idle || isErrorLike(status) else {
            pressed?.captureFailed("Busy: " + status.menuText)
            return
        }

        guard Permissions.hasMicrophone else {
            pressed?.captureFailed("Microphone permission missing")
            status = .needsPermission("Microphone")
            return
        }
        guard Permissions.hasAccessibility else {
            pressed?.captureFailed("Accessibility permission missing")
            status = .needsPermission("Accessibility")
            return
        }

        do {
            try audio.start()
        } catch {
            pressed?.captureFailed(String(describing: error))
            status = .error("Mic unavailable")
            log.error("audio.start failed: \(error.localizedDescription)")
            return
        }
        status = .recording

        // Observe the existing key-down request; never wait for it on release.
        Task { [client, weak pressed] in
            if let reply = try? await client.start() { pressed?.startReply(ready: reply.isReady) }
        }
        startPreviewIfEnabled()
    }

    private func startPreviewIfEnabled() {
        guard config.livePreview, audio.isRecording else { return }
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
        let (samples, stopped, changed) = audio.stop()
        pressed?.release(committed: committed, reason: reason, samples: samples, endedAt: endedAt,
                         engineStopped: stopped, configurationChanged: changed)
        guard status == .recording, committed, !samples.isEmpty else {
            currentPreview?.stop()
            if status == .recording { status = .idle }
            holdLog.submit(pressed)
            pressed = nil
            return
        }

        processing = pressed
        pressed = nil
        transcribeTask = FinalTranscription.start(
            preview: currentPreview, samples: samples, client: client, language: config.language,
            trace: processing,
            status: { [weak self] in self?.status = $0 },
            insert: { [weak self] in self?.handleTranscription($0) },
            failure: { [weak self] error in
                guard let self else { return }
                let message = (error as? WhisperError)?.userMessage ?? "Transcription failed"
                self.status = .error(message)
                self.finishProcessing()
                self.log.error("transcribe failed: \(message)")
            }
        )
    }

    private func handleTranscription(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            status = .error("No speech detected")
            finishProcessing()
            return
        }
        status = .inserting
        guard TextInserter.insert(trimmed) else {
            status = .error("Paste failed")
            finishProcessing()
            return
        }
        processing?.inserted(trimmed)
        // Give the paste a beat, then return to idle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            if case .inserting = self?.status { self?.status = .idle }
            self?.finishProcessing()
        }
    }

    private func finishProcessing() {
        holdLog.submit(processing)
        processing = nil
    }

    func cancelForExit() {
        transcribeTask?.cancel()
        endRecording(committed: false, reason: "app_exit")
        finishProcessing()
    }

    private func isErrorLike(_ status: AppStatus) -> Bool {
        switch status {
        case .error, .needsPermission: return true
        default: return false
        }
    }

    // MARK: - Health check

    /// Runs a `/health` probe and reports a human-readable line (used by the
    /// menu's "Check server" action).
    func checkServer() async -> String {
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
        try await client.fetchDictionary()
    }

    func saveDictionary(_ dictionary: WhisperDictionary) async throws -> WhisperDictionary {
        try await client.saveDictionary(dictionary)
    }

    // MARK: - Config mutation

    func updateConfig(_ mutate: (inout AppConfig) -> Void) {
        var updated = config
        mutate(&updated)
        let urlChanged = updated.serverBaseURLString != config.serverBaseURLString
        let previewChanged = urlChanged || updated.language != config.language
            || updated.livePreview != config.livePreview || updated.previewInterval != config.previewInterval
        if !updated.keepLocalLog {
            pressed = nil
            processing = nil
        }
        holdLog.enabled = updated.keepLocalLog
        config = updated
        store.save(updated)
        if urlChanged {
            client = DictationController.makeClient(for: updated)
        }
        if previewChanged, audio.isRecording {
            preview?.stop()
            preview = nil
            startPreviewIfEnabled()
        }
    }

    /// Reset a transient error back to idle (e.g. after the user acts on it).
    func clearError() {
        if isErrorLike(status) { status = .idle }
    }

    /// Surface that the global hotkey cannot arm until Accessibility is granted.
    func beginNeedsAccessibility() {
        status = .needsPermission("Accessibility")
    }
}
