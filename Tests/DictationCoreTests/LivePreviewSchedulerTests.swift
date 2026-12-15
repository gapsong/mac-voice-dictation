import Testing
@testable import DictationCore

@Suite @MainActor
struct LivePreviewSchedulerTests {
    @Test func previewSnapshotKeepsNewestSamplesWithoutDrainingCapture() {
        let short: [Int16] = [1, 2, 3]
        #expect(WhisperClient.previewSnapshot(short) == short)
        let window = [Int16](repeating: 2, count: 30 * 16_000)
        let capture = short + window
        let snapshot = WhisperClient.previewSnapshot(capture)
        #expect(snapshot.count == window.count)
        #expect(snapshot.elementsEqual(window))
        #expect(capture.first == 1)
    }

    @Test func gatesOnAudioAndSkipsBusyTicksBeforeCopying() async throws {
        var samples = [Int16](repeating: 1, count: 12_799)
        var copies = 0
        var displayed: [String?] = []
        let scheduler = LivePreviewScheduler(
            snapshot: { copies += 1; return samples },
            request: { "samples: \($0.count)" },
            display: { displayed.append($0) }
        )
        #expect(scheduler.tick() == nil)
        scheduler.start(interval: .three)
        #expect(scheduler.tick() == nil)
        samples.append(2)
        let first = try #require(scheduler.tick())
        samples.append(3)
        #expect(scheduler.tick() == nil)
        #expect(copies == 2)
        await first.value
        let second = try #require(scheduler.tick())
        await second.value
        #expect(displayed == ["samples: 12800", "samples: 12801"])
        scheduler.stop()
        #expect(displayed == ["samples: 12800", "samples: 12801", nil])
        #expect(scheduler.tick() == nil)
    }

    @Test func failedTickKeepsLastDraftAndReleasesSlot() async throws {
        var replies: [String?] = ["first", nil, "corrected"]
        var displayed: [String?] = []
        let scheduler = LivePreviewScheduler(
            snapshot: { [Int16](repeating: 0, count: 16_000) },
            request: { _ in replies.removeFirst() },
            display: { displayed.append($0) }
        )
        scheduler.start(interval: .three)
        defer { scheduler.stop() }
        for _ in 0..<3 {
            let task = try #require(scheduler.tick())
            await task.value
        }
        #expect(displayed == ["first", "corrected"])
    }

    @Test func lateSuccessCannotOverwriteOrUnlockANewHold() async throws {
        // A transport that ignores cancellation until we explicitly resume it.
        let (stream, requests) = AsyncStream<CheckedContinuation<String?, Never>>.makeStream()
        var pending = stream.makeAsyncIterator()
        var displayed: [String?] = []
        let scheduler = LivePreviewScheduler(
            snapshot: { [Int16](repeating: 0, count: 16_000) },
            request: { _ in await withCheckedContinuation { requests.yield($0) } },
            display: { displayed.append($0) }
        )
        scheduler.start(interval: .three)
        let old = try #require(scheduler.tick())
        let oldReply = await pending.next()
        scheduler.stop()
        #expect(old.isCancelled)
        #expect(displayed == [nil])

        scheduler.start(interval: .three)
        let current = try #require(scheduler.tick())
        let newReply = await pending.next()
        oldReply?.resume(returning: "stale")
        await old.value
        #expect(scheduler.tick() == nil)
        #expect(displayed == [nil])
        newReply?.resume(returning: "new")
        await current.value
        #expect(displayed == [nil, "new"])
        scheduler.stop()
        requests.finish()
    }
}
