import UIKit
import Foundation

// Serializes 3D thumbnail generation so scrolling folders with many STL/3MF/OBJ/SCAD files stays responsive.
actor Model3DThumbnailGate {
    static let shared = Model3DThumbnailGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run(_ body: @Sendable () async -> UIImage?) async -> UIImage? {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if !waiters.isEmpty {
                waiters.removeFirst().resume()
            } else {
                busy = false
            }
        }
        guard !Task.isCancelled else { return nil }
        return await body()
    }
}

// Fast, pure-CoreGraphics isometric shaded thumbnail generator for STL, 3MF, OBJ and small OpenSCAD files.
// Runs safely on background threads without requiring Metal/OpenGL contexts.
enum Model3DThumbnail {
    static let extensions: Set<String> = ["stl", "3mf", "obj", "scad"]
    private static let maxMeshBytes = 50 * 1024 * 1024
    private static let maxSCADBytes = 128 * 1024
    private static let maxRenderTriangles = 6_000

    static func handles(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func image(_ url: URL, side: CGFloat, dark: Bool) -> UIImage? {
        guard side > 4 else { return nil }
        let ext = url.pathExtension.lowercased()
        guard extensions.contains(ext) else { return nil }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if ext == "scad" {
            guard fileSize > 0, fileSize <= maxSCADBytes else { return nil }
            guard let doc = try? PlainTextFile.load(url),
                  let output = try? SCADDocument.evaluate(source: doc.text, folder: url.deletingLastPathComponent()) else {
                return nil
            }
            return render(surfaces: output.model.surfaces, zUp: output.model.zUp, side: side, dark: dark)
        }
        guard fileSize > 0, fileSize <= maxMeshBytes else { return nil }
        switch ext {
        case "stl":
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let positions = try? STLReader.read(data) else { return nil }
            return render(surfaces: [Model3D.Surface(positions: positions, ink: nil)], zUp: true, side: side, dark: dark)
        case "3mf":
            guard let surfaces = try? ThreeMFReader.read(url), !surfaces.isEmpty else { return nil }
            return render(surfaces: surfaces, zUp: true, side: side, dark: dark)
        case "obj":
            guard let positions = loadOBJPositions(url), positions.count >= 9 else { return nil }
            return render(surfaces: [Model3D.Surface(storage: positions, ink: nil)], zUp: false, side: side, dark: dark)
        default:
            return nil
        }
    }

    // Fast pure-Swift OBJ vertex + face parser for thumbnail previews.
    static func loadOBJPositions(_ url: URL) -> MeshPositions? {
        guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            return nil
        }
        var verts: [(Float, Float, Float)] = []
        var out: [Float] = []
        verts.reserveCapacity(1024)
        out.reserveCapacity(4096)

        text.enumerateLines { raw, stop in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("v ") {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    verts.append((x, y, z))
                }
            } else if line.hasPrefix("f ") {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 4 else { return }
                var indices: [Int] = []
                indices.reserveCapacity(parts.count - 1)
                for token in parts.dropFirst() {
                    let head = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? token
                    guard let rawIdx = Int(head) else { continue }
                    let idx = rawIdx > 0 ? rawIdx - 1 : verts.count + rawIdx
                    if verts.indices.contains(idx) { indices.append(idx) }
                }
                guard indices.count >= 3 else { return }
                let a = verts[indices[0]]
                for i in 1..<(indices.count - 1) {
                    let b = verts[indices[i]]
                    let c = verts[indices[i + 1]]
                    out.append(contentsOf: [a.0, a.1, a.2, b.0, b.1, b.2, c.0, c.1, c.2])
                    if out.count >= 9 * 100_000 { stop = true; return }
                }
            }
        }
        return out.count >= 9 ? .array(out) : nil
    }

    private struct ProjectedTri {
        let ax, ay, bx, by, cx, cy: Float
        let depth: Float
        let shade: Float
        let r, g, b: Float
    }

    static func render(surfaces: [Model3D.Surface], zUp: Bool, side: CGFloat, dark: Bool) -> UIImage? {
        let totalTris = surfaces.reduce(0) { $0 + $1.positions.count / 9 }
        guard totalTris > 0 else { return nil }
        let stride = max(1, totalTris / maxRenderTriangles)

        // Isometric view basis (yaw 35 deg, pitch 25 deg).
        let yaw: Float = 0.610865
        let pitch: Float = 0.436332
        let cy = cos(yaw), sy = sin(yaw)
        let cp = cos(pitch), sp = sin(pitch)

        // Directional light vector (upper-right-front, normalized).
        let lx: Float = 0.45, ly: Float = 0.70, lz: Float = 0.55
        let lLen = (lx * lx + ly * ly + lz * lz).squareRoot()
        let dlx = lx / lLen, dly = ly / lLen, dlz = lz / lLen

        @inline(__always)
        func toView(_ px: Float, _ py: Float, _ pz: Float) -> (Float, Float, Float) {
            // Convert Z-up to Y-up if needed: (x, z, -y)
            let x = px
            let y = zUp ? pz : py
            let z = zUp ? -py : pz
            let rx = x * cy + z * sy
            let rz = -x * sy + z * cy
            let py2 = y * cp - rz * sp
            let pz2 = y * sp + rz * cp
            return (rx, py2, pz2)
        }

        var tris: [ProjectedTri] = []
        tris.reserveCapacity(min(totalTris, maxRenderTriangles + 256))
        var minX = Float.infinity, maxX = -Float.infinity
        var minY = Float.infinity, maxY = -Float.infinity

        for surface in surfaces where surface.positions.count >= 9 {
            let baseColor: (Float, Float, Float) = {
                switch surface.ink {
                case let .rgb(r, g, b)?: return (Float(r) / 255, Float(g) / 255, Float(b) / 255)
                default: return dark ? (0.45, 0.78, 0.88) : (0.20, 0.58, 0.72)
                }
            }()
            let triCount = surface.positions.count / 9
            surface.positions.withFloats { buf in
                var i = 0
                while i < triCount {
                    let o = i * 9
                    let a = toView(buf[o], buf[o + 1], buf[o + 2])
                    let b = toView(buf[o + 3], buf[o + 4], buf[o + 5])
                    let c = toView(buf[o + 6], buf[o + 7], buf[o + 8])
                    guard a.0.isFinite, a.1.isFinite, b.0.isFinite, b.1.isFinite, c.0.isFinite, c.1.isFinite else {
                        i += stride
                        continue
                    }
                    minX = min(minX, a.0, b.0, c.0)
                    maxX = max(maxX, a.0, b.0, c.0)
                    minY = min(minY, a.1, b.1, c.1)
                    maxY = max(maxY, a.1, b.1, c.1)

                    let ux = b.0 - a.0, uy = b.1 - a.1, uz = b.2 - a.2
                    let vx = c.0 - a.0, vy = c.1 - a.1, vz = c.2 - a.2
                    let nx = uy * vz - uz * vy
                    let ny = uz * vx - ux * vz
                    let nz = ux * vy - uy * vx
                    let nLen = (nx * nx + ny * ny + nz * nz).squareRoot()
                    let dot = nLen > 1e-7 ? abs((nx * dlx + ny * dly + nz * dlz) / nLen) : 0.5
                    let shade = 0.34 + 0.66 * dot
                    let depth = (a.2 + b.2 + c.2) / 3.0
                    tris.append(ProjectedTri(
                        ax: a.0, ay: a.1, bx: b.0, by: b.1, cx: c.0, cy: c.1,
                        depth: depth, shade: shade,
                        r: baseColor.0, g: baseColor.1, b: baseColor.2
                    ))
                    i += stride
                }
            }
        }

        guard !tris.isEmpty, minX < maxX || minY < maxY else { return nil }
        tris.sort { $0.depth < $1.depth }

        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let bg = dark ? UIColor(white: 0.14, alpha: 1) : UIColor(white: 0.95, alpha: 1)
            cg.setFillColor(bg.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))

            let pad = side * 0.10
            let span = CGFloat(max(maxX - minX, maxY - minY, 1e-6))
            let scale = (side - pad * 2) / span
            let cx = CGFloat(minX + maxX) / 2
            let cy = CGFloat(minY + maxY) / 2
            let mid = side / 2

            for t in tris {
                let p1 = CGPoint(x: mid + (CGFloat(t.ax) - cx) * scale, y: mid - (CGFloat(t.ay) - cy) * scale)
                let p2 = CGPoint(x: mid + (CGFloat(t.bx) - cx) * scale, y: mid - (CGFloat(t.by) - cy) * scale)
                let p3 = CGPoint(x: mid + (CGFloat(t.cx) - cx) * scale, y: mid - (CGFloat(t.cy) - cy) * scale)
                cg.setFillColor(red: CGFloat(t.r * t.shade), green: CGFloat(t.g * t.shade), blue: CGFloat(t.b * t.shade), alpha: 1)
                cg.beginPath()
                cg.move(to: p1)
                cg.addLine(to: p2)
                cg.addLine(to: p3)
                cg.closePath()
                cg.fillPath()
            }
        }
    }
}
