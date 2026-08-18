import AppKit
import ArgumentParser
import Foundation

@main
struct Parrot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "parrot",
        abstract: "Minimal macOS dictation daemon. Hold Fn, speak, release.",
        subcommands: [Run.self, Setup.self, Doctor.self, Models.self, Install.self],
        defaultSubcommand: Run.self
    )
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the daemon (default)."
    )

    @Flag(name: .long, help: "Skip permission checks at startup.")
    var skipDoctor: Bool = false

    @Flag(name: .long, help: "Print every keyboard event the tap sees (debug).")
    var debugHotkey: Bool = false

    @Flag(name: .long, help: "Write each capture to /tmp/parrot-last.wav for inspection.")
    var dumpWav: Bool = false

    @Flag(name: .long, help: "Disable the on-screen recording overlay.")
    var noOverlay: Bool = false

    @Option(name: .long, help: "Model id to use for this run. Defaults to the selected model.")
    var model: String?

    func run() throws {
        if !skipDoctor {
            let checks = DoctorReport.run()
            if !DoctorReport.allOK(checks) {
                FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
                DoctorReport.print(checks)
                FileHandle.standardError.write(Data("\nfix the above or pass --skip-doctor\n".utf8))
                throw ExitCode(1)
            }
        }

        let chosenModel: TranscriptionModel
        do {
            chosenModel = try ModelRegistry.resolve(requested: model)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            throw ExitCode(1)
        }

        // Warm up before the app loop starts, so the first hotkey press isn't
        // waiting on a download.
        let transcriber = WhisperKitTranscriber(model: chosenModel)
        do {
            try Blocking.run { try await transcriber.warmUp() }
        } catch {
            FileHandle.standardError.write(Data("warmup failed: \(error)\n".utf8))
            throw ExitCode(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let monitor = HotkeyMonitor(debug: debugHotkey)
        let capture = AudioCapture()
        let dumpWav = self.dumpWav
        let overlay: RecordingOverlay? = noOverlay ? nil : MainActor.assumeIsolated { RecordingOverlay() }
        if let overlay {
            capture.onLevel = { level in overlay.pushLevel(level) }
        }

        let session = MainActor.assumeIsolated {
            ModelSession(model: chosenModel, transcriber: transcriber)
        }
        let menuBar = MainActor.assumeIsolated {
            let bar = MenuBarController(models: ModelRegistry.all, currentModelID: chosenModel.id)
            // Both callbacks only ever fire on the main thread — menu actions
            // and the session's own main-actor work — but neither closure type
            // carries that isolation, so it's stated explicitly.
            bar.onSelectModel = { picked in
                MainActor.assumeIsolated { session.select(picked) }
            }
            session.onStateChange = { [weak bar] state in
                MainActor.assumeIsolated { bar?.apply(state) }
            }
            return bar
        }

        do {
            try monitor.start { event in
                switch event {
                case .pressed:
                    do {
                        try capture.start()
                        FileHandle.standardError.write(Data("● recording\n".utf8))
                        MainActor.assumeIsolated {
                            overlay?.show(.recording)
                            menuBar.setRecording(true)
                        }
                    } catch {
                        FileHandle.standardError.write(Data("capture failed: \(error)\n".utf8))
                    }
                case .released:
                    let samples = capture.stop()
                    // Read the transcriber per capture rather than capturing
                    // one: the model can change under us mid-session.
                    let active = MainActor.assumeIsolated { () -> WhisperKitTranscriber in
                        overlay?.show(.transcribing)
                        menuBar.setTranscribing()
                        return session.transcriber
                    }
                    let seconds = Double(samples.count) / AudioCapture.targetSampleRate
                    let rms = computeRMS(samples)
                    FileHandle.standardError.write(Data(
                        String(format: "○ captured %.2fs · rms %.3f\n", seconds, rms).utf8
                    ))
                    if dumpWav, !samples.isEmpty {
                        let path = "/tmp/parrot-last.wav"
                        do {
                            try WAVWriter.write(samples: samples, sampleRate: 16_000, to: path)
                            FileHandle.standardError.write(Data("  wrote \(path)\n".utf8))
                        } catch {
                            FileHandle.standardError.write(Data("  wav write failed: \(error)\n".utf8))
                        }
                    }
                    guard !samples.isEmpty else {
                        MainActor.assumeIsolated {
                            overlay?.hide()
                            menuBar.setRecording(false)
                        }
                        return
                    }
                    Task {
                        let started = Date()
                        do {
                            let text = try await active.transcribe(samples)
                            let elapsed = Date().timeIntervalSince(started)
                            FileHandle.standardError.write(Data(
                                String(format: "→ %.2fs · %@\n", elapsed, text).utf8
                            ))
                            await MainActor.run {
                                TextInjector.inject(text)
                                overlay?.hide()
                                menuBar.setRecording(false)
                            }
                        } catch {
                            FileHandle.standardError.write(Data("transcription failed: \(error)\n".utf8))
                            await MainActor.run {
                                overlay?.hide()
                                menuBar.setRecording(false)
                            }
                        }
                    }
                }
            }
        } catch {
            FileHandle.standardError.write(Data("failed to register hotkey tap: \(error)\n".utf8))
            FileHandle.standardError.write(Data("run `parrot setup` to configure permissions.\n".utf8))
            throw ExitCode(1)
        }

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            monitor.stop()
            NSApp.terminate(nil)
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(Data("listening on fn hold · model: \(chosenModel.id) · ^C to quit\n".utf8))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, accessibility, and Fn key configuration."
    )

    func run() throws {
        let checks = DoctorReport.run()
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

struct Models: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage transcription models.",
        subcommands: [List.self, Add.self, Use.self, Download.self, Remove.self]
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List available models."
        )

        func run() throws {
            let models = ModelRegistry.all
            let active = try? ModelRegistry.resolve(requested: nil)

            for m in models {
                let marker = m.id == active?.id ? "●" : " "
                let id = m.id.padding(toLength: 26, withPad: " ", startingAt: 0)
                let langs = "[\(m.languages.joined(separator: ","))]"
                    .padding(toLength: 9, withPad: " ", startingAt: 0)
                let size = m.sizeMB > 0 ? String(format: "%5d MB", m.sizeMB) : "     ? MB"
                let downloaded = ModelPaths.isDownloaded(m) ? "✓" : " "
                var description = m.displayName
                if let repo = m.repo { description += "  (\(repo))" }
                print("\(marker) \(id) \(size)  \(langs) \(downloaded) \(description)")
            }
            print()
            print("● in use   ✓ downloaded")
            print("switch with `parrot models use <id>`, add one with `parrot models add <hf-repo>`")
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a model from a Hugging Face repo.",
            discussion: """
            The repo has to hold WhisperKit-format CoreML models — a folder per \
            variant containing MelSpectrogram.mlmodelc, AudioEncoder.mlmodelc and \
            TextDecoder.mlmodelc. Repos already in that format are tagged on the \
            Hub: https://huggingface.co/models?library=whisperkit

            A fine-tune published as PyTorch weights (most of them) has to be \
            converted first with argmax's whisperkittools and pushed to a repo \
            of your own.

            Nothing is downloaded until you use the model, unless you pass \
            --download.
            """
        )

        @Argument(help: "Hugging Face repo, e.g. yourname/whisper-base-pt-coreml.")
        var repo: String

        @Option(name: .long, help: "Model folder inside the repo. Required when the repo holds several.")
        var variant: String?

        @Option(name: .long, help: "Id to refer to this model by. Defaults to the variant name.")
        var id: String?

        @Option(name: .long, help: "Name shown in the list and the menu bar.")
        var name: String?

        @Option(name: .long, help: "Language code to pin at decode time, e.g. pt. Omit to auto-detect.")
        var language: String?

        @Option(name: .long, help: "Hugging Face token for a private or gated repo. HF_TOKEN is used when set.")
        var token: String?

        @Flag(name: .long, help: "Download the weights now instead of on first use.")
        var download: Bool = false

        @Flag(name: .long, help: "Make this the model parrot uses.")
        var use: Bool = false

        func run() throws {
            guard repo.split(separator: "/").count == 2 else {
                FileHandle.standardError.write(Data(
                    "\(HuggingFaceError.invalidRepoName(repo).localizedDescription)\n".utf8
                ))
                throw ExitCode(1)
            }

            print("inspecting \(repo)...")
            // Bound out of `self` so the blocking call captures plain values.
            let repoID = repo
            let hfToken = token
            let available: [RemoteModelVariant]
            do {
                available = try Blocking.run {
                    try await HuggingFaceRepo.variants(in: repoID, token: hfToken)
                }
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                throw ExitCode(1)
            }

            let picked: RemoteModelVariant
            if let variant {
                guard let match = available.first(where: { $0.name == variant })
                    ?? available.first(where: { $0.name.contains(variant) })
                else {
                    let error = HuggingFaceError.variantNotFound(
                        requested: variant,
                        available: available.map(\.name)
                    )
                    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                    throw ExitCode(1)
                }
                picked = match
            } else if available.count == 1 {
                picked = available[0]
            } else {
                print("\(repo) holds \(available.count) models — pick one with --variant:")
                for v in available {
                    print("  \(v.name)  (\(v.sizeMB) MB)")
                }
                throw ExitCode(1)
            }

            let modelID = id ?? Self.defaultID(for: picked.name)
            if let existing = ModelRegistry.find(modelID), existing.builtIn {
                FileHandle.standardError.write(Data(
                    "\(modelID) is a built-in model id — pick another with --id\n".utf8
                ))
                throw ExitCode(1)
            }
            let replacing = ModelStore.customModels.contains { $0.id == modelID }

            let model = TranscriptionModel(
                id: modelID,
                displayName: name ?? picked.name,
                engine: .whisperKit,
                variant: picked.name,
                repo: repo,
                language: language,
                sizeMB: picked.sizeMB,
                languages: [language ?? "multi"],
                recommended: false,
                builtIn: false
            )

            do {
                try ModelStore.add(model)
            } catch {
                FileHandle.standardError.write(Data("could not save model: \(error)\n".utf8))
                throw ExitCode(1)
            }

            print("\(replacing ? "updated" : "added") \(model.id) — \(picked.name) from \(repo) (\(picked.sizeMB) MB)")
            if let language {
                print("  decoding pinned to language: \(language)")
            }

            if download {
                do {
                    try Blocking.run { _ = try await ModelDownloader.download(model) }
                } catch {
                    FileHandle.standardError.write(Data("download failed: \(error)\n".utf8))
                    throw ExitCode(1)
                }
            }

            if use {
                try ModelStore.select(model.id)
                print("  now in use — restart a running `parrot`, or pick it from the menu bar")
            } else {
                print("  use it with `parrot models use \(model.id)`")
            }
        }

        /// `openai_whisper-base-pt` → `whisper-base-pt`. Keeps ids short enough
        /// to type after `--model` without losing what they refer to.
        static func defaultID(for variant: String) -> String {
            var id = variant
            if id.hasPrefix("openai_") { id.removeFirst("openai_".count) }
            id = id.replacingOccurrences(of: "_", with: "-")
            return id
        }
    }

    struct Use: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Choose the model parrot transcribes with."
        )

        @Argument(help: "Model id, as shown by `parrot models list`.")
        var id: String

        func run() throws {
            guard let model = ModelRegistry.find(id) else {
                FileHandle.standardError.write(Data(
                    "\(ModelResolutionError.unknownModel(id).localizedDescription)\n".utf8
                ))
                throw ExitCode(1)
            }
            try ModelStore.select(model.id)
            print("using \(model.id) — \(model.displayName)")
            if !ModelPaths.isDownloaded(model) {
                print("not downloaded yet (\(model.sizeMB) MB) — it'll be fetched on first use,")
                print("or now with `parrot models download \(model.id)`")
            }
            print("a running `parrot` keeps its current model until you pick this one from the menu bar")
        }
    }

    struct Download: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pre-download a model's weights."
        )

        @Argument(help: "Model id to download.") var id: String

        func run() throws {
            guard let model = ModelRegistry.find(id) else {
                FileHandle.standardError.write(Data(
                    "\(ModelResolutionError.unknownModel(id).localizedDescription)\n".utf8
                ))
                throw ExitCode(1)
            }
            if ModelPaths.isDownloaded(model) {
                print("\(model.id) is already downloaded")
                return
            }
            print("downloading \(model.id) from \(model.effectiveRepo) (~\(model.sizeMB) MB)")
            try Blocking.run { _ = try await ModelDownloader.download(model) }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a model you added."
        )

        @Argument(help: "Model id to remove.") var id: String

        @Flag(name: .long, help: "Also delete the downloaded weights from disk.")
        var purge: Bool = false

        func run() throws {
            guard let model = ModelRegistry.find(id) else {
                FileHandle.standardError.write(Data(
                    "\(ModelResolutionError.unknownModel(id).localizedDescription)\n".utf8
                ))
                throw ExitCode(1)
            }
            guard !model.builtIn else {
                FileHandle.standardError.write(Data("\(id) is built in and can't be removed\n".utf8))
                throw ExitCode(1)
            }

            if purge, let folder = ModelPaths.localFolder(for: model) {
                // Only ever delete inside our own support directory.
                guard folder.path.hasPrefix(ModelPaths.supportDirectory.path) else {
                    FileHandle.standardError.write(Data(
                        "refusing to delete \(folder.path): outside \(ModelPaths.supportDirectory.path)\n".utf8
                    ))
                    throw ExitCode(1)
                }
                try FileManager.default.removeItem(at: folder)
                print("deleted \(folder.path)")
            }

            try ModelStore.remove(id: id)
            print("removed \(id)")
            if !purge, ModelPaths.isDownloaded(model) {
                print("weights are still on disk — `parrot models remove \(id) --purge` deletes them")
            }
        }
    }
}

/// Bridges async work into ArgumentParser's synchronous `run()`.
///
/// The root command is a plain `ParsableCommand`, so there is no async entry
/// point to await from; each command that touches the network or the model
/// pipeline blocks its thread here instead. Safe because these calls all happen
/// before `NSApp.run()`, on a thread with nothing else to do.
enum Blocking {
    static func run<T>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let box = ResultBox<T>()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                box.result = .success(try await operation())
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        switch box.result {
        case .success(let value): return value
        case .failure(let error): throw error
        case nil: throw ExitCode(1)
        }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }
}
