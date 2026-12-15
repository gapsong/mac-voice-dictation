import Foundation
import Testing
@testable import DictationCore

@Suite struct PreviewDiffTests {
    private func diff(_ old: String, _ new: String) -> PreviewDiff {
        PreviewDiff(previous: PreviewDiff.words(in: old), text: new)
    }

    @Test func identicalAndAppendedWords() {
        #expect(diff("one two", "one two").edits == [.stable(0), .stable(1)])
        #expect(diff("one two", "one two three four").edits == [.stable(0), .stable(1), .added, .added])
    }

    @Test func correctionsKeepBothNeighbours() {
        let correction = diff("Das ist ein Test", "Das ist kein Test")
        #expect(correction.edits == [.stable(0), .stable(1), .changed, .stable(3)])
        #expect(correction.removed == ["ein"])
        let spelling = diff("hello there", "Hello there!")
        #expect(spelling.words == ["Hello", "there!"])
        #expect(spelling.edits == [.changed, .changed])
    }

    @Test func middleInsertionAndDeletion() {
        #expect(diff("one three", "one two three").edits == [.stable(0), .added, .stable(1)])
        let deletion = diff("one two three", "one three")
        #expect(deletion.edits == [.stable(0), .stable(2)])
        #expect(deletion.removed == ["two"])
    }

    @Test func emptyDrafts() {
        #expect(diff("", "first").edits == [.added])
        #expect(diff("first", "").removed == ["first"])
        #expect(diff("", "").edits.isEmpty)
    }

    @Test func boundedTailKeepsTheNewestWords() {
        let old = String(repeating: "a ", count: 50_000) + "last"
        let change = diff(old, String(repeating: "b ", count: 50_000) + "last")
        #expect(change.edits.count <= 161)
        #expect(change.edits.last == .stable(change.words.count - 1))
    }
}

@Suite struct PreviewEffectTests {
    @Test func newWordFadesFromClearToBlue() {
        let effect = PreviewEffect.added(at: 1)
        #expect(effect.sample(at: 0).alpha == 0)
        #expect(effect.sample(at: 1).alpha == 0)
        let middle = effect.sample(at: 1.09)
        #expect(middle.alpha > 0 && middle.alpha < 1)
        #expect(middle.highlight == 0)
        #expect(middle.animating)
        #expect(effect.sample(at: 1.19).alpha == 1)
        #expect(!effect.sample(at: 1.19).animating)
    }

    @Test func correctionStaysOpaqueWhileHighlightDecays() {
        let effect = PreviewEffect.changed(at: 0)
        #expect(effect.sample(at: 0).highlight == 1)
        let middle = effect.sample(at: 0.35)
        #expect(middle.alpha == 1)
        #expect(middle.highlight > 0 && middle.highlight < 1)
        #expect(middle.animating)
        #expect(effect.sample(at: 0.7).highlight == 0)
        #expect(!effect.sample(at: 0.7).animating)
    }
}

@Suite struct PreviewRevealTests {
    @Test func staggerReservesTheFullLayoutIncludingWhitespace() {
        var reveal = PreviewReveal()
        let text = "🌳  und\nBlätter"
        reveal.update(text, at: 0)
        let first = reveal.frame(at: 0.04)
        #expect(first.words.map { (text as NSString).substring(with: $0.range) } == ["🌳", "und", "Blätter"])
        #expect(first.words.map { $0.alpha > 0 } == [true, false, false])
        #expect(reveal.frame(at: 0.1).words.map { $0.alpha > 0 } == [true, true, false])
        #expect(reveal.frame(at: 0.17).words.allSatisfy { $0.alpha > 0 })
        #expect(first.animating)
    }

    @Test func largeBacklogFinishesIncludingFadesByDeadline() {
        var reveal = PreviewReveal()
        reveal.update(String(repeating: "word ", count: 60), at: 10)
        #expect(reveal.frame(at: 10.04).words.filter { $0.alpha > 0 }.count > 1)
        let last = reveal.frame(at: 10.6)
        #expect(last.words.count == 60)
        #expect(last.words.allSatisfy { $0.alpha == 1 })
        #expect(!last.animating)
    }

    @Test func newDraftPreservesActiveFadesButDoesNotCorrectUnseenWords() {
        var reveal = PreviewReveal()
        reveal.update("one two three", at: 0)
        let before = reveal.frame(at: 0.1)
        reveal.update("one two four five", at: 0.1)
        let after = reveal.frame(at: 0.1)
        #expect(after.words.prefix(2).map(\.alpha) == before.words.prefix(2).map(\.alpha))
        #expect(after.words[2].highlight == 0)
        #expect(after.words[2].alpha == 0)
        #expect(reveal.frame(at: 0.2).words[0].alpha == 1)
    }

    @Test func rollingTailKeepsOverlapAndDoesNotRestartCorrection() {
        var reveal = PreviewReveal()
        reveal.update("zero one two three", at: 0)
        reveal.update("zero one new three", at: 1)
        let tail = OverlayViewModel.previewTail("zero one new three four") { $0.count <= 20 }
        #expect(tail == "… one new three four")
        let highlight = reveal.frame(at: 1.25).words[2].highlight
        #expect(highlight > 0)
        reveal.update(tail, at: 1.25)
        let frame = reveal.frame(at: 1.25)
        #expect(frame.words.map(\.alpha) == [1, 1, 1, 0])
        #expect(frame.words.map(\.highlight) == [0, highlight, 0, 0])
        #expect(!reveal.frame(at: 1.71).animating)
    }

    @Test func reducedMotionShowsEverythingAndOnlyMarksThisCorrection() {
        var reveal = PreviewReveal()
        reveal.update("one two", at: 0, reduceMotion: true)
        #expect(reveal.frame(at: 0).words.map(\.alpha) == [1, 1])
        reveal.update("one new three", at: 1, reduceMotion: true)
        let frame = reveal.frame(at: 1)
        #expect(frame.words.map(\.alpha) == [1, 1, 1])
        #expect(frame.words.map(\.highlight) == [0, 1, 0])
        #expect(!frame.animating)
        reveal.update("one new three", at: 2, reduceMotion: true)
        #expect(reveal.frame(at: 2).words.allSatisfy { $0.highlight == 0 })
    }

    @Test func clearingDiscardsPendingAndVisibleWords() {
        var reveal = PreviewReveal()
        reveal.update("one two", at: 0)
        reveal.update("", at: 0.04)
        #expect(reveal.frame(at: 0.04).words.isEmpty)
        #expect(!reveal.frame(at: 0.04).animating)
        reveal.update("one", at: 1)
        #expect(reveal.frame(at: 1).words.first?.alpha == 0)
    }
}
