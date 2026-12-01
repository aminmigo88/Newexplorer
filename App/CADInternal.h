// Shared Open CASCADE helpers for STEP/IGES reading (CADMesh.cpp) and OpenSCAD B-Rep evaluation/export (SCADShape.cpp).

#ifndef CAD_INTERNAL_H
#define CAD_INTERNAL_H

#include "CADMesh.h"

#include <Message_ProgressIndicator.hxx>
#include <TopoDS_Shape.hxx>
#include <XCAFPrs.hxx>

#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

struct CADCancel {
    std::atomic<bool> stopped{false};
};

struct CADCancelled {};

class CADReadProgress : public Message_ProgressIndicator {
public:
    explicit CADReadProgress(const CADCancel *token) : token_(token) {}
    Standard_Boolean UserBreak() override { return token_ && token_->stopped.load(); }
    void check() {
        if (UserBreak()) throw CADCancelled();
    }

private:
    const CADCancel *token_;
    void Show(const Message_ProgressScope &, Standard_Boolean) override {}
};

enum CADStatus {
    CADStatusRead = 0,
    CADStatusUnreadable = 1,
    CADStatusEmpty = 2,
    CADStatusTooBig = 3,
    CADStatusNoMemory = 4,
    CADStatusCancelled = 5
};

struct CADPartEntry {
    int parent;
    std::string name;
    TopoDS_Shape leaf;
    int color;
};

struct CADAssembly {
    std::vector<CADPartEntry> parts;
    std::vector<CADSpan> spans;
};

std::timed_mutex &CADGate();
void CADQuiet();
int CADTriangulateShape(const TopoDS_Shape &shape, bool singleGroupMode, long maxTriangles,
                        std::unique_ptr<CADAssembly> assembly,
                        const XCAFPrs_IndexedDataMapOfShapeStyle *styles,
                        CADMesh *result, CADReadProgress &progress);

#endif
