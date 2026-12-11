import UIKit
import SceneKit
import simd

/// What the measuring tool found on the tapped part's triangles.
private enum MeshFind: Sendable {
    /// A flat face: its fitted normal and the corners of its triangles, to light it up.
    case face(SIMD3<Float>, [SIMD3<Float>])
    case circle(MeasuredCircle)
    case edge(MeasuredEdge)
    /// A curved edge, such as a rim, followed all the way along.
    case round(MeasuredRoundEdge)
    case nothing
}

// The imported vertices already include occurrence placement in millimetres. The
// identity-transform hierarchy lets SceneKit hide whole branches independently.
@MainActor final class CADInspector: NSObject {
    private let parts: [Model3D.Part]
    private let nodes: [SCNNode]
    private let root: SCNNode
    private weak var scene: SCNView?
    private weak var host: UIViewController?
    /// How far above the tool bar the measure and cut panels sit, clear of the 3D view's globe.
    nonisolated static let aboveToolbar: CGFloat = 72
    /// How far from an edge a tap still picks it, in marker sizes (a marker is 0.4% of the distance to the
    /// camera, so this is about a fingertip on screen).
    nonisolated static let snapMarkers: Float = 6
    // The tool bar at the bottom: one tap for each tool.
    let toolbar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let toolStack = UIStackView()
    private let measureButton = UIButton(type: .system)
    private let sectionButton = UIButton(type: .system)
    private let viewsButton = UIButton(type: .system)
    private let partsButton = UIButton(type: .system)
    private let visibilityButton = UIButton(type: .system)
    // Shown above the tool bar while measuring.
    let measurePanel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let modePicker = UISegmentedControl(items: MeasureMode.allCases.map(\.title))
    private let status = PaddedLabel()
    private var selected: Int?
    private var measuring = false
    private(set) var mode: MeasureMode = .point
    private var firstPoint: SIMD3<Float>?
    private var firstFace: MeasuredFace?
    private var firstCircle: MeasuredCircle?
    private var firstEdge: MeasuredEdge?
    private var meshes: [ObjectIdentifier: (mesh: MeshMeasure.Mesh, starts: [Int])] = [:]
    private var finding: Task<Void, Never>?
    private let marks = SCNNode()
    private var highlighted: [(SCNGeometry, SCNMaterial)] = []
    private let haptic = UISelectionFeedbackGenerator()

    var activeSectionAxis: SectionCutAxis = .off
    var onSelectCamera: ((Model3DCameraPreset) -> Void)?
    var onSelectSectionCut: ((SectionCutAxis) -> Void)?

    init(parts: [Model3D.Part], root: SCNNode, scene: SCNView, host: UIViewController) {
        self.parts = parts
        self.nodes = parts.map { _ in SCNNode() }
        self.root = root
        self.scene = scene
        self.host = host
        super.init()
        for (id, part) in parts.enumerated() {
            nodes[id].name = "cad-\(id)"
            (node(for: part.parent) ?? root).addChildNode(nodes[id])
        }
    }

    func node(for index: Int?) -> SCNNode? {
        guard let index, nodes.indices.contains(index) else { return nil }
        return nodes[index]
    }

    private func toolButton(_ button: UIButton, symbol: String, label: String, id: String) {
        var style = UIButton.Configuration.plain()
        style.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        style.baseForegroundColor = .label
        style.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        button.configuration = style
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        button.configurationUpdateHandler = { button in
            UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.7, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                button.transform = button.isHighlighted ? CGAffineTransform(scaleX: 0.88, y: 0.88) : .identity
            }
        }
    }

    private func setActive(_ button: UIButton, _ active: Bool) {
        var style = button.configuration ?? .plain()
        style.baseForegroundColor = active ? Seaglass.uiAccent : .label
        style.background.backgroundColor = active ? Seaglass.uiAccent.withAlphaComponent(0.16) : .clear
        style.background.cornerRadius = 14
        button.configuration = style
    }

    func install(after doubleTap: UITapGestureRecognizer) {
        guard let scene, let view = host?.view else { return }
        status.numberOfLines = 3
        status.textAlignment = .center
        status.backgroundColor = .secondarySystemBackground.withAlphaComponent(0.92)
        status.layer.cornerRadius = 12
        status.layer.cornerCurve = .continuous
        status.clipsToBounds = true
        status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        status.isAccessibilityElement = true
        status.accessibilityIdentifier = "cad-status"
        let stack = UIStackView(arrangedSubviews: [status])
        stack.axis = .vertical
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        toolButton(measureButton, symbol: "ruler", label: "Measure", id: "cad-measure")
        measureButton.addAction(UIAction { [weak self] _ in self?.toggleMeasurement() }, for: .touchUpInside)
        toolButton(sectionButton, symbol: "scissors", label: "Section cut", id: "cad-section")
        sectionButton.showsMenuAsPrimaryAction = true
        toolButton(viewsButton, symbol: "cube", label: "Camera views", id: "cad-views")
        viewsButton.showsMenuAsPrimaryAction = true
        toolButton(partsButton, symbol: "list.bullet.indent", label: "Assembly tree", id: "cad-parts")
        partsButton.addAction(UIAction { [weak self] _ in self?.tree() }, for: .touchUpInside)
        toolButton(visibilityButton, symbol: "eye", label: "Show and hide parts", id: "cad-visibility")
        visibilityButton.showsMenuAsPrimaryAction = true
        var tools = [measureButton]
        if onSelectSectionCut != nil { tools.append(sectionButton) }
        if onSelectCamera != nil { tools.append(viewsButton) }
        if !parts.isEmpty { tools += [partsButton, visibilityButton] }
        tools.forEach { toolStack.addArrangedSubview($0) }
        toolStack.axis = .horizontal
        toolStack.spacing = 2
        toolStack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.contentView.addSubview(toolStack)
        toolbar.layer.cornerRadius = 26
        toolbar.layer.cornerCurve = .continuous
        toolbar.clipsToBounds = true
        toolbar.accessibilityIdentifier = "cad-inspect"
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        modePicker.selectedSegmentIndex = mode.rawValue
        modePicker.accessibilityIdentifier = "cad-measure-mode"
        modePicker.addAction(UIAction { [weak self] _ in
            guard let self, let mode = MeasureMode(rawValue: self.modePicker.selectedSegmentIndex) else { return }
            self.setMode(mode)
        }, for: .valueChanged)
        var done = UIButton.Configuration.filled()
        done.title = "Done"
        done.cornerStyle = .capsule
        done.buttonSize = .small
        done.baseBackgroundColor = Seaglass.uiAccent
        let doneButton = UIButton(configuration: done, primaryAction: UIAction { [weak self] _ in self?.toggleMeasurement() })
        doneButton.accessibilityIdentifier = "cad-measure-done"
        let row = UIStackView(arrangedSubviews: [modePicker, doneButton])
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        measurePanel.contentView.addSubview(row)
        measurePanel.layer.cornerRadius = 16
        measurePanel.layer.cornerCurve = .continuous
        measurePanel.clipsToBounds = true
        measurePanel.translatesAutoresizingMaskIntoConstraints = false
        measurePanel.alpha = 0
        measurePanel.isHidden = true
        view.addSubview(measurePanel)

        // The tool bar sits in the middle when there is room; the 3D view moves it left of the globe.
        let middle = toolbar.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        middle.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.94),
            toolStack.topAnchor.constraint(equalTo: toolbar.contentView.topAnchor, constant: 4),
            toolStack.bottomAnchor.constraint(equalTo: toolbar.contentView.bottomAnchor, constant: -4),
            toolStack.leadingAnchor.constraint(equalTo: toolbar.contentView.leadingAnchor, constant: 8),
            toolStack.trailingAnchor.constraint(equalTo: toolbar.contentView.trailingAnchor, constant: -8),
            middle,
            toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: measurePanel.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: measurePanel.contentView.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: measurePanel.contentView.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: measurePanel.contentView.trailingAnchor, constant: -10),
            measurePanel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            // Clear of the globe, which reaches above the tool bar.
            measurePanel.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -Self.aboveToolbar)
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(pick(_:)))
        tap.require(toFail: doubleTap)
        scene.addGestureRecognizer(tap)
        refresh()
    }

    private func action(_ title: String, image: String? = nil, _ handler: @escaping (CADInspector) -> Void) -> UIAction {
        UIAction(title: title, image: image.flatMap { UIImage(systemName: $0) }) { [weak self] _ in
            if let self { handler(self) }
        }
    }

    func refresh() {
        if onSelectCamera != nil {
            viewsButton.menu = UIMenu(title: "Camera view", children: Model3DCameraPreset.allCases.map { preset in
                UIAction(title: preset.rawValue) { [weak self] _ in self?.onSelectCamera?(preset) }
            })
        }
        if onSelectSectionCut != nil {
            sectionButton.menu = UIMenu(title: "Section cut", children: SectionCutAxis.allCases.map { axis in
                UIAction(title: axis.title, state: axis == activeSectionAxis ? .on : .off) { [weak self] _ in
                    self?.onSelectSectionCut?(axis)
                }
            })
        }
        var visibility: [UIMenuElement] = []
        if selected != nil {
            visibility.append(action("Hide selected", image: "eye.slash") { $0.hideSelected() })
            visibility.append(action("Isolate selected", image: "scope") { $0.isolateSelected() })
        }
        visibility.append(action("Show all", image: "eye") { $0.showAll() })
        visibilityButton.menu = UIMenu(children: visibility)
        setActive(measureButton, measuring)
        setActive(sectionButton, activeSectionAxis != .off)
        setActive(visibilityButton, selected != nil)
        if measuring {
            if firstPoint != nil || firstFace != nil { status.text = mode == .point ? "Tap the second point" : "Tap the second flat face" }
            else if firstEdge != nil { status.text = "Tap the second edge" }
            else if firstCircle == nil { status.text = mode.hint }
        } else {
            let target = node(for: selected) ?? root
            let box = target.boundingBox
            let dx = max(0, box.max.x - box.min.x)
            let dy = max(0, box.max.y - box.min.y)
            let dz = max(0, box.max.z - box.min.z)
            let title = selected.map { parts[$0].name } ?? "Model"
            if dx.isFinite && dy.isFinite && dz.isFinite {
                status.text = title + String(format: "\nX %.2f · Y %.2f · Z %.2f mm", dx, dy, dz)
            } else {
                status.text = title
            }
        }
    }

    func toggleMeasurement() {
        clearMeasurement()
        measuring.toggle()
        haptic.selectionChanged()
        let panel = measurePanel
        if measuring { panel.isHidden = false }
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            panel.alpha = self.measuring ? 1 : 0
            panel.transform = self.measuring ? .identity : CGAffineTransform(translationX: 0, y: 12).scaledBy(x: 0.96, y: 0.96)
        } completion: { _ in
            if !self.measuring { panel.isHidden = true }
        }
        refresh()
    }

    func setMode(_ newMode: MeasureMode) {
        mode = newMode
        modePicker.selectedSegmentIndex = newMode.rawValue
        clearMeasurement()
        haptic.selectionChanged()
        refresh()
    }

    func hideSelected() {
        guard let id = selected, let target = node(for: id) else { return }
        target.isHidden = true
        select(nil)
    }

    func isolateSelected() {
        guard let id = selected, let target = node(for: id) else { return }
        root.enumerateChildNodes { child, _ in child.isHidden = false }
        var current = target
        while let parent = current.parent {
            for sibling in parent.childNodes where sibling !== current {
                sibling.isHidden = true
            }
            if parent === root { break }
            current = parent
        }
        clearMeasurement()
        refresh()
    }

    func showAll() {
        root.enumerateChildNodes { child, _ in child.isHidden = false }
        select(nil)
    }

    private func select(_ id: Int?) {
        for (geometry, original) in highlighted { geometry.firstMaterial = original }
        highlighted.removeAll()
        clearMeasurement()
        selected = id
        node(for: id)?.enumerateChildNodes { child, _ in
            // The dark edge lines and outline stay dark.
            guard child.categoryBitMask != Model3DViewController.outlineMask,
                  let geometry = child.geometry, let original = geometry.firstMaterial,
                  let tint = original.copy() as? SCNMaterial else { return }
            tint.emission.contents = UIColor.systemYellow.withAlphaComponent(0.4)
            self.highlighted.append((geometry, original))
            geometry.firstMaterial = tint
        }
        refresh()
    }

    private func clearMeasurement() {
        firstPoint = nil
        firstFace = nil
        firstCircle = nil
        firstEdge = nil
        finding?.cancel()
        finding = nil
        marks.removeFromParentNode()
        marks.childNodes.forEach { $0.removeFromParentNode() }
    }

    @objc private func pick(_ gesture: UITapGestureRecognizer) {
        guard let scene else { return }
        guard let hit = scene.hitTest(gesture.location(in: scene), options: [.categoryBitMask: 1]).first else {
            if !measuring && selected != nil { select(nil) }
            return
        }
        handle(hit)
    }

    func handle(_ hit: SCNHitTestResult) {
        guard let scene else { return }
        guard measuring else {
            var current: SCNNode? = hit.node
            while let n = current {
                if let name = n.name, name.hasPrefix("cad-"), let id = Int(name.dropFirst(4)) { select(id); return }
                current = n.parent
            }
            return
        }
        let p = root.simdConvertPosition(hit.simdWorldCoordinates, from: nil)
        if marks.parent == nil { scene.scene?.rootNode.addChildNode(marks) }
        // Markers keep the same size on screen whatever the zoom.
        let size = max(0.0001, simd_distance(scene.pointOfView?.simdWorldPosition ?? .zero, hit.simdWorldCoordinates) * 0.004)
        switch mode {
        case .point:
            if firstPoint == nil { clearMeasurement(); if marks.parent == nil { scene.scene?.rootNode.addChildNode(marks) } }
            addDot(at: hit.simdWorldCoordinates, size: size)
            if let start = firstPoint {
                firstPoint = nil
                addLine(from: root.simdConvertPosition(start, to: nil), to: hit.simdWorldCoordinates, size: size)
                status.text = MeshMeasure.pointText(start, p)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else { firstPoint = p; refresh() }
        case .face, .circle, .edge:
            findOnMesh(hit: hit, tap: p, size: size)
        }
    }

    /// Face, Circle and Edge work on the tapped part's own triangles. Reading the geometry is quick;
    /// welding and searching a large model runs off the main thread.
    private func findOnMesh(hit: SCNHitTestResult, tap: SIMD3<Float>, size: Float) {
        let key = ObjectIdentifier(hit.node)
        let cached = meshes[key]
        let root = self.root
        let mode = self.mode
        switch mode {
        case .circle: status.text = "Finding the circle…"
        case .edge: status.text = "Finding the edge…"
        default: status.text = "Finding the face…"
        }
        finding?.cancel()
        let raw = cached == nil ? MeshMeasure.raw(of: hit.node, in: root) : nil
        let starts: [Int] = cached?.starts ?? raw?.starts ?? []
        let rawIndex = MeshMeasure.rawTriangleIndex(starts: starts, geometryIndex: hit.geometryIndex, faceIndex: hit.faceIndex)
        let hitNormal = simd_normalize(root.simdConvertVector(hit.simdWorldNormal, from: nil))
        let world = hit.simdWorldCoordinates
        // About a fingertip on screen: a tap this close to an edge still picks it.
        let reach = size * Self.snapMarkers
        finding = Task { [weak self] in
            let result: (MeshMeasure.Mesh?, MeshFind) = await Task.detached(priority: .userInitiated) {
                let mesh = cached?.mesh ?? raw.map { MeshMeasure.Mesh(positions: $0.positions, triangles: $0.triangles) }
                guard let mesh, let start = mesh.tappedTriangle(rawIndex: rawIndex, at: tap) else { return (mesh, .nothing) }
                switch mode {
                case .circle:
                    return (mesh, mesh.circle(near: tap, from: start, reach: reach).map { MeshFind.circle($0) } ?? MeshFind.nothing)
                case .edge:
                    switch mesh.pickEdge(near: tap, from: start, reach: reach) {
                    case let .straight(edge)?: return (mesh, MeshFind.edge(edge))
                    case let .round(edge)?: return (mesh, MeshFind.round(edge))
                    case nil: return (mesh, MeshFind.nothing)
                    }
                default:
                    guard let flat = mesh.flatFace(from: start) else { return (mesh, .nothing) }
                    var corners: [SIMD3<Float>] = []
                    for i in flat.triangles.prefix(20_000) {
                        let c = mesh.corners(i)
                        corners.append(c.0); corners.append(c.1); corners.append(c.2)
                    }
                    return (mesh, .face(flat.normal, corners))
                }
            }.value
            guard let self, !Task.isCancelled, self.measuring, self.mode == mode else { return }
            if let mesh = result.0, self.meshes[key] == nil { self.meshes[key] = (mesh, starts) }
            self.show(result.1, tap: tap, world: world, hitNormal: hitNormal, size: size)
        }
    }

    private func show(_ found: MeshFind, tap: SIMD3<Float>, world: SIMD3<Float>, hitNormal: SIMD3<Float>, size: Float) {
        if marks.parent == nil { scene?.scene?.rootNode.addChildNode(marks) }
        switch (mode, found) {
        case let (.face, .face(normal, corners)):
            // Keep the fitted normal pointing the same way as the face SceneKit hit.
            let aligned = simd_dot(normal, hitNormal) < 0 ? -normal : normal
            showFace(MeasuredFace(point: tap, normal: aligned), corners: corners, world: world, size: size)
        case (.face, _):
            showFace(MeasuredFace(point: tap, normal: hitNormal), corners: [], world: world, size: size)
        case let (.circle, .circle(circle)):
            showCircle(circle, size: size)
        case let (.edge, .edge(edge)):
            showEdge(edge, size: size)
        case let (.edge, .round(edge)):
            showRoundEdge(edge, size: size)
        case (.edge, _):
            status.text = "No sharp edge near there\nTap close to an edge of the model"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        default:
            status.text = "That spot isn’t round\nTap the wall of a hole or a round edge"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }

    private func showFace(_ face: MeasuredFace, corners: [SIMD3<Float>], world: SIMD3<Float>, size: Float) {
        if firstFace == nil { clearMeasurement(); if marks.parent == nil { scene?.scene?.rootNode.addChildNode(marks) } }
        addPatch(corners, normal: face.normal, size: size)
        addDot(at: world, size: size)
        if let first = firstFace {
            firstFace = nil
            addLine(from: root.simdConvertPosition(first.point, to: nil), to: world, size: size)
            status.text = MeshMeasure.faceText(first, face)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else { firstFace = face; refresh() }
    }

    private func showCircle(_ circle: MeasuredCircle, size: Float) {
        if let first = firstCircle {
            firstCircle = nil
            addRing(circle, size: size)
            addLine(from: root.simdConvertPosition(first.center, to: nil), to: root.simdConvertPosition(circle.center, to: nil), size: size)
            status.text = MeshMeasure.twoCirclesText(first, circle)
        } else {
            marks.childNodes.forEach { $0.removeFromParentNode() }
            firstCircle = circle
            addRing(circle, size: size)
            status.text = MeshMeasure.circleText(circle) + "\nTap another circle for the distance between centres"
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func showEdge(_ edge: MeasuredEdge, size: Float) {
        let a = root.simdConvertPosition(edge.start, to: nil)
        let b = root.simdConvertPosition(edge.end, to: nil)
        if let first = firstEdge {
            firstEdge = nil
            addLine(from: a, to: b, size: size * 1.4)
            let link = MeshMeasure.edgeLink(first, edge)
            let from = root.simdConvertPosition(link.from, to: nil)
            let to = root.simdConvertPosition(link.to, to: nil)
            addDot(at: from, size: size)
            addDot(at: to, size: size)
            addLine(from: from, to: to, size: size)
            status.text = MeshMeasure.edgeText(first, edge)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            clearMeasurement()
            if marks.parent == nil { scene?.scene?.rootNode.addChildNode(marks) }
            firstEdge = edge
            addLine(from: a, to: b, size: size * 1.4)
            refresh()
        }
    }

    /// A round edge stands on its own: it is lit up along its whole length, with its size.
    private func showRoundEdge(_ edge: MeasuredRoundEdge, size: Float) {
        clearMeasurement()
        if marks.parent == nil { scene?.scene?.rootNode.addChildNode(marks) }
        let points = edge.points.map { root.simdConvertPosition($0, to: nil) }
        for i in points.indices.dropFirst() { addLine(from: points[i - 1], to: points[i], size: size * 1.4) }
        if edge.closed, let first = points.first, let last = points.last { addLine(from: last, to: first, size: size * 1.4) }
        addDot(at: root.simdConvertPosition(edge.circle.center, to: nil), size: size)
        status.text = MeshMeasure.roundEdgeText(edge) + "\nA round edge is measured on its own"
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        refresh()
    }

    /// Lights up a whole flat face with a see-through orange layer, lifted a little off the face.
    private func addPatch(_ corners: [SIMD3<Float>], normal: SIMD3<Float>, size: Float) {
        guard corners.count >= 3 else { return }
        let transform = root.simdWorldTransform
        let lift = simd_normalize(root.simdConvertVector(normal, to: nil)) * size * 0.3
        let vertices: [SCNVector3] = corners.map { corner in
            let p = transform * SIMD4<Float>(corner.x, corner.y, corner.z, 1)
            return SCNVector3(p.x + lift.x, p.y + lift.y, p.z + lift.z)
        }
        let indices = (0..<UInt32(vertices.count)).map { $0 }
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                                   elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.systemOrange.withAlphaComponent(0.38)
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.writesToDepthBuffer = false
        geometry.materials = [material]
        let patch = SCNNode(geometry: geometry)
        patch.categoryBitMask = 2
        patch.renderingOrder = 99
        marks.addChildNode(patch)
    }

    private func marker(_ geometry: SCNGeometry) -> SCNNode {
        geometry.firstMaterial?.diffuse.contents = UIColor.systemOrange
        geometry.firstMaterial?.lightingModel = .constant
        geometry.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: geometry)
        node.categoryBitMask = 2
        node.renderingOrder = 100
        return node
    }

    private func addDot(at world: SIMD3<Float>, size: Float) {
        let dot = marker(SCNSphere(radius: CGFloat(size)))
        dot.simdPosition = world
        dot.scale = SCNVector3(0.01, 0.01, 0.01)
        marks.addChildNode(dot)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.22
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeOut)
        dot.scale = SCNVector3(1, 1, 1)
        SCNTransaction.commit()
    }

    private func addLine(from a: SIMD3<Float>, to b: SIMD3<Float>, size: Float) {
        let length = simd_distance(a, b)
        guard length > 0 else { return }
        let line = marker(SCNCylinder(radius: CGFloat(size * 0.35), height: CGFloat(length)))
        line.simdPosition = (a + b) / 2
        line.simdOrientation = simd_quatf(from: [0, 1, 0], to: simd_normalize(b - a))
        marks.addChildNode(line)
    }

    private func addRing(_ circle: MeasuredCircle, size: Float) {
        let worldCenter = root.simdConvertPosition(circle.center, to: nil)
        let worldAxis = simd_normalize(root.simdConvertVector(circle.axis, to: nil))
        let worldRadius = simd_length(root.simdConvertVector(SIMD3(circle.radius, 0, 0), to: nil))
        let ring = marker(SCNTorus(ringRadius: CGFloat(worldRadius), pipeRadius: CGFloat(size * 0.45)))
        ring.simdPosition = worldCenter
        ring.simdOrientation = simd_quatf(from: [0, 1, 0], to: worldAxis)
        marks.addChildNode(ring)
        addDot(at: worldCenter, size: size)
    }

    private func tree() {
        guard let host else { return }
        let list = CADPartsTable(parts: parts, parentID: nil) { [weak self] id in
            self?.measuring = false
            self?.select(id)
        }
        host.present(UINavigationController(rootViewController: list), animated: true)
    }
}

@MainActor private final class CADPartsTable: UITableViewController {
    let parts: [Model3D.Part]
    let rows: [Int]
    let parents: Set<Int>
    let choose: (Int) -> Void
    init(parts: [Model3D.Part], parentID: Int?, choose: @escaping (Int) -> Void) {
        self.parts = parts
        rows = parts.indices.filter { parts[$0].parent == parentID }
        parents = Set(parts.compactMap(\.parent))
        self.choose = choose
        super.init(style: .insetGrouped)
        title = parentID.map { parts[$0].name } ?? "Assembly"
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }
    required init?(coder: NSCoder) { fatalError() }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "part") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "part")
        let id = rows[path.row]
        cell.textLabel?.text = parts[id].name
        cell.detailTextLabel?.text = parents.contains(id) ? "Tap to open · ⓘ to select" : nil
        cell.accessoryType = parents.contains(id) ? .detailDisclosureButton : .none
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        let id = rows[path.row]
        if parents.contains(id) {
            navigationController?.pushViewController(CADPartsTable(parts: parts, parentID: id, choose: choose), animated: true)
        } else { choose(id); dismiss(animated: true) }
    }
    override func tableView(_ tableView: UITableView, accessoryButtonTappedForRowWith path: IndexPath) {
        choose(rows[path.row]); dismiss(animated: true)
    }
}

/// A label with room around its text, for the measurement card.
final class PaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines lines: Int) -> CGRect {
        let inner = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: lines)
        return inner.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
    }
}
