import Testing
import Foundation
@testable import DictationCore

@Suite struct WhisperDictionaryTests {

    @Test func parseWordsSplitsCommasAndNewlinesAndDeduplicates() {
        let parsed = WhisperDictionary.parseWords("  Supabase, supabase\nKubernetes , , MLX\r\nKUBERNETES  ")
        #expect(parsed == ["Supabase", "Kubernetes", "MLX"])
        #expect(WhisperDictionary.formatWords(parsed) == "Supabase\nKubernetes\nMLX")
    }

    @Test func parseReplacementsSupportsArrowAndEqualsFormats() {
        let input = """
        # comment line
        Super base -> Supabase
        Super-base => Supabase
        Supa base → Supabase
        Kube net = Kubernetes

        """
        let parsed = WhisperDictionary.parseReplacements(input)
        #expect(parsed.invalidLines.isEmpty)
        #expect(parsed.replacements == [
            "Super base": "Supabase",
            "Super-base": "Supabase",
            "Supa base": "Supabase",
            "Kube net": "Kubernetes",
        ])
    }

    @Test func parseReplacementsReportsInvalidLinesWithoutDroppingValidOnes() {
        let input = """
        Super base -> Supabase
        missing separator
        empty rhs ->
        -> empty lhs
        """
        let parsed = WhisperDictionary.parseReplacements(input)
        #expect(parsed.replacements == ["Super base": "Supabase"])
        #expect(parsed.invalidLines == ["missing separator", "empty rhs ->", "-> empty lhs"])
    }

    @Test func formatReplacementsIsStableAlphabetical() {
        let formatted = WhisperDictionary.formatReplacements([
            "z word": "Z",
            "a word": "A",
        ])
        #expect(formatted == "a word -> A\nz word -> Z")
    }
}
