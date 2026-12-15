import Foundation

/// One ticker per hold. Keep the request separate from the clock: a slow
/// response skips ticks rather than queuing work or shifting the cadence.
@MainActor
public final class LivePreviewScheduler {
    private weak var trace: HoldTrace?
    private let snapshot: () -> [Int16]
    private let request: @MainActor ([Int16]) async -> String?
    private let display: (String?) -> Void
    private var ticker: Task<Void, Never>?
    private var inFlight: Task<Void, Never>?

    public init(
        trace: HoldTrace? = nil,
        snapshot: @escaping () -> [Int16],
        request: @escaping @MainActor ([Int16]) async -> String?,
        display: @escaping (String?) -> Void
    ) {
        self.trace = trace
        self.snapshot = snapshot
        self.request = request
        self.display = display
    }

    public func start(interval: PreviewInterval) {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval.rawValue)) }
                catch { return }
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    public func stop() {
        ticker?.cancel()
        ticker = nil
        inFlight?.cancel()
        inFlight = nil
        display(nil)
    }

    /// Exposed internally so tests can drive the clock without sleeping.
    @discardableResult
    func tick() -> Task<Void, Never>? {
        guard ticker != nil else { return nil }
        guard inFlight == nil else {
            trace?.previewBusy()
            return nil
        }
        let samples = snapshot()
        guard samples.count >= Int(WavEncoder.defaultSampleRate) * 8 / 10 else { return nil }

        inFlight = Task { [weak self, request] in
            guard !Task.isCancelled else { return }
            let text = await request(samples)
            // Each task's cancellation flag is its generation token. Even a
            // transport that returns success after stop cannot free a newer
            // request's slot or repaint the next hold.
            guard !Task.isCancelled, let self else { return }
            self.inFlight = nil
            if let text {
                self.trace?.previewShown(text)
                self.display(text)
            }
        }
        return inFlight
    }
}
