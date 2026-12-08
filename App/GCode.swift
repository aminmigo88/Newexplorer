import UIKit
import Foundation

struct GCodeSegment {
    let x1: Float
    let y1: Float
    let x2: Float
    let y2: Float
    let isExtrusion: Bool
}

struct GCodeLayer {
    let index: Int
    let z: Float
    var segments: [GCodeSegment]
}

struct GCodeSummary: Equatable {
    var slicer: String?
    var estimatedTime: String?
    var filamentMeters: Double?
    var filamentGrams: Double?
    var layerHeight: Double?
    var nozzleTemp: Int?
    var bedTemp: Int?
    var layerCount: Int = 0
    var minX: Float = .infinity
    var maxX: Float = -.infinity
    var minY: Float = .infinity
    var maxY: Float = -.infinity
    var minZ: Float = .infinity
    var maxZ: Float = -.infinity
    var truncated: Bool = false

    var hasBounds: Bool { minX <= maxX && minY <= maxY }
    var sizeText: String? {
        guard hasBounds else { return nil }
        let dx = max(0, maxX - minX)
        let dy = max(0, maxY - minY)
        let dz = (minZ <= maxZ) ? max(0, maxZ - minZ) : 0
        if dz > 0.001 {
            return String(format: "%.1f × %.1f × %.1f mm", dx, dy, dz)
        }
        return String(format: "%.1f × %.1f mm", dx, dy)
    }
}

struct GCodeModel {
    let summary: GCodeSummary
    let layers: [GCodeLayer]
}

enum GCodeDocument {
    static let extensions: Set<String> = ["gcode", "gco", "g", "nc", "cnc", "tap", "mpf"]
    // Enough for a whole multi-hour print (about 40 MB of memory); later moves are left out of the preview.
    static let maxSegments = 2_000_000

    static func handles(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func parse(_ text: String) -> GCodeModel {
        var parser = GCodeParser()
        text.enumerateLines { rawLine, _ in
            parser.consume(rawLine[...])
        }
        return parser.finish()
    }

    fileprivate static func param(_ letter: Character, in tokens: [Substring]) -> Double? {
        for token in tokens.dropFirst() {
            guard let first = token.first, first == letter || first.uppercased() == String(letter) else { continue }
            if let value = Double(token.dropFirst()) { return value }
        }
        return nil
    }

    fileprivate static func parseComment(_ line: String, into summary: inout GCodeSummary) {
        let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
        let lower = body.lowercased()
        if summary.slicer == nil {
            if lower.contains("orcaslicer") { summary.slicer = "OrcaSlicer" }
            else if lower.contains("bambu studio") || lower.contains("bambustudio") { summary.slicer = "Bambu Studio" }
            else if lower.contains("prusaslicer") { summary.slicer = "PrusaSlicer" }
            else if lower.contains("superslicer") { summary.slicer = "SuperSlicer" }
            else if lower.contains("cura_steamengine") || lower.contains("generated with cura") { summary.slicer = "Cura" }
        }
        if lower.hasPrefix("time:") {
            if let secs = Double(body.dropFirst(5).trimmingCharacters(in: .whitespaces)), secs > 0 {
                summary.estimatedTime = formatDuration(secs)
            }
        } else if lower.hasPrefix("estimated printing time") || lower.hasPrefix("total estimated time") {
            if let eq = body.firstIndex(of: "=") ?? body.firstIndex(of: ":") {
                let value = body[body.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { summary.estimatedTime = value }
            }
        } else if let r = lower.range(of: "total estimated time") {
            // Bambu Studio and OrcaSlicer: "; model printing time: 1h 2m; total estimated time: 1h 8m 15s"
            let rest = lower[r.upperBound...].drop(while: { $0 == " " || $0 == ":" || $0 == "=" })
            let value = rest.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { summary.estimatedTime = value }
        } else if lower.hasPrefix("filament used [mm]") || lower.hasPrefix("total filament length [mm]") {
            if let val = trailingNumber(body) { summary.filamentMeters = val / 1000.0 }
        } else if lower.hasPrefix("filament used [g]") || lower.hasPrefix("total filament used [g]")
                    || lower.hasPrefix("total filament weight [g]") {
            if let val = trailingNumber(body) { summary.filamentGrams = val }
        } else if lower.hasPrefix("filament used:") {
            let value = body.dropFirst("filament used:".count).trimmingCharacters(in: .whitespaces)
            if value.hasSuffix("m"), let num = Double(value.dropLast().trimmingCharacters(in: .whitespaces)) {
                summary.filamentMeters = num
            }
        } else if lower.hasPrefix("layer_height") || lower.hasPrefix("layer height:") {
            if let val = trailingNumber(body), val > 0, val < 5 { summary.layerHeight = val }
        } else if lower.hasPrefix("layer_count:") || lower.hasPrefix("total layers count") || lower.hasPrefix("total layer number") {
            if let val = trailingNumber(body), val > 0 { summary.layerCount = max(summary.layerCount, Int(val.rounded())) }
        }
    }

    private static func trailingNumber(_ text: String) -> Double? {
        guard let sep = text.lastIndex(where: { $0 == "=" || $0 == ":" }) else { return nil }
        let part = text[text.index(after: sep)...].trimmingCharacters(in: .whitespaces)
        let prefix = part.prefix(while: { $0.isNumber || $0 == "." || $0 == "-" })
        return Double(prefix)
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }
}

/// Reads G-code one line at a time, so a big file can be fed in pieces without holding all of its text.
struct GCodeParser {
    private var summary = GCodeSummary()
    private var layers: [GCodeLayer] = []
    private var currentSegments: [GCodeSegment] = []
    private var totalSegments = 0
    private var absXYZ = true
    private var absE = true
    private var scale: Double = 1.0 // mm; G20 sets 25.4
    private var x: Double = 0, y: Double = 0, z: Double = 0, e: Double = 0
    private var currentLayerZ: Float = 0
    private var hasLayerExtrusion = false
    private var lastZ: Double = 0

    private mutating func flushLayerIfNeeded(nextZ: Float) {
        if !currentSegments.isEmpty && hasLayerExtrusion {
            layers.append(GCodeLayer(index: layers.count + 1, z: currentLayerZ, segments: currentSegments))
            currentSegments = []
            hasLayerExtrusion = false
        }
        currentLayerZ = nextZ
    }

    /// Text made of whole lines (UTF-8), as read from a file in pieces.
    mutating func consume(lines bytes: Data) {
        let text = String(decoding: bytes, as: UTF8.self)
        for line in text.split(whereSeparator: { $0.isNewline }) {
            consume(line)
        }
    }

    mutating func consume(_ rawLine: Substring) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }

        // Parse slicer metadata comments.
        if line.hasPrefix(";") {
            GCodeDocument.parseComment(line, into: &summary)
            let upper = line.uppercased()
            if upper.hasPrefix(";LAYER:") || upper.hasPrefix(";LAYER_CHANGE") || upper.hasPrefix("; CHANGE_LAYER") {
                flushLayerIfNeeded(nextZ: Float(z))
            }
            return
        }

        // Strip inline comments (`;` or `( ... )`).
        var code = line
        if let semi = code.firstIndex(of: ";") {
            let comment = String(code[semi...])
            GCodeDocument.parseComment(comment, into: &summary)
            code = String(code[..<semi])
        }
        if let paren = code.firstIndex(of: "(") {
            code = String(code[..<paren])
        }
        let tokens = code.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = tokens.first else { return }
        let cmd = first.uppercased()

        switch cmd {
        case "G20": scale = 25.4
        case "G21": scale = 1.0
        case "G90": absXYZ = true
        case "G91": absXYZ = false
        case "M82": absE = true
        case "M83": absE = false
        case "M104", "M109":
            if summary.nozzleTemp == nil, let s = GCodeDocument.param("S", in: tokens), s > 50 {
                summary.nozzleTemp = Int(s.rounded())
            }
        case "M140", "M190":
            if summary.bedTemp == nil, let s = GCodeDocument.param("S", in: tokens), s > 10 {
                summary.bedTemp = Int(s.rounded())
            }
        case "G92":
            if let nx = GCodeDocument.param("X", in: tokens) { x = nx * scale }
            if let ny = GCodeDocument.param("Y", in: tokens) { y = ny * scale }
            if let nz = GCodeDocument.param("Z", in: tokens) { z = nz * scale }
            if let ne = GCodeDocument.param("E", in: tokens) { e = ne }
        case "G0", "G00", "G1", "G01":
            let oldX = x, oldY = y, oldZ = z, oldE = e
            if let nx = GCodeDocument.param("X", in: tokens) { x = absXYZ ? nx * scale : x + nx * scale }
            if let ny = GCodeDocument.param("Y", in: tokens) { y = absXYZ ? ny * scale : y + ny * scale }
            if let nz = GCodeDocument.param("Z", in: tokens) { z = absXYZ ? nz * scale : z + nz * scale }
            var deltaE: Double = 0
            if let ne = GCodeDocument.param("E", in: tokens) {
                if absE {
                    deltaE = ne - oldE
                    e = ne
                } else {
                    deltaE = ne
                    e += ne
                }
            }
            let isExtrusion = (cmd == "G1" || cmd == "G01") && deltaE > 1e-6 && (abs(x - oldX) > 1e-5 || abs(y - oldY) > 1e-5)
            if isExtrusion {
                if z > lastZ + 0.001 && hasLayerExtrusion {
                    flushLayerIfNeeded(nextZ: Float(z))
                } else if !hasLayerExtrusion {
                    currentLayerZ = Float(z)
                }
                lastZ = z
                hasLayerExtrusion = true
                summary.minX = min(summary.minX, Float(min(oldX, x)))
                summary.maxX = max(summary.maxX, Float(max(oldX, x)))
                summary.minY = min(summary.minY, Float(min(oldY, y)))
                summary.maxY = max(summary.maxY, Float(max(oldY, y)))
                summary.minZ = min(summary.minZ, Float(min(oldZ, z)))
                summary.maxZ = max(summary.maxZ, Float(max(oldZ, z)))
            }
            if abs(x - oldX) > 1e-5 || abs(y - oldY) > 1e-5 {
                if totalSegments < GCodeDocument.maxSegments {
                    currentSegments.append(GCodeSegment(
                        x1: Float(oldX), y1: Float(oldY),
                        x2: Float(x), y2: Float(y),
                        isExtrusion: isExtrusion
                    ))
                    totalSegments += 1
                } else {
                    summary.truncated = true
                }
            }
        default:
            break
        }
    }

    mutating func finish() -> GCodeModel {
        if !currentSegments.isEmpty && hasLayerExtrusion {
            layers.append(GCodeLayer(index: layers.count + 1, z: currentLayerZ, segments: currentSegments))
        } else if layers.isEmpty && !currentSegments.isEmpty {
            // Pure CNC / laser G-code without E axis: keep toolpaths as a single preview layer.
            for seg in currentSegments {
                summary.minX = min(summary.minX, min(seg.x1, seg.x2))
                summary.maxX = max(summary.maxX, max(seg.x1, seg.x2))
                summary.minY = min(summary.minY, min(seg.y1, seg.y2))
                summary.maxY = max(summary.maxY, max(seg.y1, seg.y2))
            }
            layers.append(GCodeLayer(index: 1, z: currentLayerZ, segments: currentSegments))
        }
        currentSegments = []
        summary.layerCount = max(summary.layerCount, layers.count)
        return GCodeModel(summary: summary, layers: layers)
    }
}

/// Feeds a G-code file to the parser in pieces, cut only at line ends, and keeps its beginning for the Code tab.
struct GCodeStream {
    /// A file up to this size shows in full on the Code tab, like any G-code file before.
    static let fullCodeBytes = PlainTextFile.maxBytes
    /// A bigger file shows this much of its beginning on the Code tab.
    static let partialCodeBytes = 2 * 1024 * 1024

    private var parser = GCodeParser()
    private var carry = Data()
    private var head = Data()
    private var total = 0

    mutating func feed(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        total += chunk.count
        if head.count < Self.fullCodeBytes + 1 {
            head.append(chunk.prefix(Self.fullCodeBytes + 1 - head.count))
        }
        carry.append(chunk)
        // CR and LF never occur inside a multi-byte UTF-8 character, so cutting after one is safe.
        guard let cut = carry.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return }
        parser.consume(lines: carry[carry.startIndex...cut])
        carry.removeSubrange(carry.startIndex...cut)
    }

    mutating func finish() throws -> GCodeFileLoader.Loaded {
        if !carry.isEmpty {
            parser.consume(lines: carry)
            carry.removeAll()
        }
        let model = parser.finish()
        let partial = total > Self.fullCodeBytes
        var shown = partial ? head.prefix(Self.partialCodeBytes) : head
        if partial, let cut = shown.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            shown = shown[shown.startIndex...cut]
        }
        let document = try (try? PlainTextFile.decode(Data(shown))) ?? PlainTextFile.decode(Data())
        return GCodeFileLoader.Loaded(document: document, model: model, partialCode: partial)
    }
}

/// Opens a G-code file for the viewer. Up to 10 MB it's read as text, as before; a bigger file is read in
/// pieces, so the preview covers the whole print and the Code tab shows the beginning.
enum GCodeFileLoader {
    struct Loaded {
        let document: PlainTextDocument
        let model: GCodeModel
        /// The Code tab shows only the beginning of the file.
        let partialCode: Bool
    }

    static func load(_ url: URL) throws -> Loaded {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size <= PlainTextFile.maxBytes {
            let document = try PlainTextFile.load(url)
            return Loaded(document: document, model: GCodeDocument.parse(document.text), partialCode: false)
        }
        return try Files.read(url) { item -> Loaded in
            let handle = try FileHandle(forReadingFrom: item)
            defer { try? handle.close() }
            var stream = GCodeStream()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                stream.feed(chunk)
            }
            return try stream.finish()
        }
    }
}

/// What the G-code viewer adds for big files and sliced 3MF files.
struct GCodeViewExtras {
    /// The Code tab shows only the beginning of the file.
    var partialCode = false
    /// Plates in a sliced 3MF file; with more than one the viewer offers a plate menu.
    var plates: [Int] = []
    var plate: Int?
    var loadPlate: ((Int) async throws -> GCodeFileLoader.Loaded)?
}

final class GCodePreviewController: UIViewController, UIScrollViewDelegate {
    private var document: PlainTextDocument
    private var model: GCodeModel
    private var extras: GCodeViewExtras
    private var loadingPlate = false

    private let topBar = UIView()
    private let modeSwitch = UISegmentedControl(items: ["Preview", "Code"])
    private let travelButton = UIButton(type: .system)
    private let plateButton = UIButton(type: .system)
    private let summaryLabel = UILabel()
    private let contentHost = UIView()
    private let scroll = UIScrollView()
    private let canvas = GCodeLayerCanvasView()
    private let bottomBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let layerLabel = UILabel()
    private let layerSlider = UISlider()
    private let prevLayerButton = UIButton(type: .system)
    private let nextLayerButton = UIButton(type: .system)
    private var codeController: TextPreviewController?
    private var currentLayerIndex = 0
    private var showTravel = false
    private var laidOutSize = CGSize.zero

    init(document: PlainTextDocument, model: GCodeModel, extras: GCodeViewExtras = GCodeViewExtras()) {
        self.document = document
        self.model = model
        self.extras = extras
        self.currentLayerIndex = max(0, model.layers.count - 1)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = .secondarySystemBackground
        let divider = UIView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.backgroundColor = .separator
        topBar.addSubview(divider)

        var travelCfg = UIButton.Configuration.gray()
        travelCfg.cornerStyle = .capsule
        travelCfg.buttonSize = .small
        travelCfg.title = "Travel"
        travelButton.configuration = travelCfg
        travelButton.translatesAutoresizingMaskIntoConstraints = false
        travelButton.addTarget(self, action: #selector(toggleTravel), for: .touchUpInside)
        topBar.addSubview(travelButton)

        // Sliced 3MF files with more than one plate: pick the plate to show.
        var plateCfg = UIButton.Configuration.gray()
        plateCfg.cornerStyle = .capsule
        plateCfg.buttonSize = .small
        plateCfg.image = UIImage(systemName: "square.grid.2x2")
        plateCfg.imagePadding = 6
        plateButton.configuration = plateCfg
        plateButton.showsMenuAsPrimaryAction = true
        plateButton.translatesAutoresizingMaskIntoConstraints = false
        plateButton.accessibilityIdentifier = "gcode-plate"
        topBar.addSubview(plateButton)
        updatePlateMenu()

        modeSwitch.selectedSegmentIndex = model.layers.isEmpty ? 1 : 0
        modeSwitch.translatesAutoresizingMaskIntoConstraints = false
        modeSwitch.accessibilityIdentifier = "gcode-mode"
        modeSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        topBar.addSubview(modeSwitch)

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.font = .preferredFont(forTextStyle: .caption1)
        summaryLabel.textColor = .secondaryLabel
        summaryLabel.numberOfLines = 2
        summaryLabel.text = summaryText()
        summaryLabel.accessibilityIdentifier = "gcode-summary"
        topBar.addSubview(summaryLabel)

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentHost)
        view.addSubview(topBar)

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 20
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.addSubview(canvas)
        contentHost.addSubview(scroll)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(resetZoom))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        layerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        layerLabel.textColor = .label
        layerLabel.textAlignment = .center

        layerSlider.minimumValue = 0
        layerSlider.maximumValue = Float(max(0, model.layers.count - 1))
        layerSlider.value = Float(currentLayerIndex)
        layerSlider.isEnabled = model.layers.count > 1
        layerSlider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)

        prevLayerButton.setImage(UIImage(systemName: "minus.circle"), for: .normal)
        prevLayerButton.addTarget(self, action: #selector(stepDown), for: .touchUpInside)
        nextLayerButton.setImage(UIImage(systemName: "plus.circle"), for: .normal)
        nextLayerButton.addTarget(self, action: #selector(stepUp), for: .touchUpInside)

        let sliderRow = UIStackView(arrangedSubviews: [prevLayerButton, layerSlider, nextLayerButton])
        sliderRow.axis = .horizontal
        sliderRow.spacing = 8
        sliderRow.alignment = .center

        let bottomStack = UIStackView(arrangedSubviews: [layerLabel, sliderRow])
        bottomStack.axis = .vertical
        bottomStack.spacing = 4
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.contentView.addSubview(bottomStack)
        contentHost.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            travelButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            travelButton.topAnchor.constraint(equalTo: topBar.topAnchor, constant: 8),

            plateButton.leadingAnchor.constraint(equalTo: travelButton.trailingAnchor, constant: 8),
            plateButton.centerYAnchor.constraint(equalTo: travelButton.centerYAnchor),
            plateButton.trailingAnchor.constraint(lessThanOrEqualTo: modeSwitch.leadingAnchor, constant: -8),

            modeSwitch.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            modeSwitch.centerYAnchor.constraint(equalTo: travelButton.centerYAnchor),

            summaryLabel.topAnchor.constraint(equalTo: travelButton.bottomAnchor, constant: 6),
            summaryLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            summaryLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            summaryLabel.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -8),

            divider.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1.0 / max(traitCollection.displayScale, 1)),

            contentHost.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            scroll.topAnchor.constraint(equalTo: contentHost.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            bottomStack.topAnchor.constraint(equalTo: bottomBar.contentView.topAnchor, constant: 8),
            bottomStack.bottomAnchor.constraint(equalTo: bottomBar.contentView.bottomAnchor, constant: -8),
            bottomStack.leadingAnchor.constraint(equalTo: bottomBar.contentView.leadingAnchor, constant: 14),
            bottomStack.trailingAnchor.constraint(equalTo: bottomBar.contentView.trailingAnchor, constant: -14)
        ])

        refreshMode()
        updateLayerUI()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scroll.bounds.size != laidOutSize, scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
        laidOutSize = scroll.bounds.size
        scroll.zoomScale = 1
        canvas.frame = CGRect(origin: .zero, size: scroll.bounds.size)
        scroll.contentSize = scroll.bounds.size
        canvas.setNeedsDisplay()
    }

    private func summaryText() -> String {
        var parts: [String] = []
        if let slicer = model.summary.slicer { parts.append(slicer) }
        if model.summary.layerCount > 0 { parts.append("\(model.summary.layerCount) layers") }
        if let time = model.summary.estimatedTime { parts.append(time) }
        if let grams = model.summary.filamentGrams { parts.append(String(format: "%.1fg", grams)) }
        else if let meters = model.summary.filamentMeters { parts.append(String(format: "%.2fm", meters)) }
        if let lh = model.summary.layerHeight { parts.append(String(format: "%.2f mm layer", lh)) }
        if let n = model.summary.nozzleTemp, let b = model.summary.bedTemp { parts.append("\(n)°/\(b)°C") }
        else if let n = model.summary.nozzleTemp { parts.append("Nozzle \(n)°C") }
        if let size = model.summary.sizeText { parts.append(size) }
        if model.summary.truncated { parts.append("preview capped") }
        if extras.partialCode { parts.append("Code shows the first 2 MB") }
        return parts.isEmpty ? "G-code toolpath" : parts.joined(separator: " · ")
    }

    private func updatePlateMenu() {
        plateButton.isHidden = extras.plates.count < 2
        guard extras.plates.count >= 2 else { return }
        let current = extras.plate ?? extras.plates[0]
        var configuration = plateButton.configuration ?? UIButton.Configuration.gray()
        configuration.title = "Plate \(current)"
        configuration.showsActivityIndicator = loadingPlate
        plateButton.configuration = configuration
        plateButton.accessibilityLabel = "Plate"
        plateButton.accessibilityValue = "\(current)"
        plateButton.menu = UIMenu(children: extras.plates.map { plate in
            UIAction(title: "Plate \(plate)", state: plate == current ? .on : .off) { [weak self] _ in
                self?.choosePlate(plate)
            }
        })
    }

    private func choosePlate(_ plate: Int) {
        guard plate != (extras.plate ?? extras.plates.first), !loadingPlate, let load = extras.loadPlate else { return }
        loadingPlate = true
        updatePlateMenu()
        Task { [weak self] in
            let result: Result<GCodeFileLoader.Loaded, Error>
            do { result = .success(try await load(plate)) } catch { result = .failure(error) }
            guard let self else { return }
            self.loadingPlate = false
            switch result {
            case let .success(loaded):
                self.display(loaded, plate: plate)
            case let .failure(error):
                self.updatePlateMenu()
                self.summaryLabel.text = error.localizedDescription
            }
        }
    }

    private func display(_ loaded: GCodeFileLoader.Loaded, plate: Int) {
        document = loaded.document
        model = loaded.model
        extras.partialCode = loaded.partialCode
        extras.plate = plate
        if let code = codeController {
            code.willMove(toParent: nil)
            code.view.removeFromSuperview()
            code.removeFromParent()
            codeController = nil
        }
        currentLayerIndex = max(0, model.layers.count - 1)
        layerSlider.maximumValue = Float(max(0, model.layers.count - 1))
        layerSlider.value = Float(currentLayerIndex)
        layerSlider.isEnabled = model.layers.count > 1
        summaryLabel.text = summaryText()
        updatePlateMenu()
        refreshMode()
        updateLayerUI()
    }

    @objc private func modeChanged() { refreshMode() }

    private func refreshMode() {
        let showCode = modeSwitch.selectedSegmentIndex == 1
        travelButton.isHidden = showCode || model.layers.isEmpty
        if showCode {
            if codeController == nil {
                let vc = TextPreviewController(document: document, monospaced: true, filename: "preview.gcode")
                addChild(vc)
                vc.view.frame = contentHost.bounds
                vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                contentHost.addSubview(vc.view)
                vc.didMove(toParent: self)
                codeController = vc
            }
            codeController?.view.isHidden = false
        } else {
            codeController?.view.isHidden = true
            bottomBar.isHidden = model.layers.isEmpty
        }
    }

    @objc private func toggleTravel() {
        showTravel.toggle()
        if var cfg = travelButton.configuration {
            cfg.baseBackgroundColor = showTravel ? .systemTeal.withAlphaComponent(0.25) : nil
            cfg.baseForegroundColor = showTravel ? .systemTeal : .label
            travelButton.configuration = cfg
        }
        canvas.showTravel = showTravel
        canvas.setNeedsDisplay()
    }

    @objc private func sliderChanged() {
        let next = Int(layerSlider.value.rounded())
        guard next != currentLayerIndex else { return }
        currentLayerIndex = max(0, min(next, max(0, model.layers.count - 1)))
        updateLayerUI()
    }

    @objc private func stepDown() {
        guard currentLayerIndex > 0 else { return }
        currentLayerIndex -= 1
        layerSlider.value = Float(currentLayerIndex)
        updateLayerUI()
    }

    @objc private func stepUp() {
        guard currentLayerIndex + 1 < model.layers.count else { return }
        currentLayerIndex += 1
        layerSlider.value = Float(currentLayerIndex)
        updateLayerUI()
    }

    @objc private func resetZoom() {
        scroll.setZoomScale(scroll.zoomScale > 1 ? 1 : 2.5, animated: true)
    }

    private func updateLayerUI() {
        guard model.layers.indices.contains(currentLayerIndex) else {
            layerLabel.text = "No toolpath moves found"
            prevLayerButton.isEnabled = false
            nextLayerButton.isEnabled = false
            return
        }
        let layer = model.layers[currentLayerIndex]
        layerLabel.text = String(format: "Layer %d of %d · Z = %.2f mm", currentLayerIndex + 1, model.layers.count, layer.z)
        prevLayerButton.isEnabled = currentLayerIndex > 0
        nextLayerButton.isEnabled = currentLayerIndex + 1 < model.layers.count
        canvas.model = model
        canvas.layerIndex = currentLayerIndex
        canvas.showTravel = showTravel
        canvas.setNeedsDisplay()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }
}

private final class GCodeLayerCanvasView: UIView {
    var model: GCodeModel?
    var layerIndex: Int = 0
    var showTravel: Bool = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext(), let model, model.summary.hasBounds,
              model.layers.indices.contains(layerIndex) else { return }
        let s = model.summary
        let pad: CGFloat = 20
        let width = CGFloat(max(s.maxX - s.minX, 1))
        let height = CGFloat(max(s.maxY - s.minY, 1))
        let availW = max(bounds.width - pad * 2, 1)
        let availH = max(bounds.height - pad * 2, 1)
        let k = min(availW / width, availH / height)
        let ox = (bounds.width - width * k) / 2 - CGFloat(s.minX) * k
        let oy = (bounds.height + height * k) / 2 + CGFloat(s.minY) * k

        func pt(_ x: Float, _ y: Float) -> CGPoint {
            CGPoint(x: ox + CGFloat(x) * k, y: oy - CGFloat(y) * k)
        }

        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // Draw subtle bed/part bounding frame.
        let boxRect = CGRect(x: ox + CGFloat(s.minX) * k, y: oy - CGFloat(s.maxY) * k,
                             width: width * k, height: height * k)
        cg.setStrokeColor(UIColor.separator.cgColor)
        cg.setLineWidth(0.75)
        cg.stroke(boxRect)

        // Draw up to 12 preceding layers faintly for context.
        let startGhost = max(0, layerIndex - 12)
        if startGhost < layerIndex {
            cg.setStrokeColor(UIColor.secondaryLabel.withAlphaComponent(0.18).cgColor)
            cg.setLineWidth(1.0)
            cg.beginPath()
            for idx in startGhost..<layerIndex {
                for seg in model.layers[idx].segments where seg.isExtrusion {
                    cg.move(to: pt(seg.x1, seg.y1))
                    cg.addLine(to: pt(seg.x2, seg.y2))
                }
            }
            cg.strokePath()
        }

        let current = model.layers[layerIndex]
        if showTravel {
            cg.saveGState()
            cg.setStrokeColor(UIColor.systemOrange.withAlphaComponent(0.45).cgColor)
            cg.setLineWidth(0.75)
            cg.setLineDash(phase: 0, lengths: [3, 3])
            cg.beginPath()
            for seg in current.segments where !seg.isExtrusion {
                cg.move(to: pt(seg.x1, seg.y1))
                cg.addLine(to: pt(seg.x2, seg.y2))
            }
            cg.strokePath()
            cg.restoreGState()
        }

        cg.setStrokeColor(UIColor.systemTeal.cgColor)
        cg.setLineWidth(1.6)
        cg.beginPath()
        for seg in current.segments where seg.isExtrusion || model.layers.count == 1 {
            cg.move(to: pt(seg.x1, seg.y1))
            cg.addLine(to: pt(seg.x2, seg.y2))
        }
        cg.strokePath()
    }
}
