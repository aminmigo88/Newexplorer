import Foundation
import SceneKit
import simd

/// The measuring modes of the 3D viewer, as in Bambu Studio's measure tool.
enum MeasureMode: Int, CaseIterable {
    case point, face, circle, edge

    var title: String {
        switch self {
        case .point: return "Point"
        case .face: return "Face"
        case .circle: return "Circle"
        case .edge: return "Edge"
        }
    }

    var hint: String {
        switch self {
        case .point: return "Tap two points on the model"
        case .face: return "Tap two flat faces"
        case .circle: return "Touch a round edge or the wall of a hole"
        case .edge: return "Touch an edge of the model"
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

/// A straight edge picked by a tap, from end to end, in model millimetres.
struct MeasuredEdge: Equatable, Sendable {
    var start: SIMD3<Float>
    var end: SIMD3<Float>
    var direction: SIMD3<Float> {
        let d = end - start
        let length = simd_length(d)
        return length > 0 ? d / length : [1, 0, 0]
    }
}

/// A curved sharp edge picked by a tap, such as the rim of a disc or the edge of a hole: its points in order
/// and the circle it follows. `closed` when it goes all the way round.
struct MeasuredRoundEdge: Equatable, Sendable {
    var points: [SIMD3<Float>]
    var closed: Bool
    var circle: MeasuredCircle
}

/// A sharp edge seen on screen near a finger: its two vertices, how far it is from the finger in screen
/// points, and the spot on it nearest the finger, in model millimetres.
struct ScreenEdge: Equatable, Sendable {
    var u: Int32
    var v: Int32
    var distance: Float
    var point: SIMD3<Float>
}

/// What a tap in Edge mode picks: a straight edge, or a round one.
enum EdgePick: Equatable, Sendable {
    case straight(MeasuredEdge)
    case round(MeasuredRoundEdge)
}

enum MeshMeasure {
    /// Faces or edges that differ by less than 1° are parallel.
    static let parallelCosine: Float = cos(1 * .pi / 180)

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
        let cosine = simd_dot(a.normal, b.normal)
        if abs(cosine) >= parallelCosine {
            // Nearly parallel faces are measured square to their shared direction.
            let shared = simd_normalize(a.normal + (cosine < 0 ? -b.normal : b.normal))
            let gap = abs(simd_dot(b.point - a.point, shared))
            return String(format: "Gap between faces %.3f mm\nParallel faces", gap)
        }
        let angle = acos(min(max(simd_dot(a.normal, b.normal), -1), 1)) * 180 / .pi
        return String(format: "Angle between faces %.1f°\nPoint distance %.3f mm", angle, simd_distance(a.point, b.point))
    }

    static func circleText(_ circle: MeasuredCircle) -> String {
        String(format: "Diameter %.3f mm\nRadius %.3f mm", circle.diameter, circle.radius)
    }

    /// Where the measurement between two edges runs: square across for parallel edges, otherwise
    /// between the closest points of the two edges.
    static func edgeLink(_ a: MeasuredEdge, _ b: MeasuredEdge) -> (from: SIMD3<Float>, to: SIMD3<Float>, parallel: Bool) {
        if abs(simd_dot(a.direction, b.direction)) >= parallelCosine {
            let offset = b.start - a.start
            let across = offset - a.direction * simd_dot(offset, a.direction)
            return (a.start, a.start + across, true)
        }
        let pair = closestPoints(a.start, a.end, b.start, b.end)
        return (pair.0, pair.1, false)
    }

    /// Parallel edges give the distance between them; other edges give the closest distance and the angle.
    static func edgeText(_ a: MeasuredEdge, _ b: MeasuredEdge) -> String {
        let link = edgeLink(a, b)
        let distance = simd_distance(link.from, link.to)
        if link.parallel {
            return String(format: "Distance between edges %.3f mm · parallel\n", distance) + deltaText(link.from, link.to)
        }
        let cosine = min(abs(simd_dot(a.direction, b.direction)), 1)
        let angle = acos(cosine) * 180 / .pi
        return String(format: "Closest distance %.3f mm · angle %.1f°\n", distance, angle) + deltaText(link.from, link.to)
    }

    /// The closest points between the segments p1–q1 and p2–q2.
    static func closestPoints(_ p1: SIMD3<Float>, _ q1: SIMD3<Float>, _ p2: SIMD3<Float>, _ q2: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let d1 = q1 - p1, d2 = q2 - p2, r = p1 - p2
        let a: Float = simd_dot(d1, d1), e: Float = simd_dot(d2, d2), f: Float = simd_dot(d2, r)
        let tiny: Float = 1e-12
        func clamp(_ x: Float) -> Float { min(max(x, 0), 1) }
        if a <= tiny && e <= tiny { return (p1, p2) }
        var s: Float = 0
        var t: Float = 0
        if a <= tiny {
            t = clamp(f / e)
        } else {
            let c: Float = simd_dot(d1, r)
            if e <= tiny {
                s = clamp(-c / a)
            } else {
                let b: Float = simd_dot(d1, d2)
                let denominator: Float = a * e - b * b
                s = denominator > tiny ? clamp((b * f - c * e) / denominator) : 0
                t = (b * s + f) / e
                if t < 0 {
                    t = 0
                    s = clamp(-c / a)
                } else if t > 1 {
                    t = 1
                    s = clamp((b - c) / a)
                }
            }
        }
        return (p1 + d1 * s, p2 + d2 * t)
    }

    /// The point of triangle abc nearest to p.
    static func closestPoint(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> SIMD3<Float> {
        let ab = b - a, ac = c - a, ap = p - a
        let d1: Float = simd_dot(ab, ap), d2: Float = simd_dot(ac, ap)
        if d1 <= 0 && d2 <= 0 { return a }
        let bp = p - b
        let d3: Float = simd_dot(ab, bp), d4: Float = simd_dot(ac, bp)
        if d3 >= 0 && d4 <= d3 { return b }
        let vc: Float = d1 * d4 - d3 * d2
        if vc <= 0 && d1 >= 0 && d3 <= 0 { return a + ab * (d1 / (d1 - d3)) }
        let cp = p - c
        let d5: Float = simd_dot(ab, cp), d6: Float = simd_dot(ac, cp)
        if d6 >= 0 && d5 <= d6 { return c }
        let vb: Float = d5 * d2 - d1 * d6
        if vb <= 0 && d2 >= 0 && d6 <= 0 { return a + ac * (d2 / (d2 - d6)) }
        let va: Float = d3 * d6 - d5 * d4
        let e1: Float = d4 - d3
        let e2: Float = d5 - d6
        if va <= 0 && e1 >= 0 && e2 >= 0 { return b + (c - b) * (e1 / (e1 + e2)) }
        let sum: Float = va + vb + vc
        guard sum != 0 else { return a }
        return a + ab * (vb / sum) + ac * (vc / sum)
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
        /// For each triangle as the file has it, its welded triangle, or -1 when welding dropped it.
        private var weldedFromRaw: [Int32] = []
        /// The triangles on each side of every edge, and the vertices each vertex shares an edge with.
        private var edgeFaces: [SIMD2<Int32>: [Int32]] = [:]
        private var links: [[Int32]] = []
        /// Every sharp edge of the shape, as the two vertices at its ends.
        private(set) var sharpEdges: [SIMD2<Int32>] = []
        /// The vertices at the ends of sharp edges, each once, and each sharp edge as two places in that list,
        /// in the same order as `sharpEdges`. A tap projects each of these vertices once, not once per edge.
        private(set) var sharpVertices: [Int32] = []
        private(set) var sharpEnds: [SIMD2<Int32>] = []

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
            var kept: [SIMD3<Int32>] = []
            var mapping = [Int32](repeating: -1, count: rawTriangles.count)
            for (i, t) in rawTriangles.enumerated() {
                guard raw.indices.contains(Int(t.x)), raw.indices.contains(Int(t.y)), raw.indices.contains(Int(t.z)) else { continue }
                let w = SIMD3<Int32>(remap[Int(t.x)], remap[Int(t.y)], remap[Int(t.z)])
                if w.x == w.y || w.y == w.z || w.x == w.z { continue }
                mapping[i] = Int32(kept.count)
                kept.append(w)
            }
            triangles = kept
            weldedFromRaw = mapping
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
            edgeFaces = edges
            let sharpCosine = cos(Float(30) * .pi / 180)
            sharpEdges = edges.compactMap { key, faces in
                if faces.count != 2 { return key }
                return abs(simd_dot(normals[Int(faces[0])], normals[Int(faces[1])])) < sharpCosine ? key : nil
            }
            var place: [Int32: Int32] = [:]
            var ends: [SIMD2<Int32>] = []
            var endVertices: [Int32] = []
            ends.reserveCapacity(sharpEdges.count)
            for key in sharpEdges {
                var pair = SIMD2<Int32>(0, 0)
                for side in 0..<2 {
                    let vertex = key[side]
                    if let known = place[vertex] {
                        pair[side] = known
                    } else {
                        let id = Int32(endVertices.count)
                        endVertices.append(vertex)
                        place[vertex] = id
                        pair[side] = id
                    }
                }
                ends.append(pair)
            }
            sharpVertices = endVertices
            sharpEnds = ends
            links = Array(repeating: [], count: positions.count)
            for key in edges.keys {
                links[Int(key.x)].append(key.y)
                links[Int(key.y)].append(key.x)
            }
        }

        /// The corners of a triangle.
        func corners(_ i: Int) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
            let t = triangles[i]
            return (positions[Int(t.x)], positions[Int(t.y)], positions[Int(t.z)])
        }

        /// How far a point is from a triangle.
        func distance(from point: SIMD3<Float>, toTriangle i: Int) -> Float {
            let (a, b, c) = corners(i)
            return simd_distance(point, MeshMeasure.closestPoint(point, a, b, c))
        }

        /// The triangle nearest to a point, measured to the triangle itself rather than its middle, so
        /// long thin triangles (common in STL files) are found correctly.
        func triangle(nearest point: SIMD3<Float>) -> Int? {
            var best: (Int, Float)?
            for i in triangles.indices {
                let d = distance(from: point, toTriangle: i)
                if best == nil || d < best!.1 { best = (i, d) }
            }
            return best?.0
        }

        /// The tapped triangle: the one SceneKit reports when it is really under the tap, otherwise the nearest.
        /// `rawIndex` counts triangles across all of the geometry's parts, before welding.
        func tappedTriangle(rawIndex: Int?, at point: SIMD3<Float>) -> Int? {
            if let rawIndex, weldedFromRaw.indices.contains(rawIndex) {
                let welded = Int(weldedFromRaw[rawIndex])
                if welded >= 0 && distance(from: point, toTriangle: welded) <= 0.05 { return welded }
            }
            return triangle(nearest: point)
        }

        /// Triangles joined to `start` while the surface bends by less than `maxBendDegrees` from one triangle
        /// to the next and `keep` allows them. Normals are compared either way round, as STL files don't
        /// always wind their triangles the same way.
        func region(from start: Int, maxBendDegrees: Float, limit: Int = 60_000, keep: (Int) -> Bool = { _ in true }) -> [Int] {
            guard triangles.indices.contains(start), keep(start) else { return [] }
            let minCosine = cos(maxBendDegrees * .pi / 180)
            var seen: Set<Int> = [start]
            var queue = [start]
            var head = 0
            while head < queue.count && queue.count < limit {
                let current = queue[head]
                head += 1
                for next in neighbours[current] {
                    let n = Int(next)
                    guard !seen.contains(n), abs(simd_dot(normals[current], normals[n])) >= minCosine, keep(n) else { continue }
                    seen.insert(n)
                    queue.append(n)
                }
            }
            return queue
        }

        /// The smooth surface around a triangle: the search stops at sharp edges.
        func smoothRegion(from start: Int, maxBendDegrees: Float = 40, limit: Int = 60_000) -> [Int] {
            region(from: start, maxBendDegrees: maxBendDegrees, limit: limit)
        }

        /// Fits a circle to the round surface around `start`. Nil when the surface is flat or isn't round.
        func circle(around start: Int) -> MeasuredCircle? {
            let rough = smoothRegion(from: start)
            guard rough.count >= 3, let roughAxis = turningAxis(of: rough) else { return nil }
            // Keep only the round wall itself, where normals are square to the axis (within about 6°), so
            // fillets and the flat faces around a hole don't spoil the fit.
            let wall = region(from: start, maxBendDegrees: 60) { abs(simd_dot(self.normals[$0], roughAxis)) < 0.1 }
            guard wall.count >= 3, let axis = MeshMeasure.normalAxis(wall.map { normals[$0] }) else { return nil }
            // A flat face has every normal the same; a round wall turns.
            let first = normals[start]
            let turns = wall.contains { simd_length(simd_cross(normals[$0], first)) > 0.09 }
            guard turns else { return nil }
            let along = wall.map { abs(simd_dot(normals[$0], axis)) }
            guard along.reduce(0, +) / Float(along.count) < 0.35 else { return nil }
            var used: Set<Int32> = []
            for i in wall {
                let t = triangles[i]
                used.insert(t.x); used.insert(t.y); used.insert(t.z)
            }
            let points = used.map { positions[Int($0)] }
            return MeshMeasure.fitCircle(points, axis: axis)
        }

        /// The line a round surface turns around. Each pair of neighbouring triangles that bends turns around
        /// some line; around a round wall nearly all of them turn around its axis, while a fillet or chamfer
        /// beside it turns around lines that point every which way. The line most pairs agree on wins.
        func turningAxis(of region: [Int]) -> SIMD3<Float>? {
            let inside = Set(region)
            var turns: [SIMD3<Float>] = []
            for i in region {
                for next in neighbours[i] where Int(next) > i && inside.contains(Int(next)) {
                    let c = simd_cross(normals[i], normals[Int(next)])
                    let length = simd_length(c)
                    if length > 0.017 { turns.append(c / length) }
                }
            }
            guard !turns.isEmpty else { return nil }
            let close = cos(Float(3) * .pi / 180)
            let voters = Array(turns.enumerated().filter { $0.offset % max(1, turns.count / 3000) == 0 }.map(\.element))
            let choices = Array(turns.enumerated().filter { $0.offset % max(1, turns.count / 300) == 0 }.map(\.element))
            var best: (SIMD3<Float>, Int)?
            for choice in choices {
                var votes = 0
                for other in voters where abs(simd_dot(choice, other)) >= close { votes += 1 }
                if best == nil || votes > best!.1 { best = (choice, votes) }
            }
            guard let winner = best?.0 else { return nil }
            var sum = SIMD3<Float>.zero
            for other in turns {
                let d = simd_dot(winner, other)
                if abs(d) >= close { sum += d < 0 ? -other : other }
            }
            let length = simd_length(sum)
            return length > 0 ? sum / length : winner
        }

        /// The whole flat face around a triangle, and its normal averaged over the face by area.
        /// Triangles count as the same face while they are within `toleranceDegrees` of the tapped one.
        func flatFace(from start: Int, toleranceDegrees: Float = 1) -> (normal: SIMD3<Float>, triangles: [Int])? {
            guard triangles.indices.contains(start) else { return nil }
            let base = normals[start]
            guard simd_length(base) > 0 else { return nil }
            let minCosine = cos(toleranceDegrees * .pi / 180)
            let face = region(from: start, maxBendDegrees: toleranceDegrees) { abs(simd_dot(self.normals[$0], base)) >= minCosine }
            var sum = SIMD3<Float>.zero
            for i in face {
                let (a, b, c) = corners(i)
                let n = simd_cross(b - a, c - a)
                sum += simd_dot(n, base) < 0 ? -n : n
            }
            let length = simd_length(sum)
            return length > 0 ? (sum / length, face) : nil
        }

        /// Whether the edge between two vertices is a sharp edge of the shape: the open edge of a surface,
        /// or a fold of more than `sharpDegrees`.
        func isSharp(_ u: Int32, _ v: Int32, sharpDegrees: Float = 30) -> Bool {
            guard let faces = edgeFaces[SIMD2(min(u, v), max(u, v))] else { return false }
            if faces.count != 2 { return true }
            return abs(simd_dot(normals[Int(faces[0])], normals[Int(faces[1])])) < cos(sharpDegrees * .pi / 180)
        }

        /// The straight sharp edge nearest to a tap on the triangle `start`, followed from end to end.
        func edge(near point: SIMD3<Float>, from start: Int, sharpDegrees: Float = 30) -> MeasuredEdge? {
            guard triangles.indices.contains(start) else { return nil }
            // The triangles around the tap, a few steps out.
            var seen: Set<Int> = [start]
            var ring = [start]
            for _ in 0..<4 where seen.count < 400 {
                var next: [Int] = []
                for i in ring { for n in neighbours[i] where !seen.contains(Int(n)) { seen.insert(Int(n)); next.append(Int(n)) } }
                ring = next
            }
            var best: (Int32, Int32, Float)?
            for i in seen {
                let t = triangles[i]
                for (u, v) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where isSharp(u, v, sharpDegrees: sharpDegrees) {
                    let a = positions[Int(u)], b = positions[Int(v)]
                    let d = simd_distance(point, MeshMeasure.closestPoints(point, point, a, b).1)
                    if best == nil || d < best!.2 { best = (u, v, d) }
                }
            }
            guard let found = best else { return nil }
            let a = positions[Int(found.0)], b = positions[Int(found.1)]
            let direction = simd_normalize(b - a)
            let end = follow(from: found.1, previous: found.0, direction: direction, sharpDegrees: sharpDegrees)
            let begin = follow(from: found.0, previous: found.1, direction: -direction, sharpDegrees: sharpDegrees)
            return MeasuredEdge(start: positions[Int(begin)], end: positions[Int(end)])
        }

        /// The sharp edge nearest a tap on triangle `start`. It looks at the triangles a few steps out, and
        /// also at every triangle within `reach` of the tap, so a tap a fingertip away from an edge still finds it.
        func sharpEdge(near point: SIMD3<Float>, from start: Int, reach: Float, sharpDegrees: Float = 30) -> (Int32, Int32)? {
            guard triangles.indices.contains(start) else { return nil }
            var seen: Set<Int> = [start]
            var queue = [start]
            var depth = [0]
            var head = 0
            while head < queue.count && queue.count < 6000 {
                let current = queue[head]
                let level = depth[head]
                head += 1
                for n in neighbours[current] where !seen.contains(Int(n)) {
                    let i = Int(n)
                    guard level < 4 || distance(from: point, toTriangle: i) <= reach else { continue }
                    seen.insert(i)
                    queue.append(i)
                    depth.append(level + 1)
                }
            }
            var best: (Int32, Int32, Float)?
            for i in queue {
                let t = triangles[i]
                for (u, v) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] where isSharp(u, v, sharpDegrees: sharpDegrees) {
                    let d = simd_distance(point, MeshMeasure.closestPoints(point, point, positions[Int(u)], positions[Int(v)]).1)
                    if best == nil || d < best!.2 { best = (u, v, d) }
                }
            }
            return best.map { ($0.0, $0.1) }
        }

        /// Follows sharp edges from the edge `u`–`v` both ways while each step bends by less than
        /// `maxTurnDegrees`, so it goes round a curve but stops at a corner. `closed` when it comes back round.
        func chain(_ u: Int32, _ v: Int32, sharpDegrees: Float = 30, maxTurnDegrees: Float = 40) -> (vertices: [Int32], closed: Bool) {
            let minCosine = cos(maxTurnDegrees * .pi / 180)
            var visited: Set<Int32> = [u, v]
            func walk(from vertex: Int32, previous: Int32) -> (path: [Int32], backToStart: Bool) {
                var path: [Int32] = []
                var current = vertex
                var before = previous
                for _ in 0..<100_000 {
                    let incoming = positions[Int(current)] - positions[Int(before)]
                    let inLength = simd_length(incoming)
                    guard inLength > 0 else { break }
                    var step: (Int32, Float)?
                    for other in links[Int(current)] where other != before && isSharp(current, other, sharpDegrees: sharpDegrees) {
                        let d = positions[Int(other)] - positions[Int(current)]
                        let length = simd_length(d)
                        guard length > 0 else { continue }
                        let c = simd_dot(d / length, incoming / inLength)
                        if c >= minCosine && (step == nil || c > step!.1) { step = (other, c) }
                    }
                    guard let next = step?.0 else { break }
                    if next == u || next == v { return (path, true) }
                    guard !visited.contains(next) else { break }
                    visited.insert(next)
                    path.append(next)
                    before = current
                    current = next
                }
                return (path, false)
            }
            let forward = walk(from: v, previous: u)
            if forward.backToStart { return ([u, v] + forward.path, true) }
            let backward = walk(from: u, previous: v)
            let back: [Int32] = Array(backward.path.reversed())
            return (back + [u, v] + forward.path, false)
        }

        /// What a tap in Edge mode picks: the nearest sharp edge, followed end to end. A curved one that follows a
        /// circle comes back round, with its circle; otherwise the straight edge under the tap.
        func pickEdge(near point: SIMD3<Float>, from start: Int, reach: Float, sharpDegrees: Float = 30) -> EdgePick? {
            guard let pair = sharpEdge(near: point, from: start, reach: reach, sharpDegrees: sharpDegrees) else { return nil }
            return pickEdge(pair.0, pair.1, sharpDegrees: sharpDegrees)
        }

        /// The edge that the sharp edge `u`–`v` belongs to, followed end to end: round with its circle when it
        /// follows one, otherwise the straight edge through `u`–`v`.
        func pickEdge(_ u: Int32, _ v: Int32, sharpDegrees: Float = 30) -> EdgePick? {
            guard positions.indices.contains(Int(u)), positions.indices.contains(Int(v)) else { return nil }
            let found = chain(u, v, sharpDegrees: sharpDegrees)
            let points = found.vertices.map { positions[Int($0)] }
            if MeshMeasure.isStraight(points), let first = points.first, let last = points.last {
                return .straight(MeasuredEdge(start: first, end: last))
            }
            if let round = MeshMeasure.roundEdge(points, closed: found.closed) { return .round(round) }
            // A straight stretch running into a curve: just the straight part under the tap.
            let direction = simd_normalize(positions[Int(v)] - positions[Int(u)])
            let end = follow(from: v, previous: u, direction: direction, sharpDegrees: sharpDegrees)
            let begin = follow(from: u, previous: v, direction: -direction, sharpDegrees: sharpDegrees)
            return .straight(MeasuredEdge(start: positions[Int(begin)], end: positions[Int(end)]))
        }

        /// The circle under a tap: the round wall when the tap is on one, otherwise the round edge nearest the tap
        /// (the rim of a disc or the edge of a hole, tapped on the edge itself or the flat face beside it).
        func circle(near point: SIMD3<Float>, from start: Int, reach: Float) -> MeasuredCircle? {
            if let wall = circle(around: start) { return wall }
            guard let pair = sharpEdge(near: point, from: start, reach: reach) else { return nil }
            let found = chain(pair.0, pair.1)
            return MeshMeasure.roundEdge(found.vertices.map { positions[Int($0)] }, closed: found.closed)?.circle
        }

        /// Walks along sharp edges that carry on in the same straight line, and returns the last vertex.
        private func follow(from vertex: Int32, previous: Int32, direction: SIMD3<Float>, sharpDegrees: Float) -> Int32 {
            let straight = cos(Float(2) * .pi / 180)
            var current = vertex
            var visited: Set<Int32> = [previous, vertex]
            for _ in 0..<100_000 {
                let here = positions[Int(current)]
                var step: Int32?
                for other in links[Int(current)] where !visited.contains(other) && isSharp(current, other, sharpDegrees: sharpDegrees) {
                    let d = positions[Int(other)] - here
                    let length = simd_length(d)
                    if length > 0 && simd_dot(d / length, direction) >= straight { step = other; break }
                }
                guard let next = step else { break }
                visited.insert(next)
                current = next
            }
            return current
        }
    }

    /// The axis that a set of surface normals turn around: the direction they vary least in.
    /// The direction square to the plane a set of points lies in: the one they spread out least along.
    static func planeNormal(_ points: [SIMD3<Float>]) -> SIMD3<Float>? {
        guard points.count >= 3 else { return nil }
        let middle = points.reduce(SIMD3<Float>.zero, +) / Float(points.count)
        var scatter = simd_float3x3()
        for p in points {
            let d = p - middle
            scatter += simd_float3x3(columns: (d * d.x, d * d.y, d * d.z))
        }
        return leastEigenvector(scatter)
    }

    /// Where a point lands on screen, in points from the top left, for a camera's `clip` matrix (model
    /// millimetres to clip space). Nil behind the camera. `depth` is the clip w, for perspective-correct steps.
    static func screenPoint(_ p: SIMD3<Float>, clip: simd_float4x4, viewport: SIMD2<Float>) -> (point: SIMD2<Float>, depth: Float)? {
        let c = clip * SIMD4<Float>(p.x, p.y, p.z, 1)
        guard c.w > 1e-6 else { return nil }
        let x: Float = (c.x / c.w + 1) / 2 * viewport.x
        let y: Float = (1 - c.y / c.w) / 2 * viewport.y
        return (SIMD2(x, y), c.w)
    }

    /// The sharp edges nearest a finger on screen, nearest first, at most `limit` of them. Each carries how far
    /// it is from the finger in screen points and the spot on the edge (in model millimetres) closest to it.
    static func screenEdges(_ mesh: Mesh, clip: simd_float4x4, viewport: SIMD2<Float>, touch: SIMD2<Float>,
                            limit: Int = 12) -> [ScreenEdge] {
        // Each end vertex is projected once; depth 0 marks one behind the camera.
        var projected = [SIMD3<Float>](repeating: .zero, count: mesh.sharpVertices.count)
        for (i, vertex) in mesh.sharpVertices.enumerated() {
            if let s = screenPoint(mesh.positions[Int(vertex)], clip: clip, viewport: viewport) {
                projected[i] = SIMD3(s.point.x, s.point.y, s.depth)
            }
        }
        var found: [ScreenEdge] = []
        var worst: Float = .infinity
        for (index, ends) in mesh.sharpEnds.enumerated() {
            let pa = projected[Int(ends.x)], pb = projected[Int(ends.y)]
            guard pa.z > 0, pb.z > 0 else { continue }
            let sa = SIMD2(pa.x, pa.y), sb = SIMD2(pb.x, pb.y)
            if found.count >= limit {
                // The edge lies inside the box around its ends, so it is at least this far from the touch.
                let gap = simd_max(simd_max(simd_min(sa, sb) - touch, touch - simd_max(sa, sb)), .zero)
                if simd_length(gap) >= worst { continue }
            }
            let span = sb - sa
            let lengthSquared = simd_length_squared(span)
            var t: Float = 0
            if lengthSquared > 0 { t = min(1, max(0, simd_dot(touch - sa, span) / lengthSquared)) }
            let distance = simd_distance(touch, sa + span * t)
            if found.count >= limit && distance >= worst { continue }
            // A step along the screen is not the same step along the edge when one end is nearer the camera.
            let weight: Float = t * pa.z + (1 - t) * pb.z
            let s: Float = weight > 0 ? t * pa.z / weight : t
            let key = mesh.sharpEdges[index]
            let a = mesh.positions[Int(key.x)], b = mesh.positions[Int(key.y)]
            found.append(ScreenEdge(u: key.x, v: key.y, distance: distance, point: a + (b - a) * s))
            if found.count > limit * 4 {
                found.sort { $0.distance < $1.distance }
                found.removeLast(found.count - limit)
                worst = found.last?.distance ?? .infinity
            }
        }
        found.sort { $0.distance < $1.distance }
        if found.count > limit { found.removeLast(found.count - limit) }
        return found
    }

    /// What a tap that finds nothing says, with how far the nearest edge is from the tap when it is known.
    static func missText(mode: MeasureMode, nearestMillimetres: Float?) -> String {
        let first = mode == .circle ? "No round edge under your finger" : "No edge under your finger"
        guard let nearestMillimetres else { return first + "\nTouch the model on or right next to an edge" }
        return first + String(format: "\nThe nearest edge is %.2f mm from where you touched", nearestMillimetres)
    }

    /// Whether points run along one straight line, within 0.5% of its length (at least 0.01 mm).
    static func isStraight(_ points: [SIMD3<Float>]) -> Bool {
        guard let first = points.first, let last = points.last else { return true }
        let span = last - first
        let length = simd_length(span)
        guard length > 0 else { return false }
        let direction = span / length
        let allowed = max(0.01, length * 0.005)
        for p in points {
            let d = p - first
            if simd_length(d - simd_dot(d, direction) * direction) > allowed { return false }
        }
        return true
    }

    /// The circle a curved edge follows, or nil when the edge is straight or not part of a circle.
    static func roundEdge(_ points: [SIMD3<Float>], closed: Bool) -> MeasuredRoundEdge? {
        guard points.count >= 5, !isStraight(points), let axis = planeNormal(points),
              let circle = fitCircle(points, axis: axis) else { return nil }
        return MeasuredRoundEdge(points: points, closed: closed, circle: circle)
    }

    static func roundEdgeText(_ edge: MeasuredRoundEdge) -> String {
        edge.closed
            ? circleText(edge.circle)
            : String(format: "Arc radius %.3f mm\nDiameter %.3f mm", edge.circle.radius, edge.circle.diameter)
    }

    static func normalAxis(_ normals: [SIMD3<Float>]) -> SIMD3<Float>? {
        var scatter = simd_float3x3()
        for n in normals {
            scatter += simd_float3x3(columns: (n * n.x, n * n.y, n * n.z))
        }
        return leastEigenvector(scatter)
    }

    /// Where triangle `faceIndex` of part `geometryIndex` sits among all of a geometry's triangles, as
    /// `raw(of:in:)` lists them. `starts` is the first triangle of each part.
    static func rawTriangleIndex(starts: [Int], geometryIndex: Int, faceIndex: Int) -> Int? {
        guard starts.indices.contains(geometryIndex), faceIndex >= 0 else { return nil }
        return starts[geometryIndex] + faceIndex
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
    /// `starts` is where each of the geometry's parts begins in `triangles`, to find a tapped triangle.
    static func raw(of node: SCNNode, in root: SCNNode) -> (positions: [SIMD3<Float>], triangles: [SIMD3<Int32>], starts: [Int])? {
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
        var starts: [Int] = []
        for element in geometry.elements {
            starts.append(triangles.count)
            guard element.primitiveType == .triangles else { continue }
            let size = element.bytesPerIndex
            let wanted = element.primitiveCount * 3
            // The 3D view draws its surfaces with no index list: corners 0, 1, 2 make the first triangle,
            // 3, 4, 5 the next, and so on. Reading only the index list found no triangles at all.
            if size <= 0 || element.data.count < wanted * size {
                var k = 0
                while k + 2 < min(wanted, positions.count) {
                    triangles.append(SIMD3(Int32(k), Int32(k + 1), Int32(k + 2)))
                    k += 3
                }
                continue
            }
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
        return (positions, triangles, starts)
    }
}
