// Fast OpenSCAD 3D preview & STL mesh kernel backed by Manifold + Clipper2 (SCADManifold.cpp).
// Plain C interface callable from Swift via the bridging header.

#ifndef SCADMANIFOLD_H
#define SCADMANIFOLD_H

#include "CADMesh.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SCADFastShape SCADFastShape;
typedef struct SCADFastList SCADFastList;
typedef struct SCADFastScene SCADFastScene;

// 3D primitives (dimensions in millimetres).
SCADFastShape *SCADFastMakeBox(double dx, double dy, double dz, int centered);
SCADFastShape *SCADFastMakeSphere(double r, int segments);
SCADFastShape *SCADFastMakeCylinder(double h, double r1, double r2, int centered, int segments);
SCADFastShape *SCADFastMakePolyhedron(const double *points, int pointCount,
                                      const int *faceIndices, const int *faceCounts, int faceCount);
SCADFastShape *SCADFastFromTriangles(const float *positions, long floatCount);

// 2D primitives in the XY plane (Z = 0).
SCADFastShape *SCADFastMakeCircle2D(double r, int segments);
SCADFastShape *SCADFastMakeSquare2D(double dx, double dy, int centered);
SCADFastShape *SCADFastMakePolygon2D(const double *points, int pointCount,
                                     const int *ringIndices, const int *ringCounts, int ringCount,
                                     int nonZeroFill);

// 2D <-> 3D operations and Clipper2 2D offsetting.
SCADFastShape *SCADFastLinearExtrude(const SCADFastShape *shape2D, double height, int centered,
                                     double twistDegrees, double scaleX, double scaleY,
                                     int slices, const CADCancel *token);
SCADFastShape *SCADFastRotateExtrude(const SCADFastShape *shape2D, double angleDegrees,
                                     int segments, const CADCancel *token);
SCADFastShape *SCADFastProjection2D(const SCADFastShape *shape3D, int cutAtZ0, const CADCancel *token);
SCADFastShape *SCADFastOffset2D(const SCADFastShape *shape2D, double delta, int roundJoin,
                                int segments, const CADCancel *token);

// Affine 4x4 row-major transform [m00 m01 m02 tx; m10 m11 m12 ty; m20 m21 m22 tz; 0 0 0 1].
SCADFastShape *SCADFastTransform(const SCADFastShape *shape, const double matrix16[16]);

SCADFastList *SCADFastListCreate(void);
void SCADFastListAdd(SCADFastList *list, const SCADFastShape *shape);
void SCADFastListFree(SCADFastList *list);

// CSG operations (op: 0 = union, 1 = difference, 2 = intersection).
SCADFastShape *SCADFastBoolean(int op, const SCADFastList *list, const CADCancel *token);
SCADFastShape *SCADFastHull(const SCADFastList *list, const CADCancel *token);
SCADFastShape *SCADFastMinkowski(const SCADFastShape *a, const SCADFastShape *b, const CADCancel *token);

int SCADFastShapeIsEmpty(const SCADFastShape *shape);
int SCADFastShapeIs2D(const SCADFastShape *shape);
void SCADFastFreeShape(SCADFastShape *shape);

// Scene assembly and direct mesh extraction for the 3D viewer and binary STL export.
SCADFastScene *SCADFastSceneCreate(void);
int SCADFastSceneAddPart(SCADFastScene *scene, int parent, const char *name, int color, const SCADFastShape *leafShape);
CADMesh *SCADFastSceneToMesh(const SCADFastScene *scene, long maxTriangles, const CADCancel *token);
void SCADFastSceneFree(SCADFastScene *scene);

#ifdef __cplusplus
}
#endif

#endif
