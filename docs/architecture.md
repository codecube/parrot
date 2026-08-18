# Architecture

## Goals

1. **CLI executable.** Single binary, launched from the terminal. No menubar, no dock icon, no settings window.
2. **Push-to-talk.** Hold Fn, speak, release — transcript appears at the cursor.
3. **Minimal recording feedback.** A small floating pill at the bottom of the screen while recording, so the user knows the mic is hot. Click-through, borderless, hidden when idle.
4. **On-device.** No network calls for transcription. Audio never leaves the machine.
5. **Pluggable models.** Whisper out of the box, any WhisperKit-format model from Hugging Face via `parrot models add`, and Parakeet (or future engines) behind the same registry.
6. **Native and lean.** One Swift Package executable target. No sidecar processes. No HTTP servers.

## Non-goals

- Cross-platform (macOS only)
- Dock icon, settings window, preferences UI (the menu bar item is the one exception: recording state and the model picker)
- Cloud transcription providers
- AI post-processing, summarization, agents
- Speaker diarization, meeting recording, semantic search
- Auto-launch at login (user wires this themselves with `launchd` if desired)

## Why Swift

- **CoreML / ANE access.** WhisperKit and FluidAudio are Swift-native and run inference on the Apple Neural Engine — lower power, lower latency than CPU/GPU paths in Rust.
- **No FFI for platform APIs.** `AVAudioEngine`, `CGEventTap`, `CGEvent`, `AXIsProcessTrusted`, `NSWindow` — all first-party, no bindings to maintain.
- **Permissions plumbing** (microphone, accessibility) is dramatically smoother in a Swift binary than via Rust crates.
- **AppKit overlay for free.** The recording indicator (see below) is a borderless `NSWindow` — trivial in Swift, awkward in Rust.

The binary is a Swift Package executable — `swift build`, `swift run`, ship a single binary. Even with the overlay window, there is no `.app` bundle, no menubar entry, no dock icon.

## High-level shape

```
$ parrot
                                    ┌──────────────────┐
                                    │   ParrotCLI      │
                                    │   (main.swift)   │
                                    └────────┬─────────┘
                                             │ wires modules, runs RunLoop
                                             ▼
┌──────────────────┐  hotkey down   ┌──────────────────┐
│   HotkeyMonitor  │ ─────────────▶ │  AudioCapture    │
│  (CGEventTap)    │  hotkey up     │ (AVAudioEngine)  │
└──────────────────┘ ◀───────────── └────────┬─────────┘
                                             │ [Float] PCM
                                             ▼
                                    ┌──────────────────┐
                                    │   Transcriber    │
                                    │   (protocol)     │
                                    │  ┌────────────┐  │
                                    │  │ WhisperKit │  │
                                    │  └────────────┘  │
                                    │  ┌────────────┐  │
                                    │  │  Parakeet  │  │
                                    │  └────────────┘  │
                                    └────────┬─────────┘
                                             │ String
                                             ▼
                                    ┌──────────────────┐
                                    │  TextInjector    │
                                    │   (CGEvent)      │
                                    └──────────────────┘
```

## Modules

### `main.swift` (ParrotCLI)

Argument parsing (via `swift-argument-parser`), config loading, module wiring. Calls `NSApplication.shared.setActivationPolicy(.accessory)` so the process has no dock icon and no menu bar entry, then runs `NSApp.run()` to keep the process alive and drive the AppKit run loop (needed for `NSWindow`, `CGEventTap`, and AVFoundation). Exits cleanly on SIGINT. Logs status to stderr so a user running it in a terminal can see what's happening.

Subcommands:
- `parrot` (default) — run the daemon
- `parrot models list` — show registered models, marking the one in use and the ones downloaded
- `parrot models use <id>` — pick the model to transcribe with
- `parrot models add <hf-repo>` — register a model from Hugging Face
- `parrot models download <id>` — pre-fetch a model
- `parrot models remove <id>` — drop a model the user added
- `parrot doctor` — check microphone and accessibility permissions, print remediation steps

The commands are synchronous (`ParsableCommand`, not the async variant), so the
few calls that need `await` — repo probes, downloads, warmup — go through a
`Blocking` helper that runs them on a detached task and waits. All of them
happen before `NSApp.run()`, on a thread with nothing else to do.

### `HotkeyMonitor`

Global hotkey via `CGEventTap` (requires Accessibility permission). Default: **hold Fn**. Detected via `flagsChanged` events with `NSEvent.ModifierFlags.function` / `kCGEventFlagMaskSecondaryFn`. Emits `.pressed` / `.released`. Configurable via `--hotkey` flag or config file.

**Fn key caveat:** macOS by default maps the Fn (🌐) key to "Show Emoji & Symbols" or "Start Dictation" depending on the user's setting in System Settings → Keyboard → Press 🌐 key to. The CGEventTap sees the keypress regardless, but the system action also fires. `parrot doctor` will detect this setting and instruct the user to change it to "Do Nothing" so Fn becomes a clean modifier.

### `AudioCapture`

`AVAudioEngine` tap on the input node. Streams 16 kHz mono `Float32` buffers into a ring buffer while the hotkey is held. On release, hands the full buffer to the active `Transcriber`.

### `Transcriber` (protocol)

```swift
protocol Transcriber {
    func transcribe(_ audio: [Float]) async throws -> String
    var modelID: String { get }
}
```

Concrete implementations:

- `WhisperKitTranscriber` — wraps the `WhisperKit` package. CoreML, ANE-accelerated.
- `ParakeetTranscriber` — wraps `FluidAudio` (or direct CoreML) for NVIDIA Parakeet TDT.

Adding an engine = one new file conforming to `Transcriber`.

### `TextInjector`

`CGEventCreateKeyboardEvent` + `CGEventKeyboardSetUnicodeString` — pastes the transcript at the current cursor position. Works in nearly every text field on macOS (some Electron apps and secure fields are flaky; platform constraint).

### `RecordingOverlay`

A single borderless `NSWindow` displayed at the bottom-center of the active screen while recording. Provides visual feedback that the mic is hot — the only piece of UI in the app.

Window configuration:
- `styleMask: .borderless`
- `backgroundColor: .clear`, `isOpaque: false`, `hasShadow: true`
- `level: .statusBar` (or `.floating`) — sits above all other windows
- `ignoresMouseEvents = true` — clicks pass through to whatever is underneath
- `collectionBehavior: [.canJoinAllSpaces, .stationary, .ignoresCycle]` — visible across Spaces, doesn't appear in window switcher

Content: a small SwiftUI view hosted via `NSHostingView`, showing a pulsing dot + "listening" text, optionally a live mic level meter fed from `AudioCapture`. Total footprint: ~120pt wide, ~40pt tall, positioned 60pt above the bottom of the screen.

States:
- **Hidden** — idle. No window on screen.
- **Recording** — shown on `.pressed`, mic level animated.
- **Transcribing** — brief spinner state between hotkey release and text injection (usually <500 ms).
- **Hidden** — back to idle after injection.

This is the only reason the process needs an `NSApplication` run loop instead of a bare `CFRunLoop`.

### `ModelRegistry`

Two sources, merged at call time:

```swift
struct TranscriptionModel: Codable {
    let id: String              // "whisper-large-v3-turbo"
    let displayName: String
    let engine: Engine          // .whisperKit | .parakeet
    let variant: String?        // model folder inside the repo
    let repo: String?           // Hugging Face repo; nil = argmaxinc/whisperkit-coreml
    let language: String?       // pinned decode language, nil = auto-detect
    let sizeMB: Int
    let languages: [String]
    let recommended: Bool
    let builtIn: Bool
}

enum Engine: String, Codable { case whisperKit, parakeet }
```

The built-ins live in source rather than in a bundled `models.json`, so the
executable stays a single file with no resource bundle beside it. User-added
models come from `ModelStore` and shadow a built-in of the same id.

Adding a model = `parrot models add <hf-repo>`. Adding an engine = one new
`Transcriber` conformance + one entry in the `Engine` enum.

### `ModelStore`

`~/Library/Application Support/parrot/models.json` — the models the user added
and the one they picked:

```json
{
  "selected": "whisper-base-pt",
  "models": [
    {
      "id": "whisper-base-pt",
      "displayName": "Whisper Base (Portuguese)",
      "engine": "whisperKit",
      "variant": "whisper-base-pt",
      "repo": "yourname/whisper-base-pt-coreml",
      "language": "pt",
      "sizeMB": 145,
      "languages": ["pt"],
      "recommended": false,
      "builtIn": false
    }
  ]
}
```

Read on every command rather than cached, so a model added in one terminal is
visible to a daemon already running in another. Decoding is tolerant of missing
keys — a store written by an older parrot still loads.

No token is ever written here. Private and gated repos read `HF_TOKEN` from the
environment, which is also where swift-transformers looks.

### `HuggingFaceRepo`

`parrot models add` probes the Hub's tree API before writing anything:
`GET /api/models/<repo>/tree/main?recursive=true`, grouped into variant folders,
keeping the ones that hold `MelSpectrogram.mlmodelc`, `AudioEncoder.mlmodelc`
and `TextDecoder.mlmodelc`.

This is the whole reason the command isn't a one-liner. WhisperKit will happily
download a repo of PyTorch weights and then fail at load time with an opaque
CoreML error; most Whisper fine-tunes on the Hub are exactly that. Probing first
turns a gigabyte-later failure into an immediate message naming the conversion
tool.

### `ModelDownloader`

Wraps `WhisperKit.download` with a stderr progress bar (`\r` overwrites). Weights
land in `~/Library/Application Support/parrot/models/<repo>/<variant>/` — the
`models/<repo>` part is swift-transformers' own layout under the `downloadBase`
we hand it, chosen so the tree reads naturally instead of defaulting to
`~/Documents/huggingface`.

A model is downloaded on first use if it isn't already on disk; `parrot models
download <id>` just does it earlier.

### `ModelSession`

Owns the transcriber the daemon is currently using and swaps it out at runtime
when the user picks a different model from the menu bar. The incoming model is
downloaded and warmed up in the background and only adopted once it loads
cleanly, so a hotkey press mid-switch still transcribes — with the outgoing
model — and a model that fails to load leaves the daemon working. A successful
switch is written back to `ModelStore`.

### `Config`

Plain `Codable` struct. Loaded from (in order): CLI flags > `~/.config/parrot/config.toml` > defaults.

```toml
model = "whisper-large-v3-turbo"
hotkey = "fn"
inject_mode = "paste"   # or "type-unicode"
overlay = true          # show recording pill at bottom of screen
```

CLI flags override the file. No settings UI; you edit the TOML.

Not built yet. Today the only persisted setting is the model choice, which lives
in `models.json` next to the added models — written by `parrot models use` and
by picking a model from the menu bar, overridden for one run by `--model`.

## Permissions

Two prompts on first run, both surfaced via `parrot doctor`:

1. **Microphone** — standard `AVCaptureDevice` request, fires on first audio engine start.
2. **Accessibility** — required for `CGEventTap` (hotkey) and `CGEvent` posting (text injection). User toggles in System Settings → Privacy & Security → Accessibility, granting the *terminal* (or whatever launched parrot) permission, since the binary inherits its parent's TCC identity.

`parrot doctor` checks both and prints actionable next steps if either is missing. Without these, the daemon refuses to start.

### TCC quirk worth knowing

When you launch `parrot` from `Terminal.app`, accessibility permission is granted to *Terminal*, not parrot itself. This means:
- Switching terminals (Terminal → iTerm → Ghostty) requires re-granting permission.
- Running under `launchd` requires granting permission to whatever spawns it.

This is a macOS platform behavior, not a parrot bug. `parrot doctor` will identify the parent process and tell the user which app needs the permission.

## Models — what ships

| Engine | Model | Size | Notes |
|---|---|---|---|
| WhisperKit | `whisper-base.en` | 145 MB | Default. Fast, English only |
| WhisperKit | `whisper-small.en` | 488 MB | English, more accurate |
| WhisperKit | `whisper-large-v3-turbo` | 1.6 GB | Multilingual |
| Parakeet | `parakeet-tdt-0.6b-v3` | ~600 MB | Not shipped yet |

Plus anything the user adds from Hugging Face — see [models.md](models.md).
Models live in `~/Library/Application Support/parrot/models/`. Not bundled —
fetched on first use or via `parrot models download`.

## Data flow, end-to-end

1. User runs `parrot` in a terminal.
2. `ParrotCLI` validates permissions (`parrot doctor` logic), loads config, instantiates modules.
3. Sets `.accessory` activation policy and enters `NSApp.run()`. Status: `listening`. Overlay hidden.
4. User holds Fn.
5. `HotkeyMonitor` fires `.pressed`. `RecordingOverlay` shows. Status: `recording`.
6. `AudioCapture` starts the AVAudioEngine tap. Buffers fill. Overlay animates mic level.
7. User releases Fn.
8. `HotkeyMonitor` fires `.released`. Overlay switches to spinner. Status: `transcribing`.
9. `AudioCapture` stops, hands buffer to active `Transcriber`.
10. `Transcriber` runs CoreML inference. Returns string.
11. `TextInjector` posts the string at the cursor.
12. Overlay hides. Status: `listening`. Loop.
13. User hits `^C`. Process exits cleanly.

End-to-end latency target: <500 ms after hotkey release for utterances under 10 seconds, on Apple Silicon.

## What we are deliberately NOT building

- No streaming partial transcripts in v1. Press, speak, release, get full text.
- No VAD-based hands-free mode. Push-to-talk is more reliable and uses zero idle CPU.
- No history, transcript log, or clipboard manager. Output goes to the cursor and that's it.
- No custom vocabulary, prompts, or post-processing.
- No menubar, no settings window, no preferences panel. The only UI is the recording overlay. Configuration is flags + TOML.

These are deliberate cuts. Each can be revisited if real usage demands it.

## Project layout (planned)

Organized by feature area. These are folders within a single SPM executable target — Swift sees them as one module, but the directory grouping keeps related code together. If a group later earns its keep as a reusable library (e.g. `Transcription` consumed by another tool), it can be promoted to its own SPM target with no rewriting.

```
parrot/
  Package.swift                 # SPM, single executable target
  Sources/parrot/
    main.swift                  # entry point, argument parsing, NSApp.run()
    Config.swift
    Doctor.swift

    Transcription/              # the inference layer
      Transcriber.swift         # protocol
      WhisperKitTranscriber.swift
      ParakeetTranscriber.swift
      ModelSession.swift        # active model, runtime switching

    Models/                     # registry + download pipeline
      ModelRegistry.swift       # built-ins + user-added, merged
      ModelStore.swift          # models.json: added models + selection
      ModelPaths.swift          # support dir, download base, on-disk checks
      ModelDownloader.swift     # WhisperKit.download + progress bar
      HuggingFaceRepo.swift     # Hub tree probe for `models add`
      TranscriptionModel.swift  # Codable types

    Audio/
      AudioCapture.swift        # AVAudioEngine tap + ring buffer

    Input/
      HotkeyMonitor.swift       # CGEventTap
      TextInjector.swift        # CGEvent posting

    UI/
      RecordingOverlay.swift    # borderless NSWindow + SwiftUI pill

  docs/
    architecture.md
    models.md
  README.md
```

Build: `swift build -c release`. Resulting binary at `.build/release/parrot`. Install: copy to `~/.local/bin/` or `/usr/local/bin/`.

### On Swift "modules"

Swift's module unit is the **SPM target** (one target = one module = one `import` namespace). For parrot v1 we use a single executable target with the folder structure above; everything is in the same module so no `import` statements between files. If we ever want enforced boundaries (e.g. `Transcription` and `UI` shouldn't reach into `Audio` internals), we promote folders to separate targets in `Package.swift` — a structural change, not a semantic one.

## Open questions

- **Parakeet via FluidAudio vs. direct CoreML?** FluidAudio is faster to integrate but adds a dependency. Decide once we benchmark both.
- **Hotkey conflicts.** Right-Option is unused on most keyboards but some users remap it. Print a clear error if `CGEventTap` registration fails.
- **First-run UX.** Bundle `whisper-base.en` so `parrot` works out of the box, or always require an explicit download? Probably the latter — keeps the binary small and the model directory clean.
- **Code signing.** A self-built unsigned binary works fine locally but accessibility permission persistence is more reliable for signed binaries. Decide if we sign for personal distribution.
