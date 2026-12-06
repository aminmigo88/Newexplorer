// Fast OpenSCAD 3D preview & STL mesh kernel backed by Manifold + Clipper2.

#include "SCADManifold.h"
#include "CADInternal.h"

#include "manifold/common.h"
#include "manifold/cross_section.h"
#include "manifold/manifold.h"
#include "manifold/polygon.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <map>
#include <memory>
#include <new>
#include <tuple>
#include <vector>

struct SCADFastShape {
    manifold::Manifold solid;
    manifold::CrossSection section;
    // Fallback triangle Soup if a user polyhedron/imported STL is non-manifold.
    std::vector<float> fallbackTriangles;
    bool is2D = false;
};

struct SCADFastList {
    std::vector<const SCADFastShape *> items;
};

namespace {

struct FastPart {
    int parent;
    std::string name;
    int color;
    std::shared_ptr<SCADFastShape> leaf;
};

constexpr double kFastEps = 1e-8;

bool isCancelled(const CADCancel *token) {
    return token && token->stopped.load();
}

SCADFastShape *wrapSolid(manifold::Manifold &&m) {
    SCADFastShape *out = new (std::nothrow) SCADFastShape();
    if (!out) return nullptr;
    out->solid = std::move(m);
    out->is2D = false;
    return out;
}

SCADFastShape *wrapSection(manifold::CrossSection &&cs) {
    SCADFastShape *out = new (std::nothrow) SCADFastShape();
    if (!out) return nullptr;
    out->section = std::move(cs);
    out->is2D = true;
    return out;
}

SCADFastShape *emptyFast(bool is2D = false) {
    SCADFastShape *out = new (std::nothrow) SCADFastShape();
    if (out) out->is2D = is2D;
    return out;
}

manifold::OpType toOpType(int op) {
    switch (op) {
    case 1: return manifold::OpType::Subtract;
    case 2: return manifold::OpType::Intersect;
    default: return manifold::OpType::Add;
    }
}

int defaultSegs(double r, int requested) {
    if (requested >= 3) return requested;
    // Smooth CAD-like default when $fn == 0.
    int segs = static_cast<int>(std::ceil(std::clamp(r * 6.0, 24.0, 96.0)));
    return (segs + 3) & ~3;
}

}  // namespace

struct SCADFastScene {
    std::vector<FastPart> parts;
};

extern "C" SCADFastShape *SCADFastMakeBox(double dx, double dy, double dz, int centered) {
    if (!std::isfinite(dx) || !std::isfinite(dy) || !std::isfinite(dz) || dx <= kFastEps || dy <= kFastEps || dz <= kFastEps) {
        return emptyFast(false);
    }
    try {
        return wrapSolid(manifold::Manifold::Cube(manifold::vec3(dx, dy, dz), centered != 0));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastMakeSphere(double r, int segments) {
    if (!std::isfinite(r) || r <= kFastEps) return emptyFast(false);
    try {
        int segs = defaultSegs(r, segments);
        if (segments >= 3 && segments <= 24) {
            // Match OpenSCAD UV-sphere layout for explicit low-poly $fn.
            int lon = segments;
            int lat = std::max(2, (segments + 1) / 2);
            manifold::MeshGL64 mesh;
            mesh.numProp = 3;
            // South pole (index 0), north pole (index 1), intermediate rings.
            auto pushV = [&](double x, double y, double z) -> uint64_t {
                uint64_t id = mesh.vertProperties.size() / 3;
                mesh.vertProperties.push_back(x);
                mesh.vertProperties.push_back(y);
                mesh.vertProperties.push_back(z);
                return id;
            };
            uint64_t south = pushV(0, 0, -r);
            uint64_t north = pushV(0, 0, r);
            std::vector<std::vector<uint64_t>> rings(lat - 1, std::vector<uint64_t>(lon));
            for (int i = 1; i < lat; ++i) {
                double phi = -0.5 * manifold::kPi + manifold::kPi * static_cast<double>(i) / lat;
                double z = r * std::sin(phi), rc = r * std::cos(phi);
                for (int j = 0; j < lon; ++j) {
                    double th = 2.0 * manifold::kPi * static_cast<double>(j) / lon;
                    rings[i - 1][j] = pushV(rc * std::cos(th), rc * std::sin(th), z);
                }
            }
            auto pushTri = [&](uint64_t a, uint64_t b, uint64_t c) {
                mesh.triVerts.push_back(a);
                mesh.triVerts.push_back(b);
                mesh.triVerts.push_back(c);
            };
            for (int j = 0; j < lon; ++j) {
                int jn = (j + 1) % lon;
                pushTri(south, rings[0][jn], rings[0][j]);
                pushTri(rings[lat - 2][j], rings[lat - 2][jn], north);
            }
            for (int i = 0; i + 1 < lat - 1; ++i) {
                for (int j = 0; j < lon; ++j) {
                    int jn = (j + 1) % lon;
                    pushTri(rings[i][j], rings[i][jn], rings[i + 1][jn]);
                    pushTri(rings[i][j], rings[i + 1][jn], rings[i + 1][j]);
                }
            }
            return wrapSolid(manifold::Manifold(mesh));
        }
        return wrapSolid(manifold::Manifold::Sphere(r, segs));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastMakeCylinder(double h, double r1, double r2, int centered, int segments) {
    if (!std::isfinite(h) || !std::isfinite(r1) || !std::isfinite(r2) || h <= kFastEps || r1 < 0 || r2 < 0 || (r1 <= kFastEps && r2 <= kFastEps)) {
        return emptyFast(false);
    }
    try {
        int segs = defaultSegs(std::max(r1, r2), segments);
        if (r1 <= kFastEps) {
            // Inverted cone: apex at bottom (z = 0 or -h/2), base r2 at top.
            manifold::Manifold cone = manifold::Manifold::Cylinder(h, r2, 0.0, segs, true).Mirror(manifold::vec3(0, 0, 1));
            if (!centered) cone = cone.Translate(manifold::vec3(0, 0, h * 0.5));
            return wrapSolid(std::move(cone));
        }
        return wrapSolid(manifold::Manifold::Cylinder(h, r1, r2, segs, centered != 0));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastMakePolyhedron(const double *points, int pointCount,
                                                 const int *faceIndices, const int *faceCounts, int faceCount) {
    if (!points || pointCount < 3 || !faceIndices || !faceCounts || faceCount < 1) return emptyFast(false);
    try {
        manifold::MeshGL64 mesh;
        mesh.numProp = 3;
        mesh.vertProperties.assign(points, points + pointCount * 3);
        std::vector<float> fallback;
        int cursor = 0;
        for (int f = 0; f < faceCount; ++f) {
            int cnt = faceCounts[f];
            if (cnt < 3) { cursor += std::max(cnt, 0); continue; }
            std::vector<int> ring;
            ring.reserve(cnt);
            bool ok = true;
            for (int k = 0; k < cnt; ++k) {
                int idx = faceIndices[cursor + k];
                if (idx < 0 || idx >= pointCount) { ok = false; break; }
                ring.push_back(idx);
            }
            cursor += cnt;
            if (!ok || ring.size() < 3) continue;
            // OpenSCAD polyhedron faces wind CW from outside; reverse to CCW.
            std::reverse(ring.begin(), ring.end());
            auto emitTri = [&](int a, int b, int c) {
                if (a == b || b == c || c == a) return;
                mesh.triVerts.push_back(static_cast<uint64_t>(a));
                mesh.triVerts.push_back(static_cast<uint64_t>(b));
                mesh.triVerts.push_back(static_cast<uint64_t>(c));
                for (int vi : {a, b, c}) {
                    fallback.push_back(static_cast<float>(points[vi * 3]));
                    fallback.push_back(static_cast<float>(points[vi * 3 + 1]));
                    fallback.push_back(static_cast<float>(points[vi * 3 + 2]));
                }
            };
            if (ring.size() == 3) {
                emitTri(ring[0], ring[1], ring[2]);
            } else {
                // Compute Newell normal and project onto the face plane for concave-safe triangulation.
                double nx = 0, ny = 0, nz = 0;
                const size_t rn = ring.size();
                for (size_t k = 0; k < rn; ++k) {
                    int i0 = ring[k], i1 = ring[(k + 1) % rn];
                    double x0 = points[i0 * 3], y0 = points[i0 * 3 + 1], z0 = points[i0 * 3 + 2];
                    double x1 = points[i1 * 3], y1 = points[i1 * 3 + 1], z1 = points[i1 * 3 + 2];
                    nx += (y0 - y1) * (z0 + z1);
                    ny += (z0 - z1) * (x0 + x1);
                    nz += (x0 - x1) * (y0 + y1);
                }
                double nlen = std::sqrt(nx * nx + ny * ny + nz * nz);
                bool triangulated = false;
                if (nlen > 1e-12) {
                    nx /= nlen; ny /= nlen; nz /= nlen;
                    double ax = std::abs(nx) < 0.9 ? 1.0 : 0.0;
                    double ay = std::abs(nx) < 0.9 ? 0.0 : 1.0;
                    double az = 0.0;
                    // U = normalize(A x N), V = N x U so (U, V, N) is right-handed (U x V = N).
                    double ux = ay * nz - az * ny;
                    double uy = az * nx - ax * nz;
                    double uz = ax * ny - ay * nx;
                    double ulen = std::sqrt(ux * ux + uy * uy + uz * uz);
                    if (ulen > 1e-12) {
                        ux /= ulen; uy /= ulen; uz /= ulen;
                        double vx = ny * uz - nz * uy;
                        double vy = nz * ux - nx * uz;
                        double vz = nx * uy - ny * ux;
                        double ox = points[ring[0] * 3];
                        double oy = points[ring[0] * 3 + 1];
                        double oz = points[ring[0] * 3 + 2];
                        manifold::SimplePolygon poly2D;
                        poly2D.reserve(rn);
                        for (int idx : ring) {
                            double dx = points[idx * 3] - ox;
                            double dy = points[idx * 3 + 1] - oy;
                            double dz = points[idx * 3 + 2] - oz;
                            poly2D.push_back({dx * ux + dy * uy + dz * uz, dx * vx + dy * vy + dz * vz});
                        }
                        auto tris = manifold::Triangulate({poly2D});
                        if (!tris.empty()) {
                            for (const auto &t : tris) {
                                if (t[0] >= 0 && static_cast<size_t>(t[0]) < rn &&
                                    t[1] >= 0 && static_cast<size_t>(t[1]) < rn &&
                                    t[2] >= 0 && static_cast<size_t>(t[2]) < rn) {
                                    emitTri(ring[t[0]], ring[t[1]], ring[t[2]]);
                                }
                            }
                            triangulated = true;
                        }
                    }
                }
                if (!triangulated) {
                    for (size_t k = 1; k + 1 < rn; ++k) {
                        emitTri(ring[0], ring[k], ring[k + 1]);
                    }
                }
            }
        }
        mesh.Merge();
        manifold::Manifold m(mesh);
        if (m.Status() == manifold::Manifold::Error::NoError && !m.IsEmpty()) {
            return wrapSolid(std::move(m));
        }
        SCADFastShape *out = emptyFast(false);
        if (out) out->fallbackTriangles = std::move(fallback);
        return out;
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastFromTriangles(const float *positions, long floatCount) {
    if (!positions || floatCount < 9) return emptyFast(false);
    try {
        long triCount = floatCount / 9;
        manifold::MeshGL64 mesh;
        mesh.numProp = 3;
        std::map<std::tuple<long long, long long, long long>, uint64_t> weld;
        auto getVert = [&](float x, float y, float z) -> uint64_t {
            auto key = std::make_tuple(std::llround(x * 1e5), std::llround(y * 1e5), std::llround(z * 1e5));
            auto it = weld.find(key);
            if (it != weld.end()) return it->second;
            uint64_t id = mesh.vertProperties.size() / 3;
            mesh.vertProperties.push_back(x);
            mesh.vertProperties.push_back(y);
            mesh.vertProperties.push_back(z);
            weld.emplace(key, id);
            return id;
        };
        for (long t = 0; t < triCount; ++t) {
            const float *p = positions + t * 9;
            uint64_t a = getVert(p[0], p[1], p[2]);
            uint64_t b = getVert(p[3], p[4], p[5]);
            uint64_t c = getVert(p[6], p[7], p[8]);
            if (a == b || b == c || c == a) continue;
            mesh.triVerts.push_back(a);
            mesh.triVerts.push_back(b);
            mesh.triVerts.push_back(c);
        }
        mesh.Merge();
        manifold::Manifold m(mesh);
        if (m.Status() == manifold::Manifold::Error::NoError && !m.IsEmpty()) {
            return wrapSolid(std::move(m));
        }
        SCADFastShape *out = emptyFast(false);
        if (out) out->fallbackTriangles.assign(positions, positions + triCount * 9);
        return out;
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastMakeCircle2D(double r, int segments) {
    if (!std::isfinite(r) || r <= kFastEps) return emptyFast(true);
    try {
        return wrapSection(manifold::CrossSection::Circle(r, defaultSegs(r, segments)));
    } catch (...) {
        return emptyFast(true);
    }
}

extern "C" SCADFastShape *SCADFastMakeSquare2D(double dx, double dy, int centered) {
    if (!std::isfinite(dx) || !std::isfinite(dy) || dx <= kFastEps || dy <= kFastEps) return emptyFast(true);
    try {
        return wrapSection(manifold::CrossSection::Square(manifold::vec2(dx, dy), centered != 0));
    } catch (...) {
        return emptyFast(true);
    }
}

extern "C" SCADFastShape *SCADFastMakePolygon2D(const double *points, int pointCount,
                                                const int *ringIndices, const int *ringCounts, int ringCount,
                                                int nonZeroFill) {
    if (!points || pointCount < 3) return emptyFast(true);
    try {
        manifold::Polygons polys;
        if (!ringIndices || !ringCounts || ringCount <= 0) {
            manifold::SimplePolygon ring;
            ring.reserve(pointCount);
            for (int i = 0; i < pointCount; ++i) ring.push_back({points[i * 2], points[i * 2 + 1]});
            polys.push_back(std::move(ring));
        } else {
            int cursor = 0;
            for (int r = 0; r < ringCount; ++r) {
                int cnt = ringCounts[r];
                manifold::SimplePolygon ring;
                for (int k = 0; k < cnt; ++k) {
                    int idx = ringIndices[cursor + k];
                    if (idx >= 0 && idx < pointCount) ring.push_back({points[idx * 2], points[idx * 2 + 1]});
                }
                cursor += std::max(cnt, 0);
                if (ring.size() >= 3) polys.push_back(std::move(ring));
            }
        }
        auto rule = nonZeroFill ? manifold::CrossSection::FillRule::NonZero : manifold::CrossSection::FillRule::EvenOdd;
        return wrapSection(manifold::CrossSection(polys, rule));
    } catch (...) {
        return emptyFast(true);
    }
}

extern "C" SCADFastShape *SCADFastLinearExtrude(const SCADFastShape *shape2D, double height, int centered,
                                                double twistDegrees, double scaleX, double scaleY,
                                                int slices, const CADCancel *token) {
    if (!shape2D || !shape2D->is2D || shape2D->section.IsEmpty() || !std::isfinite(height) || height <= kFastEps) {
        return emptyFast(false);
    }
    if (isCancelled(token)) return emptyFast(false);
    if (!std::isfinite(scaleX) || !std::isfinite(scaleY) || scaleX < 0 || scaleY < 0) return emptyFast(false);
    try {
        // Manifold::Extrude adds 1 internally (nDivisions = extra intermediate cross-sections),
        // so slices == 1 -> nDivisions = 0, slices == N -> nDivisions = N - 1.
        int divs = 0;
        if (slices > 0) {
            divs = std::clamp(slices - 1, 0, 240);
        } else if (std::abs(twistDegrees) > 1e-6) {
            divs = std::clamp(static_cast<int>(std::ceil(std::abs(twistDegrees) / 8.0)) - 1, 0, 240);
        }
        double sx = scaleX, sy = scaleY;
        if ((sx <= kFastEps) != (sy <= kFastEps)) {
            sx = std::max(sx, 1e-5);
            sy = std::max(sy, 1e-5);
        }
        manifold::Manifold ext = manifold::Manifold::Extrude(
            shape2D->section.ToPolygons(),
            height,
            divs,
            -twistDegrees,
            manifold::vec2(sx, sy)
        );
        if (centered) ext = ext.Translate(manifold::vec3(0, 0, -height * 0.5));
        return wrapSolid(std::move(ext));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastRotateExtrude(const SCADFastShape *shape2D, double angleDegrees,
                                                int segments, const CADCancel *token) {
    if (!shape2D || !shape2D->is2D || shape2D->section.IsEmpty() || !std::isfinite(angleDegrees) || std::abs(angleDegrees) <= kFastEps) {
        return emptyFast(false);
    }
    if (isCancelled(token)) return emptyFast(false);
    try {
        double clamped = std::clamp(angleDegrees, -360.0, 360.0);
        manifold::CrossSection prof = shape2D->section;
        manifold::Rect b = prof.Bounds();
        if (b.max.x <= kFastEps && b.min.x < -kFastEps) {
            prof = prof.Mirror(manifold::vec2(1, 0));
            b = prof.Bounds();
        }
        int segs = defaultSegs(std::max(std::abs(b.max.x), 1.0), segments);
        if (segments == 0 && std::abs(clamped) < 360.0) {
            segs = std::max(3, static_cast<int>(std::ceil(segs * std::abs(clamped) / 360.0)));
        }
        manifold::Manifold rev = manifold::Manifold::Revolve(prof.ToPolygons(), segs, std::abs(clamped));
        if (clamped < 0) {
            rev = rev.Mirror(manifold::vec3(0, 1, 0));
        }
        return wrapSolid(std::move(rev));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastProjection2D(const SCADFastShape *shape3D, int cutAtZ0, const CADCancel *token) {
    if (!shape3D || isCancelled(token)) return emptyFast(true);
    if (shape3D->is2D) return wrapSection(manifold::CrossSection(shape3D->section));
    if (shape3D->solid.IsEmpty()) return emptyFast(true);
    try {
        manifold::Polygons polys = cutAtZ0 ? shape3D->solid.Slice(0.0) : shape3D->solid.Project();
        return wrapSection(manifold::CrossSection(polys, manifold::CrossSection::FillRule::Positive));
    } catch (...) {
        return emptyFast(true);
    }
}

extern "C" SCADFastShape *SCADFastOffset2D(const SCADFastShape *shape2D, double delta, int roundJoin,
                                           int segments, const CADCancel *token) {
    if (!shape2D || !shape2D->is2D || shape2D->section.IsEmpty() || !std::isfinite(delta) || isCancelled(token)) {
        return emptyFast(true);
    }
    if (std::abs(delta) <= kFastEps) return wrapSection(manifold::CrossSection(shape2D->section));
    try {
        auto jt = roundJoin ? manifold::CrossSection::JoinType::Round : manifold::CrossSection::JoinType::Miter;
        int segs = roundJoin ? defaultSegs(std::abs(delta), segments) : 0;
        return wrapSection(shape2D->section.Offset(delta, jt, 2.0, segs));
    } catch (...) {
        return emptyFast(true);
    }
}

extern "C" SCADFastShape *SCADFastTransform(const SCADFastShape *shape, const double m[16]) {
    if (!shape || !m) return emptyFast(shape ? shape->is2D : false);
    for (int i = 0; i < 16; ++i) {
        if (!std::isfinite(m[i])) return emptyFast(shape->is2D);
    }
    try {
        // Pure 2D transforms ignore Z translation (m[11]) in OpenSCAD so 2D shapes stay extrudable in XY.
        bool stays2D = shape->is2D &&
            std::abs(m[8]) <= 1e-9 && std::abs(m[9]) <= 1e-9 &&
            std::abs(m[2]) <= 1e-9 && std::abs(m[6]) <= 1e-9;
        if (stays2D) {
            manifold::mat2x3 m2({m[0], m[4]}, {m[1], m[5]}, {m[3], m[7]});
            return wrapSection(shape->section.Transform(m2));
        }
        if (shape->is2D) {
            // A 2D shape rotated out of the XY plane: give it a hairline 0.05 mm thickness so 3D view can show it.
            manifold::Manifold slab = manifold::Manifold::Extrude(shape->section.ToPolygons(), 0.05, 0)
                .Translate(manifold::vec3(0, 0, -0.025));
            manifold::mat3x4 m3({m[0], m[4], m[8]},
                                {m[1], m[5], m[9]},
                                {m[2], m[6], m[10]},
                                {m[3], m[7], m[11]});
            return wrapSolid(slab.Transform(m3));
        }
        if (!shape->solid.IsEmpty()) {
            manifold::mat3x4 m3({m[0], m[4], m[8]},
                                {m[1], m[5], m[9]},
                                {m[2], m[6], m[10]},
                                {m[3], m[7], m[11]});
            return wrapSolid(shape->solid.Transform(m3));
        }
        if (!shape->fallbackTriangles.empty()) {
            SCADFastShape *out = emptyFast(false);
            if (!out) return nullptr;
            const auto &src = shape->fallbackTriangles;
            out->fallbackTriangles.resize(src.size());
            double det = m[0] * (m[5] * m[10] - m[6] * m[9])
                       - m[1] * (m[4] * m[10] - m[6] * m[8])
                       + m[2] * (m[4] * m[9] - m[5] * m[8]);
            for (size_t i = 0; i + 8 < src.size(); i += 9) {
                for (int v = 0; v < 3; ++v) {
                    double x = src[i + v * 3], y = src[i + v * 3 + 1], z = src[i + v * 3 + 2];
                    out->fallbackTriangles[i + v * 3]     = static_cast<float>(m[0] * x + m[1] * y + m[2] * z + m[3]);
                    out->fallbackTriangles[i + v * 3 + 1] = static_cast<float>(m[4] * x + m[5] * y + m[6] * z + m[7]);
                    out->fallbackTriangles[i + v * 3 + 2] = static_cast<float>(m[8] * x + m[9] * y + m[10] * z + m[11]);
                }
                if (det < 0) {
                    for (int c = 0; c < 3; ++c) {
                        std::swap(out->fallbackTriangles[i + 3 + c], out->fallbackTriangles[i + 6 + c]);
                    }
                }
            }
            return out;
        }
        return emptyFast(false);
    } catch (...) {
        return emptyFast(shape->is2D);
    }
}

extern "C" SCADFastList *SCADFastListCreate(void) {
    return new (std::nothrow) SCADFastList();
}

extern "C" void SCADFastListAdd(SCADFastList *list, const SCADFastShape *shape) {
    if (list && shape) list->items.push_back(shape);
}

extern "C" void SCADFastListFree(SCADFastList *list) {
    delete list;
}

extern "C" SCADFastShape *SCADFastBoolean(int op, const SCADFastList *list, const CADCancel *token) {
    if (!list || list->items.empty() || isCancelled(token)) return emptyFast(false);
    const auto &shapes = list->items;
    auto hasGeometry = [](const SCADFastShape *s) {
        if (!s) return false;
        return s->is2D ? !s->section.IsEmpty() : (!s->solid.IsEmpty() || !s->fallbackTriangles.empty());
    };
    bool is2D = shapes[0] ? shapes[0]->is2D : false;
    if (op == 0) {
        for (const auto *s : shapes) {
            if (hasGeometry(s)) {
                is2D = s->is2D;
                break;
            }
        }
    }
    try {
        if (op == 1 && !hasGeometry(shapes[0])) {
            return emptyFast(is2D);
        }
        if (op == 2) {
            for (const auto *s : shapes) {
                if (!hasGeometry(s)) return emptyFast(is2D);
            }
        }
        if (is2D) {
            std::vector<manifold::CrossSection> sections;
            sections.reserve(shapes.size());
            for (const auto *s : shapes) {
                if (s && s->is2D && !s->section.IsEmpty()) sections.push_back(s->section);
            }
            if (sections.empty()) return emptyFast(true);
            return wrapSection(manifold::CrossSection::BatchBoolean(sections, toOpType(op)));
        }
        std::vector<manifold::Manifold> solids;
        solids.reserve(shapes.size());
        std::vector<float> fallbackSoup;
        for (size_t i = 0; i < shapes.size(); ++i) {
            const auto *s = shapes[i];
            if (!s || s->is2D) continue;
            if (!s->solid.IsEmpty()) solids.push_back(s->solid);
            if (!s->fallbackTriangles.empty() && (op == 0 || (op == 1 && i == 0))) {
                fallbackSoup.insert(fallbackSoup.end(), s->fallbackTriangles.begin(), s->fallbackTriangles.end());
            }
        }
        if (solids.empty() && fallbackSoup.empty()) return emptyFast(false);
        SCADFastShape *out = solids.empty()
            ? emptyFast(false)
            : wrapSolid(manifold::Manifold::BatchBoolean(solids, toOpType(op)));
        if (out && !fallbackSoup.empty()) {
            out->fallbackTriangles = std::move(fallbackSoup);
        }
        return out;
    } catch (...) {
        return emptyFast(is2D);
    }
}

extern "C" SCADFastShape *SCADFastHull(const SCADFastList *list, const CADCancel *token) {
    if (!list || list->items.empty() || isCancelled(token)) return emptyFast(false);
    const auto &shapes = list->items;
    bool all2D = true;
    int validCount = 0;
    for (const auto *s : shapes) {
        if (!s) continue;
        if (s->is2D && !s->section.IsEmpty()) { ++validCount; }
        else if (!s->is2D && !s->solid.IsEmpty()) { ++validCount; all2D = false; }
    }
    if (validCount == 0) return emptyFast(false);
    try {
        if (all2D) {
            std::vector<manifold::CrossSection> sections;
            for (const auto *s : shapes) {
                if (s && s->is2D && !s->section.IsEmpty()) sections.push_back(s->section);
            }
            return wrapSection(manifold::CrossSection::Hull(sections));
        }
        std::vector<manifold::Manifold> solids;
        for (const auto *s : shapes) {
            if (s && !s->is2D && !s->solid.IsEmpty()) solids.push_back(s->solid);
        }
        return wrapSolid(manifold::Manifold::Hull(solids));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" SCADFastShape *SCADFastMinkowski(const SCADFastShape *a, const SCADFastShape *b, const CADCancel *token) {
    if (!a || !b || isCancelled(token)) return emptyFast(false);
    try {
        if (a->is2D && b->is2D) {
            if (a->section.IsEmpty() || b->section.IsEmpty()) return emptyFast(true);
            auto pa = a->section.ToPolygons();
            auto pb = b->section.ToPolygons();
            auto ta = manifold::Triangulate(pa);
            auto tb = manifold::Triangulate(pb);
            auto flatVerts = [](const manifold::Polygons &polys) {
                std::vector<manifold::vec2> v;
                for (const auto &r : polys) v.insert(v.end(), r.begin(), r.end());
                return v;
            };
            auto va = flatVerts(pa);
            auto vb = flatVerts(pb);
            std::vector<manifold::CrossSection> cells;
            for (const auto &triA : ta) {
                if (isCancelled(token)) return emptyFast(true);
                for (const auto &triB : tb) {
                    manifold::SimplePolygon pts;
                    pts.reserve(9);
                    for (int i = 0; i < 3; ++i) {
                        for (int j = 0; j < 3; ++j) {
                            pts.push_back(va[triA[i]] + vb[triB[j]]);
                        }
                    }
                    cells.push_back(manifold::CrossSection::Hull(pts));
                }
            }
            if (cells.empty()) return emptyFast(true);
            return wrapSection(manifold::CrossSection::BatchBoolean(cells, manifold::OpType::Add));
        }

        if (a->solid.IsEmpty() || b->solid.IsEmpty()) return emptyFast(false);
        auto partsA = a->solid.Decompose();
        auto partsB = b->solid.Decompose();
        std::vector<manifold::Manifold> hulls;
        for (const auto &ca : partsA) {
            if (isCancelled(token)) return emptyFast(false);
            manifold::MeshGL64 ma = ca.GetMeshGL64();
            size_t na = ma.NumVert();
            size_t stepA = std::max<size_t>(1, na / 128);
            for (const auto &cb : partsB) {
                manifold::MeshGL64 mb = cb.GetMeshGL64();
                size_t nb = mb.NumVert();
                size_t stepB = std::max<size_t>(1, nb / 64);
                std::vector<manifold::vec3> sumPts;
                sumPts.reserve((na / stepA + 1) * (nb / stepB + 1));
                for (size_t i = 0; i < na; i += stepA) {
                    auto va = ma.GetVertPos(i);
                    for (size_t j = 0; j < nb; j += stepB) {
                        sumPts.push_back(va + mb.GetVertPos(j));
                    }
                }
                manifold::Manifold h = manifold::Manifold::Hull(sumPts);
                if (!h.IsEmpty()) hulls.push_back(std::move(h));
            }
        }
        if (hulls.empty()) return emptyFast(false);
        return wrapSolid(manifold::Manifold::BatchBoolean(hulls, manifold::OpType::Add));
    } catch (...) {
        return emptyFast(false);
    }
}

extern "C" int SCADFastShapeIsEmpty(const SCADFastShape *shape) {
    if (!shape) return 1;
    if (shape->is2D) return shape->section.IsEmpty() ? 1 : 0;
    return (shape->solid.IsEmpty() && shape->fallbackTriangles.empty()) ? 1 : 0;
}

extern "C" int SCADFastShapeIs2D(const SCADFastShape *shape) {
    return (shape && shape->is2D) ? 1 : 0;
}

extern "C" void SCADFastFreeShape(SCADFastShape *shape) {
    delete shape;
}

extern "C" SCADFastScene *SCADFastSceneCreate(void) {
    return new (std::nothrow) SCADFastScene();
}

extern "C" int SCADFastSceneAddPart(SCADFastScene *scene, int parent, const char *name, int color, const SCADFastShape *leafShape) {
    if (!scene) return -1;
    int id = static_cast<int>(scene->parts.size());
    std::string label = (name && name[0]) ? std::string(name) : ("Part " + std::to_string(id + 1));
    std::shared_ptr<SCADFastShape> copy;
    if (leafShape && !SCADFastShapeIsEmpty(leafShape)) {
        copy = std::make_shared<SCADFastShape>(*leafShape);
    }
    scene->parts.push_back({parent, std::move(label), color, std::move(copy)});
    return id;
}

extern "C" CADMesh *SCADFastSceneToMesh(const SCADFastScene *scene, long maxTriangles, const CADCancel *token) {
    CADMesh *result = static_cast<CADMesh *>(std::calloc(1, sizeof(CADMesh)));
    if (!result) return nullptr;
    if (!scene || scene->parts.empty()) {
        result->status = CADStatusEmpty;
        return result;
    }

    try {
        auto assembly = std::make_unique<CADAssembly>();
        assembly->parts.reserve(scene->parts.size());

        std::vector<float> allTris;
        long totalTriangles = 0;

        for (size_t i = 0; i < scene->parts.size(); ++i) {
            if (isCancelled(token)) {
                result->status = CADStatusCancelled;
                return result;
            }
            const auto &part = scene->parts[i];
            assembly->parts.push_back({part.parent, part.name, TopoDS_Shape(), part.color});
            if (!part.leaf) continue;

            long startFloat = static_cast<long>(allTris.size());
            if (part.leaf->is2D) {
                auto polys = part.leaf->section.ToPolygons();
                auto tris = manifold::Triangulate(polys);
                std::vector<manifold::vec2> verts;
                for (const auto &ring : polys) verts.insert(verts.end(), ring.begin(), ring.end());
                if (totalTriangles + static_cast<long>(tris.size()) > maxTriangles) {
                    result->status = CADStatusTooBig;
                    return result;
                }
                for (const auto &t : tris) {
                    for (int k = 0; k < 3; ++k) {
                        const auto &v = verts[t[k]];
                        allTris.push_back(static_cast<float>(v.x));
                        allTris.push_back(static_cast<float>(v.y));
                        allTris.push_back(0.0f);
                    }
                }
                totalTriangles += static_cast<long>(tris.size());
            } else if (!part.leaf->solid.IsEmpty()) {
                manifold::MeshGL mesh = part.leaf->solid.GetMeshGL();
                long numTri = static_cast<long>(mesh.NumTri());
                if (totalTriangles + numTri > maxTriangles) {
                    result->status = CADStatusTooBig;
                    return result;
                }
                allTris.reserve(allTris.size() + static_cast<size_t>(numTri) * 9);
                const size_t stride = mesh.numProp;
                for (long t = 0; t < numTri; ++t) {
                    for (int k = 0; k < 3; ++k) {
                        uint32_t vid = mesh.triVerts[static_cast<size_t>(t) * 3 + k];
                        size_t base = static_cast<size_t>(vid) * stride;
                        allTris.push_back(mesh.vertProperties[base]);
                        allTris.push_back(mesh.vertProperties[base + 1]);
                        allTris.push_back(mesh.vertProperties[base + 2]);
                    }
                }
                totalTriangles += numTri;
            } else if (!part.leaf->fallbackTriangles.empty()) {
                long numTri = static_cast<long>(part.leaf->fallbackTriangles.size() / 9);
                if (totalTriangles + numTri > maxTriangles) {
                    result->status = CADStatusTooBig;
                    return result;
                }
                allTris.insert(allTris.end(), part.leaf->fallbackTriangles.begin(), part.leaf->fallbackTriangles.end());
                totalTriangles += numTri;
            }

            long usedFloats = static_cast<long>(allTris.size()) - startFloat;
            if (usedFloats > 0) {
                assembly->spans.push_back({static_cast<int>(i), part.color, 0, startFloat, usedFloats});
            }
        }

        if (allTris.empty()) {
            result->status = CADStatusEmpty;
            return result;
        }
        result->triangles = static_cast<float *>(std::malloc(allTris.size() * sizeof(float)));
        if (!result->triangles) {
            result->status = CADStatusNoMemory;
            return result;
        }
        std::copy(allTris.begin(), allTris.end(), result->triangles);
        result->triangleFloats = static_cast<long>(allTris.size());
        result->assembly = assembly.release();
        result->status = CADStatusRead;
        return result;
    } catch (const std::bad_alloc &) {
        result->status = CADStatusNoMemory;
        return result;
    } catch (...) {
        result->status = CADStatusUnreadable;
        return result;
    }
}

extern "C" void SCADFastSceneFree(SCADFastScene *scene) {
    delete scene;
}
