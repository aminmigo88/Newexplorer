import UIKit
import SceneKit
import simd

// The imported vertices already include occurrence placement in millimetres. The
// identity-transform hierarchy lets SceneKit hide whole branches independently.
@MainActor final class CADInspector: NSObject {
    private let parts: [Model3D.Part]
    private let nodes: [SCNNode]
    private let root: SCNNode
    private weak var scene: SCNView?
    private weak var host: UIViewController?
    private let tools = UIButton(type: .system)
    private let status = UILabel()
    private var selected: Int?
    private var measuring = false
    private var firstPoint: SIMD3<Float>?
    private let marks = SCNNode()
    private var highlighted: [(SCNGeometry, SCNMaterial)] = []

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

    func install(after doubleTap: UITapGestureRecognizer) {
        guard let scene, let view = host?.view else { return }
        var style = UIButton.Configuration.gray()
        style.title = "Inspect"
        style.image = UIImage(systemName: "cube.transparent")
        style.imagePadding = 6
        tools.configuration = style
        tools.showsMenuAsPrimaryAction = true
        status.numberOfLines = 3
        status.textAlignment = .center
        status.backgroundColor = .secondarySystemBackground
        status.font = .preferredFont(forTextStyle: .footnote)
        status.isAccessibilityElement = true
        status.accessibilityIdentifier = "cad-status"
        let stack = UIStackView(arrangedSubviews: [tools, status])
        stack.axis = .vertical
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.94)])
        let tap = UITapGestureRecognizer(target: self, action: #selector(pick(_:)))
        tap.require(toFail: doubleTap)
        scene.addGestureRecognizer(tap)
        refresh()
    }

    private func action(_ title: String, _ handler: @escaping (CADInspector) -> Void) -> UIAction {
        UIAction(title: title) { [weak self] _ in if let self { handler(self) } }
    }

    private func refresh() {
        var actions = [action("Assembly tree") { $0.tree() },
                       action(measuring ? "Finish measuring" : "Measure two surface points") { $0.toggleMeasurement() }]
        if selected != nil {
            actions.append(action("Hide selected") { $0.hideSelected() })
            actions.append(action("Isolate selected") { $0.isolateSelected() })
        }
        actions.append(action("Show all") { $0.showAll() })
        tools.menu = UIMenu(children: actions)
        if measuring { status.text = firstPoint == nil ? "Tap the first surface point" : "Tap the second surface point" }
        else {
            let node = node(for: selected) ?? root
            let box = node.boundingBox
            let extent = SCNVector3(box.max.x-box.min.x, box.max.y-box.min.y, box.max.z-box.min.z)
            status.text = (selected.map { parts[$0].name } ?? "Model") + String(format: "\nX %.2f · Y %.2f · Z %.2f mm", extent.x, extent.y, extent.z)
        }
    }

    func toggleMeasurement() {
        clearMeasurement()
        measuring.toggle()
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
            guard let geometry = child.geometry, let original = geometry.firstMaterial,
                  let tint = original.copy() as? SCNMaterial else { return }
            tint.emission.contents = UIColor.systemYellow.withAlphaComponent(0.4)
            self.highlighted.append((geometry, original))
            geometry.firstMaterial = tint
        }
        refresh()
    }

    private func clearMeasurement() {
        firstPoint = nil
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
        if measuring {
            let p = root.convertPosition(hit.worldCoordinates, from: nil)
            let point = SIMD3<Float>(p.x, p.y, p.z)
            if firstPoint == nil { clearMeasurement() }
            // Keep markers outside the model so they never enlarge its measured bounds.
            if marks.parent == nil { scene.scene?.rootNode.addChildNode(marks) }
            let radius = max(0.0001, simd_distance(scene.pointOfView?.simdWorldPosition ?? .zero, SIMD3<Float>(hit.worldCoordinates.x, hit.worldCoordinates.y, hit.worldCoordinates.z)) * 0.004)
            let marker = SCNNode(geometry: SCNSphere(radius: CGFloat(radius)))
            marker.geometry?.firstMaterial?.diffuse.contents = UIColor.systemOrange
            marker.categoryBitMask = 2
            marker.position = hit.worldCoordinates
            marks.addChildNode(marker)
            if let start = firstPoint {
                firstPoint = nil
                status.text = String(format: "Distance ≈ %.3f mm\nTap to start another measurement", simd_distance(start, point))
            } else { firstPoint = point; refresh() }
        } else {
            var current: SCNNode? = hit.node
            while let n = current {
                if let name = n.name, name.hasPrefix("cad-"), let id = Int(name.dropFirst(4)) { select(id); return }
                current = n.parent
            }
        }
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
