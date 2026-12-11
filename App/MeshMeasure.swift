import Foundation
import SceneKit
import simd

/// The three measuring modes of the 3D viewer, as in Bambu Studio's measure tool.
enum MeasureMode: Int, CaseIterable {
    case point, face, circle

    var title: String {
        switch self {
        case .point: return "Point"
        case .face: return "Face"
        case .circle: return "Circle"
        }
    }

    var hint: String {
        switch self {
        case .point: return "Tap two points on the model"
        case .face: return "Tap two flat faces"
        case .circle: return "Tap the wall of a hole or a round edge"
        }
    }
}

/// A flat face picked by a tap: a point on it and its unit normal, in model millimetres.
struct MeasuredFace: Equatable, Sendable {
    var point: SIMD3<Float>
    var normal: SIMD3<Float>
}

/// A circle found on a round surface: its centre, unit axis and radius, in model millimetres.
struct MeasuredCircle: Equatable, Sendable {
    var center: SIMD3<Float>
    var axis: SIMD3<Float>
    var radius: Float
    var diameter: Float { radius * 2 }
}

enum MeshMeasure {
    /// Faces whose normals differ by less than this are parallel (about 1.8°).
    static let parallelCosine: Float = 0.9995

    /// "ΔX 1.20 · ΔY 0.00 · ΔZ 3.40 mm" between two points.
    static func deltaText(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> String {
        let d = simd_abs(b - a)
        return String(format: "ΔX %.2f · ΔY %.2f · ΔZ %.2f mm", d.x, d.y, d.z)
    }

    static func pointText(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> String {
        String(format: "Distance %.3f mm\n", simd_distance(a, b)) + deltaText(a, b)
    }

    /// Parallel faces give the gap between their planes; other faces give the angle between them.
    static func faceText(_ a: MeasuredFace, _ b: MeasuredFace) -> String {
        let cosine = abs(simd_dot(a.normal, b.normal))
        if cosine >= parallelCosine {
            let gap = abs(simd_dot(b.point - a.point, a.normal))
            return String(format: "Gap between faces %.3f mm\nParallel faces", gap)
        }
        let angle = acos(min(max(simd_dot(a.normal, b.normal), -1), 1)) * 180 / .pi
        return String(format: "Angle between faces %.1f°\nPoint distance %.3f mm", angle, simd_distance(a.point, b.point))
    }

    static func circleText(_ circle: MeasuredCircle) -> String {
        String(format: "Diameter %.3f mm\nRadius %.3f mm", circle.diameter, circle.radius)
    }

    static func twoCirclesText(_ a: MeasuredCircle, _ b: MeasuredCircle) -> String {
        String(format: "Centre distance %.3f mm · Ø %.2f / %.2f\n", simd_distance(a.center, b.center), a.diameter, b.diameter)
            + deltaText(a.center, b.center)
    }

    // MARK: - Finding a circle on a mesh

    /// A triangle mesh with welded vertices, in model millimetres.
    struct Mesh: Sendable {
        let positions: [SIMD3<Float>]
        let triangles: [SIMD3<Int32>]
        private(set) var normals: [SIMD3<Float>] = []
        private var neighbours: [[Int32]] = []

        /// Welds vertices that sit at the same spot (STL files repeat them for every triangle).
        init(positions raw: [SIMD3<Float>], triangles rawTriangles: [SIMD3<Int32>]) {
            var index: [SIMD3<Int32>: Int32] = [:]
            var welded: [SIMD3<Float>] = []
            var remap = [Int32](repeating: 0, count: raw.count)
            for (i, p) in raw.enumerated() {
                let key = SIMD3<Int32>(Int32((p.x * 1000).rounded()), Int32((p.y * 1000).rounded()), Int32((p.z * 1000).rounded()))
                if let found = index[key] { remap[i] = found }
                else {
                    let id = Int32(welded.count)
                    index[key] = id
                    welded.append(p)
                    remap[i] = id
                }
            }
            positions = welded
            triangles = rawTriangles.compactMap { t in
                guard raw.indices.contains(Int(t.x)), raw.indices.contains(Int(t.y)), raw.indices.contains(Int(t.z)) else { return nil }
                let w = SIMD3<Int32>(remap[Int(t.x)], remap[Int(t.y)], remap[Int(t.z)])
                return (w.x == w.y || w.y == w.z || w.x == w.z) ? nil : w
            }
            normals = triangles.map { t in
                let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
                let n = simd_cross(b - a, c - a)
                let length = simd_length(n)
                return length > 0 ? n / length : .zero
            }
            var edges: [SIMD2<Int32>: [Int32]] = [:]
            for (i, t) in triangles.enumerated() {
                for (u, v) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] {
                    edges[SIMD2(min(u, v), max(u, v)), default: []].append(Int32(i))
                }
            }
            neighbours = Array(repeating: [], count: triangles.count)
            for list in edges.values where list.count > 1 {
                for a in list { for b in list where a != b { neighbours[Int(a)].append(b) } }
            }
        }

        /// The triangle nearest to a point (used to find the tapped one).
        func triangle(nearest point: SIMD3<Float>) -> Int? {
            var best: (Int, Float)?
            for (i, t) in triangles.enumerated() {
                let c = (positions[Int(t.x)] + positions[Int(t.y)] + positions[Int(t.z)]) / 3
                let d = simd_distance_squared(c, point)
                if best == nil || d < best!.1 { best = (i, d) }
            }
            return best?.0
        }

        /// The smooth surface around a triangle: neighbours are added while the surface bends by less than
        /// `maxBendDegrees` from one triangle to the next, so the search stops at sharp edges.
        func smoothRegion(from start: Int, maxBendDegrees: Float = 40, limit: Int = 60_000) -> [Int] {
            guard triangles.indices.contains(start) else { return [] }
            let minCosine = cos(maxBendDegrees * .pi / 180)
            var seen: Set<Int> = [start]
            var queue = [start]
            var head = 0
            while head < queue.count && queue.count < limit {
                let current = queue[head]
                head += 1
                for next in neighbours[current] {
                    let n = Int(next)
                    guard !seen.contains(n), simd_dot(normals[current], normals[n]) >= minCosine else { continue }
                    seen.insert(n)
                    queue.append(n)
                }
            }
            return queue
        }

        /// Fits a circle to the round surface around `start`. Nil when the surface is flat or isn't round.
        func circle(around start: Int) -> MeasuredCircle? {
            let region = smoothRegion(from: start)
            guard region.count >= 3 else { return nil }
            // Normals of a cylinder all lie across its axis: the axis is the direction they vary least in.
            var scatter = simd_float3x3()
            for i in region {
                let n = normals[i]
                scatter += simd_float3x3(columns: (n * n.x, n * n.y, n * n.z))
            }
            guard let axis = MeshMeasure.leastEigenvector(scatter) else { return nil }
            // A flat face has every normal on its axis; that isn't a circle.
            let along = region.map { abs(simd_dot(normals[$0], axis)) }
            guard along.reduce(0, +) / Float(along.count) < 0.35 else { return nil }
            var used: Set<Int32> = []
            for i in region {
                let t = triangles[i]
                used.insert(t.x); used.insert(t.y); used.insert(t.z)
            }
            let points = used.map { positions[Int($0)] }
            return MeshMeasure.fitCircle(points, axis: axis)
        }
    }

    /// The eigenvector of the smallest eigenvalue of a symmetric 3×3 matrix (Jacobi rotations).
    static func leastEigenvector(_ m: simd_float3x3) -> SIMD3<Float>? {
        var a = [[Double]](repeating: [0, 0, 0], count: 3)
        for c in 0..<3 { for r in 0..<3 { a[r][c] = Double(m[c][r]) } }
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<50 {
            var p = 0, q = 1
            var largest = abs(a[0][1])
            if abs(a[0][2]) > largest { largest = abs(a[0][2]); p = 0; q = 2 }
            if abs(a[1][2]) > largest { largest = abs(a[1][2]); p = 1; q = 2 }
            if largest < 1e-12 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1 : -1) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            for k in 0..<3 {
                let akp = a[k][p], akq = a[k][q]
                a[k][p] = c * akp - s * akq
                a[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = a[p][k], aqk = a[q][k]
                a[p][k] = c * apk - s * aqk
                a[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = v[k][p], vkq = v[k][q]
                v[k][p] = c * vkp - s * vkq
                v[k][q] = s * vkp + c * vkq
            }
        }
        let smallest = (0..<3).min { a[$0][$0] < a[$1][$1] } ?? 0
        let vector = SIMD3<Float>(Float(v[0][smallest]), Float(v[1][smallest]), Float(v[2][smallest]))
        let length = simd_length(vector)
        return length > 0 ? vector / length : nil
    }

    /// Least-squares circle through points seen along `axis`. Nil when the points don't lie on a circle.
    static func fitCircle(_ points: [SIMD3<Float>], axis: SIMD3<Float>) -> MeasuredCircle? {
        guard points.count >= 3 else { return nil }
        let w = simd_normalize(axis)
        let helper: SIMD3<Float> = abs(w.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(w, helper))
        let v = simd_cross(w, u)
        let origin = points.reduce(SIMD3<Float>.zero, +) / Float(points.count)
        // Solve x² + y² + D·x + E·y + F = 0 by least squares.
        var ata = [[Double]](repeating: [0, 0, 0], count: 3)
        var atb = [Double](repeating: 0, count: 3)
        var flat: [(Double, Double)] = []
        for p in points {
            let d = p - origin
            let x = Double(simd_dot(d, u)), y = Double(simd_dot(d, v))
            flat.append((x, y))
            let row = [x, y, 1.0]
            let rhs = -(x * x + y * y)
            for i in 0..<3 {
                atb[i] += row[i] * rhs
                for j in 0..<3 { ata[i][j] += row[i] * row[j] }
            }
        }
        guard let sol = solve3(ata, atb) else { return nil }
        let cx: Double = -sol[0] / 2, cy: Double = -sol[1] / 2
        let r2: Double = cx * cx + cy * cy - sol[2]
        guard r2 > 0 else { return nil }
        let r = r2.squareRoot()
        // Every point should sit on the circle: allow 3% of the radius, at least 0.02 mm.
        var worst = 0.0
        for (x, y) in flat {
            let dx: Double = x - cx
            let dy: Double = y - cy
            let off: Double = abs((dx * dx + dy * dy).squareRoot() - r)
            worst = max(worst, off)
        }
        guard worst <= max(r * 0.03, 0.02) else { return nil }
        let center3 = origin + u * Float(cx) + v * Float(cy)
        // Put the centre halfway along the round surface's length.
        let heights = points.map { simd_dot($0 - center3, w) }
        let mid = ((heights.min() ?? 0) + (heights.max() ?? 0)) / 2
        return MeasuredCircle(center: center3 + w * mid, axis: w, radius: Float(r))
    }

    private static func solve3(_ m: [[Double]], _ b: [Double]) -> [Double]? {
        var a = m
        var x = b
        for col in 0..<3 {
            guard let pivot = (col..<3).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[pivot][col]) > 1e-12 else { return nil }
            a.swapAt(col, pivot); x.swapAt(col, pivot)
            for row in 0..<3 where row != col {
                let f = a[row][col] / a[col][col]
                for k in col..<3 { a[row][k] -= f * a[col][k] }
                x[row] -= f * x[col]
            }
        }
        return (0..<3).map { x[$0] / a[$0][$0] }
    }

    // MARK: - Reading SceneKit geometry

    /// The triangles of one geometry, with positions in `root`'s space (model millimetres).
    static func mesh(of node: SCNNode, in root: SCNNode) -> Mesh? {
        raw(of: node, in: root).map { Mesh(positions: $0.positions, triangles: $0.triangles) }
    }

    /// The positions and triangle indices of one geometry, before welding.
    static func raw(of node: SCNNode, in root: SCNNode) -> (positions: [SIMD3<Float>], triangles: [SIMD3<Int32>])? {
        guard let geometry = node.geometry,
              let source = geometry.sources(for: .vertex).first,
              source.usesFloatComponents, source.bytesPerComponent == 4, source.componentsPerVector >= 3 else { return nil }
        let transform = node.simdConvertTransform(matrix_identity_float4x4, to: root)
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(source.vectorCount)
        source.data.withUnsafeBytes { raw in
            for i in 0..<source.vectorCount {
                let base = source.dataOffset + i * source.dataStride
                guard base + 12 <= raw.count else { break }
                let x = raw.loadUnaligned(fromByteOffset: base, as: Float.self)
                let y = raw.loadUnaligned(fromByteOffset: base + 4, as: Float.self)
                let z = raw.loadUnaligned(fromByteOffset: base + 8, as: Float.self)
                let p = transform * SIMD4<Float>(x, y, z, 1)
                positions.append(SIMD3(p.x, p.y, p.z))
            }
        }
        var triangles: [SIMD3<Int32>] = []
        for element in geometry.elements where element.primitiveType == .triangles {
            let size = element.bytesPerIndex
            element.data.withUnsafeBytes { raw in
                func index(_ k: Int) -> Int32 {
                    switch size {
                    case 1: return Int32(raw.load(fromByteOffset: k, as: UInt8.self))
                    case 2: return Int32(raw.loadUnaligned(fromByteOffset: k * 2, as: UInt16.self))
                    default: return Int32(truncatingIfNeeded: raw.loadUnaligned(fromByteOffset: k * 4, as: UInt32.self))
                    }
                }
                let count = min(element.primitiveCount * 3, raw.count / max(size, 1))
                var k = 0
                while k + 2 < count {
                    triangles.append(SIMD3(index(k), index(k + 1), index(k + 2)))
                    k += 3
                }
            }
        }
        guard !triangles.isEmpty else { return nil }
        return (positions, triangles)
    }
}
