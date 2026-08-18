import Foundation

/// A model folder inside a Hugging Face repo that WhisperKit can actually load.
struct RemoteModelVariant {
    let name: String
    let sizeBytes: Int

    var sizeMB: Int { max(1, sizeBytes / 1_000_000) }
}

/// Read-only probe of the Hugging Face Hub, used by `parrot models add` before
/// anything is written to the store or pulled to disk.
///
/// WhisperKit downloads a variant by globbing `*<variant>/*` inside a repo and
/// loading three compiled CoreML models out of the matched folder. A repo of
/// PyTorch weights — which is what most Whisper fine-tunes on the Hub are —
/// will download happily and then fail at load time with an opaque error. So we
/// look first, and refuse to add a repo we know can't work.
enum HuggingFaceRepo {
    static let endpoint = "https://huggingface.co"

    /// Lists the WhisperKit-compatible model folders in a repo.
    static func variants(in repo: String, token: String? = nil) async throws -> [RemoteModelVariant] {
        let entries = try await tree(repo: repo, token: token ?? tokenFromEnvironment())

        var sizes: [String: Int] = [:]
        var components: [String: Set<String>] = [:]
        var rootLevelComponents: Set<String> = []

        for entry in entries where entry.type == "file" {
            let parts = entry.path.components(separatedBy: "/")
            let size = entry.lfs?.size ?? entry.size ?? 0

            if let first = parts.first, first.hasSuffix(".mlmodelc") {
                rootLevelComponents.insert(first)
                continue
            }
            guard parts.count >= 2, let folder = parts.first else { continue }
            sizes[folder, default: 0] += size
            if parts.count >= 3, parts[1].hasSuffix(".mlmodelc") {
                components[folder, default: []].insert(parts[1])
            }
        }

        let required = Set(ModelPaths.requiredComponents)
        let variants = components
            .filter { required.isSubset(of: $0.value) }
            .map { RemoteModelVariant(name: $0.key, sizeBytes: sizes[$0.key] ?? 0) }
            .sorted { $0.name < $1.name }

        guard !variants.isEmpty else {
            throw HuggingFaceError.noCoreMLVariants(repo: repo, flatLayout: !rootLevelComponents.isEmpty)
        }
        return variants
    }

    /// `HF_TOKEN` / `HUGGING_FACE_HUB_TOKEN` — the same variables
    /// swift-transformers reads when WhisperKit downloads, so a gated repo that
    /// probes successfully also downloads successfully. Nothing is persisted.
    static func tokenFromEnvironment() -> String? {
        let env = ProcessInfo.processInfo.environment
        for key in ["HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "HUGGINGFACE_TOKEN"] {
            if let value = env[key], !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: - Hub tree API

    private struct TreeEntry: Decodable {
        struct LFS: Decodable { let size: Int? }
        let type: String
        let path: String
        let size: Int?
        let lfs: LFS?
    }

    private static func tree(repo: String, token: String?) async throws -> [TreeEntry] {
        guard var url = URL(string: "\(endpoint)/api/models/\(repo)/tree/main?recursive=true") else {
            throw HuggingFaceError.invalidRepoName(repo)
        }

        var all: [TreeEntry] = []
        // The tree endpoint pages at 1000 entries and points at the next page
        // with a Link header; a repo with several variants blows past that.
        var pagesRemaining = 25
        while pagesRemaining > 0 {
            pagesRemaining -= 1
            var request = URLRequest(url: url)
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw HuggingFaceError.transport(repo: repo, message: "no HTTP response")
            }
            switch http.statusCode {
            case 200:
                break
            case 401, 403:
                throw HuggingFaceError.authorizationRequired(repo: repo)
            case 404:
                throw HuggingFaceError.repoNotFound(repo)
            default:
                throw HuggingFaceError.transport(repo: repo, message: "HTTP \(http.statusCode)")
            }

            all += try JSONDecoder().decode([TreeEntry].self, from: data)

            guard let link = http.value(forHTTPHeaderField: "Link"),
                  let next = nextPageURL(from: link)
            else { break }
            url = next
        }
        return all
    }

    /// Pulls `<url>; rel="next"` out of an RFC 5988 Link header.
    private static func nextPageURL(from header: String) -> URL? {
        for part in header.components(separatedBy: ",") {
            let fields = part.components(separatedBy: ";")
            guard fields.count >= 2,
                  fields.dropFirst().contains(where: { $0.contains("rel=\"next\"") }),
                  let raw = fields.first
            else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return URL(string: trimmed)
        }
        return nil
    }
}

enum HuggingFaceError: LocalizedError {
    case invalidRepoName(String)
    case repoNotFound(String)
    case authorizationRequired(repo: String)
    case transport(repo: String, message: String)
    case noCoreMLVariants(repo: String, flatLayout: Bool)
    case variantNotFound(requested: String, available: [String])

    var errorDescription: String? {
        switch self {
        case .invalidRepoName(let repo):
            return "not a usable repo name: \(repo)\nexpected the Hugging Face form <owner>/<repo>."
        case .repoNotFound(let repo):
            return "no such Hugging Face repo: \(repo)"
        case .authorizationRequired(let repo):
            return """
            \(repo) is private or gated.
            Set HF_TOKEN (or pass --token) with a token that can read it:
              HF_TOKEN=hf_… parrot models add \(repo)
            """
        case .transport(let repo, let message):
            return "could not read \(repo) from Hugging Face: \(message)"
        case .noCoreMLVariants(let repo, let flatLayout):
            var message = "\(repo) has no WhisperKit-compatible model in it.\n"
            if flatLayout {
                message += """

                    Its .mlmodelc files sit at the repo root. WhisperKit only loads
                    them from a named subfolder, so the repo needs one more level of
                    nesting (e.g. whisper-base-pt/AudioEncoder.mlmodelc).

                    """
            }
            message += """

                parrot runs Whisper through CoreML on the Neural Engine, so a model
                folder has to hold compiled CoreML models:
                  <variant>/MelSpectrogram.mlmodelc
                  <variant>/AudioEncoder.mlmodelc
                  <variant>/TextDecoder.mlmodelc

                Most Whisper fine-tunes on the Hub ship PyTorch weights instead.
                Convert one with argmax's whisperkittools, push the result to a repo
                of your own, then add that repo:
                  https://github.com/argmaxinc/whisperkittools

                Repos that are already converted are tagged on the Hub:
                  https://huggingface.co/models?library=whisperkit
                """
            return message
        case .variantNotFound(let requested, let available):
            return """
            no model folder named \(requested) in that repo.
            available: \(available.joined(separator: ", "))
            """
        }
    }
}
