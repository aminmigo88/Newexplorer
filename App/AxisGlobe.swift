import SceneKit
import UIKit
import simd

/// The small X/Y/Z globe in the corner of the 3D viewer. It turns with the model; tapping an axis
/// turns the view to look along it.
final class AxisGlobeView: SCNView, SCNSceneRendererDelegate {
    /// The model's axes as SceneKit sees them, so +Z points up for files with Z up.
    static let axes: [(name: String, direction: SIMD3<Float>, color: UIColor)] = [
        ("X", [1, 0, 0], .systemRed), ("Y", [0, 1, 0], .systemGreen), ("Z", [0, 0, 1], .systemBlue)
    ]

    /// Where the camera goes to look at the origin from `direction`, `distance` away, and which way is up.
    static func placement(direction: SIMD3<Float>, distance: Float) -> (position: SIMD3<Float>, up: SIMD3<Float>) {
        let d = simd_normalize(direction)
        // Looking straight down or up, "up" on screen is the far side (-Z in SceneKit space).
        let up: SIMD3<Float> = abs(simd_dot(d, [0, 1, 0])) > 0.99 ? [0, 0, d.y > 0 ? -1 : 1] : [0, 1, 0]
        return (d * distance, up)
    }

    /// The direction for a tapped axis cap ("+X", "-Z" and so on) in the model's own axes.
    static func direction(named name: String) -> SIMD3<Float>? {
        guard name.count == 2, let axis = axes.first(where: { $0.name == String(name.suffix(1)) }) else { return nil }
        return name.hasPrefix("-") ? -axis.direction : axis.direction
    }

    private let axisRoot = SCNNode()
    private let eye = SCNNode()
    weak var follow: SCNView?
    var onPick: ((SIMD3<Float>) -> Void)?

    /// `modelOrientation` is the turn the viewer gives the model (Z-up files are stood upright).
    init(modelOrientation: simd_quatf) {
        super.init(frame: CGRect(x: 0, y: 0, width: 84, height: 84), options: nil)
        backgroundColor = .clear
        antialiasingMode = .multisampling4X
        isUserInteractionEnabled = true
        accessibilityIdentifier = "axis-globe"
        accessibilityLabel = "Axis globe"
        let scene = SCNScene()
        axisRoot.simdOrientation = modelOrientation
        scene.rootNode.addChildNode(axisRoot)
        let hub = SCNNode(geometry: SCNSphere(radius: 0.12))
        hub.geometry?.firstMaterial?.diffuse.contents = UIColor.secondaryLabel
        axisRoot.addChildNode(hub)
        for axis in Self.axes {
            let stick = SCNNode(geometry: SCNCylinder(radius: 0.045, height: 0.75))
            stick.geometry?.firstMaterial?.diffuse.contents = axis.color
            stick.simdPosition = axis.direction * 0.375
            stick.simdOrientation = simd_quatf(from: [0, 1, 0], to: axis.direction)
            axisRoot.addChildNode(stick)
            axisRoot.addChildNode(cap("+" + axis.name, at: axis.direction, color: axis.color, label: axis.name, radius: 0.24))
            axisRoot.addChildNode(cap("-" + axis.name, at: -axis.direction * 0.85, color: axis.color.withAlphaComponent(0.45), label: nil, radius: 0.14))
        }
        let lens = SCNCamera()
        lens.usesOrthographicProjection = true
        lens.orthographicScale = 1.35
        eye.camera = lens
        scene.rootNode.addChildNode(eye)
        self.scene = scene
        pointOfView = eye
        autoenablesDefaultLighting = true
        delegate = self
        isPlaying = true
        rendersContinuously = true
        preferredFramesPerSecond = 60
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func cap(_ name: String, at position: SIMD3<Float>, color: UIColor, label: String?, radius: CGFloat) -> SCNNode {
        // A round badge that always faces the camera, with the axis letter on it.
        let node = SCNNode(geometry: SCNPlane(width: radius * 2, height: radius * 2))
        node.name = name
        node.simdPosition = position
        let material = node.geometry?.firstMaterial
        material?.diffuse.contents = Self.badge(label, color: color)
        material?.lightingModel = .constant
        material?.isDoubleSided = true
        material?.writesToDepthBuffer = false
        node.constraints = [SCNBillboardConstraint()]
        node.renderingOrder = label == nil ? 1 : 2
        return node
    }

    private static func badge(_ text: String?, color: UIColor) -> UIImage {
        let size = CGSize(width: 96, height: 96)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            color.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)).fill()
            guard let text else { return }
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 50, weight: .bold), .foregroundColor: UIColor.white]
            let string = text as NSString
            let box = string.size(withAttributes: attributes)
            string.draw(at: CGPoint(x: (size.width - box.width) / 2, y: (size.height - box.height) / 2), withAttributes: attributes)
        }
    }

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let main = follow?.pointOfView?.presentation else { return }
        let orientation = main.simdWorldOrientation
        eye.simdOrientation = orientation
        eye.simdPosition = orientation.act([0, 0, 3])
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let hits = hitTest(gesture.location(in: self), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
        guard let name = hits.lazy.compactMap({ $0.node.name }).first(where: { Self.direction(named: $0) != nil }),
              let direction = Self.direction(named: name) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onPick?(axisRoot.simdConvertVector(direction, to: nil))
    }
}
