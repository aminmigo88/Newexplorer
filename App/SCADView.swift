import SwiftUI
import UIKit

struct SCADPagePayload {
    let fileURL: URL
    let sourceFolder: URL?
    let editableTarget: (url: URL, keep: AnyObject?)?
    let document: PlainTextDocument
    let parameters: [SCADParameter]
    let initialOutput: SCADRenderOutput?
    let initialError: String?
    let onRecordModified: @MainActor () -> Void
}

final class SCADViewController: UIViewController {
    private let fileURL: URL
    private let sourceFolder: URL?
    private let editableTarget: (url: URL, keep: AnyObject?)?
    private let onRecordModified: @MainActor () -> Void

    private var document: PlainTextDocument
    private var parameters: [SCADParameter]
    private var overrides: [String: SCADValue] = [:]
    private var currentOutput: SCADRenderOutput?
    private var currentError: String?

    private let topBar = UIView()
    private let paramsButton = UIButton(type: .system)
    private let exportButton = UIButton(type: .system)
    private let consoleButton = UIButton(type: .system)
    private let modeSwitch = UISegmentedControl(items: ["3D", "Code"])
    private let contentHost = UIView()
    private let banner = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let bannerLabel = UILabel()
    private let bannerShareButton = UIButton(type: .system)
    private var lastExportedURL: URL?
    private var tempExportFolder: URL?

    private var activeChild: UIViewController?
    private var workTask: Task<Void, Never>?
    private var activeCancellation: CADCancellation?
    private var isBusy = false

    init(payload: SCADPagePayload) {
        self.fileURL = payload.fileURL
        self.sourceFolder = payload.sourceFolder
        self.editableTarget = payload.editableTarget
        self.document = payload.document
        self.parameters = payload.parameters
        self.currentOutput = payload.initialOutput
        self.currentError = payload.initialError
        self.onRecordModified = payload.onRecordModified
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        activeCancellation?.cancel()
        workTask?.cancel()
        if let folder = tempExportFolder {
            Files.releaseWorkspace(folder)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = .secondarySystemBackground
        let divider = UIView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.backgroundColor = .separator
        topBar.addSubview(divider)

        var paramCfg = UIButton.Configuration.gray()
        paramCfg.cornerStyle = .capsule
        paramCfg.buttonSize = .small
        paramCfg.image = UIImage(systemName: "slider.horizontal.3")
        paramCfg.imagePadding = 5
        paramCfg.title = "Parameters"
        paramsButton.configuration = paramCfg
        paramsButton.translatesAutoresizingMaskIntoConstraints = false
        paramsButton.accessibilityIdentifier = "scad-parameters"
        paramsButton.addTarget(self, action: #selector(openParameters), for: .touchUpInside)
        topBar.addSubview(paramsButton)

        var exportCfg = UIButton.Configuration.gray()
        exportCfg.cornerStyle = .capsule
        exportCfg.buttonSize = .small
        exportCfg.image = UIImage(systemName: "square.and.arrow.down")
        exportCfg.imagePadding = 5
        exportCfg.title = "Export"
        exportButton.configuration = exportCfg
        exportButton.showsMenuAsPrimaryAction = true
        exportButton.translatesAutoresizingMaskIntoConstraints = false
        exportButton.accessibilityIdentifier = "scad-export"
        topBar.addSubview(exportButton)

        var consoleCfg = UIButton.Configuration.gray()
        consoleCfg.cornerStyle = .capsule
        consoleCfg.buttonSize = .small
        consoleCfg.image = UIImage(systemName: "terminal")
        consoleButton.configuration = consoleCfg
        consoleButton.translatesAutoresizingMaskIntoConstraints = false
        consoleButton.accessibilityLabel = "OpenSCAD console"
        consoleButton.accessibilityIdentifier = "scad-console"
        consoleButton.addTarget(self, action: #selector(openConsole), for: .touchUpInside)
        topBar.addSubview(consoleButton)

        modeSwitch.selectedSegmentIndex = 0
        modeSwitch.translatesAutoresizingMaskIntoConstraints = false
        modeSwitch.accessibilityIdentifier = "scad-mode"
        modeSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        topBar.addSubview(modeSwitch)

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentHost)
        view.addSubview(topBar)

        setupBanner()

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            divider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1.0 / max(traitCollection.displayScale, 1)),

            paramsButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            paramsButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            exportButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            consoleButton.leadingAnchor.constraint(equalTo: exportButton.trailingAnchor, constant: 6),
            consoleButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            consoleButton.trailingAnchor.constraint(lessThanOrEqualTo: modeSwitch.leadingAnchor, constant: -8),

            modeSwitch.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            modeSwitch.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            contentHost.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        exportLeadingToParams = exportButton.leadingAnchor.constraint(equalTo: paramsButton.trailingAnchor, constant: 8)
        exportLeadingToEdge = exportButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12)
        updateExportConstraint()
        refreshToolbar()
        refreshContent()
    }

    private var exportLeadingToParams: NSLayoutConstraint?
    private var exportLeadingToEdge: NSLayoutConstraint?

    private func updateExportConstraint() {
        exportLeadingToParams?.isActive = false
        exportLeadingToEdge?.isActive = false
        if parameters.isEmpty {
            paramsButton.isHidden = true
            exportLeadingToEdge?.isActive = true
        } else {
            paramsButton.isHidden = false
            exportLeadingToParams?.isActive = true
        }
    }

    private func setupBanner() {
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.layer.cornerRadius = 12
        banner.clipsToBounds = true
        banner.isHidden = true

        bannerLabel.font = .preferredFont(forTextStyle: .footnote)
        bannerLabel.textColor = .label
        bannerLabel.numberOfLines = 2

        var shareCfg = UIButton.Configuration.tinted()
        shareCfg.buttonSize = .mini
        shareCfg.cornerStyle = .capsule
        shareCfg.title = "Share"
        shareCfg.image = UIImage(systemName: "square.and.arrow.up")
        shareCfg.imagePadding = 4
        bannerShareButton.configuration = shareCfg
        bannerShareButton.addTarget(self, action: #selector(shareLastExport), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [bannerLabel, bannerShareButton])
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        banner.contentView.addSubview(stack)
        view.addSubview(banner)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: banner.contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: banner.contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: banner.contentView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: banner.contentView.trailingAnchor, constant: -12),

            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            banner.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            banner.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        page?.lockPaging(false)
    }

    private var page: PageController? {
        var node: UIViewController? = parent
        while let current = node {
            if let found = current as? PageController { return found }
            node = current.parent
        }
        return nil
    }

    private func refreshToolbar() {
        let activeOverrides = parameters.filter { param in
            guard let v = overrides[param.name] else { return false }
            return v != param.defaultValue
        }.count
        if var cfg = paramsButton.configuration {
            cfg.title = activeOverrides > 0 ? "Parameters (\(activeOverrides))" : "Parameters"
            paramsButton.configuration = cfg
        }
        paramsButton.isEnabled = !isBusy

        if var cfg = exportButton.configuration {
            cfg.showsActivityIndicator = isBusy
            exportButton.configuration = cfg
        }
        exportButton.isEnabled = !isBusy && currentOutput != nil
        exportButton.menu = UIMenu(title: "Export 3D Model", children: SCADExportFormat.allCases.map { format in
            UIAction(title: format.menuTitle, image: UIImage(systemName: format == .stl ? "cube" : "cube.transparent")) { [weak self] _ in
                self?.exportModel(format)
            }
        })

        let consoleLines = currentOutput?.console ?? []
        consoleButton.isHidden = consoleLines.isEmpty
        if var cfg = consoleButton.configuration {
            cfg.title = consoleLines.isEmpty ? nil : "\(consoleLines.count)"
            cfg.imagePadding = 4
            consoleButton.configuration = cfg
        }
    }

    @objc private func openConsole() {
        let lines = currentOutput?.console ?? []
        let sheet = UIHostingController(rootView: SCADConsoleSheet(lines: lines))
        if let detents = sheet.sheetPresentationController {
            detents.detents = [.medium(), .large()]
            detents.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
    }

    @objc private func modeChanged() {
        banner.isHidden = true
        refreshContent()
    }

    private func refreshContent() {
        if let activeChild {
            activeChild.willMove(toParent: nil)
            activeChild.view.removeFromSuperview()
            activeChild.removeFromParent()
            self.activeChild = nil
        }

        if modeSwitch.selectedSegmentIndex == 1 {
            page?.lockPaging(false)
            let codeVC = TextPreviewController(document: document, monospaced: true, filename: fileURL.lastPathComponent)
            installChild(codeVC)
            return
        }

        if let output = currentOutput {
            let modelVC = Model3DViewController(content: .mesh(output.model), folder: sourceFolder)
            installChild(modelVC)
            page?.lockPaging(true)
        } else {
            page?.lockPaging(false)
            let errVC = makeErrorController(message: currentError ?? "This OpenSCAD file produced no shapes.")
            installChild(errVC)
        }
    }

    private func installChild(_ child: UIViewController) {
        addChild(child)
        child.view.frame = contentHost.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentHost.addSubview(child.view)
        child.didMove(toParent: self)
        activeChild = child
    }

    private func makeErrorController(message: String) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .callout)

        var btnCfg = UIButton.Configuration.tinted()
        btnCfg.cornerStyle = .capsule
        btnCfg.title = "View OpenSCAD Code"
        let button = UIButton(configuration: btnCfg, primaryAction: UIAction { [weak self] _ in
            self?.modeSwitch.selectedSegmentIndex = 1
            self?.modeChanged()
        })

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 14
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        vc.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: vc.view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: vc.view.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: vc.view.trailingAnchor, constant: -28)
        ])
        return vc
    }

    @objc private func openParameters() {
        guard !parameters.isEmpty else { return }
        let canSave = editableTarget != nil
        let presetsURL = editableTarget.map { SCADPresetStore.presetsURL(for: $0.url) }
            ?? sourceFolder.map { $0.appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent + ".json") }
        let sheetView = SCADParametersSheet(
            parameters: parameters,
            initialOverrides: overrides,
            canSaveToFile: canSave,
            presetsURL: presetsURL,
            presetsKeep: editableTarget?.keep,
            onApply: { [weak self] newOverrides, saveToFile in
                self?.applyParameters(newOverrides, saveToFile: saveToFile)
            }
        )
        let host = UIHostingController(rootView: sheetView)
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private func applyParameters(_ newOverrides: [String: SCADValue], saveToFile: Bool) {
        activeCancellation?.cancel()
        workTask?.cancel()
        isBusy = true
        banner.isHidden = true
        refreshToolbar()

        let currentDoc = document
        let currentParams = parameters
        let folder = sourceFolder
        let target = editableTarget
        let cancel = try? CADCancellation()
        activeCancellation = cancel

        workTask = Task { [weak self] in
            let updatedDoc: PlainTextDocument
            let effectiveOverrides: [String: SCADValue]
            if saveToFile, let target {
                let rewritten = SCADDocument.rewriteSource(currentDoc.text, parameters: currentParams, overrides: newOverrides)
                do {
                    updatedDoc = try await Task.detached(priority: .userInitiated) {
                        try withExtendedLifetime(target.keep) {
                            try PlainTextFile.save(rewritten, to: target.url, document: currentDoc)
                        }
                    }.value
                } catch is CancellationError {
                    guard let self else { return }
                    self.isBusy = false
                    self.refreshToolbar()
                    return
                } catch {
                    // Preserve the existing rendered model if saving failed (for example on an external-change conflict).
                    guard let self else { return }
                    self.isBusy = false
                    self.refreshToolbar()
                    self.showBanner(error.localizedDescription, shareURL: nil)
                    return
                }
                guard let self, !Task.isCancelled else { return }
                // Commit the saved file version immediately so a later evaluation error never leaves a stale TextFileVersion.
                self.document = updatedDoc
                self.parameters = SCADDocument.parseParameters(in: updatedDoc.text)
                self.overrides = [:]
                self.onRecordModified()
                self.updateExportConstraint()
                effectiveOverrides = [:]
            } else {
                updatedDoc = currentDoc
                effectiveOverrides = newOverrides
            }

            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try SCADDocument.evaluate(source: updatedDoc.text, folder: folder,
                                              overrides: effectiveOverrides, cancellation: cancel)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.document = updatedDoc
                if saveToFile {
                    self.parameters = output.parameters
                    self.overrides = [:]
                } else {
                    self.overrides = newOverrides
                }
                self.currentOutput = output
                self.currentError = nil
                self.isBusy = false
                self.updateExportConstraint()
                self.refreshToolbar()
                self.modeSwitch.selectedSegmentIndex = 0
                self.refreshContent()
                if saveToFile {
                    self.showBanner("Saved updated parameters to \(self.fileURL.lastPathComponent)", shareURL: nil)
                }
            } catch is CancellationError {
                guard let self else { return }
                self.isBusy = false
                self.refreshToolbar()
            } catch {
                guard let self else { return }
                self.currentOutput = nil
                self.currentError = error.localizedDescription
                self.isBusy = false
                self.refreshToolbar()
                self.refreshContent()
            }
        }
    }

    private func exportModel(_ format: SCADExportFormat) {
        guard let output = currentOutput, !isBusy else { return }
        activeCancellation?.cancel()
        workTask?.cancel()
        isBusy = true
        banner.isHidden = true
        refreshToolbar()

        let target = editableTarget
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let cancel = try? CADCancellation()
        activeCancellation = cancel

        workTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let target {
                    let savedURL = try await Task.detached(priority: .userInitiated) {
                        try SCADDocument.exportBeside(sourceURL: target.url, keep: target.keep,
                                                      output: output, format: format, cancellation: cancel)
                    }.value
                    guard !Task.isCancelled else { return }
                    self.isBusy = false
                    self.refreshToolbar()
                    self.onRecordModified()
                    self.showBanner("Exported \(savedURL.lastPathComponent)", shareURL: savedURL)
                } else {
                    let scratch: URL
                    if let existing = self.tempExportFolder {
                        scratch = existing
                    } else {
                        let made = try Files.workspace()
                        Files.protectWorkspace(made)
                        self.tempExportFolder = made
                        scratch = made
                    }
                    let tempURL = scratch.appendingPathComponent("\(stem).\(format.fileExtension)")
                    try? Files.fm.removeItem(at: tempURL)
                    try await Task.detached(priority: .userInitiated) {
                        try SCADDocument.export(output, format: format, to: tempURL, cancellation: cancel)
                    }.value
                    guard !Task.isCancelled else { return }
                    self.isBusy = false
                    self.refreshToolbar()
                    self.presentShareSheet(for: tempURL)
                }
            } catch is CancellationError {
                self.isBusy = false
                self.refreshToolbar()
            } catch {
                self.isBusy = false
                self.refreshToolbar()
                self.showBanner(error.localizedDescription, shareURL: nil)
            }
        }
    }

    private func showBanner(_ message: String, shareURL: URL?) {
        lastExportedURL = shareURL
        bannerLabel.text = message
        bannerShareButton.isHidden = (shareURL == nil)
        banner.isHidden = false
    }

    @objc private func shareLastExport() {
        guard let url = lastExportedURL else { return }
        presentShareSheet(for: url)
    }

    private func presentShareSheet(for url: URL) {
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = exportButton
            pop.sourceRect = exportButton.bounds
        }
        present(activity, animated: true)
    }
}

// MARK: - OpenSCAD Echo Console Sheet

struct SCADConsoleSheet: View {
    let lines: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if lines.isEmpty {
                    Text("No console output.")
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    List(Array(lines.enumerated()), id: \.offset) { idx, line in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(idx + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(minWidth: 22, alignment: .trailing)
                            Text(line)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Console (\(lines.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if !lines.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(copied ? "Copied" : "Copy All") {
                            UIPasteboard.general.string = lines.joined(separator: "\n")
                            copied = true
                        }
                    }
                }
            }
        }
    }
}

// MARK: - SwiftUI Customizer Sheet

struct SCADParametersSheet: View {
    let parameters: [SCADParameter]
    let canSaveToFile: Bool
    let presetsURL: URL?
    let presetsKeep: AnyObject?
    let onApply: ([String: SCADValue], Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: SCADValue]
    @State private var presets: [String: [String: SCADValue]] = [:]
    @State private var activePresetName: String?
    @State private var savingPreset = false
    @State private var newPresetName = ""
    @State private var presetError: String?

    init(parameters: [SCADParameter],
         initialOverrides: [String: SCADValue],
         canSaveToFile: Bool,
         presetsURL: URL? = nil,
         presetsKeep: AnyObject? = nil,
         onApply: @escaping ([String: SCADValue], Bool) -> Void) {
        self.parameters = parameters
        self.canSaveToFile = canSaveToFile
        self.presetsURL = presetsURL
        self.presetsKeep = presetsKeep
        self.onApply = onApply
        var seeded: [String: SCADValue] = [:]
        for p in parameters {
            seeded[p.name] = initialOverrides[p.name] ?? p.defaultValue
        }
        _values = State(initialValue: seeded)
    }

    private var groups: [(String, [SCADParameter])] {
        var order: [String] = []
        var bucket: [String: [SCADParameter]] = [:]
        for p in parameters {
            if bucket[p.group] == nil { order.append(p.group) }
            bucket[p.group, default: []].append(p)
        }
        return order.map { ($0, bucket[$0] ?? []) }
    }

    private var activeOverrides: [String: SCADValue] {
        var out: [String: SCADValue] = [:]
        for p in parameters {
            if let v = values[p.name], v != p.defaultValue {
                out[p.name] = v
            }
        }
        return out
    }

    private var sortedPresetNames: [String] {
        presets.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            Form {
                if presetsURL != nil || !presets.isEmpty {
                    Section("Presets") {
                        if !sortedPresetNames.isEmpty {
                            Menu {
                                ForEach(sortedPresetNames, id: \.self) { name in
                                    Button(name) { loadPreset(name) }
                                }
                            } label: {
                                LabeledContent("Load preset") {
                                    Text(activePresetName ?? "Choose…")
                                        .foregroundStyle(activePresetName == nil ? .secondary : .primary)
                                }
                            }
                        }
                        if canSaveToFile, presetsURL != nil {
                            Button("Save Current as Preset…", systemImage: "bookmark.fill") {
                                newPresetName = activePresetName ?? ""
                                savingPreset = true
                            }
                            if !sortedPresetNames.isEmpty {
                                Menu {
                                    ForEach(sortedPresetNames, id: \.self) { name in
                                        Button(name, role: .destructive) { deletePreset(name) }
                                    }
                                } label: {
                                    Label("Delete Preset", systemImage: "trash")
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
                ForEach(groups, id: \.0) { groupName, items in
                    Section(groupName) {
                        ForEach(items) { param in
                            parameterRow(param)
                        }
                    }
                }
                if canSaveToFile {
                    Section {
                        Button {
                            let ov = activeOverrides
                            dismiss()
                            onApply(ov, true)
                        } label: {
                            Label("Save Parameter Values to .scad File", systemImage: "square.and.arrow.down.on.square")
                        }
                        .disabled(activeOverrides.isEmpty)
                    } footer: {
                        Text("Updates the top-level defaults in this .scad file while preserving comments and modules.")
                    }
                }
            }
            .navigationTitle("Parameters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Reset Defaults") {
                        for p in parameters { values[p.name] = p.defaultValue }
                        activePresetName = nil
                    }
                    .disabled(activeOverrides.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        let ov = activeOverrides
                        dismiss()
                        onApply(ov, false)
                    }
                    .bold()
                }
            }
            .alert("Save Preset", isPresented: $savingPreset) {
                TextField("Preset name", text: $newPresetName)
                Button("Save") { savePreset(named: newPresetName) }
                    .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saved in standard OpenSCAD Customizer JSON format next to the .scad file.")
            }
            .alert("Presets", isPresented: Binding(get: { presetError != nil }, set: { if !$0 { presetError = nil } })) {
                Button("OK") { presetError = nil }
            } message: { Text(presetError ?? "") }
            .task { loadPresetsFromDisk() }
        }
    }

    private func loadPresetsFromDisk() {
        guard let url = presetsURL else { return }
        let keep = presetsKeep
        if let loaded = try? withExtendedLifetime(keep, { try SCADPresetStore.load(from: url) }) {
            presets = loaded
        }
    }

    private func loadPreset(_ name: String) {
        guard let preset = presets[name] else { return }
        for p in parameters {
            if let raw = preset[p.name] {
                values[p.name] = SCADPresetStore.coerce(raw, for: p)
            } else {
                values[p.name] = p.defaultValue
            }
        }
        activePresetName = name
    }

    private func savePreset(named raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let url = presetsURL else { return }
        var snapshot: [String: SCADValue] = [:]
        for p in parameters {
            snapshot[p.name] = values[p.name] ?? p.defaultValue
        }
        var updated = presets
        updated[name] = snapshot
        do {
            try withExtendedLifetime(presetsKeep) { try SCADPresetStore.save(updated, to: url) }
            presets = updated
            activePresetName = name
        } catch {
            presetError = error.localizedDescription
        }
    }

    private func deletePreset(_ name: String) {
        guard let url = presetsURL else { return }
        var updated = presets
        updated.removeValue(forKey: name)
        do {
            try withExtendedLifetime(presetsKeep) { try SCADPresetStore.save(updated, to: url) }
            presets = updated
            if activePresetName == name { activePresetName = nil }
        } catch {
            presetError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func parameterRow(_ param: SCADParameter) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch param.control {
            case .toggle:
                Toggle(param.name, isOn: Binding(
                    get: { values[param.name]?.isTruthy ?? false },
                    set: { values[param.name] = .bool($0) }
                ))
            case let .slider(lo, step, hi):
                HStack {
                    Text(param.name).font(.body.monospaced())
                    Spacer()
                    TextField("", value: Binding(
                        get: { values[param.name]?.numberValue ?? param.defaultValue.numberValue ?? lo },
                        set: { values[param.name] = .number($0) }
                    ), format: .number)
                    .keyboardType(lo < 0 ? .numbersAndPunctuation : .decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 84)
                    .textFieldStyle(.roundedBorder)
                }
                Slider(
                    value: Binding(
                        get: { min(max(values[param.name]?.numberValue ?? lo, lo), hi) },
                        set: { values[param.name] = .number($0) }
                    ),
                    in: lo...hi,
                    step: step
                )
            case let .options(opts):
                Picker(param.name, selection: Binding(
                    get: { values[param.name]?.stringDisplay ?? param.defaultValue.stringDisplay },
                    set: { chosen in
                        if let match = opts.first(where: { $0.value.stringDisplay == chosen }) {
                            values[param.name] = match.value
                        }
                    }
                )) {
                    ForEach(opts, id: \.value.stringDisplay) { opt in
                        Text(opt.label).tag(opt.value.stringDisplay)
                    }
                }
            case .number:
                HStack {
                    Text(param.name).font(.body.monospaced())
                    Spacer()
                    TextField("Value", value: Binding(
                        get: { values[param.name]?.numberValue ?? 0 },
                        set: { values[param.name] = .number($0) }
                    ), format: .number)
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 110)
                    .textFieldStyle(.roundedBorder)
                }
            case .text:
                HStack {
                    Text(param.name).font(.body.monospaced())
                    Spacer()
                    TextField("Text", text: Binding(
                        get: {
                            if case let .string(s)? = values[param.name] { return s }
                            return values[param.name]?.stringDisplay ?? ""
                        },
                        set: { values[param.name] = .string($0) }
                    ))
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                }
            case let .vector(count):
                Text(param.name).font(.body.monospaced())
                HStack(spacing: 8) {
                    ForEach(0..<count, id: \.self) { idx in
                        TextField(["X", "Y", "Z", "W"][min(idx, 3)], value: Binding(
                            get: {
                                if case let .list(arr)? = values[param.name], arr.indices.contains(idx) {
                                    return arr[idx].numberValue ?? 0
                                }
                                return 0
                            },
                            set: { newComp in
                                var arr: [SCADValue]
                                if case let .list(existing)? = values[param.name] { arr = existing }
                                else { arr = Array(repeating: .number(0), count: count) }
                                while arr.count <= idx { arr.append(.number(0)) }
                                arr[idx] = .number(newComp)
                                values[param.name] = .list(arr)
                            }
                        ), format: .number)
                        .keyboardType(.numbersAndPunctuation)
                        .textFieldStyle(.roundedBorder)
                    }
                }
            }
            if let caption = param.caption, !caption.isEmpty {
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
