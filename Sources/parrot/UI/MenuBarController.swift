import AppKit

/// Status bar item in the top-right of the menu bar. Shows recording state at
/// a glance and provides the only persistent control surface for the daemon
/// (since we run as `.accessory` — no dock icon, no main window).
@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let modelLabel: NSMenuItem
    private let stateLabel: NSMenuItem
    private let modelMenu = NSMenu()
    private var models: [TranscriptionModel]
    private var currentModelID: String
    private var loadingModelID: String?

    /// Called when the user picks a different model from the submenu.
    var onSelectModel: ((TranscriptionModel) -> Void)?

    init(models: [TranscriptionModel], currentModelID: String) {
        self.models = models
        self.currentModelID = currentModelID
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.stateLabel = NSMenuItem(title: "idle · hold fn to dictate", action: nil, keyEquivalent: "")
        self.modelLabel = NSMenuItem(title: "model: \(currentModelID)", action: nil, keyEquivalent: "")
        super.init()

        let menu = NSMenu()
        menu.autoenablesItems = false

        stateLabel.isEnabled = false
        menu.addItem(stateLabel)

        // The submenu is rebuilt on open, so a model added from another
        // terminal shows up without restarting the daemon.
        modelMenu.delegate = self
        modelLabel.submenu = modelMenu
        menu.addItem(modelLabel)

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit parrot",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        configureButton()
        rebuildModelMenu()
    }

    func setRecording(_ recording: Bool) {
        stateLabel.title = recording ? "● recording" : "idle · hold fn to dictate"
    }

    func setTranscribing() {
        stateLabel.title = "transcribing…"
    }

    /// Reflects a model switch driven from anywhere — the submenu, or a future
    /// caller — including the intermediate download/load state.
    func apply(_ state: ModelSession.State) {
        switch state {
        case .ready(let model):
            currentModelID = model.id
            loadingModelID = nil
            modelLabel.title = "model: \(model.id)"
        case .loading(let model):
            loadingModelID = model.id
            modelLabel.title = "model: \(model.id) — loading…"
        case .failed(let model, _):
            loadingModelID = nil
            modelLabel.title = "model: \(model.id) failed to load"
        }
        rebuildModelMenu()
    }

    /// Rebuilt rather than mutated: the model list can grow while the daemon
    /// runs (`parrot models add` in another terminal writes the same store).
    func reloadModels(_ models: [TranscriptionModel]) {
        self.models = models
        rebuildModelMenu()
    }

    private func rebuildModelMenu() {
        modelMenu.removeAllItems()
        modelMenu.autoenablesItems = false

        for model in models {
            let item = NSMenuItem(
                title: menuTitle(for: model),
                action: #selector(modelClicked(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = model.id
            item.state = model.id == currentModelID ? .on : .off
            // Nothing to switch to while a switch is already running.
            item.isEnabled = loadingModelID == nil
            modelMenu.addItem(item)
        }
    }

    private func menuTitle(for model: TranscriptionModel) -> String {
        var title = model.displayName
        if model.id == loadingModelID {
            title += " — loading…"
        } else if !ModelPaths.isDownloaded(model) {
            title += " — not downloaded (\(model.sizeMB) MB)"
        }
        return title
    }

    @objc private func modelClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let model = models.first(where: { $0.id == id })
        else { return }
        onSelectModel?(model)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        let image = Self.birdImage()
        image?.isTemplate = true
        button.image = image
    }

    // Inlined Lucide bird SVG. Keeping it in source means the executable has
    // no separate resource bundle to install alongside it — true single-binary.
    private static let birdSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
    stroke-linecap="round" stroke-linejoin="round">\
    <path d="M16 7h.01"/>\
    <path d="M3.4 18H12a8 8 0 0 0 8-8V7a4 4 0 0 0-7.28-2.3L2 20"/>\
    <path d="m20 7 2 .5-2 .5"/>\
    <path d="M10 18v3"/>\
    <path d="M14 17.75V21"/>\
    <path d="M7 18a6 6 0 0 0 3.84-10.61"/>\
    </svg>
    """

    private static func birdImage() -> NSImage? {
        guard let data = birdSVG.data(using: .utf8),
              let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }
}

extension MenuBarController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === modelMenu else { return }
        reloadModels(ModelRegistry.all)
    }
}
