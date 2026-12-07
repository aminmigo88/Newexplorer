// OpenSCAD B-Rep geometry kernel and STEP/STP exporter backed by Open CASCADE Technology (SCADShape.cpp).
// Plain C interface callable from Swift via the bridging header.

#ifndef SCADSHAPE_H
#define SCADSHAPE_H

#include "CADMesh.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SCADShape SCADShape;
typedef struct SCADShapeList SCADShapeList;
typedef struct SCADScene SCADScene;

// 3D primitives (dimensions in millimetres).
SCADShape *SCADMakeBox(double dx, double dy, double dz, int centered);
SCADShape *SCADMakeSphere(double r, int segments);
SCADShape *SCADMakeCylinder(double h, double r1, double r2, int centered, int segments);
SCADShape *SCADMakePolyhedron(const double *points, int pointCount,
                              const int *faceIndices, const int *faceCounts, int faceCount);
SCADShape *SCADFromTriangles(const float *positions, long floatCount);

// 2D primitives in the XY plane (Z = 0).
SCADShape *SCADMakeCircle2D(double r, int segments);
SCADShape *SCADMakeSquare2D(double dx, double dy, int centered);
SCADShape *SCADMakePolygon2D(const double *points, int pointCount,
                             const int *ringIndices, const int *ringCounts, int ringCount,
                             int nonZeroFill);

// 2D <-> 3D operations and 2D offsetting.
SCADShape *SCADLinearExtrude(const SCADShape *shape2D, double height, int centered,
                             double twistDegrees, double scaleX, double scaleY,
                             int slices, const CADCancel *token);
SCADShape *SCADRotateExtrude(const SCADShape *shape2D, double angleDegrees,
                             int segments, const CADCancel *token);
SCADShape *SCADProjection2D(const SCADShape *shape3D, int cutAtZ0, const CADCancel *token);
SCADShape *SCADOffset2D(const SCADShape *shape2D, double delta, int roundJoin,
                        int segments, const CADCancel *token);

// Affine 4x4 row-major transform [m00 m01 m02 tx; m10 m11 m12 ty; m20 m21 m22 tz; 0 0 0 1].
SCADShape *SCADTransform(const SCADShape *shape, const double matrix16[16]);

SCADShapeList *SCADListCreate(void);
void SCADListAdd(SCADShapeList *list, const SCADShape *shape);
void SCADListFree(SCADShapeList *list);

// CSG operations (op: 0 = union, 1 = difference, 2 = intersection).
SCADShape *SCADBoolean(int op, const SCADShapeList *list, const CADCancel *token);
SCADShape *SCADHull(const SCADShapeList *list, const CADCancel *token);
SCADShape *SCADMinkowski(const SCADShape *a, const SCADShape *b, const CADCancel *token);

int SCADShapeIsEmpty(const SCADShape *shape);
int SCADShapeIs2D(const SCADShape *shape);
SCADShape *SCADCloneShape(const SCADShape *shape);
void SCADFreeShape(SCADShape *shape);

// Scene assembly, meshing for the 3D viewer, and ISO-10303-21 STEP/STP export.
SCADScene *SCADSceneCreate(void);
int SCADSceneAddPart(SCADScene *scene, int parent, const char *name, int color, const SCADShape *leafShape);
CADMesh *SCADSceneToMesh(const SCADScene *scene, long maxTriangles, const CADCancel *token);
// Returns 0 on success, 5 on cancellation, non-zero on error (writing a message into errorBuf).
int SCADSceneExportSTEP(const SCADScene *scene, const char *path, const CADCancel *token,
                        char *errorBuf, int errorCap);
void SCADSceneFree(SCADScene *scene);

#ifdef __cplusplus
}
#endif

#endif
