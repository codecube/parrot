import Foundation
import WhisperKit

/// Fetches a model's weights into `~/Library/Application Support/parrot/models/`
/// and draws a progress bar on stderr while it does.
enum ModelDownloader {
    @discardableResult
    static func download(_ model: TranscriptionModel, showProgress: Bool = true) async throws -> URL {
        guard let variant = model.variant else {
            throw TranscriberError.missingEngineID
        }
        try ModelPaths.ensureSupportDirectory()

        let printer = showProgress ? ProgressPrinter(label: model.id) : nil
        do {
            let folder = try await WhisperKit.download(
                variant: variant,
                downloadBase: ModelPaths.downloadBase,
                from: model.effectiveRepo,
                progressCallback: { progress in printer?.update(progress.fractionCompleted) }
            )
            printer?.finish(success: true)
            return folder
        } catch {
            printer?.finish(success: false)
            throw error
        }
    }
}

/// stderr progress bar. `Progress` callbacks arrive off the main thread and far
/// more often than a terminal needs repainting, so updates are locked and
/// throttled to whole percent steps.
private final class ProgressPrinter: @unchecked Sendable {
    private let label: String
    private let lock = NSLock()
    private var lastPercent = -1

    init(label: String) {
        self.label = label
    }

    func update(_ fraction: Double) {
        let percent = Int((fraction * 100).rounded(.down))
        lock.lock()
        defer { lock.unlock() }
        guard percent != lastPercent, percent >= 0 else { return }
        lastPercent = percent

        let width = 24
        let filled = min(width, max(0, percent * width / 100))
        let bar = String(repeating: "█", count: filled) + String(repeating: "·", count: width - filled)
        write("\r  \(label) [\(bar)] \(percent)%")
    }

    func finish(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        write(success ? "\r  \(label) downloaded\u{1B}[K\n" : "\r\u{1B}[K")
    }

    private func write(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
