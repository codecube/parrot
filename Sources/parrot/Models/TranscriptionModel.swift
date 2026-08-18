import Foundation

enum Engine: String, Codable {
    case whisperKit
    case parakeet
}

/// A model parrot can transcribe with — either one of the built-ins or one the
/// user added from a Hugging Face repo via `parrot models add`.
struct TranscriptionModel: Codable, Equatable {
    let id: String
    let displayName: String
    let engine: Engine
    /// Engine-specific variant. For WhisperKit this is the name of the model
    /// folder inside the repo, e.g. "openai_whisper-base.en".
    let variant: String?
    /// Hugging Face repo hosting the model. `nil` means WhisperKit's own repo
    /// (`argmaxinc/whisperkit-coreml`), which is where the built-ins live.
    let repo: String?
    /// Whisper language code pinned at decode time ("pt", "en", …). `nil` lets
    /// the model auto-detect. A fine-tune targeting one language transcribes
    /// noticeably better when the language is pinned rather than detected.
    let language: String?
    let sizeMB: Int
    let languages: [String]
    let recommended: Bool
    /// False for models the user added; only those can be removed again.
    let builtIn: Bool

    init(
        id: String,
        displayName: String,
        engine: Engine,
        variant: String?,
        repo: String? = nil,
        language: String? = nil,
        sizeMB: Int,
        languages: [String],
        recommended: Bool = false,
        builtIn: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.engine = engine
        self.variant = variant
        self.repo = repo
        self.language = language
        self.sizeMB = sizeMB
        self.languages = languages
        self.recommended = recommended
        self.builtIn = builtIn
    }

    /// The repo a download actually reads from.
    var effectiveRepo: String {
        repo ?? ModelRegistry.defaultRepo
    }

    /// Tolerant decoding: everything the built-ins don't need is optional, so a
    /// models.json written by an older (or newer) parrot still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? id
        engine = try c.decodeIfPresent(Engine.self, forKey: .engine) ?? .whisperKit
        variant = try c.decodeIfPresent(String.self, forKey: .variant)
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        sizeMB = try c.decodeIfPresent(Int.self, forKey: .sizeMB) ?? 0
        languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? ["multi"]
        recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
        builtIn = try c.decodeIfPresent(Bool.self, forKey: .builtIn) ?? false
    }
}
