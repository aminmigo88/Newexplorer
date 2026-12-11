import Foundation
import simd

/// The dark lines that make a 3D model easy to read: thin lines on its sharp edges and an outline
/// around it, whether or not the edge there is sharp. Flat faces stacked on each other stand apart
/// this way, with no patchy shadows on the flat faces.
enum ModelOutline {
    /// Folds sharper than this get a line.
    static let sharpDegrees: Float = 30
    /// Models with more triangles than this get no lines, so they stay smooth to turn.
    static let maxTriangles = 300_000
    /// How thick the outline is, as a share of the distance to the camera (about half a point on a phone).
    static let outlineWidth: Float = 0.0006

    struct Result: Sendable {
        /// The corners, welded, each with a smooth normal that points out of the shape.
        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        /// Three point numbers per triangle, every triangle turned the same way round.
        var triangles: [Int32] = []
        /// Two point numbers per sharp edge.
        var edges: [Int32] = []
    }

    private struct EdgeUse {
        var first: Int32
        var second: Int32 = -1
        var count: Int32 = 1
    }

    private static func key(_ u: Int32, _ v: Int32) -> Int64 {
        (Int64(min(u, v)) << 32) | Int64(max(u, v))
    }

    /// Whether the triangle goes from `u` straight to `v`.
    private static func runs(_ t: SIMD3<Int32>, _ u: Int32, _ v: Int32) -> Bool {
        (t.x == u && t.y == v) || (t.y == u && t.z == v) || (t.z == u && t.x == v)
    }

    /// Lines for triangles given as x, y and z of each corner, three corners per triangle.
    /// Several lists make one shape, so a seam between two of them gets no line unless it is sharp.
    static func make(_ lists: [MeshPositions], sharpDegrees: Float = ModelOutline.sharpDegrees) -> Result? {
        // Corners closer than a millionth of the model's size are the same corner.
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for list in lists {
            list.withFloats { f in
                var i = 0
                while i + 2 < f.count {
                    let p = SIMD3<Float>(f[i], f[i + 1], f[i + 2])
                    if p.x.isFinite && p.y.isFinite && p.z.isFinite {
                        low = simd_min(low, p)
                        high = simd_max(high, p)
                    }
                    i += 3
                }
            }
        }
        guard low.x <= high.x else { return nil }
        let step = max(simd_length(high - low), 1e-6) * 1e-6

        var index: [SIMD3<Int64>: Int32] = [:]
        var points: [SIMD3<Float>] = []
        var triangles: [SIMD3<Int32>] = []
        func corner(_ p: SIMD3<Float>) -> Int32 {
            let q = (p - low) / step
            let k = SIMD3<Int64>(Int64(q.x.rounded()), Int64(q.y.rounded()), Int64(q.z.rounded()))
            if let found = index[k] { return found }
            let id = Int32(points.count)
            index[k] = id
            points.append(p)
            return id
        }
        for list in lists {
            list.withFloats { f in
                var i = 0
                while i + 8 < f.count {
                    let a = SIMD3<Float>(f[i], f[i + 1], f[i + 2])
                    let b = SIMD3<Float>(f[i + 3], f[i + 4], f[i + 5])
                    let c = SIMD3<Float>(f[i + 6], f[i + 7], f[i + 8])
                    i += 9
                    let sum = a + b + c
                    guard sum.x.isFinite && sum.y.isFinite && sum.z.isFinite else { continue }
                    let t = SIMD3<Int32>(corner(a), corner(b), corner(c))
                    if t.x == t.y || t.y == t.z || t.x == t.z { continue }
                    triangles.append(t)
                }
            }
        }
        guard !triangles.isEmpty else { return nil }

        var edges: [Int64: EdgeUse] = [:]
        for (i, t) in triangles.enumerated() {
            for (u, v) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] {
                let k = key(u, v)
                if var use = edges[k] {
                    if use.count == 1 { use.second = Int32(i) }
                    use.count += 1
                    edges[k] = use
                } else {
                    edges[k] = EdgeUse(first: Int32(i))
                }
            }
        }

        orient(&triangles, points: points, edges: edges)

        var faceNormals: [SIMD3<Float>] = []
        faceNormals.reserveCapacity(triangles.count)
        var normals = [SIMD3<Float>](repeating: .zero, count: points.count)
        for t in triangles {
            let a = points[Int(t.x)], b = points[Int(t.y)], c = points[Int(t.z)]
            // Longer for bigger triangles, so each corner's normal leans toward its bigger faces.
            let n = simd_cross(b - a, c - a)
            normals[Int(t.x)] += n
            normals[Int(t.y)] += n
            normals[Int(t.z)] += n
            let length = simd_length(n)
            faceNormals.append(length > 0 ? n / length : .zero)
        }
        for i in normals.indices {
            let length = simd_length(normals[i])
            normals[i] = length > 0 ? normals[i] / length : .zero
        }

        let sharp = cos(sharpDegrees * .pi / 180)
        var lines: [Int32] = []
        for (k, use) in edges {
            let u = Int32(truncatingIfNeeded: k >> 32), v = Int32(truncatingIfNeeded: k & 0xFFFF_FFFF)
            var draw = use.count != 2
            if !draw {
                let n1 = faceNormals[Int(use.first)], n2 = faceNormals[Int(use.second)]
                if n1 != .zero && n2 != .zero { draw = simd_dot(n1, n2) < sharp }
            }
            if draw {
                lines.append(u)
                lines.append(v)
            }
        }

        var flat: [Int32] = []
        flat.reserveCapacity(triangles.count * 3)
        for t in triangles {
            flat.append(t.x)
            flat.append(t.y)
            flat.append(t.z)
        }
        return Result(points: points, normals: normals, triangles: flat, edges: lines)
    }

    /// Turns every triangle the same way round as the ones it shares an edge with, then turns each
    /// closed piece so its triangles face outward. Files often have a few triangles the wrong way.
    private static func orient(_ triangles: inout [SIMD3<Int32>], points: [SIMD3<Float>], edges: [Int64: EdgeUse]) {
        var seen = [Bool](repeating: false, count: triangles.count)
        for start in triangles.indices where !seen[start] {
            seen[start] = true
            var piece = [start]
            var next = 0
            while next < piece.count {
                let i = piece[next]
                next += 1
                let t = triangles[i]
                for (u, v) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] {
                    guard let use = edges[key(u, v)], use.count == 2 else { continue }
                    let other = Int(use.first) == i ? Int(use.second) : Int(use.first)
                    guard other >= 0, !seen[other] else { continue }
                    // A neighbour turned the same way runs along the shared edge the other way.
                    if runs(triangles[other], u, v) { triangles[other] = SIMD3(triangles[other].x, triangles[other].z, triangles[other].y) }
                    seen[other] = true
                    piece.append(other)
                }
            }
            // Measured from a corner of the piece, so far-off coordinates keep their precision.
            let origin = points[Int(triangles[start].x)]
            var volume: Float = 0
            for i in piece {
                let t = triangles[i]
                let a = points[Int(t.x)] - origin, b = points[Int(t.y)] - origin, c = points[Int(t.z)] - origin
                volume += simd_dot(a, simd_cross(b, c))
            }
            if volume < 0 {
                for i in piece { triangles[i] = SIMD3(triangles[i].x, triangles[i].z, triangles[i].y) }
            }
        }
    }
}
