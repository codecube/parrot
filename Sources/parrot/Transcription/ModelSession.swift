import Foundation

/// Holds the model the daemon is currently transcribing with, and swaps it out
/// on request without restarting anything else.
///
/// Switching keeps the old pipeline loaded until the new one is warm, so a
/// hotkey press during a switch still transcribes — with the outgoing model —
/// rather than failing. A successful switch is written back to the model store,
/// so the choice survives a restart.
@MainActor
final class ModelSession {
    enum State: Equatable {
        case ready(TranscriptionModel)
        case loading(TranscriptionModel)
        case failed(model: TranscriptionModel, message: String)
    }

    private(set) var model: TranscriptionModel
    private(set) var transcriber: WhisperKitTranscriber
    private(set) var state: State
    private var switching = false

    /// Called on the main actor whenever the model or its load state changes.
    var onStateChange: ((State) -> Void)?

    /// Takes an already warmed-up transcriber for `model` — startup warmup runs
    /// before the app loop, off the main actor.
    init(model: TranscriptionModel, transcriber: WhisperKitTranscriber) {
        self.model = model
        self.transcriber = transcriber
        self.state = .ready(model)
    }

    var isSwitching: Bool { switching }

    /// Loads `next` in the background and adopts it if it comes up clean.
    /// No-op when it's already the active model or another switch is in flight.
    func select(_ next: TranscriptionModel) {
        guard !switching, next.id != model.id else { return }
        switching = true
        publish(.loading(next))

        Task {
            let candidate = WhisperKitTranscriber(model: next)
            do {
                try await candidate.warmUp()
                self.model = next
                self.transcriber = candidate
                do {
                    try ModelStore.select(next.id)
                } catch {
                    FileHandle.standardError.write(Data(
                        "warning: could not save model selection: \(error)\n".utf8
                    ))
                }
                FileHandle.standardError.write(Data("switched to \(next.id)\n".utf8))
                self.publish(.ready(next))
            } catch {
                FileHandle.standardError.write(Data(
                    "could not switch to \(next.id): \(error)\n".utf8
                ))
                // Stay on the model that still works, but leave the failure on
                // screen long enough to be read.
                self.publish(.failed(model: next, message: "\(error)"))
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if case .failed = self.state { self.publish(.ready(self.model)) }
                }
            }
            self.switching = false
        }
    }

    private func publish(_ state: State) {
        self.state = state
        onStateChange?(state)
    }
}
