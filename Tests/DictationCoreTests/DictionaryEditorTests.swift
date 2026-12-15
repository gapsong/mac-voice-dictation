import Testing
@testable import DictationCore

@Suite struct DictionaryEditorTests {
    private let a = "https://a.example"
    private let b = "https://b.example"
    private let alpha = WhisperDictionary(words: ["alpha"], replacements: ["alfa": "alpha"])
    private let beta = WhisperDictionary(words: ["beta"])

    @Test func switchServer() throws {
        var editor = DictionaryEditor()
        let load = editor.load(from: a)
        editor.finish(load, on: a, with: .success(alpha))
        #expect(editor.canSave)
        #expect(editor.save(to: b) == nil)

        // The menu can also change the server after Save but before its Task runs.
        let saveRequest = editor.save(to: a)
        let save = try #require(saveRequest)
        #expect(save.payload == alpha)
        #expect(editor.isCurrent(save, on: a))
        #expect(!editor.isCurrent(save, on: b))
        #expect(!editor.canSave)
        #expect(editor.save(to: a) == nil)
    }

    @Test func loadFailure() {
        var editor = DictionaryEditor()
        #expect(!editor.canEdit && !editor.canSave)
        let load = editor.load(from: a)
        editor.finish(load, on: a, with: .success(alpha))
        let reload = editor.load(from: b)
        #expect(!editor.canEdit && !editor.canSave)
        editor.edit(words: "late edit", replacements: "a -> b")
        #expect(editor.words.isEmpty && editor.replacements.isEmpty)
        #expect(editor.save(to: b) == nil)
        editor.finish(reload, on: b, with: .failure(WhisperError.httpStatus(404)))
        #expect(editor.isError && editor.message.contains("/dictionary"))
        #expect(!editor.canEdit && !editor.canSave)
        #expect(editor.save(to: b) == nil)
        let retry = editor.load(from: b)
        editor.finish(retry, on: b, with: .success(WhisperDictionary()))
        #expect(editor.canEdit && editor.canSave)
    }

    @Test func oldLoad() {
        var editor = DictionaryEditor()
        let first = editor.load(from: a)
        let next = editor.load(from: b)
        let latest = editor.load(from: b)
        editor.finish(latest, on: b, with: .success(beta))
        let message = editor.message
        editor.finish(first, on: b, with: .success(alpha))
        editor.finish(next, on: b, with: .failure(WhisperError.backendDown))
        #expect(editor.words == "beta")
        #expect(editor.message == message && !editor.isError)
    }

    @Test func staleSaveAfterRoundTrip() throws {
        var editor = DictionaryEditor()
        let first = editor.load(from: a)
        editor.finish(first, on: a, with: .success(alpha))
        let saveRequest = editor.save(to: a)
        let save = try #require(saveRequest)
        let other = editor.load(from: b)
        let latest = editor.load(from: a)
        editor.finish(latest, on: a, with: .success(beta))
        editor.finish(save, on: a, with: .success(alpha))
        editor.finish(other, on: a, with: .failure(WhisperError.backendDown))
        #expect(editor.words == "beta")
        #expect(editor.canSave && !editor.isError)
    }

    @Test func newerEdit() throws {
        var editor = DictionaryEditor()
        let load = editor.load(from: a)
        editor.finish(load, on: a, with: .success(alpha))
        let saveRequest = editor.save(to: a)
        let save = try #require(saveRequest)
        #expect(editor.canEdit)
        editor.edit(words: "new edit", replacements: editor.replacements)
        editor.finish(save, on: a, with: .success(alpha))
        #expect(editor.words == "new edit" && editor.canSave)
        #expect(editor.message.contains("unsaved"))

        let retryRequest = editor.save(to: a)
        let retry = try #require(retryRequest)
        #expect(retry.payload?.words == ["new edit"])
        editor.edit(words: editor.words, replacements: "word => term")
        editor.finish(retry, on: a, with: .success(beta))
        #expect(editor.words == "new edit" && editor.replacements == "word => term")
    }

    @Test func validateRetryAndAcceptServerFormatting() throws {
        var editor = DictionaryEditor()
        let load = editor.load(from: a)
        editor.finish(load, on: a, with: .success(alpha))
        editor.edit(words: editor.words, replacements: "invalid")
        #expect(editor.save(to: a) == nil)
        #expect(editor.isError && editor.canSave)
        editor.edit(words: editor.words, replacements: "word => term")
        let saveRequest = editor.save(to: a)
        let save = try #require(saveRequest)
        #expect(save.payload?.replacements == ["word": "term"])
        editor.finish(save, on: a, with: .failure(WhisperError.backendDown))
        #expect(editor.isError && editor.canSave && editor.replacements == "word => term")
        let retryRequest = editor.save(to: a)
        let retry = try #require(retryRequest)
        editor.finish(retry, on: a, with: .success(beta))
        #expect(!editor.isError && editor.words == "beta" && editor.replacements.isEmpty)
    }
}
