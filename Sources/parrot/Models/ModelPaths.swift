import Foundation

/// Where parrot keeps state on disk.
///
/// Models land under `~/Library/Application Support/parrot/models/<repo>/<variant>/`.
/// That layout isn't ours to choose: WhisperKit hands `downloadBase` to
/// swift-transformers' `HubApi`, which appends `models/<repo-id>` itself. We
/// pass the support directory as the base so the result reads naturally
/// instead of defaulting to `~/Documents/huggingface`.
enum ModelPaths {
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("parrot", isDirectory: true)
    }

    /// Passed to WhisperKit as `downloadBase`.
    static var downloadBase: URL { supportDirectory }

    /// User-added models + the selected model id.
    static var storeFile: URL {
        supportDirectory.appendingPathComponent("models.json")
    }

    static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true
        )
    }

    /// The three compiled CoreML models WhisperKit needs in a variant folder.
    static let requiredComponents = [
        "MelSpectrogram.mlmodelc",
        "AudioEncoder.mlmodelc",
        "TextDecoder.mlmodelc",
    ]

    /// On-disk folder for a downloaded model, or nil if it isn't there yet.
    ///
    /// The folder name in the repo is not always the variant string we asked
    /// for (`base.en` lives in `openai_whisper-base.en`), so we scan the repo
    /// directory for a folder that both matches the variant and holds the
    /// CoreML components.
    static func localFolder(for model: TranscriptionModel) -> URL? {
        guard let variant = model.variant else { return nil }
        let repoDir = supportDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(model.effectiveRepo, isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: repoDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        let candidates = entries
            .filter { $0.lastPathComponent.contains(variant) }
            .sorted { $0.lastPathComponent.count < $1.lastPathComponent.count }
        return candidates.first { folder in
            requiredComponents.allSatisfy { component in
                fm.fileExists(atPath: folder.appendingPathComponent(component).path)
            }
        }
    }

    static func isDownloaded(_ model: TranscriptionModel) -> Bool {
        localFolder(for: model) != nil
    }
}
