import SceneKit
import UIKit
import simd

/// The small X/Y/Z globe in the corner of the 3D viewer: a see-through ball with the axes inside.
/// It turns with the model; dragging it turns the model, and tapping an axis looks along it.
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
    /// Called while the ball is dragged, with the turn in radians: sideways, then up and down.
    var onDrag: ((Float, Float) -> Void)?

    /// How far a drag of one point turns the model, in radians.
    nonisolated static let dragTurn: Float = 0.02

    /// Moves a camera around its target: `yaw` turns around the up axis and `pitch` tips it up or down,
    /// stopping just short of straight above or below. `offset` is the camera's place relative to the target.
    nonisolated static func orbit(offset: SIMD3<Float>, yaw: Float, pitch: Float) -> SIMD3<Float> {
        let r = max(simd_length(offset), 0.0001)
        let azimuth = atan2(offset.x, offset.z) - yaw
        let elevation = max(-1.55, min(1.55, asin(max(-1, min(1, offset.y / r))) + pitch))
        let flat = r * cos(elevation)
        return SIMD3<Float>(flat * sin(azimuth), r * sin(elevation), flat * cos(azimuth))
    }

    /// Turns a camera around its target like a trackball, the way Google Earth turns the globe: `yaw` turns
    /// around the camera's own up direction and `pitch` around its own right direction, so a drag keeps
    /// turning the same way on screen with no stop at the top or bottom.
    nonisolated static func trackball(position: SIMD3<Float>, orientation: simd_quatf, target: SIMD3<Float>,
                                      yaw: Float, pitch: Float) -> (position: SIMD3<Float>, orientation: simd_quatf) {
        let up = orientation.act(SIMD3<Float>(0, 1, 0))
        let right = orientation.act(SIMD3<Float>(1, 0, 0))
        let turn = simd_quatf(angle: -yaw, axis: up) * simd_quatf(angle: -pitch, axis: right)
        return (target + turn.act(position - target), simd_normalize(turn * orientation))
    }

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
        addBall(to: scene)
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
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
        accessibilityHint = "Drag to turn the model. Tap an axis to look along it."
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func addBall(to scene: SCNScene) {
        // A faint glass ball, with an outline that always faces you and a few lines of latitude
        // and longitude that turn with the model, so it reads as a globe.
        let ball = SCNNode(geometry: SCNSphere(radius: 1.08))
        ball.name = "globe-ball"
        let glass = ball.geometry?.firstMaterial
        glass?.diffuse.contents = UIColor.systemGray.withAlphaComponent(0.16)
        glass?.lightingModel = .constant
        glass?.writesToDepthBuffer = false
        glass?.isDoubleSided = false
        ball.renderingOrder = -1
        scene.rootNode.addChildNode(ball)

        let outline = SCNNode()
        outline.constraints = [SCNBillboardConstraint()]
        outline.addChildNode(line(radius: 1.08, thickness: 0.025, alpha: 0.55, turn: simd_quatf(angle: .pi / 2, axis: [1, 0, 0])))
        scene.rootNode.addChildNode(outline)

        let grid: [simd_quatf] = [
            simd_quatf(angle: 0, axis: [0, 1, 0]),
            simd_quatf(angle: .pi / 2, axis: [1, 0, 0]),
            simd_quatf(angle: .pi / 2, axis: [0, 0, 1])
        ]
        for turn in grid { axisRoot.addChildNode(line(radius: 1.08, thickness: 0.012, alpha: 0.28, turn: turn)) }
    }

    private func line(radius: CGFloat, thickness: CGFloat, alpha: CGFloat, turn: simd_quatf) -> SCNNode {
        let node = SCNNode(geometry: SCNTorus(ringRadius: radius, pipeRadius: thickness))
        let material = node.geometry?.firstMaterial
        material?.diffuse.contents = UIColor.secondaryLabel.withAlphaComponent(alpha)
        material?.lightingModel = .constant
        material?.writesToDepthBuffer = false
        node.simdOrientation = turn
        node.renderingOrder = 0
        return node
    }

    private var lastDrag = CGPoint.zero

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.translation(in: self)
        if gesture.state == .began { lastDrag = .zero }
        let dx = Float(point.x - lastDrag.x)
        let dy = Float(point.y - lastDrag.y)
        lastDrag = point
        guard gesture.state == .began || gesture.state == .changed else { return }
        onDrag?(dx * Self.dragTurn, dy * Self.dragTurn)
    }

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
