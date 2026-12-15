import Foundation

/// Align only the measured tail. Substrings retain the indices needed to colour
/// the original text without changing its whitespace, punctuation or wrapping.
struct PreviewDiff {
    enum Edit: Equatable {
        case stable(Int) // Index in the previously visible words.
        case changed
        case added
    }

    let words: [Substring]
    let edits: [Edit]
    let removed: [Substring]

    static func words(in text: String) -> [Substring] {
        // The truncation marker is HUD chrome, not a correction or a new word.
        let content = text.hasPrefix("… ") ? text.dropFirst(2) : text[...]
        return content.suffix(OverlayViewModel.previewCharacterLimit).split(whereSeparator: \.isWhitespace)
    }

    init(previous: [Substring], text: String) {
        words = Self.words(in: text)
        var deletions = IndexSet()
        var insertions = IndexSet()
        for change in words.difference(from: previous) {
            switch change {
            case let .remove(offset, _, _): deletions.insert(offset)
            case let .insert(offset, _, _): insertions.insert(offset)
            }
        }
        removed = deletions.map { previous[$0] }

        // Between common words, pair inserts with deletes left to right.
        // Surplus inserts are additions; surplus deletes just scroll away.
        var old = 0
        edits = words.indices.map { index in
            if insertions.contains(index) {
                guard deletions.contains(old) else { return .added }
                old += 1
                return .changed
            }
            while deletions.contains(old) { old += 1 }
            defer { old += 1 }
            return .stable(old)
        }
    }
}

enum PreviewEffect {
    case steady, marked
    case added(at: TimeInterval)
    case changed(at: TimeInterval)

    static let fade: TimeInterval = 0.18

    func sample(at now: TimeInterval) -> (alpha: Double, highlight: Double, animating: Bool) {
        switch self {
        case .steady: return (1, 0, false)
        case .marked: return (1, 1, false)
        case .added(let start):
            let progress = min(1, max(0, (now - start) / Self.fade))
            return (progress * (2 - progress), 0, progress < 1)
        case .changed(let start):
            let progress = min(1, max(0, (now - start) / 0.7))
            return (1, 1 - progress, progress < 1)
        }
    }
}

/// One hold's display-only timeline. The caller supplies monotonic seconds for
/// both draft arrivals and frame samples, so missed frames never delay a word.
public struct PreviewReveal {
    public struct Word {
        public let range: NSRange
        public let alpha: Double
        public let highlight: Double
    }

    private struct ScheduledWord {
        let text: Substring
        let range: NSRange
        let effect: PreviewEffect
    }

    private var schedule: [ScheduledWord] = []

    public init() {}

    public mutating func update(_ tail: String, at now: TimeInterval, reduceMotion: Bool = false) {
        let visible = schedule.filter { $0.effect.sample(at: now).alpha > 0 }
        let diff = PreviewDiff(previous: visible.map(\.text), text: tail)
        let additions = diff.edits.filter { $0 == .added }.count
        // Leave time for the last word to finish fading within 600 ms.
        let interval = min(0.075, (0.6 - PreviewEffect.fade) / Double(max(1, additions)))
        var next = now
        schedule = zip(diff.words, diff.edits).map { word, edit in
            let effect: PreviewEffect
            switch edit {
            case .stable(let index):
                // Continue an in-flight transition, but drop a static mark on
                // the next draft (including when Reduce Motion is switched off).
                let prior = visible[index].effect
                effect = !reduceMotion && prior.sample(at: now).animating ? prior : .steady
            case .changed:
                effect = reduceMotion ? .marked : .changed(at: now)
            case .added:
                effect = reduceMotion ? .steady : .added(at: next)
                next += interval
            }
            let range = NSRange(word.startIndex..<word.endIndex, in: tail)
            return ScheduledWord(text: word, range: range, effect: effect)
        }
    }

    public func frame(at now: TimeInterval) -> (words: [Word], animating: Bool) {
        var animating = false
        let words = schedule.map { word in
            let style = word.effect.sample(at: now)
            if style.animating { animating = true }
            return Word(range: word.range, alpha: style.alpha, highlight: style.highlight)
        }
        return (words, animating)
    }
}
