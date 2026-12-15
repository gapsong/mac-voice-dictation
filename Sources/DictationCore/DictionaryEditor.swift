/// One editor session at a time. A new load supersedes *both* kinds of
/// request, even on a reload of the same server or a switch from A to B to A.
package struct DictionaryEditor {
    package final class Request {
        fileprivate let server: String
        package let payload: WhisperDictionary?

        fileprivate init(server: String, payload: WhisperDictionary? = nil) {
            self.server = server
            self.payload = payload
        }
    }

    private var loadedServer: String?
    private var pending: Request?
    private var editedDuringSave = false
    package private(set) var words = ""
    package private(set) var replacements = ""
    package private(set) var message = ""
    package private(set) var isError = false

    package init() {}

    package var canEdit: Bool { loadedServer != nil }
    package var canSave: Bool { canEdit && pending == nil }

    package mutating func load(from server: String) -> Request {
        self = DictionaryEditor()
        let request = Request(server: server)
        pending = request
        message = "Loading…"
        return request
    }

    package mutating func edit(words: String, replacements: String) {
        guard canEdit else { return }
        self.words = words
        self.replacements = replacements
        editedDuringSave = pending != nil
    }

    package mutating func save(to server: String) -> Request? {
        guard canSave, loadedServer == server else { return nil }
        let parsed = WhisperDictionary.parseReplacements(replacements)
        if let first = parsed.invalidLines.first {
            message = "Invalid replacement line (use wrong -> right): \(first)"
            isError = true
            return nil
        }
        let payload = WhisperDictionary(words: WhisperDictionary.parseWords(words), replacements: parsed.replacements)
        let request = Request(server: server, payload: payload)
        pending = request
        editedDuringSave = false
        message = "Saving…"
        isError = false
        return request
    }

    /// Check just before dispatch as well as after the await: the controller
    /// resolves the destination from its current configuration at call time.
    package func isCurrent(_ request: Request, on server: String) -> Bool {
        pending === request && request.server == server
    }

    package mutating func finish(_ request: Request, on server: String, with result: Result<WhisperDictionary, Error>) {
        guard isCurrent(request, on: server) else { return }
        pending = nil
        let saving = request.payload != nil
        switch result {
        case .success(let dictionary):
            if saving && editedDuringSave {
                message = "Saved. Newer edits are unsaved."
                return
            }
            loadedServer = server
            words = WhisperDictionary.formatWords(dictionary.words)
            replacements = WhisperDictionary.formatReplacements(dictionary.replacements)
            let w = dictionary.words.count
            let r = dictionary.replacements.count
            let prefix = saving ? "Saved" : "Loaded"
            message = "\(prefix): \(w) word\(w == 1 ? "" : "s"), \(r) replacement\(r == 1 ? "" : "s")"
        case .failure(let error):
            isError = true
            if let error = error as? WhisperError {
                message = error == .httpStatus(404)
                    ? "Server does not support /dictionary yet (update whisper-service)"
                    : error.userMessage
            } else {
                message = saving ? "Could not save dictionary" : "Could not load dictionary"
            }
        }
    }
}
