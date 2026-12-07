// OpenSCAD B-Rep geometry kernel and STEP/STP exporter backed by Open CASCADE Technology.

#include "SCADShape.h"
#include "CADInternal.h"

#include "manifold/cross_section.h"

#include <BRepAdaptor_Curve.hxx>
#include <BRepAlgoAPI_Common.hxx>
#include <BRepAlgoAPI_Cut.hxx>
#include <BRepAlgoAPI_Fuse.hxx>
#include <BRepBndLib.hxx>
#include <BRepBuilderAPI_GTransform.hxx>
#include <BRepBuilderAPI_MakeEdge.hxx>
#include <BRepBuilderAPI_MakeFace.hxx>
#include <BRepBuilderAPI_MakePolygon.hxx>
#include <BRepBuilderAPI_MakeShell.hxx>
#include <BRepBuilderAPI_MakeSolid.hxx>
#include <BRepBuilderAPI_MakeWire.hxx>
#include <BRepBuilderAPI_Sewing.hxx>
#include <BRepBuilderAPI_Transform.hxx>
#include <BRepCheck_Analyzer.hxx>
#include <BRepGProp.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRepPrimAPI_MakeBox.hxx>
#include <BRepPrimAPI_MakeCone.hxx>
#include <BRepPrimAPI_MakeCylinder.hxx>
#include <BRepPrimAPI_MakePrism.hxx>
#include <BRepPrimAPI_MakeRevol.hxx>
#include <BRepPrimAPI_MakeSphere.hxx>
#include <BRepTools.hxx>
#include <BRepTools_WireExplorer.hxx>
#include <BRep_Builder.hxx>
#include <BRep_Tool.hxx>
#include <Bnd_Box.hxx>
#include <GCPnts_TangentialDeflection.hxx>
#include <GC_MakeCircle.hxx>
#include <Geom_Surface.hxx>
#include <GProp_GProps.hxx>
#include <IFSelect_ReturnStatus.hxx>
#include <Interface_Static.hxx>
#include <Poly_Triangle.hxx>
#include <Poly_Triangulation.hxx>
#include <Quantity_Color.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <STEPControl_StepModelType.hxx>
#include <ShapeFix_Face.hxx>
#include <ShapeFix_Shape.hxx>
#include <ShapeFix_Solid.hxx>
#include <ShapeUpgrade_UnifySameDomain.hxx>
#include <Standard_Failure.hxx>
#include <Standard_OutOfMemory.hxx>
#include <TCollection_ExtendedString.hxx>
#include <TDataStd_Name.hxx>
#include <TDF_Label.hxx>
#include <TDocStd_Document.hxx>
#include <TopAbs_Orientation.hxx>
#include <TopExp_Explorer.hxx>
#include <TopLoc_Location.hxx>
#include <TopTools_ListOfShape.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Compound.hxx>
#include <TopoDS_Edge.hxx>
#include <TopoDS_Face.hxx>
#include <TopoDS_Iterator.hxx>
#include <TopoDS_Shell.hxx>
#include <TopoDS_Solid.hxx>
#include <TopoDS_Wire.hxx>
#include <XCAFDoc_ColorTool.hxx>
#include <XCAFDoc_ColorType.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <gp_Ax1.hxx>
#include <gp_Ax2.hxx>
#include <gp_Ax3.hxx>
#include <gp_Circ.hxx>
#include <gp_Dir.hxx>
#include <gp_GTrsf.hxx>
#include <gp_Mat.hxx>
#include <gp_Pln.hxx>
#include <gp_Pnt.hxx>
#include <gp_Trsf.hxx>
#include <gp_Vec.hxx>
#include <gp_XYZ.hxx>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <map>
#include <new>
#include <numeric>
#include <set>
#include <tuple>
#include <vector>

struct SCADShape {
    TopoDS_Shape shape;
    bool is2D = false;
};

struct SCADShapeList {
    std::vector<const SCADShape *> items;
};

struct SCADScene {
    std::vector<CADPartEntry> parts;
};

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kEps = 1e-7;

struct Vec2 {
    double x = 0;
    double y = 0;
};

struct Vec3 {
    double x = 0;
    double y = 0;
    double z = 0;
    Vec3 operator+(const Vec3 &o) const { return {x + o.x, y + o.y, z + o.z}; }
    Vec3 operator-(const Vec3 &o) const { return {x - o.x, y - o.y, z - o.z}; }
    Vec3 operator*(double s) const { return {x * s, y * s, z * s}; }
};

double dot3(const Vec3 &a, const Vec3 &b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
Vec3 cross3(const Vec3 &a, const Vec3 &b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}
double norm3(const Vec3 &v) { return std::sqrt(dot3(v, v)); }

SCADShape *wrapShape(const TopoDS_Shape &s, bool is2D = false) {
    SCADShape *out = new (std::nothrow) SCADShape();
    if (!out) return nullptr;
    out->shape = s;
    out->is2D = is2D;
    return out;
}

SCADShape *emptyShape(bool is2D = false) { return wrapShape(TopoDS_Shape(), is2D); }

int countFaces(const TopoDS_Shape &s) {
    int n = 0;
    for (TopExp_Explorer ex(s, TopAbs_FACE); ex.More(); ex.Next()) ++n;
    return n;
}

TopoDS_Shape unifyIfReasonable(const TopoDS_Shape &shape, int maxFaces = 300) {
    if (shape.IsNull()) return shape;
    int faces = countFaces(shape);
    if (faces <= 1 || faces > maxFaces) return shape;
    try {
        ShapeUpgrade_UnifySameDomain unifier(shape, Standard_True, Standard_True, Standard_False);
        unifier.SetLinearTolerance(1e-5);
        unifier.SetAngularTolerance(1e-4);
        unifier.Build();
        if (!unifier.Shape().IsNull()) return unifier.Shape();
    } catch (...) {}
    return shape;
}

TopoDS_Face makePlanarPolygonFace(const std::vector<gp_Pnt> &pts) {
    if (pts.size() < 3) return {};
    BRepBuilderAPI_MakePolygon poly;
    for (const auto &p : pts) poly.Add(p);
    poly.Close();
    if (!poly.IsDone()) return {};
    BRepBuilderAPI_MakeFace mf(poly.Wire(), Standard_True);
    if (mf.IsDone()) return mf.Face();
    return {};
}

// Sews a list of planar faces into closed TopoDS_Solid(s) (or shells if open).
TopoDS_Shape sewFacesToSolid(const std::vector<TopoDS_Face> &faces, double tolerance = 1e-4) {
    if (faces.empty()) return {};
    BRepBuilderAPI_Sewing sewer(tolerance);
    for (const auto &f : faces) {
        if (!f.IsNull()) sewer.Add(f);
    }
    sewer.Perform();
    TopoDS_Shape sewed = sewer.SewedShape();
    if (sewed.IsNull()) return {};

    BRep_Builder builder;
    TopoDS_Compound result;
    builder.MakeCompound(result);
    int added = 0;

    auto addShell = [&](const TopoDS_Shell &shell) {
        BRepBuilderAPI_MakeSolid ms(shell);
        if (ms.IsDone()) {
            TopoDS_Solid solid = ms.Solid();
            try {
                ShapeFix_Solid fixer(solid);
                fixer.Perform();
                TopoDS_Shape fixed = fixer.Solid();
                if (!fixed.IsNull()) {
                    GProp_GProps props;
                    BRepGProp::VolumeProperties(fixed, props);
                    if (props.Mass() < 0) fixed.Reverse();
                    builder.Add(result, fixed);
                    ++added;
                    return;
                }
            } catch (...) {}
            GProp_GProps props;
            BRepGProp::VolumeProperties(solid, props);
            if (props.Mass() < 0) solid.Reverse();
            builder.Add(result, solid);
            ++added;
        } else {
            builder.Add(result, shell);
            ++added;
        }
    };

    if (sewed.ShapeType() == TopAbs_SHELL) {
        addShell(TopoDS::Shell(sewed));
    } else {
        int shells = 0;
        for (TopExp_Explorer ex(sewed, TopAbs_SHELL); ex.More(); ex.Next()) {
            addShell(TopoDS::Shell(ex.Current()));
            ++shells;
        }
        if (shells == 0) return sewed;
    }
    if (added == 0) return sewed;
    if (added == 1) {
        TopoDS_Iterator it(result);
        if (it.More()) return it.Value();
    }
    return result;
}

double signedArea2D(const std::vector<Vec2> &ring) {
    double a = 0;
    size_t n = ring.size();
    for (size_t i = 0; i < n; ++i) {
        const auto &p = ring[i];
        const auto &q = ring[(i + 1) % n];
        a += p.x * q.y - q.x * p.y;
    }
    return 0.5 * a;
}

bool pointInRing2D(const Vec2 &pt, const std::vector<Vec2> &ring) {
    bool inside = false;
    size_t n = ring.size();
    for (size_t i = 0, j = n - 1; i < n; j = i++) {
        const auto &pi = ring[i];
        const auto &pj = ring[j];
        if (((pi.y > pt.y) != (pj.y > pt.y)) &&
            (pt.x < (pj.x - pi.x) * (pt.y - pi.y) / (pj.y - pi.y) + pi.x)) {
            inside = !inside;
        }
    }
    return inside;
}

TopoDS_Wire makeWire2D(const std::vector<Vec2> &ring, bool wantCCW) {
    if (ring.size() < 3) return {};
    std::vector<Vec2> pts = ring;
    double area = signedArea2D(pts);
    if (std::abs(area) < 1e-12) return {};
    if ((area > 0) != wantCCW) std::reverse(pts.begin(), pts.end());
    BRepBuilderAPI_MakePolygon poly;
    for (const auto &v : pts) poly.Add(gp_Pnt(v.x, v.y, 0));
    poly.Close();
    return poly.IsDone() ? poly.Wire() : TopoDS_Wire();
}

TopoDS_Shape buildPolygonsWithHoles2D(const std::vector<std::vector<Vec2>> &rawRings) {
    std::vector<std::vector<Vec2>> rings;
    for (const auto &raw : rawRings) {
        std::vector<Vec2> clean;
        for (const auto &v : raw) {
            if (!std::isfinite(v.x) || !std::isfinite(v.y)) continue;
            if (clean.empty() || std::hypot(v.x - clean.back().x, v.y - clean.back().y) > kEps) {
                clean.push_back(v);
            }
        }
        if (clean.size() >= 2 && std::hypot(clean.front().x - clean.back().x, clean.front().y - clean.back().y) <= kEps) {
            clean.pop_back();
        }
        if (clean.size() >= 3 && std::abs(signedArea2D(clean)) > 1e-11) {
            rings.push_back(std::move(clean));
        }
    }
    if (rings.empty()) return {};
    const size_t n = rings.size();
    std::vector<double> absArea(n);
    for (size_t i = 0; i < n; ++i) absArea[i] = std::abs(signedArea2D(rings[i]));

    // Determine direct parent of each ring (smallest-area ring that strictly contains rings[i][0]).
    std::vector<int> parent(n, -1);
    std::vector<int> depth(n, 0);
    for (size_t i = 0; i < n; ++i) {
        int best = -1;
        for (size_t j = 0; j < n; ++j) {
            if (i == j || absArea[j] <= absArea[i]) continue;
            if (pointInRing2D(rings[i][0], rings[j])) {
                ++depth[i];
                if (best < 0 || absArea[j] < absArea[best]) best = static_cast<int>(j);
            }
        }
        parent[i] = best;
    }

    BRep_Builder builder;
    TopoDS_Compound compound;
    builder.MakeCompound(compound);
    int faceCount = 0;
    for (size_t i = 0; i < n; ++i) {
        if ((depth[i] % 2) != 0) continue; // Odd depth is a hole.
        TopoDS_Wire outer = makeWire2D(rings[i], true);
        if (outer.IsNull()) continue;
        BRepBuilderAPI_MakeFace mf(gp_Pln(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), outer, Standard_True);
        for (size_t j = 0; j < n; ++j) {
            if (parent[j] == static_cast<int>(i) && (depth[j] % 2) == 1) {
                TopoDS_Wire hole = makeWire2D(rings[j], false);
                if (!hole.IsNull()) mf.Add(hole);
            }
        }
        if (!mf.IsDone()) continue;
        ShapeFix_Face fixer(mf.Face());
        fixer.Perform();
        TopoDS_Shape fixed = fixer.Face();
        builder.Add(compound, fixed.IsNull() ? TopoDS_Shape(mf.Face()) : fixed);
        ++faceCount;
    }
    if (faceCount == 0) return {};
    if (faceCount == 1) {
        TopoDS_Iterator it(compound);
        if (it.More()) return it.Value();
    }
    return compound;
}

// Triangulates a TopoDS_Shape so vertices or 2D triangles can be extracted reliably.
void ensureTriangulated(const TopoDS_Shape &shape, CADReadProgress &progress) {
    Bnd_Box box;
    BRepBndLib::Add(shape, box, Standard_False);
    if (box.IsVoid()) return;
    double diag = std::sqrt(box.SquareExtent());
    double defl = (std::isfinite(diag) && diag > 1e-6) ? std::max(diag * 0.002, 1e-4) : 0.05;
    IMeshTools_Parameters params;
    params.Deflection = defl;
    params.Angle = 0.35;
    params.InParallel = Standard_True;
    BRepMesh_IncrementalMesh mesher(shape, params, progress.Start());
    progress.check();
}

// Extracts 2D triangles (oriented CCW in XY) from a 2D planar shape.
struct Mesh2D {
    std::vector<Vec2> vertices;
    std::vector<std::array<int, 3>> triangles;
    std::vector<std::pair<int, int>> boundaryEdges;
};

Mesh2D extract2DMesh(const TopoDS_Shape &shape2D, CADReadProgress &progress) {
    ensureTriangulated(shape2D, progress);
    Mesh2D out;
    std::map<std::pair<long long, long long>, int> vertexMap;
    auto getVertex = [&](double x, double y) -> int {
        long long qx = std::llround(x * 1e6);
        long long qy = std::llround(y * 1e6);
        auto key = std::make_pair(qx, qy);
        auto it = vertexMap.find(key);
        if (it != vertexMap.end()) return it->second;
        int id = static_cast<int>(out.vertices.size());
        out.vertices.push_back({x, y});
        vertexMap[key] = id;
        return id;
    };

    std::map<std::pair<int, int>, int> directedCount;
    for (TopExp_Explorer ex(shape2D, TopAbs_FACE); ex.More(); ex.Next()) {
        progress.check();
        const TopoDS_Face &face = TopoDS::Face(ex.Current());
        TopLoc_Location loc;
        const Handle(Poly_Triangulation) &tri = BRep_Tool::Triangulation(face, loc);
        if (tri.IsNull()) continue;
        const gp_Trsf trsf = loc.Transformation();
        for (Standard_Integer i = 1; i <= tri->NbTriangles(); ++i) {
            Standard_Integer c[3];
            tri->Triangle(i).Get(c[0], c[1], c[2]);
            gp_Pnt p0 = tri->Node(c[0]).Transformed(trsf);
            gp_Pnt p1 = tri->Node(c[1]).Transformed(trsf);
            gp_Pnt p2 = tri->Node(c[2]).Transformed(trsf);
            double area2 = (p1.X() - p0.X()) * (p2.Y() - p0.Y()) - (p2.X() - p0.X()) * (p1.Y() - p0.Y());
            if (std::abs(area2) < 1e-12) continue;
            int i0 = getVertex(p0.X(), p0.Y());
            int i1 = getVertex(p1.X(), p1.Y());
            int i2 = getVertex(p2.X(), p2.Y());
            if (i0 == i1 || i1 == i2 || i2 == i0) continue;
            if (area2 < 0) std::swap(i1, i2);
            out.triangles.push_back({i0, i1, i2});
            directedCount[{i0, i1}]++;
            directedCount[{i1, i2}]++;
            directedCount[{i2, i0}]++;
        }
    }
    for (const auto &kv : directedCount) {
        int u = kv.first.first;
        int v = kv.first.second;
        auto rev = directedCount.find({v, u});
        int revCount = (rev != directedCount.end()) ? rev->second : 0;
        if (kv.second > revCount) {
            out.boundaryEdges.push_back({u, v});
        }
    }
    return out;
}

manifold::CrossSection mesh2DToCrossSection(const Mesh2D &mesh) {
    if (mesh.boundaryEdges.empty()) return {};
    std::map<int, std::vector<int>> adj;
    for (const auto &e : mesh.boundaryEdges) {
        adj[e.first].push_back(e.second);
    }
    manifold::Polygons loops;
    for (auto &kv : adj) {
        while (!kv.second.empty()) {
            int start = kv.first;
            int curr = kv.second.back();
            kv.second.pop_back();
            manifold::SimplePolygon ring;
            ring.push_back({mesh.vertices[start].x, mesh.vertices[start].y});
            int guard = static_cast<int>(mesh.boundaryEdges.size()) + 4;
            while (curr != start && guard-- > 0) {
                ring.push_back({mesh.vertices[curr].x, mesh.vertices[curr].y});
                auto it = adj.find(curr);
                if (it == adj.end() || it->second.empty()) break;
                int next = it->second.back();
                it->second.pop_back();
                curr = next;
            }
            if (ring.size() >= 3) loops.push_back(std::move(ring));
        }
    }
    return manifold::CrossSection(loops, manifold::CrossSection::FillRule::Positive);
}

TopoDS_Shape crossSectionToShape2D(const manifold::CrossSection &cs) {
    if (cs.IsEmpty()) return {};
    manifold::Polygons polys = cs.ToPolygons();
    std::vector<std::vector<Vec2>> rings;
    rings.reserve(polys.size());
    for (const auto &poly : polys) {
        std::vector<Vec2> ring;
        ring.reserve(poly.size());
        for (const auto &pt : poly) ring.push_back({pt.x, pt.y});
        rings.push_back(std::move(ring));
    }
    return buildPolygonsWithHoles2D(rings);
}

TopoDS_Shape booleanShapes(int op, const std::vector<TopoDS_Shape> &items, CADReadProgress &progress) {
    if (items.empty()) return {};
    if (items.size() == 1) return op == 0 || op == 1 || op == 2 ? items[0] : TopoDS_Shape();

    if (op == 0) {
        // Union all items in one multi-argument Fuse call.
        TopTools_ListOfShape args, tools;
        args.Append(items[0]);
        for (size_t i = 1; i < items.size(); ++i) tools.Append(items[i]);
        BRepAlgoAPI_Fuse fuser;
        fuser.SetArguments(args);
        fuser.SetTools(tools);
        fuser.SetRunParallel(Standard_True);
        fuser.SetFuzzyValue(1e-5);
        fuser.Build(progress.Start());
        progress.check();
        if (fuser.IsDone() && !fuser.Shape().IsNull()) {
            return fuser.Shape();
        }
        // Fallback: pairwise union or compound.
        TopoDS_Shape acc = items[0];
        for (size_t i = 1; i < items.size(); ++i) {
            progress.check();
            BRepAlgoAPI_Fuse step(acc, items[i]);
            step.SetRunParallel(Standard_True);
            step.SetFuzzyValue(1e-5);
            step.Build(progress.Start());
            if (step.IsDone() && !step.Shape().IsNull()) acc = step.Shape();
            else {
                BRep_Builder b;
                TopoDS_Compound comp;
                b.MakeCompound(comp);
                b.Add(comp, acc);
                b.Add(comp, items[i]);
                acc = comp;
            }
        }
        return acc;
    }

    if (op == 1) {
        // Difference: items[0] minus items[1..n-1].
        TopTools_ListOfShape args, tools;
        args.Append(items[0]);
        for (size_t i = 1; i < items.size(); ++i) tools.Append(items[i]);
        BRepAlgoAPI_Cut cutter;
        cutter.SetArguments(args);
        cutter.SetTools(tools);
        cutter.SetRunParallel(Standard_True);
        cutter.SetFuzzyValue(1e-5);
        cutter.Build(progress.Start());
        progress.check();
        if (cutter.IsDone() && !cutter.Shape().IsNull()) {
            return cutter.Shape();
        }
        TopoDS_Shape acc = items[0];
        for (size_t i = 1; i < items.size(); ++i) {
            progress.check();
            BRepAlgoAPI_Cut step(acc, items[i]);
            step.SetRunParallel(Standard_True);
            step.SetFuzzyValue(1e-5);
            step.Build(progress.Start());
            if (step.IsDone()) acc = step.Shape();
        }
        return acc;
    }

    // Intersection: sequential Common across items.
    TopoDS_Shape acc = items[0];
    for (size_t i = 1; i < items.size(); ++i) {
        progress.check();
        if (acc.IsNull()) return {};
        BRepAlgoAPI_Common common(acc, items[i]);
        common.SetRunParallel(Standard_True);
        common.SetFuzzyValue(1e-5);
        common.Build(progress.Start());
        if (!common.IsDone()) return {};
        acc = common.Shape();
    }
    return acc;
}

// 2D Andrew monotone chain convex hull.
std::vector<Vec2> convexHull2D(std::vector<Vec2> pts) {
    std::sort(pts.begin(), pts.end(), [](const Vec2 &a, const Vec2 &b) {
        return a.x < b.x || (a.x == b.x && a.y < b.y);
    });
    std::vector<Vec2> uniquePts;
    for (const auto &p : pts) {
        if (uniquePts.empty() || std::hypot(p.x - uniquePts.back().x, p.y - uniquePts.back().y) > 1e-6) {
            uniquePts.push_back(p);
        }
    }
    if (uniquePts.size() < 3) return {};
    auto cross = [](const Vec2 &o, const Vec2 &a, const Vec2 &b) {
        return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
    };
    std::vector<Vec2> lower, upper;
    for (const auto &p : uniquePts) {
        while (lower.size() >= 2 && cross(lower[lower.size() - 2], lower.back(), p) <= 1e-10) lower.pop_back();
        lower.push_back(p);
    }
    for (auto it = uniquePts.rbegin(); it != uniquePts.rend(); ++it) {
        while (upper.size() >= 2 && cross(upper[upper.size() - 2], upper.back(), *it) <= 1e-10) upper.pop_back();
        upper.push_back(*it);
    }
    lower.pop_back();
    upper.pop_back();
    lower.insert(lower.end(), upper.begin(), upper.end());
    return lower.size() >= 3 ? lower : std::vector<Vec2>{};
}

// Clean 3D incremental convex hull returning outward-facing triangles.
std::vector<std::array<Vec3, 3>> convexHull3D(const std::vector<Vec3> &rawPoints, CADReadProgress &progress) {
    // Deduplicate points on a 1e-4 mm grid and cap extreme point counts by spatial subsampling.
    std::map<std::tuple<long long, long long, long long>, Vec3> grid;
    for (const auto &p : rawPoints) {
        if (!std::isfinite(p.x) || !std::isfinite(p.y) || !std::isfinite(p.z)) continue;
        auto key = std::make_tuple(std::llround(p.x * 1e4), std::llround(p.y * 1e4), std::llround(p.z * 1e4));
        grid.emplace(key, p);
    }
    std::vector<Vec3> pts;
    pts.reserve(grid.size());
    for (const auto &kv : grid) pts.push_back(kv.second);
    if (pts.size() > 2500) {
        // Coarser voxel grid so hull stays instantaneous on phones even with high-$fn spheres.
        Bnd_Box box;
        for (const auto &p : pts) box.Add(gp_Pnt(p.x, p.y, p.z));
        double cell = std::max(std::sqrt(box.SquareExtent()) / 40.0, 1e-3);
        std::map<std::tuple<long long, long long, long long>, Vec3> coarse;
        for (const auto &p : pts) {
            auto key = std::make_tuple(std::llround(p.x / cell), std::llround(p.y / cell), std::llround(p.z / cell));
            coarse.emplace(key, p);
        }
        pts.clear();
        for (const auto &kv : coarse) pts.push_back(kv.second);
    }
    if (pts.size() < 4) return {};

    // Deterministic tiny jitter prevents exact 4-point coplanarity degeneracies in incremental hull.
    std::vector<Vec3> w(pts.size());
    Bnd_Box bbox;
    for (const auto &p : pts) bbox.Add(gp_Pnt(p.x, p.y, p.z));
    double scale = std::max(std::sqrt(bbox.SquareExtent()), 1.0) * 1e-9;
    for (size_t i = 0; i < pts.size(); ++i) {
        double jx = std::sin(static_cast<double>(i + 1) * 12.9898) * scale;
        double jy = std::sin(static_cast<double>(i + 1) * 78.2330) * scale;
        double jz = std::sin(static_cast<double>(i + 1) * 37.7193) * scale;
        w[i] = {pts[i].x + jx, pts[i].y + jy, pts[i].z + jz};
    }

    // Find initial non-degenerate tetrahedron: i0, i1, i2, i3.
    size_t i0 = 0, i1 = 0;
    double bestDist = 0;
    for (size_t i = 1; i < pts.size(); ++i) {
        double d = norm3(pts[i] - pts[i0]);
        if (d > bestDist) { bestDist = d; i1 = i; }
    }
    if (bestDist < 1e-7) return {};

    size_t i2 = 0;
    double bestArea = 0;
    Vec3 dir01 = pts[i1] - pts[i0];
    for (size_t i = 0; i < pts.size(); ++i) {
        if (i == i0 || i == i1) continue;
        double a = norm3(cross3(dir01, pts[i] - pts[i0]));
        if (a > bestArea) { bestArea = a; i2 = i; }
    }
    if (bestArea < 1e-9) return {};

    size_t i3 = 0;
    double bestVol = 0;
    Vec3 baseN = cross3(pts[i1] - pts[i0], pts[i2] - pts[i0]);
    for (size_t i = 0; i < pts.size(); ++i) {
        if (i == i0 || i == i1 || i == i2) continue;
        double v = std::abs(dot3(baseN, pts[i] - pts[i0]));
        if (v > bestVol) { bestVol = v; i3 = i; }
    }
    if (bestVol < 1e-11) return {};

    struct Face {
        int a, b, c;
        Vec3 normal;
        double offset;
        bool alive = true;
    };
    auto makeFace = [&](int a, int b, int c, const Vec3 &interior) -> Face {
        Vec3 n = cross3(w[b] - w[a], w[c] - w[a]);
        if (dot3(n, interior - w[a]) > 0) {
            std::swap(b, c);
            n = n * -1.0;
        }
        double len = norm3(n);
        if (len > 0) n = n * (1.0 / len);
        return {a, b, c, n, -dot3(n, w[a]), true};
    };

    Vec3 center = (w[i0] + w[i1] + w[i2] + w[i3]) * 0.25;
    std::vector<Face> faces;
    faces.push_back(makeFace(static_cast<int>(i0), static_cast<int>(i1), static_cast<int>(i2), center));
    faces.push_back(makeFace(static_cast<int>(i0), static_cast<int>(i1), static_cast<int>(i3), center));
    faces.push_back(makeFace(static_cast<int>(i1), static_cast<int>(i2), static_cast<int>(i3), center));
    faces.push_back(makeFace(static_cast<int>(i2), static_cast<int>(i0), static_cast<int>(i3), center));

    for (size_t idx = 0; idx < w.size(); ++idx) {
        if (idx == i0 || idx == i1 || idx == i2 || idx == i3) continue;
        if ((idx & 63) == 0) progress.check();
        const Vec3 &p = w[idx];
        std::vector<size_t> visible;
        for (size_t f = 0; f < faces.size(); ++f) {
            if (faces[f].alive && (dot3(faces[f].normal, p) + faces[f].offset) > 1e-11) {
                visible.push_back(f);
            }
        }
        if (visible.empty()) continue;

        std::map<std::pair<int, int>, int> edgeCount;
        for (size_t f : visible) {
            faces[f].alive = false;
            edgeCount[{faces[f].a, faces[f].b}]++;
            edgeCount[{faces[f].b, faces[f].c}]++;
            edgeCount[{faces[f].c, faces[f].a}]++;
        }
        for (const auto &kv : edgeCount) {
            int u = kv.first.first;
            int v = kv.first.second;
            if (kv.second == 1 && edgeCount.find({v, u}) == edgeCount.end()) {
                faces.push_back(makeFace(u, v, static_cast<int>(idx), center));
            }
        }
        // Periodically compact dead faces so memory stays tiny.
        if (faces.size() > 4000) {
            faces.erase(std::remove_if(faces.begin(), faces.end(), [](const Face &f) { return !f.alive; }), faces.end());
        }
    }

    std::vector<std::array<Vec3, 3>> out;
    for (const auto &f : faces) {
        if (!f.alive) continue;
        out.push_back({pts[f.a], pts[f.b], pts[f.c]});
    }
    return out;
}

std::vector<Vec3> sample3DVertices(const TopoDS_Shape &shape, CADReadProgress &progress) {
    ensureTriangulated(shape, progress);
    std::vector<Vec3> pts;
    for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
        TopLoc_Location loc;
        const Handle(Poly_Triangulation) &tri = BRep_Tool::Triangulation(TopoDS::Face(ex.Current()), loc);
        if (tri.IsNull()) continue;
        const gp_Trsf trsf = loc.Transformation();
        for (Standard_Integer i = 1; i <= tri->NbNodes(); ++i) {
            gp_Pnt p = tri->Node(i).Transformed(trsf);
            pts.push_back({p.X(), p.Y(), p.Z()});
        }
    }
    for (TopExp_Explorer ex(shape, TopAbs_VERTEX); ex.More(); ex.Next()) {
        gp_Pnt p = BRep_Tool::Pnt(TopoDS::Vertex(ex.Current()));
        pts.push_back({p.X(), p.Y(), p.Z()});
    }
    return pts;
}

std::vector<Vec2> sample2DVertices(const TopoDS_Shape &shape2D, CADReadProgress &progress) {
    Mesh2D m = extract2DMesh(shape2D, progress);
    if (!m.vertices.empty()) return m.vertices;
    std::vector<Vec2> pts;
    for (TopExp_Explorer ex(shape2D, TopAbs_VERTEX); ex.More(); ex.Next()) {
        gp_Pnt p = BRep_Tool::Pnt(TopoDS::Vertex(ex.Current()));
        pts.push_back({p.X(), p.Y()});
    }
    return pts;
}

}  // namespace

extern "C" SCADShape *SCADMakeBox(double dx, double dy, double dz, int centered) {
    if (!std::isfinite(dx) || !std::isfinite(dy) || !std::isfinite(dz) || dx <= kEps || dy <= kEps || dz <= kEps) {
        return emptyShape(false);
    }
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        gp_Pnt origin = centered ? gp_Pnt(-dx * 0.5, -dy * 0.5, -dz * 0.5) : gp_Pnt(0, 0, 0);
        return wrapShape(BRepPrimAPI_MakeBox(origin, dx, dy, dz).Shape(), false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADMakeSphere(double r, int segments) {
    if (!std::isfinite(r) || r <= kEps) return emptyShape(false);
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        if (segments >= 3 && segments <= 24) {
            int lon = segments;
            int lat = std::max(2, (segments + 1) / 2);
            std::vector<TopoDS_Face> faces;
            for (int i = 0; i < lat; ++i) {
                double phi0 = -0.5 * kPi + kPi * static_cast<double>(i) / lat;
                double phi1 = -0.5 * kPi + kPi * static_cast<double>(i + 1) / lat;
                double z0 = r * std::sin(phi0), rc0 = r * std::cos(phi0);
                double z1 = r * std::sin(phi1), rc1 = r * std::cos(phi1);
                for (int j = 0; j < lon; ++j) {
                    double th0 = 2.0 * kPi * static_cast<double>(j) / lon;
                    double th1 = 2.0 * kPi * static_cast<double>(j + 1) / lon;
                    gp_Pnt p00(rc0 * std::cos(th0), rc0 * std::sin(th0), z0);
                    gp_Pnt p10(rc0 * std::cos(th1), rc0 * std::sin(th1), z0);
                    gp_Pnt p11(rc1 * std::cos(th1), rc1 * std::sin(th1), z1);
                    gp_Pnt p01(rc1 * std::cos(th0), rc1 * std::sin(th0), z1);
                    if (i == 0) {
                        faces.push_back(makePlanarPolygonFace({gp_Pnt(0, 0, -r), p11, p01}));
                    } else if (i == lat - 1) {
                        faces.push_back(makePlanarPolygonFace({p00, p10, gp_Pnt(0, 0, r)}));
                    } else {
                        faces.push_back(makePlanarPolygonFace({p00, p10, p11}));
                        faces.push_back(makePlanarPolygonFace({p00, p11, p01}));
                    }
                }
            }
            return wrapShape(sewFacesToSolid(faces), false);
        }
        return wrapShape(BRepPrimAPI_MakeSphere(gp_Pnt(0, 0, 0), r).Shape(), false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADMakeCylinder(double h, double r1, double r2, int centered, int segments) {
    if (!std::isfinite(h) || !std::isfinite(r1) || !std::isfinite(r2) || h <= kEps || r1 < 0 || r2 < 0 || (r1 <= kEps && r2 <= kEps)) {
        return emptyShape(false);
    }
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        double z0 = centered ? -h * 0.5 : 0.0;
        if (segments >= 3 && segments <= 24) {
            int n = segments;
            std::vector<gp_Pnt> bot(n), top(n);
            for (int i = 0; i < n; ++i) {
                double th = 2.0 * kPi * static_cast<double>(i) / n;
                double c = std::cos(th), s = std::sin(th);
                bot[i] = gp_Pnt(r1 * c, r1 * s, z0);
                top[i] = gp_Pnt(r2 * c, r2 * s, z0 + h);
            }
            std::vector<TopoDS_Face> faces;
            if (r1 > kEps) {
                std::vector<gp_Pnt> revBot(bot.rbegin(), bot.rend());
                faces.push_back(makePlanarPolygonFace(revBot));
            }
            if (r2 > kEps) {
                faces.push_back(makePlanarPolygonFace(top));
            }
            for (int i = 0; i < n; ++i) {
                int j = (i + 1) % n;
                if (r1 <= kEps) {
                    faces.push_back(makePlanarPolygonFace({gp_Pnt(0, 0, z0), top[j], top[i]}));
                } else if (r2 <= kEps) {
                    faces.push_back(makePlanarPolygonFace({bot[i], bot[j], gp_Pnt(0, 0, z0 + h)}));
                } else {
                    faces.push_back(makePlanarPolygonFace({bot[i], bot[j], top[j], top[i]}));
                }
            }
            return wrapShape(sewFacesToSolid(faces), false);
        }
        gp_Ax2 axis(gp_Pnt(0, 0, z0), gp_Dir(0, 0, 1));
        if (std::abs(r1 - r2) <= kEps) {
            return wrapShape(BRepPrimAPI_MakeCylinder(axis, r1, h).Shape(), false);
        }
        return wrapShape(BRepPrimAPI_MakeCone(axis, r1, r2, h).Shape(), false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADMakePolyhedron(const double *points, int pointCount,
                                         const int *faceIndices, const int *faceCounts, int faceCount) {
    if (!points || pointCount < 3 || !faceIndices || !faceCounts || faceCount < 1) return emptyShape(false);
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        std::vector<gp_Pnt> pts(pointCount);
        for (int i = 0; i < pointCount; ++i) {
            pts[i] = gp_Pnt(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]);
        }
        std::vector<TopoDS_Face> faces;
        int cursor = 0;
        for (int f = 0; f < faceCount; ++f) {
            int cnt = faceCounts[f];
            if (cnt < 3) { cursor += std::max(cnt, 0); continue; }
            std::vector<gp_Pnt> ring;
            ring.reserve(cnt);
            bool ok = true;
            for (int k = 0; k < cnt; ++k) {
                int idx = faceIndices[cursor + k];
                if (idx < 0 || idx >= pointCount) { ok = false; break; }
                const gp_Pnt &p = pts[idx];
                if (ring.empty() || p.Distance(ring.back()) > kEps) ring.push_back(p);
            }
            cursor += cnt;
            if (!ok || ring.size() < 3) continue;
            if (ring.front().Distance(ring.back()) <= kEps) ring.pop_back();
            if (ring.size() < 3) continue;
            // Note: OpenSCAD polyhedron faces wind clockwise when viewed from outside; reverse so outward normal is CCW.
            std::reverse(ring.begin(), ring.end());
            TopoDS_Face direct = makePlanarPolygonFace(ring);
            if (!direct.IsNull()) {
                faces.push_back(direct);
            } else {
                for (size_t k = 1; k + 1 < ring.size(); ++k) {
                    TopoDS_Face tri = makePlanarPolygonFace({ring[0], ring[k], ring[k + 1]});
                    if (!tri.IsNull()) faces.push_back(tri);
                }
            }
        }
        return wrapShape(sewFacesToSolid(faces), false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADFromTriangles(const float *positions, long floatCount) {
    if (!positions || floatCount < 9) return emptyShape(false);
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        long triCount = floatCount / 9;
        if (triCount > 250000) return emptyShape(false);
        std::vector<TopoDS_Face> faces;
        faces.reserve(static_cast<size_t>(triCount));
        for (long t = 0; t < triCount; ++t) {
            const float *p = positions + t * 9;
            gp_Pnt a(p[0], p[1], p[2]);
            gp_Pnt b(p[3], p[4], p[5]);
            gp_Pnt c(p[6], p[7], p[8]);
            if (a.Distance(b) <= kEps || b.Distance(c) <= kEps || c.Distance(a) <= kEps) continue;
            TopoDS_Face f = makePlanarPolygonFace({a, b, c});
            if (!f.IsNull()) faces.push_back(f);
        }
        return wrapShape(sewFacesToSolid(faces), false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADMakeCircle2D(double r, int segments) {
    if (!std::isfinite(r) || r <= kEps) return emptyShape(true);
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        if (segments >= 3 && segments <= 24) {
            std::vector<Vec2> ring(segments);
            for (int i = 0; i < segments; ++i) {
                double th = 2.0 * kPi * static_cast<double>(i) / segments;
                ring[i] = {r * std::cos(th), r * std::sin(th)};
            }
            return wrapShape(buildPolygonsWithHoles2D({ring}), true);
        }
        gp_Circ circ(gp_Ax2(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), r);
        TopoDS_Edge edge = BRepBuilderAPI_MakeEdge(circ).Edge();
        TopoDS_Wire wire = BRepBuilderAPI_MakeWire(edge).Wire();
        TopoDS_Face face = BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), wire, Standard_True).Face();
        return wrapShape(face, true);
    } catch (...) {
        return emptyShape(true);
    }
}

extern "C" SCADShape *SCADMakeSquare2D(double dx, double dy, int centered) {
    if (!std::isfinite(dx) || !std::isfinite(dy) || dx <= kEps || dy <= kEps) return emptyShape(true);
    double x0 = centered ? -dx * 0.5 : 0.0;
    double y0 = centered ? -dy * 0.5 : 0.0;
    std::vector<Vec2> ring = {{x0, y0}, {x0 + dx, y0}, {x0 + dx, y0 + dy}, {x0, y0 + dy}};
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        return wrapShape(buildPolygonsWithHoles2D({ring}), true);
    } catch (...) {
        return emptyShape(true);
    }
}

extern "C" SCADShape *SCADMakePolygon2D(const double *points, int pointCount,
                                        const int *ringIndices, const int *ringCounts, int ringCount,
                                        int nonZeroFill) {
    if (!points || pointCount < 3) return emptyShape(true);
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        std::vector<std::vector<Vec2>> rings;
        if (!ringIndices || !ringCounts || ringCount <= 0) {
            std::vector<Vec2> single;
            single.reserve(pointCount);
            for (int i = 0; i < pointCount; ++i) single.push_back({points[i * 2], points[i * 2 + 1]});
            rings.push_back(std::move(single));
        } else {
            int cursor = 0;
            for (int r = 0; r < ringCount; ++r) {
                int cnt = ringCounts[r];
                std::vector<Vec2> ring;
                for (int k = 0; k < cnt; ++k) {
                    int idx = ringIndices[cursor + k];
                    if (idx >= 0 && idx < pointCount) ring.push_back({points[idx * 2], points[idx * 2 + 1]});
                }
                cursor += std::max(cnt, 0);
                if (ring.size() >= 3) rings.push_back(std::move(ring));
            }
        }
        if (nonZeroFill) {
            manifold::Polygons polys;
            polys.reserve(rings.size());
            for (const auto &ring : rings) {
                manifold::SimplePolygon sp;
                sp.reserve(ring.size());
                for (const auto &pt : ring) sp.push_back({pt.x, pt.y});
                polys.push_back(std::move(sp));
            }
            manifold::CrossSection cs(polys, manifold::CrossSection::FillRule::NonZero);
            return wrapShape(crossSectionToShape2D(cs), true);
        }
        return wrapShape(buildPolygonsWithHoles2D(rings), true);
    } catch (...) {
        return emptyShape(true);
    }
}

extern "C" SCADShape *SCADLinearExtrude(const SCADShape *shape2D, double height, int centered,
                                        double twistDegrees, double scaleX, double scaleY,
                                        int slices, const CADCancel *token) {
    if (!shape2D || shape2D->shape.IsNull() || !std::isfinite(height) || height <= kEps) return emptyShape(false);
    if (!std::isfinite(scaleX) || !std::isfinite(scaleY) || scaleX < 0 || scaleY < 0) return emptyShape(false);
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();
        progress->check();
        double z0 = centered ? -height * 0.5 : 0.0;

        if (std::abs(twistDegrees) <= 1e-7 && std::abs(scaleX - 1.0) <= 1e-7 && std::abs(scaleY - 1.0) <= 1e-7) {
            TopoDS_Shape base = shape2D->shape;
            if (centered) {
                gp_Trsf shift;
                shift.SetTranslation(gp_Vec(0, 0, z0));
                base = BRepBuilderAPI_Transform(base, shift, Standard_True).Shape();
            }
            TopoDS_Shape prism = BRepPrimAPI_MakePrism(base, gp_Vec(0, 0, height)).Shape();
            return wrapShape(prism, false);
        }

        Mesh2D mesh = extract2DMesh(shape2D->shape, *progress);
        if (mesh.triangles.empty() || mesh.boundaryEdges.empty()) return emptyShape(false);
        int steps = slices > 0 ? slices : std::max(1, static_cast<int>(std::ceil(std::abs(twistDegrees) / 8.0)));
        steps = std::clamp(steps, 1, 240);

        auto lift = [&](const Vec2 &v, double t) -> gp_Pnt {
            double sx = 1.0 + t * (scaleX - 1.0);
            double sy = 1.0 + t * (scaleY - 1.0);
            // OpenSCAD positive twist rotates clockwise looking down +Z (right-handed -twist).
            double ang = -twistDegrees * (kPi / 180.0) * t;
            double c = std::cos(ang), s = std::sin(ang);
            double x = v.x * sx, y = v.y * sy;
            return gp_Pnt(x * c - y * s, x * s + y * c, z0 + t * height);
        };

        std::vector<TopoDS_Face> faces;
        // Bottom cap (normal -Z, reverse CCW triangle).
        for (const auto &tri : mesh.triangles) {
            gp_Pnt a = lift(mesh.vertices[tri[0]], 0.0);
            gp_Pnt b = lift(mesh.vertices[tri[2]], 0.0);
            gp_Pnt c = lift(mesh.vertices[tri[1]], 0.0);
            TopoDS_Face f = makePlanarPolygonFace({a, b, c});
            if (!f.IsNull()) faces.push_back(f);
        }
        // Top cap (normal +Z) unless tapered to a point/line.
        if (scaleX > kEps && scaleY > kEps) {
            for (const auto &tri : mesh.triangles) {
                gp_Pnt a = lift(mesh.vertices[tri[0]], 1.0);
                gp_Pnt b = lift(mesh.vertices[tri[1]], 1.0);
                gp_Pnt c = lift(mesh.vertices[tri[2]], 1.0);
                TopoDS_Face f = makePlanarPolygonFace({a, b, c});
                if (!f.IsNull()) faces.push_back(f);
            }
        }
        // Side walls along every directed boundary edge u -> v.
        for (int s = 0; s < steps; ++s) {
            progress->check();
            double t0 = static_cast<double>(s) / steps;
            double t1 = static_cast<double>(s + 1) / steps;
            for (const auto &edge : mesh.boundaryEdges) {
                gp_Pnt b0 = lift(mesh.vertices[edge.first], t0);
                gp_Pnt b1 = lift(mesh.vertices[edge.second], t0);
                gp_Pnt u1 = lift(mesh.vertices[edge.second], t1);
                gp_Pnt u0 = lift(mesh.vertices[edge.first], t1);
                TopoDS_Face f1 = makePlanarPolygonFace({b0, b1, u1});
                if (!f1.IsNull()) faces.push_back(f1);
                if (u1.Distance(u0) > kEps) {
                    TopoDS_Face f2 = makePlanarPolygonFace({b0, u1, u0});
                    if (!f2.IsNull()) faces.push_back(f2);
                }
            }
        }
        return wrapShape(sewFacesToSolid(faces), false);
    } catch (const CADCancelled &) {
        return emptyShape(false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADRotateExtrude(const SCADShape *shape2D, double angleDegrees,
                                        int segments, const CADCancel *token) {
    if (!shape2D || shape2D->shape.IsNull() || !std::isfinite(angleDegrees) || std::abs(angleDegrees) <= kEps) {
        return emptyShape(false);
    }
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();
        progress->check();
        double clampedDeg = std::clamp(angleDegrees, -360.0, 360.0);

        TopoDS_Shape profile = shape2D->shape;
        Bnd_Box box;
        BRepBndLib::Add(profile, box, Standard_False);
        if (box.IsVoid()) return emptyShape(false);
        double xmin, ymin, zmin, xmax, ymax, zmax;
        box.Get(xmin, ymin, zmin, xmax, ymax, zmax);

        // If profile lies strictly in X <= 0, mirror it across Y onto X >= 0; if it straddles X = 0, clip to X >= 0.
        if (xmax <= kEps && xmin < -kEps) {
            gp_Trsf flipX;
            flipX.SetMirror(gp_Ax2(gp_Pnt(0, 0, 0), gp_Dir(1, 0, 0)));
            profile = BRepBuilderAPI_Transform(profile, flipX, Standard_True).Shape();
            std::swap(xmin, xmax);
            xmin = -xmin;
            xmax = -xmax;
        } else if (xmin < -1e-6 && xmax > 1e-6) {
            double pad = std::max({ std::abs(xmax), std::abs(ymin), std::abs(ymax), 10.0 }) * 4.0;
            TopoDS_Face halfPlane = makePlanarPolygonFace({
                gp_Pnt(0, -pad, 0), gp_Pnt(pad, -pad, 0), gp_Pnt(pad, pad, 0), gp_Pnt(0, pad, 0)
            });
            BRepAlgoAPI_Common clip(profile, halfPlane);
            clip.SetRunParallel(Standard_True);
            clip.SetFuzzyValue(1e-5);
            clip.Build(progress->Start());
            if (clip.IsDone() && !clip.Shape().IsNull()) profile = clip.Shape();
        }

        if (segments >= 3 && segments <= 24) {
            Mesh2D mesh = extract2DMesh(profile, *progress);
            if (mesh.triangles.empty() || mesh.boundaryEdges.empty()) return emptyShape(false);
            bool fullTurn = std::abs(std::abs(clampedDeg) - 360.0) <= 1e-5;
            int steps = segments;
            double totalRad = clampedDeg * (kPi / 180.0);
            auto place = [&](const Vec2 &v, double ang) -> gp_Pnt {
                return gp_Pnt(v.x * std::cos(ang), v.x * std::sin(ang), v.y);
            };
            std::vector<TopoDS_Face> faces;
            for (int s = 0; s < steps; ++s) {
                progress->check();
                double a0 = totalRad * static_cast<double>(s) / steps;
                double a1 = fullTurn && (s == steps - 1) ? 0.0 : totalRad * static_cast<double>(s + 1) / steps;
                for (const auto &edge : mesh.boundaryEdges) {
                    const Vec2 &u = mesh.vertices[edge.first];
                    const Vec2 &v = mesh.vertices[edge.second];
                    if (u.x <= kEps && v.x <= kEps) continue; // On rotation axis.
                    gp_Pnt p00 = place(u, a0), p10 = place(v, a0);
                    gp_Pnt p11 = place(v, a1), p01 = place(u, a1);
                    if (totalRad < 0) {
                        std::swap(p00, p01);
                        std::swap(p10, p11);
                    }
                    // Map CCW XY boundary into outward-pointing revolved quads.
                    if (u.x <= kEps) {
                        faces.push_back(makePlanarPolygonFace({p00, p11, p10}));
                    } else if (v.x <= kEps) {
                        faces.push_back(makePlanarPolygonFace({p00, p01, p10}));
                    } else {
                        faces.push_back(makePlanarPolygonFace({p00, p01, p11}));
                        faces.push_back(makePlanarPolygonFace({p00, p11, p10}));
                    }
                }
            }
            if (!fullTurn) {
                for (const auto &tri : mesh.triangles) {
                    gp_Pnt s0 = place(mesh.vertices[tri[0]], 0);
                    gp_Pnt s1 = place(mesh.vertices[tri[1]], 0);
                    gp_Pnt s2 = place(mesh.vertices[tri[2]], 0);
                    gp_Pnt e0 = place(mesh.vertices[tri[0]], totalRad);
                    gp_Pnt e1 = place(mesh.vertices[tri[1]], totalRad);
                    gp_Pnt e2 = place(mesh.vertices[tri[2]], totalRad);
                    if (totalRad > 0) {
                        faces.push_back(makePlanarPolygonFace({s0, s1, s2}));
                        faces.push_back(makePlanarPolygonFace({e0, e2, e1}));
                    } else {
                        faces.push_back(makePlanarPolygonFace({s0, s2, s1}));
                        faces.push_back(makePlanarPolygonFace({e0, e1, e2}));
                    }
                }
            }
            return wrapShape(sewFacesToSolid(faces), false);
        }

        // Map XY plane (X = radius, Y = Z height, +Z normal) to XZ plane (X = radius, +Z = height, -Y normal)
        // so revolving around +Z by +angle sweeps counter-clockwise in XY with outward face normals.
        gp_Ax3 fromPlane(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1), gp_Dir(1, 0, 0));
        gp_Ax3 toPlane(gp_Pnt(0, 0, 0), gp_Dir(0, -1, 0), gp_Dir(1, 0, 0));
        gp_Trsf toXZ;
        toXZ.SetTransformation(toPlane, fromPlane);
        TopoDS_Shape inXZ = BRepBuilderAPI_Transform(profile, toXZ, Standard_True).Shape();

        gp_Ax1 axis(gp_Pnt(0, 0, 0), clampedDeg >= 0 ? gp_Dir(0, 0, 1) : gp_Dir(0, 0, -1));
        if (clampedDeg < 0) inXZ.Reverse();
        double rad = std::abs(clampedDeg) * (kPi / 180.0);
        TopoDS_Shape rev = BRepPrimAPI_MakeRevol(inXZ, axis, rad, Standard_True).Shape();
        return wrapShape(rev, false);
    } catch (const CADCancelled &) {
        return emptyShape(false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADProjection2D(const SCADShape *shape3D, int cutAtZ0, const CADCancel *token) {
    if (!shape3D || shape3D->shape.IsNull()) return emptyShape(true);
    if (shape3D->is2D) return SCADCloneShape(shape3D);
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();

        Bnd_Box box;
        BRepBndLib::Add(shape3D->shape, box, Standard_False);
        if (box.IsVoid()) return emptyShape(true);
        double xmin, ymin, zmin, xmax, ymax, zmax;
        box.Get(xmin, ymin, zmin, xmax, ymax, zmax);

        if (cutAtZ0) {
            if (zmin > 1e-5 || zmax < -1e-5) return emptyShape(true);
            double pad = std::max(xmax - xmin, ymax - ymin) * 0.5 + 10.0;
            TopoDS_Face cutPlane = makePlanarPolygonFace({
                gp_Pnt(xmin - pad, ymin - pad, 0),
                gp_Pnt(xmax + pad, ymin - pad, 0),
                gp_Pnt(xmax + pad, ymax + pad, 0),
                gp_Pnt(xmin - pad, ymax + pad, 0)
            });
            BRepAlgoAPI_Common sec(cutPlane, shape3D->shape);
            sec.SetRunParallel(Standard_True);
            sec.SetFuzzyValue(1e-5);
            sec.Build(progress->Start());
            if (!sec.IsDone() || sec.Shape().IsNull()) return emptyShape(true);
            return wrapShape(unifyIfReasonable(sec.Shape()), true);
        }

        ensureTriangulated(shape3D->shape, *progress);
        manifold::Polygons projTris;
        for (TopExp_Explorer ex(shape3D->shape, TopAbs_FACE); ex.More(); ex.Next()) {
            progress->check();
            TopLoc_Location loc;
            const Handle(Poly_Triangulation) &tri = BRep_Tool::Triangulation(TopoDS::Face(ex.Current()), loc);
            if (tri.IsNull()) continue;
            const gp_Trsf trsf = loc.Transformation();
            for (Standard_Integer i = 1; i <= tri->NbTriangles(); ++i) {
                Standard_Integer c[3];
                tri->Triangle(i).Get(c[0], c[1], c[2]);
                gp_Pnt p0 = tri->Node(c[0]).Transformed(trsf);
                gp_Pnt p1 = tri->Node(c[1]).Transformed(trsf);
                gp_Pnt p2 = tri->Node(c[2]).Transformed(trsf);
                double area2 = (p1.X() - p0.X()) * (p2.Y() - p0.Y()) - (p2.X() - p0.X()) * (p1.Y() - p0.Y());
                if (std::abs(area2) < 1e-8) continue;
                if (area2 < 0) std::swap(p1, p2);
                projTris.push_back({{p0.X(), p0.Y()}, {p1.X(), p1.Y()}, {p2.X(), p2.Y()}});
            }
        }
        if (projTris.empty()) return emptyShape(true);
        manifold::CrossSection merged(projTris, manifold::CrossSection::FillRule::Positive);
        return wrapShape(crossSectionToShape2D(merged), true);
    } catch (const CADCancelled &) {
        return emptyShape(true);
    } catch (...) {
        return emptyShape(true);
    }
}

extern "C" SCADShape *SCADOffset2D(const SCADShape *shape2D, double delta, int roundJoin,
                                   int segments, const CADCancel *token) {
    if (!shape2D || shape2D->shape.IsNull() || !std::isfinite(delta)) return emptyShape(true);
    if (std::abs(delta) <= kEps) return SCADCloneShape(shape2D);
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();

        double r = std::abs(delta);
        Mesh2D mesh = extract2DMesh(shape2D->shape, *progress);
        if (mesh.boundaryEdges.empty()) return emptyShape(true);

        // Use Clipper2 for miter offsets, explicit low-poly $fn, or contours with > 12 edges
        // (avoiding hundreds of OCCT circular face fusions), while keeping exact gp_Circ analytic
        // fillet arcs on simple <= 12-edge CAD profiles for smooth cylindrical STEP surfaces.
        if (!roundJoin || (segments >= 3 && segments <= 24) || mesh.boundaryEdges.size() > 12) {
            manifold::CrossSection cs = mesh2DToCrossSection(mesh);
            if (cs.IsEmpty()) return emptyShape(true);
            auto jt = roundJoin ? manifold::CrossSection::JoinType::Round : manifold::CrossSection::JoinType::Miter;
            int segs = 0;
            if (roundJoin) {
                segs = (segments >= 3) ? segments : static_cast<int>(std::ceil(std::clamp(r * 6.0, 24.0, 96.0)));
            }
            return wrapShape(crossSectionToShape2D(cs.Offset(delta, jt, 2.0, segs)), true);
        }

        std::vector<TopoDS_Shape> marginParts;
        std::set<int> boundaryVerts;
        for (const auto &e : mesh.boundaryEdges) {
            progress->check();
            boundaryVerts.insert(e.first);
            boundaryVerts.insert(e.second);
            const Vec2 &a = mesh.vertices[e.first];
            const Vec2 &b = mesh.vertices[e.second];
            double dx = b.x - a.x, dy = b.y - a.y;
            double len = std::hypot(dx, dy);
            if (len <= kEps) continue;
            double nx = -dy / len * r, ny = dx / len * r;
            TopoDS_Face strip = makePlanarPolygonFace({
                gp_Pnt(a.x - nx, a.y - ny, 0),
                gp_Pnt(b.x - nx, b.y - ny, 0),
                gp_Pnt(b.x + nx, b.y + ny, 0),
                gp_Pnt(a.x + nx, a.y + ny, 0)
            });
            if (!strip.IsNull()) marginParts.push_back(strip);
        }

        for (int vid : boundaryVerts) {
            progress->check();
            const Vec2 &v = mesh.vertices[vid];
            gp_Circ circ(gp_Ax2(gp_Pnt(v.x, v.y, 0), gp_Dir(0, 0, 1)), r);
            TopoDS_Edge edge = BRepBuilderAPI_MakeEdge(circ).Edge();
            TopoDS_Wire wire = BRepBuilderAPI_MakeWire(edge).Wire();
            TopoDS_Face disk = BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), wire, Standard_True).Face();
            if (!disk.IsNull()) marginParts.push_back(disk);
        }

        if (delta > 0) {
            std::vector<TopoDS_Shape> all;
            all.reserve(marginParts.size() + 1);
            all.push_back(shape2D->shape);
            for (const auto &m : marginParts) all.push_back(m);
            return wrapShape(unifyIfReasonable(booleanShapes(0, all, *progress)), true);
        } else {
            std::vector<TopoDS_Shape> cutList;
            cutList.reserve(marginParts.size() + 1);
            cutList.push_back(shape2D->shape);
            for (const auto &m : marginParts) cutList.push_back(m);
            return wrapShape(unifyIfReasonable(booleanShapes(1, cutList, *progress)), true);
        }
    } catch (const CADCancelled &) {
        return emptyShape(true);
    } catch (...) {
        return emptyShape(true);
    }
}

extern "C" SCADShape *SCADTransform(const SCADShape *shape, const double m[16]) {
    if (!shape || shape->shape.IsNull() || !m) return emptyShape(shape ? shape->is2D : false);
    for (int i = 0; i < 16; ++i) {
        if (!std::isfinite(m[i])) return emptyShape(shape->is2D);
    }
    try {
        std::lock_guard<std::timed_mutex> lock(CADGate());
        // Pure 2D transforms ignore Z translation (m[11]) in OpenSCAD so 2D shapes stay in XY.
        bool stays2D = shape->is2D &&
            std::abs(m[8]) <= 1e-9 && std::abs(m[9]) <= 1e-9 &&
            std::abs(m[2]) <= 1e-9 && std::abs(m[6]) <= 1e-9;
        double tz = stays2D ? 0.0 : m[11];

        gp_Mat lin(m[0], m[1], m[2],
                   m[4], m[5], m[6],
                   m[8], m[9], m[10]);
        double det = lin.Determinant();
        if (std::abs(det) <= 1e-15) return emptyShape(shape->is2D);

        // Check if M * M^T == s^2 * I (similarity / rigid + reflection).
        gp_Mat mmt = lin.Multiplied(lin.Transposed());
        double s2 = std::cbrt(det * det);
        bool isSimilarity =
            std::abs(mmt.Value(1, 1) - s2) <= 1e-6 * std::max(1.0, s2) &&
            std::abs(mmt.Value(2, 2) - s2) <= 1e-6 * std::max(1.0, s2) &&
            std::abs(mmt.Value(3, 3) - s2) <= 1e-6 * std::max(1.0, s2) &&
            std::abs(mmt.Value(1, 2)) <= 1e-6 * std::max(1.0, s2) &&
            std::abs(mmt.Value(1, 3)) <= 1e-6 * std::max(1.0, s2) &&
            std::abs(mmt.Value(2, 3)) <= 1e-6 * std::max(1.0, s2);

        TopoDS_Shape current = shape->shape;
        double a00 = m[0], a01 = m[1], a02 = m[2];
        double a10 = m[4], a11 = m[5], a12 = m[6];
        double a20 = m[8], a21 = m[9], a22 = m[10];

        if (det < 0) {
            // Factor out mirror across YZ plane (x -> -x) first so remaining 3x3 has det > 0
            // and BRepBuilderAPI_Transform fixes solid/face orientation cleanly.
            gp_Trsf mirrorX;
            mirrorX.SetMirror(gp_Ax2(gp_Pnt(0, 0, 0), gp_Dir(1, 0, 0)));
            current = BRepBuilderAPI_Transform(current, mirrorX, Standard_True).Shape();
            a00 = -a00;
            a10 = -a10;
            a20 = -a20;
        }

        if (isSimilarity) {
            gp_Trsf trsf;
            trsf.SetValues(a00, a01, a02, m[3],
                           a10, a11, a12, m[7],
                           a20, a21, a22, tz);
            current = BRepBuilderAPI_Transform(current, trsf, Standard_True).Shape();
        } else {
            gp_GTrsf gtrsf(gp_Mat(a00, a01, a02,
                                  a10, a11, a12,
                                  a20, a21, a22),
                           gp_XYZ(m[3], m[7], tz));
            current = BRepBuilderAPI_GTransform(current, gtrsf, Standard_True).Shape();
        }

        if (stays2D) {
            // Ensure every 2D face normal still points +Z after mirror/2D reflection and preserve multi-face compounds.
            BRep_Builder builder;
            TopoDS_Compound fixed2D;
            builder.MakeCompound(fixed2D);
            int count = 0;
            for (TopExp_Explorer ex(current, TopAbs_FACE); ex.More(); ex.Next()) {
                TopoDS_Face f = TopoDS::Face(ex.Current());
                Standard_Real umin = 0, umax = 0, vmin = 0, vmax = 0;
                BRepTools::UVBounds(f, umin, umax, vmin, vmax);
                TopLoc_Location loc;
                Handle(Geom_Surface) surf = BRep_Tool::Surface(f, loc);
                if (!surf.IsNull()) {
                    gp_Pnt pt;
                    gp_Vec du, dv;
                    surf->D1(0.5 * (umin + umax), 0.5 * (vmin + vmax), pt, du, dv);
                    gp_Vec n = du.Crossed(dv).Transformed(loc.Transformation());
                    if (f.Orientation() == TopAbs_REVERSED) n.Reverse();
                    if (n.Z() < 0) f.Reverse();
                }
                builder.Add(fixed2D, f);
                ++count;
            }
            if (count == 1) {
                TopoDS_Iterator it(fixed2D);
                if (it.More()) current = it.Value();
            } else if (count > 1) {
                current = fixed2D;
            }
        }
        return wrapShape(current, stays2D);
    } catch (...) {
        return emptyShape(shape->is2D);
    }
}

extern "C" SCADShapeList *SCADListCreate(void) {
    return new (std::nothrow) SCADShapeList();
}

extern "C" void SCADListAdd(SCADShapeList *list, const SCADShape *shape) {
    if (list && shape) list->items.push_back(shape);
}

extern "C" void SCADListFree(SCADShapeList *list) {
    delete list;
}

extern "C" SCADShape *SCADBoolean(int op, const SCADShapeList *list, const CADCancel *token) {
    if (!list || list->items.empty()) return emptyShape(false);
    const auto &shapes = list->items;
    const int count = static_cast<int>(shapes.size());
    bool is2D = shapes[0] ? shapes[0]->is2D : false;
    if (op == 0) {
        for (int i = 0; i < count; ++i) {
            if (shapes[i] && !shapes[i]->shape.IsNull()) {
                is2D = shapes[i]->is2D;
                break;
            }
        }
    }
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();

        // For difference, if the first child itself is empty, the result is empty.
        if (op == 1 && (!shapes[0] || shapes[0]->shape.IsNull())) {
            return emptyShape(shapes[0] ? shapes[0]->is2D : false);
        }
        // For intersection, if any child is empty, the intersection is empty.
        if (op == 2) {
            for (int i = 0; i < count; ++i) {
                if (!shapes[i] || shapes[i]->shape.IsNull()) return emptyShape(shapes[0] ? shapes[0]->is2D : false);
            }
        }

        std::vector<TopoDS_Shape> valid;
        for (int i = 0; i < count; ++i) {
            if (shapes[i] && !shapes[i]->shape.IsNull() && shapes[i]->is2D == is2D) {
                valid.push_back(shapes[i]->shape);
            }
        }
        if (valid.empty()) return emptyShape(is2D);
        return wrapShape(booleanShapes(op, valid, *progress), is2D);
    } catch (const CADCancelled &) {
        return emptyShape(is2D);
    } catch (...) {
        return emptyShape(is2D);
    }
}

extern "C" SCADShape *SCADHull(const SCADShapeList *list, const CADCancel *token) {
    if (!list || list->items.empty()) return emptyShape(false);
    const auto &shapes = list->items;
    const int count = static_cast<int>(shapes.size());
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();

        bool all2D = true;
        int validCount = 0;
        for (int i = 0; i < count; ++i) {
            if (!shapes[i] || shapes[i]->shape.IsNull()) continue;
            ++validCount;
            if (!shapes[i]->is2D) all2D = false;
        }
        if (validCount == 0) return emptyShape(false);

        if (all2D) {
            std::vector<Vec2> pts;
            for (int i = 0; i < count; ++i) {
                if (!shapes[i] || shapes[i]->shape.IsNull()) continue;
                auto sub = sample2DVertices(shapes[i]->shape, *progress);
                pts.insert(pts.end(), sub.begin(), sub.end());
            }
            auto ring = convexHull2D(std::move(pts));
            if (ring.size() < 3) return emptyShape(true);
            return wrapShape(buildPolygonsWithHoles2D({ring}), true);
        }

        std::vector<Vec3> pts;
        for (int i = 0; i < count; ++i) {
            if (!shapes[i] || shapes[i]->shape.IsNull()) continue;
            auto sub = sample3DVertices(shapes[i]->shape, *progress);
            pts.insert(pts.end(), sub.begin(), sub.end());
        }
        auto tris = convexHull3D(pts, *progress);
        if (tris.empty()) return emptyShape(false);
        std::vector<TopoDS_Face> faces;
        faces.reserve(tris.size());
        for (const auto &t : tris) {
            TopoDS_Face f = makePlanarPolygonFace({
                gp_Pnt(t[0].x, t[0].y, t[0].z),
                gp_Pnt(t[1].x, t[1].y, t[1].z),
                gp_Pnt(t[2].x, t[2].y, t[2].z)
            });
            if (!f.IsNull()) faces.push_back(f);
        }
        return wrapShape(unifyIfReasonable(sewFacesToSolid(faces)), false);
    } catch (const CADCancelled &) {
        return emptyShape(false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" SCADShape *SCADMinkowski(const SCADShape *a, const SCADShape *b, const CADCancel *token) {
    if (!a || !b || a->shape.IsNull() || b->shape.IsNull()) return emptyShape(false);
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();

        if (a->is2D && b->is2D) {
            Mesh2D ma = extract2DMesh(a->shape, *progress);
            Mesh2D mb = extract2DMesh(b->shape, *progress);
            if (ma.triangles.empty() || mb.triangles.empty()) return emptyShape(true);
            std::vector<manifold::CrossSection> cells;
            cells.reserve(ma.triangles.size() * mb.triangles.size());
            for (const auto &ta : ma.triangles) {
                progress->check();
                for (const auto &tb : mb.triangles) {
                    manifold::SimplePolygon sumPts;
                    sumPts.reserve(9);
                    for (int i = 0; i < 3; ++i) {
                        for (int j = 0; j < 3; ++j) {
                            sumPts.push_back({
                                ma.vertices[ta[i]].x + mb.vertices[tb[j]].x,
                                ma.vertices[ta[i]].y + mb.vertices[tb[j]].y
                            });
                        }
                    }
                    cells.push_back(manifold::CrossSection::Hull(sumPts));
                }
            }
            if (cells.empty()) return emptyShape(true);
            auto merged = manifold::CrossSection::BatchBoolean(cells, manifold::OpType::Add);
            return wrapShape(crossSectionToShape2D(merged), true);
        }

        // 3D Minkowski sum over sampled vertex clouds (exact for convex operands such as rounded boxes/cylinders).
        auto pa = sample3DVertices(a->shape, *progress);
        auto pb = sample3DVertices(b->shape, *progress);
        if (pa.empty() || pb.empty()) return emptyShape(false);
        auto subsample = [](std::vector<Vec3> &v, size_t cap) {
            if (v.size() <= cap) return;
            std::vector<Vec3> out;
            out.reserve(cap);
            double step = static_cast<double>(v.size()) / cap;
            for (size_t i = 0; i < cap; ++i) out.push_back(v[static_cast<size_t>(i * step)]);
            v = std::move(out);
        };
        subsample(pa, 96);
        subsample(pb, 64);
        std::vector<Vec3> sums;
        sums.reserve(pa.size() * pb.size());
        for (const auto &va : pa) {
            progress->check();
            for (const auto &vb : pb) sums.push_back(va + vb);
        }
        auto tris = convexHull3D(sums, *progress);
        std::vector<TopoDS_Face> faces;
        faces.reserve(tris.size());
        for (const auto &t : tris) {
            TopoDS_Face f = makePlanarPolygonFace({
                gp_Pnt(t[0].x, t[0].y, t[0].z),
                gp_Pnt(t[1].x, t[1].y, t[1].z),
                gp_Pnt(t[2].x, t[2].y, t[2].z)
            });
            if (!f.IsNull()) faces.push_back(f);
        }
        return wrapShape(unifyIfReasonable(sewFacesToSolid(faces)), false);
    } catch (const CADCancelled &) {
        return emptyShape(false);
    } catch (...) {
        return emptyShape(false);
    }
}

extern "C" int SCADShapeIsEmpty(const SCADShape *shape) {
    return (!shape || shape->shape.IsNull()) ? 1 : 0;
}

extern "C" int SCADShapeIs2D(const SCADShape *shape) {
    return (shape && shape->is2D) ? 1 : 0;
}

extern "C" SCADShape *SCADCloneShape(const SCADShape *shape) {
    if (!shape) return emptyShape(false);
    return wrapShape(shape->shape, shape->is2D);
}

extern "C" void SCADFreeShape(SCADShape *shape) {
    delete shape;
}

extern "C" SCADScene *SCADSceneCreate(void) {
    return new (std::nothrow) SCADScene();
}

extern "C" int SCADSceneAddPart(SCADScene *scene, int parent, const char *name, int color, const SCADShape *leafShape) {
    if (!scene) return -1;
    int id = static_cast<int>(scene->parts.size());
    std::string label = (name && name[0]) ? std::string(name) : ("Part " + std::to_string(id + 1));
    TopoDS_Shape leaf = leafShape ? leafShape->shape : TopoDS_Shape();
    scene->parts.push_back({parent, std::move(label), leaf, color});
    return id;
}

extern "C" CADMesh *SCADSceneToMesh(const SCADScene *scene, long maxTriangles, const CADCancel *token) {
    CADMesh *result = static_cast<CADMesh *>(std::calloc(1, sizeof(CADMesh)));
    if (!result) return nullptr;
    if (!scene || scene->parts.empty()) {
        result->status = CADStatusEmpty;
        return result;
    }
    int status = CADStatusUnreadable;
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();
        CADQuiet();

        auto assembly = std::make_unique<CADAssembly>();
        assembly->parts = scene->parts;
        BRep_Builder builder;
        TopoDS_Compound compound;
        builder.MakeCompound(compound);
        int leaves = 0;
        for (const auto &part : assembly->parts) {
            if (!part.leaf.IsNull()) {
                builder.Add(compound, part.leaf);
                ++leaves;
            }
        }
        if (leaves == 0) {
            status = CADStatusEmpty;
        } else {
            status = CADTriangulateShape(compound, false, maxTriangles, std::move(assembly), nullptr, result, *progress);
        }
        progress->check();
    } catch (const CADCancelled &) {
        status = CADStatusCancelled;
    } catch (const std::bad_alloc &) {
        status = CADStatusNoMemory;
    } catch (const Standard_OutOfMemory &) {
        status = CADStatusNoMemory;
    } catch (...) {
        status = CADStatusUnreadable;
    }
    if (status != CADStatusRead) {
        std::free(result->triangles);
        std::free(result->lines);
        delete static_cast<CADAssembly *>(result->assembly);
        *result = CADMesh();
    }
    result->status = status;
    return result;
}

extern "C" int SCADSceneExportSTEP(const SCADScene *scene, const char *path, const CADCancel *token,
                                   char *errorBuf, int errorCap) {
    auto setErr = [&](const char *msg) {
        if (errorBuf && errorCap > 0) {
            std::snprintf(errorBuf, static_cast<size_t>(errorCap), "%s", msg);
        }
    };
    if (!scene || !path || !path[0]) {
        setErr("No shapes to export.");
        return 1;
    }
    try {
        Handle(CADReadProgress) progress = new CADReadProgress(token);
        std::unique_lock<std::timed_mutex> lock(CADGate(), std::defer_lock);
        while (!lock.try_lock_for(std::chrono::milliseconds(50))) progress->check();
        CADQuiet();

        Handle(TDocStd_Document) doc = new TDocStd_Document("BinXCAF");
        Handle(XCAFDoc_ShapeTool) shapeTool = XCAFDoc_DocumentTool::ShapeTool(doc->Main());
        Handle(XCAFDoc_ColorTool) colorTool = XCAFDoc_DocumentTool::ColorTool(doc->Main());

        const int count = static_cast<int>(scene->parts.size());
        std::vector<TDF_Label> labels(count);
        std::vector<bool> hasChildren(count, false);
        for (const auto &p : scene->parts) {
            if (p.parent >= 0 && p.parent < count) hasChildren[p.parent] = true;
        }

        int exportedLeaves = 0;
        for (int i = 0; i < count; ++i) {
            progress->check();
            const auto &part = scene->parts[i];
            TopoDS_Shape cleanLeaf = part.leaf.IsNull() ? TopoDS_Shape() : unifyIfReasonable(part.leaf, 200);
            if (!cleanLeaf.IsNull()) {
                labels[i] = shapeTool->AddShape(cleanLeaf, Standard_False);
                ++exportedLeaves;
            } else if (hasChildren[i]) {
                labels[i] = shapeTool->NewShape();
            } else {
                continue;
            }
            TDataStd_Name::Set(labels[i], TCollection_ExtendedString(part.name.c_str(), Standard_True));
            if (part.color >= 0) {
                double r = ((part.color >> 16) & 0xFF) / 255.0;
                double g = ((part.color >> 8) & 0xFF) / 255.0;
                double b = (part.color & 0xFF) / 255.0;
                Quantity_Color col(r, g, b, Quantity_TOC_sRGB);
                colorTool->SetColor(labels[i], col, XCAFDoc_ColorSurf);
                if (!cleanLeaf.IsNull()) {
                    colorTool->SetColor(cleanLeaf, col, XCAFDoc_ColorSurf);
                }
            }
        }

        if (exportedLeaves == 0) {
            setErr("This OpenSCAD model has no shapes to export.");
            return 2;
        }

        for (int i = 0; i < count; ++i) {
            const auto &part = scene->parts[i];
            if (part.parent >= 0 && part.parent < count && !labels[i].IsNull() && !labels[part.parent].IsNull()) {
                TDF_Label occ = shapeTool->AddComponent(labels[part.parent], labels[i], TopLoc_Location());
                TDataStd_Name::Set(occ, TCollection_ExtendedString(part.name.c_str(), Standard_True));
            }
        }
        shapeTool->UpdateAssemblies();

        Interface_Static::SetCVal("write.step.schema", "AP214IS");
        Interface_Static::SetCVal("write.step.unit", "MM");
        STEPCAFControl_Writer writer;
        writer.SetNameMode(Standard_True);
        writer.SetColorMode(Standard_True);
        if (!writer.Transfer(doc, STEPControl_AsIs, nullptr, progress->Start())) {
            setErr("Open CASCADE could not prepare the STEP document.");
            return 3;
        }
        progress->check();
        if (writer.Write(path) != IFSelect_RetDone) {
            setErr("Could not write the STEP file.");
            return 4;
        }
        return 0;
    } catch (const CADCancelled &) {
        return CADStatusCancelled;
    } catch (const std::bad_alloc &) {
        setErr("Not enough memory to export this STEP model.");
        return CADStatusNoMemory;
    } catch (const Standard_OutOfMemory &) {
        setErr("Not enough memory to export this STEP model.");
        return CADStatusNoMemory;
    } catch (const Standard_Failure &e) {
        setErr(e.GetMessageString() ? e.GetMessageString() : "STEP export failed.");
        return 1;
    } catch (...) {
        setErr("STEP export failed.");
        return 1;
    }
}

extern "C" void SCADSceneFree(SCADScene *scene) {
    delete scene;
}
