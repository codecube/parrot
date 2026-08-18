import Foundation

/// On-disk record of everything the user has changed about models: the ones
/// they added from Hugging Face, and which model they picked.
///
/// Lives at `~/Library/Application Support/parrot/models.json`. Absent file =
/// no custom models, no selection — the built-in registry answers everything.
struct ModelStoreFile: Codable {
    var selected: String?
    var models: [TranscriptionModel]

    static let empty = ModelStoreFile(selected: nil, models: [])
}

enum ModelStore {
    static func load() -> ModelStoreFile {
        guard let data = try? Data(contentsOf: ModelPaths.storeFile) else { return .empty }
        do {
            return try JSONDecoder().decode(ModelStoreFile.self, from: data)
        } catch {
            FileHandle.standardError.write(Data(
                "warning: could not read \(ModelPaths.storeFile.path): \(error)\n".utf8
            ))
            return .empty
        }
    }

    static func save(_ file: ModelStoreFile) throws {
        try ModelPaths.ensureSupportDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(file).write(to: ModelPaths.storeFile, options: .atomic)
    }

    static var customModels: [TranscriptionModel] {
        load().models
    }

    static var selectedID: String? {
        load().selected
    }

    /// Adds a model, replacing any custom model with the same id.
    static func add(_ model: TranscriptionModel) throws {
        var file = load()
        file.models.removeAll { $0.id == model.id }
        file.models.append(model)
        try save(file)
    }

    /// Removes a custom model. Returns false if no such model was stored.
    @discardableResult
    static func remove(id: String) throws -> Bool {
        var file = load()
        let before = file.models.count
        file.models.removeAll { $0.id == id }
        guard file.models.count != before else { return false }
        if file.selected == id { file.selected = nil }
        try save(file)
        return true
    }

    /// Records the model to use by default. Pass nil to fall back to the
    /// recommended built-in.
    static func select(_ id: String?) throws {
        var file = load()
        file.selected = id
        try save(file)
    }
}
