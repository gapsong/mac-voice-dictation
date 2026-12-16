import Foundation

// AppStatus is the phase. Capture starts synchronously on the main actor: no
// second, independently mutable "arming" flag can outlive that call.
package extension AppStatus {
    enum Press: Equatable {
        case busy
        case needsPermission(String)
        case capture
    }

    var canBegin: Bool {
        switch self {
        case .idle, .error, .needsPermission: return true
        case .recording, .warmingUp, .transcribing, .inserting: return false
        }
    }

    // Don't query the OS for permissions on a busy press, or check
    // Accessibility when the microphone is already unavailable.
    func resolvePress(microphone: @autoclosure () -> Bool,
                      accessibility: @autoclosure () -> Bool) -> Press {
        guard canBegin else { return .busy }
        guard microphone() else { return .needsPermission("Microphone") }
        guard accessibility() else { return .needsPermission("Accessibility") }
        return .capture
    }

    enum FinalEvent {
        case progress(AppStatus)
        case reply(String)
        case failed(String)
        case pasteFailed
        case pasteSettled
    }

    enum FinalEffect: Equatable {
        case ignore
        case release // Finish processing without publishing a status.
        case show(AppStatus)
        case insert(String)
        case finish(AppStatus)
    }

    // Only a committed recording enters this table. A busy press owns
    // neither the result nor the delayed transition back to idle.
    func resolveFinal(_ event: FinalEvent) -> FinalEffect {
        switch (self, event) {
        case (.recording, .progress(.transcribing)), (.warmingUp, .progress(.transcribing)):
            return .show(.transcribing)
        case (.transcribing, .progress(.warmingUp)):
            return .show(.warmingUp)
        case (_, .reply(let text)):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard self == .transcribing else { return trimmed.isEmpty ? .release : .ignore }
            return trimmed.isEmpty ? .finish(.error(WhisperError.emptyText.userMessage)) : .insert(trimmed)
        case (.transcribing, .failed(let reason)), (.warmingUp, .failed(let reason)):
            return .finish(.error(reason))
        case (.inserting, .pasteFailed): return .finish(.error("Paste failed"))
        case (.inserting, .pasteSettled): return .finish(.idle)
        // The UI can move on before a terminal callback. Still flush the trace.
        case (_, .failed), (_, .pasteFailed), (_, .pasteSettled): return .release
        case (_, .progress): return .ignore
        }
    }
}
