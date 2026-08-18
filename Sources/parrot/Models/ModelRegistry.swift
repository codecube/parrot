import Foundation

/// Transcription model registry: three built-ins plus whatever the user added
/// with `parrot models add`.
///
/// The built-in list lives directly in source rather than as a JSON resource so
/// the binary stays self-contained — no `Bundle.module` lookup, no per-target
/// resource bundle to ship alongside the executable. User-added models are read
/// from `~/Library/Application Support/parrot/models.json` at call time, so a
/// model added in one terminal shows up in the next command without a restart.
enum ModelRegistry {
    /// Where WhisperKit looks when a model doesn't name its own repo.
    static let defaultRepo = "argmaxinc/whisperkit-coreml"

    static let builtIn: [TranscriptionModel] = [
        TranscriptionModel(
            id: "whisper-base.en",
            displayName: "Whisper Base (English)",
            engine: .whisperKit,
            variant: "openai_whisper-base.en",
            language: "en",
            sizeMB: 145,
            languages: ["en"],
            recommended: true,
            builtIn: true
        ),
        TranscriptionModel(
            id: "whisper-large-v3-turbo",
            displayName: "Whisper Large v3 Turbo",
            engine: .whisperKit,
            variant: "openai_whisper-large-v3-v20240930_turbo",
            sizeMB: 1620,
            languages: ["multi"],
            builtIn: true
        ),
        TranscriptionModel(
            id: "whisper-small.en",
            displayName: "Whisper Small (English)",
            engine: .whisperKit,
            variant: "openai_whisper-small.en",
            language: "en",
            sizeMB: 488,
            languages: ["en"],
            builtIn: true
        ),
    ]

    /// Built-ins first, then user-added models in the order they were added. A
    /// custom model shadows a built-in with the same id.
    static var all: [TranscriptionModel] {
        let custom = ModelStore.customModels
        let customIDs = Set(custom.map(\.id))
        return builtIn.filter { !customIDs.contains($0.id) } + custom
    }

    static func find(_ id: String) -> TranscriptionModel? {
        all.first { $0.id == id }
    }

    static func recommended() -> TranscriptionModel? {
        all.first { $0.recommended } ?? all.first
    }

    /// The model to run with: explicit flag, else the stored selection, else
    /// the recommended built-in.
    ///
    /// A stale selection (the model was removed behind our back) falls through
    /// to the recommendation rather than refusing to start.
    static func resolve(requested: String?) throws -> TranscriptionModel {
        if let requested {
            guard let model = find(requested) else {
                throw ModelResolutionError.unknownModel(requested)
            }
            return model
        }
        if let selected = ModelStore.selectedID, let model = find(selected) {
            return model
        }
        guard let model = recommended() else {
            throw ModelResolutionError.emptyRegistry
        }
        return model
    }
}

enum ModelResolutionError: LocalizedError {
    case unknownModel(String)
    case emptyRegistry

    var errorDescription: String? {
        switch self {
        case .unknownModel(let id):
            return "unknown model: \(id)\nrun `parrot models list` to see options."
        case .emptyRegistry:
            return "no models registered"
        }
    }
}
