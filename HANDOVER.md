# NewExplorer handover

## Release roadmap

| Version | Approved scope |
| --- | --- |
| 0.12.0 | Optimize CAD memory, cancel CAD loading, recover interrupted SMB transfers, improve regression testing, establish shared AI handover. |
| 0.13.0 | Original STEP colors, assembly hierarchy, individual component selection, hide and isolate components, dimensions and measurement tools. |
| 0.14.0 | 7z and encrypted archives, transfer queue, favorite locations, additional tabs, SFTP support. |
| 0.15.0 | Incoming file preview & archive browsing, interactive storage review with largest files, SHA-256/MD5 checksums in Info, plain-text/config/G-code editor, and file-manager bug sweep. |
| 0.16.0 | OpenSCAD (`.scad`) 3D B-Rep viewer, **3D \| Code** switch, Customizer parameter controls, and export to `.step`, `.stp`, and `.stl`. |

| 0.17.0 | Live transfer speed and ETA; bidirectional SMB throughput test; app-folder alias detection and rename UI. |

## Current work

### Build 30 (0.17.30) · SMB read-size comparison

Branch `dev/build30` from Build 29 (`3cdb344`). Main and both earlier candidates retain their histories. Amine reported roughly 8 MiB progress increments from Windows on Build 28. The pinned AMSMB2 read loop asks for the negotiated maximum, waits for completion, writes locally and reports progress once. libsmb2 can reduce the wire request according to available credits. Request size and a single outstanding read are separate possible throughput limits. The 5-second ISO rate and the whole-file benchmark rate use different averaging intervals.

The optional comparison uses the existing transfer and journal path. Upload once, read the same staged file four times in ABBA or BAAB order (random start), measure each complete download and verify every digest. A uses the negotiated read size, B caps each application read at 512 KiB. Compare the actual sizes reported because some servers already negotiate small reads. Raw LAN and the original speed test remain available.

On the iPhone use MSI/shared → SMB speed test → 32 MiB → Compare SMB read sizes. Save pass times and request timings. If both capped runs consistently win, repeat at 128 MiB before trying a cap on ordinary copies. If request counts rise and times are flat or slower, compare a bounded credit-aware pipeline with the same request size and check raw LAN and local stream time. Keep signing, encryption, digest, cancellation and recovery semantics. Upload scheduling is a separate experiment. Rust is a candidate if profiling or a controlled transport comparison justifies the integration. Device throughput and the Build 29 rename fix await owner results.

### Build 29 (0.17.29) · Rename layout and transfer diagnostics

Branched from Build 28 a99d83a. Amine tested build 28 on iPhone 17 Pro Max. The two SMB benchmark directions, speed/ETA, Delta and Brave automatic names and persistent folder permissions passed. File/folder Rename showed clipped tops and bottoms of letters with the keyboard open. A regular item previously used a system alert while shortcut aliases used a sheet. Check accented capitals and descenders in both editors on device.

Build 28 branch CI passed. The independent PR attempt had two unexpected UI failures (Files picker and photo viewer) and its retry was cancelled. Keep existing assertions. The device baseline was 32 MiB in 35.33/35.34 s with verified digest and cleanup. The ISO meter advanced from 16.8 to 25.2 MB. Build 29 keeps transfer scheduling and recovery intact; benchmark tracing separates file reads/writes from SMB request time and the final upload flush. Compare three runs per size and direction against the raw LAN peer and a normal copy. Record physical results before choosing any optimization or merging #26.

### Build 28 (0.17.28) · Transfer diagnostics and app-folder names

Owner approved this milestone on 2026-12-01. Separate development branch `dev/v0.17.0` from consolidated main `0d15de3`. Changes split into rolling ETA, recoverable SMB speed test, and app-folder aliases; version, build, package and tests updated together.

- Transfer ETA: rolling 5-second rate from existing byte meter; minimum measurement window; unknown-size, stalled, conflict, cancellation and finishing states; adjust expected byte budget when skipped or metadata-only items complete. Effective rate is not raw link speed, and clones/renames may not yield a meaningful speed.
- SMB speed test: pane ⋯ menu on a writable share; 16/32/64/128 MiB random data, existing upload/download routines, elapsed times, SHA-256 round trip, cancellation and recoverable journal cleanup. No existing file is overwritten or published. A disconnect can leave a journaled .NX staging file until the same folder is reopened. Compare against a separate raw LAN benchmark; SFTP benchmark not implemented.
- App folders: public URL metadata, filesystem display name and conservative provider identifier inference. Unresolved Documents names prompt for a friendly shortcut alias after picker dismissal, with per-folder contents examples. Existing names/grants are preserved. Separate UUIDs/bookmarks remain independent. Larger rename sheet changes only the alias.
- Regression coverage: rate/ETA and stall recovery; random payload and digest; benchmark cleanup on success, cancellation and reconnect; independent Documents aliases and bookmark persistence; conservative identifier parsing. Existing picker UI test accepts the new optional naming step without suppressing assertions.
- Validation: candidate not yet compiled or verified on physical iPhone. CI must pass and package the unsigned IPA before installation. On device test both SMB directions, cancellation and cleanup, large-file ETA, Delta/Brave aliases, rename and access after relaunch. No direct Windows throughput or iOS metadata measurements on candidate. Hold merge until owner approval.



### Build 27 (0.16.27) · OpenSCAD preview fixes

Based on build 26. Fixed grouped coordinates after commas and separated the 300,000 statement/iteration budget from a two-million-expression budget. The laptop stand default assembly required 1,258,493 expressions and 209,651 other steps in the instrumented evaluator. The model sources were kept outside the repository.

**Release approval (2026-12-01):** The owner reported “Build 27 works fine” on the physical iPhone and explicitly approved repository consolidation. This is overall device feedback, not a separately documented test of every export, Customizer, iCloud or SMB path. Both [branch CI and IPA packaging](https://github.com/aminmigo88/Newexplorer/actions/runs/46610702249) and [PR CI](https://github.com/aminmigo88/Newexplorer/actions/runs/46611317899) passed for source `1f6a5ad`. [Unsigned Build 27 artifact](https://github.com/aminmigo88/Newexplorer/actions/runs/46610702249/artifacts/15470772310).

**Integration (completed 2026-12-01):** Merged #25 → #24 → #22 → #21 into main at `a27296e`, preserving commit history and the tested Build 27 implementation. Closed superseded #23; zero open PRs at consolidation. The only tree difference relative to tested Build 27 source `1f6a5ad` was HANDOVER.md. #23 is superseded by #24: the editor regression tests are identical, and the editor implementation differs only in SCAD routing for the 0.16 branch. Do not merge the old 0.15 packaging. Next planned assignment: network link speed test between iPhone and Windows, followed by transfer ETA; start on a separate branch from consolidated main. Specific Windows/SMB and iCloud checks remain pending where not individually reported.

**Physical Files picker regression check (2026-12-01, owner-reported, installed Build 27, iPhone 17 Pro Max / iOS 27.2.1):** PASS — picker opens normally; On My iPhone root opens; adding external app folders works; external folder opens in pane B; folder access survives app restart. All five checks passed. The separate single-file picker test was not explicitly exercised in this manual checklist.

**Main CI:** [Run 46635968319](https://github.com/aminmigo88/Newexplorer/actions/runs/46635968319), attempt 1: 90 passed, one failed, zero skipped. `LocationChoiceTests/testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()` failed in `showOnMyIPhone(in:)` while searching for the simulator fixture; the diagnostic hierarchy showed the app's own panes rather than the system picker. Attempt 2 subsequently completed successfully. Device results support a simulator/UI automation reliability issue; precise cause remains unconfirmed. Keep the test enabled and investigate its picker navigation/presentation if repeated; do not change production file access solely to silence this failure.

**Additional device feedback (2026-12-01, Build 27):** Adding GarageBand shows its app name, while Delta and Brave appear as `Documents`; both third-party folders open, and changing one saved display name does not change the other. The native `Name in list` alert text field is too cramped for comfortable editing. `Places.displayName(for:)` currently checks container/localized metadata and a `#`-prefixed provider identifier, otherwise uses the last path component; the precise metadata returned for these apps is not yet measured. `Places.rename` uses the individual saved UUID and leaves the bookmark unchanged. Approved Build 28 follow-up: improve public-API name resolution with diagnostic evidence, prompt for a friendly alias only when unresolved (support multiple independent folders), and replace the rename alert with a roomy focused editor; preserve existing manually assigned names and grants. Add regressions for separate Documents folders and name persistence.

### Build 26 (0.16.26) · Editor safety on the OpenSCAD branch

Based on build 24 at fd9808b. Carries the editor changes and regression tests from PR #23 without its 0.15 packaging. The Customizer regression saves a parameter, reopens the model to verify its dimension and checks that a subsequent stale save preserves external edits. Existing build 24 findings remain tracked. Physical validation is pending.

Source c8dd6e9, [PR #24](https://github.com/aminmigo88/Newexplorer/pull/24). All 88 tests succeeded independently in the [branch](https://github.com/aminmigo88/Newexplorer/actions/runs/46536460857) and [PR](https://github.com/aminmigo88/Newexplorer/actions/runs/46536475205) simulator results. The downloaded [build 26 IPA](https://github.com/aminmigo88/Newexplorer/actions/runs/46536460857/artifacts/15436075398) passed archive integrity, embedded version, SMB framework, Manifold/Clipper2 notices and SHA-256 verification (79c3f6b5a8304d78d3ae96ecadcfb38382d769e0021da9ffdd09651b58a76197). Amine’s physical iPhone and iCloud tests remain pending.

### Build 24 (`0.16.24`) — Fast Manifold + Clipper2 OpenSCAD engine & optimized STEP export (`dev/v0.16.0`)

- **Physical-device feedback on build 23 (`0.16.23`)**: Amine tested `0.16.23` on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) and reported that opening a complex `.scad` file took ~1 minute, asking whether that was expected before approving a two-speed engine upgrade.
- **Root cause & approved two-speed architecture**:
  - In `0.16.23`, opening any `.scad` file evaluated full single-threaded Open CASCADE B-Rep booleans (`SetRunParallel(Standard_False)`), ran `ShapeUpgrade_UnifySameDomain` after every intermediate boolean, fused multi-part user `module`s and `union()` blocks eagerly before cutting, and built circular 2D `offset` profiles by fusing one `gp_Circ` face per boundary vertex.
  - **1. Interactive 3D preview, Customizer updates & `.stl` export (`App/SCADManifold.h`, `App/SCADManifold.cpp`, `Scripts/prepare_manifold.sh`)**:
    - Pinned **Manifold `v3.0.1`** (`98b8142519d35c13e0e25cfa9fd6e3a271403be6`, Apache-2.0) and **Clipper2 `1.5.2`** (`6901921c4be75126d1de60bfd24bd86a61319fd0`, Boost-1.0) compiled directly in Xcode (`-O2 -DMANIFOLD_CROSS_SECTION -DMANIFOLD_PAR=-1`).
    - `SCADDocument.evaluate(...)` now runs exclusively on `SCADManifoldBackend` (`SCADFast*`), producing watertight `CADMesh*` buffers directly from `manifold::Manifold` / `manifold::CrossSection` with zero Open CASCADE calls when opening a `.scad` file, adjusting **Parameters** sliders, editing `.scad` code, or exporting binary `.stl`.
  - **2. Lazy group nodes & on-demand multi-core Open CASCADE `.step` / `.stp` export (`App/SCAD.swift`, `App/SCADShape.cpp`)**:
    - User `module`s and `union()` blocks now stay lazy group nodes (`shape: nil`) instead of eagerly fusing child shapes; `difference()`, `hull()` and `combineNodes` flatten leaf tool shapes directly into a single batch operation.
    - `SCADDocument.export(..., format: .step / .stp)` evaluates `SCADBRepBackend` on demand with multi-threaded booleans/meshing (`SetRunParallel(Standard_True)`), `Clipper2`-accelerated complex 2D `offset`/`projection`/`minkowski` (while preserving exact analytical `gp_Circ` cylindrical fillet surfaces on simple `<= 12`-edge profiles), and `ShapeUpgrade_UnifySameDomain` deferred once per exported leaf inside `SCADSceneExportSTEP`.
  - **Regression coverage (`Tests/SCADTests.swift`)**: Added `testComplexMultiHoleEnclosureEvaluatesFastViaManifoldAndExportsSTEPAndSTL` (**85 total tests**).
- **Performance measurements (native Linux `g++ -O2` benchmark on scalloped `offset` + 48-vent + 8-hex-nut + 4-`hull` + `rotate_extrude` enclosure; separate from iPhone hardware)**:
  - **Build 23 (`0.16.23`) OCCT 3D open/preview**: **`51,730.4 ms`** (`51.7 s`, matching Amine's ~1 minute observation on complex `.scad` models).
  - **Build 24 (`0.16.24`) Manifold + Clipper2 3D open/preview**: **`118.23 ms`** (`0.118 s`, median of 5 runs, `9,276` triangles) — **`437.6×` faster** 3D open and slider updates.
  - **Build 24 (`0.16.24`) on-demand optimized OCCT `.step` export**: **`2,038.9 ms`** (`2.04 s`, median of 3 runs, verified via `CADMeshRead` round-trip at `12,396` triangles) — **`25.4×` faster** `.step`/`.stp` export.
- **Build 24 (`0.16.24`) verification**:
  - **Candidate source**: `3eb317b` on `dev/v0.16.0` ([draft PR #22](https://github.com/aminmigo88/Newexplorer/pull/22), stacked on [draft PR #21](https://github.com/aminmigo88/Newexplorer/pull/21)).
  - **Simulator results**: [Branch run 46448410081](https://github.com/aminmigo88/Newexplorer/actions/runs/46448410081) succeeded on Attempt 1 across all **85 tests** (`0` skipped, `0` failed): **84 passed** and **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`). [PR run 46448428307](https://github.com/aminmigo88/Newexplorer/actions/runs/46448428307) on the same commit passed all **81 unit tests** (including all 6 `SCADTests`) and 2 UI tests (`83` passed, `1` expected failure) and stopped on the transient iOS simulator Files-picker delivery drop in `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()`.
  - **Package validation**: `Newexplorer-v0.16.24-unsigned.ipa` ([artifact 15395736526](https://github.com/aminmigo88/Newexplorer/actions/runs/46448410081/artifacts/15395736526), `15,854,642` bytes, version `0.16.24`, build `24`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, `Manifold` + `Clipper2` notices verified in `ThirdPartyNotices.txt`, SHA-256 `429445ca0bea23fc4cc8a126312e8175f861bca7547865c60da4e16eaa056b8f`).
  - **Physical device check (next step)**: Install `Newexplorer-v0.16.24-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `.scad` opening time on the same model tested on `0.16.23`, **Parameters** responsiveness, and **Export STEP (`.step`) / STP (`.stp`) / STL (`.stl`)**. Keep PRs #21 and #22 in draft until approved.

### Build 23 (`0.16.23`, superseded by build 24) — OpenSCAD (`.scad`) 3D viewer, Customizer & STEP/STP/STL export (`dev/v0.16.0`)

- **Approved scope**: Amine requested OpenSCAD (`.scad`) support with **3D rendering**, a **3D | Code** switch, in-place text editing, **Customizer parameter controls**, and **Export to `.stl`, `.step`, and `.stp`**. Implemented on stacked milestone branch `dev/v0.16.0` (based on `dev/v0.15.0` at `5945d06` so draft PR [#21](https://github.com/aminmigo88/Newexplorer/pull/21) stays untouched until merged).
- **Architecture & changes**:
  - **Open CASCADE B-Rep CSG & STEP/STP exporter (`App/SCADShape.h`, `App/SCADShape.cpp`, `App/CADInternal.h`, `App/CADMesh.cpp`, `App/Model3D.swift`)**:
    - Reuses the existing cached `Vendor/occt` 7.9.3 static toolkits (`Scripts/build_occt.sh` unchanged — zero OCCT rebuild required) and shares `CADGate()` + `CADTriangulateShape()` with `CADMeshRead`.
    - Builds analytical B-Rep solids (`BRepPrimAPI_MakeBox`, `MakeSphere`, `MakeCylinder`, `MakeCone`, `MakePrism`, `MakeRevol`, `GC_MakeCircle`) for smooth CAD surfaces and exact faceted solids when low-poly `$fn` (`3...24`, such as `$fn = 6` hex sockets) is specified.
    - Supports multi-contour 2D polygons with holes, analytical circular/miter 2D `offset`, `projection(cut = true/false)`, twisted/scaled `linear_extrude`, multi-tool fuzzy CSG (`BRepAlgoAPI_Fuse` / `Cut` / `Common` + `ShapeUpgrade_UnifySameDomain`), 2D & 3D `hull`, `minkowski`, `polyhedron`, and `import` of sibling `.stl`/`.3mf`/`.step`/`.iges` files.
    - Exports ISO-10303-21 AP214 `.step` and `.stp` files via `STEPCAFControl_Writer` preserving module part names (`TDataStd_Name`) and RGB surface colors (`XCAFDoc_ColorSurf`).
  - **OpenSCAD parser, evaluator, CoreText `text()` & Customizer (`App/SCAD.swift`)**:
    - Evaluates OpenSCAD expressions, list comprehensions (`for`, `if`, `let`, `each`), user `function` and `module` closures with `children()` and dynamic `$`-variables, CoreText glyph outlines for `text(...)`, sibling `include <...>` / `use <...>` (blocking `../` traversal outside the granted folder), `#`/`%`/`*`/`!` modifiers, and step/recursion cancellation guards.
    - Discovers OpenSCAD Customizer parameters (`/* [Section] */`, `/* [Hidden] */`, `[min:step:max]` sliders, choice lists, toggles, numbers, strings and vectors), recomputes dependent top-level formulas on override, rewrites `.scad` parameter defaults on save, and streams binary `.stl` exports with error propagation and `.NX-` atomic staging.
  - **Viewer & browser UI (`App/SCADView.swift`, `App/Viewer.swift`, `App/TextFile.swift`, `App/Thumbnails.swift`, `App/Browser.swift`)**:
    - `SCADViewController` embeds `Model3DViewController` (including `CADInspector` assembly tree, dimensions and surface point measurement) and `TextPreviewController` beneath a dedicated control bar with **Parameters**, **Export** (`.step`, `.stp`, `.stl`) and **3D | Code**, plus row context-menu **Export 3D model** on local `.scad` files.
  - **Regression coverage (`Tests/SCADTests.swift`)**: Added 5 end-to-end test suites covering `.scad` routing/icons, parametric booleans/extrusions/hull/Customizer overrides & source rewriting, `.step`/`.stp`/`.stl` round-trip verification + non-overwriting unique naming, `include`/`use` + path-traversal blocking, and `SCADViewController` 3D loading (**84 total tests**).
- **Build 23 (`0.16.23`) verification**:
  - **Candidate source**: `4ba2000` on `dev/v0.16.0` ([draft PR #22](https://github.com/aminmigo88/Newexplorer/pull/22), stacked on [draft PR #21](https://github.com/aminmigo88/Newexplorer/pull/21)).
  - **Native Linux OCCT C++ check**: `App/CADMesh.cpp` + `App/SCADShape.cpp` compiled cleanly under `g++ -std=c++17 -Wall -Wextra -Werror` against Linux OCCT 7.6; verified `Tests/ColoredAssembly.step`, filleted `offset` + `linear_extrude` + `difference` + `$fn=6` hex socket + `rotate_extrude` torus + `hull` + twisted extrusion (`3,340` triangles, `4` assembly parts, `3` RGB color spans), and verified byte-exact triangle/part/color round-trip through `.step` and `.stp` (`SCADSceneExportSTEP` → `CADMeshRead`).
  - **Simulator results**: Both [PR run 46421220837](https://github.com/aminmigo88/Newexplorer/actions/runs/46421220837) (Attempt 1) and [branch run 46421133474](https://github.com/aminmigo88/Newexplorer/actions/runs/46421133474) (Attempt 2, after a transient simulator Files-picker delivery drop in `testFolderPickerReturnsExternalDownloadsToPaneBAndReopensAfterRelaunch()` on Attempt 1 while all 80 unit tests passed on Attempt 1) succeeded across all **84 tests** (`0` skipped): **83 passed** and **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`).
  - **Package validation**: `Newexplorer-v0.16.23-unsigned.ipa` ([artifact 15384466484](https://github.com/aminmigo88/Newexplorer/actions/runs/46421133474/artifacts/15384466484), `15,598,692` bytes, version `0.16.23`, build `23`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, SHA-256 `4a55e5f2434ce8de42ad63602e0acb93a7fb3fdbd625885c55fe3b2d0296d73e`).
  - **Physical device check (next step)**: Install `Newexplorer-v0.16.23-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `.scad` 3D preview, **3D | Code** toggle, **Parameters** sheet, and **Export STEP (`.step`) / STP (`.stp`) / STL (`.stl`)** (as well as `0.15.22` multi-root Storage review + batch duplicate deletion included in this stacked build). Keep PRs #21 and #22 in draft until approved.

## Prior v0.15 work (`dev/v0.15.0`, draft PR #21)

Amine approved merging stacked PRs [#18](https://github.com/aminmigo88/Newexplorer/pull/18) (`0.12.0`), [#19](https://github.com/aminmigo88/Newexplorer/pull/19) (`0.13.0`) and [#20](https://github.com/aminmigo88/Newexplorer/pull/20) (`0.14.0` build 20) into `main` (`d468d68`) after confirming build 20 fixed the RAR issue on iPhone 17 Pro Max, and selected the **Everyday File-Manager Polish & Bug Sweep** scope for `v0.15.0` on `dev/v0.15.0`.

### Build 21 — Everyday file-manager polish & bug sweep (`dev/v0.15.0`)

- **Preview now & Browse archive (`App/PaneSpot.swift`, `App/Views.swift`, `App/Browser.swift`)**:
  - `SaveToView` (`onOpenURL`) now offers **Preview now** (for incoming files) and **Browse archive** (for a single browsable `.zip`/`.rar`/`.tar`/`.tgz`/`.iso`) without forcing a folder copy first.
  - `Documents/Inbox` temporary copies are discarded only after the viewer closes (or moved into `NX-` temporary workspace when browsing an Inbox archive), while files opened in place from Files retain their `FolderGrant` untouched.
- **Built-in plain-text, config and G-code viewer & editor (`App/TextFile.swift`, `App/Viewer.swift`, `App/Browser.swift`, `App/FileActions.swift`)**:
  - `PlainTextFile` handles `.txt`, `.md`, `.log`, `.cfg`, `.conf`, `.ini`, `.toml`, `.yaml`, `.yml`, `.env`, `.json`, `.jsonl`, `.xml`, `.plist` (XML; binary `bplist00` falls back to Quick Look in the viewer and is rejected before editing), `.csv`, `.tsv`, `.gcode`, `.gco`, `.nc`, `.cnc`, `.scad` and source files up to 10 MB, plus **Edit text** for `.html`/`.htm`/`.svg`.
  - Detects and preserves UTF-8, UTF-8 BOM, UTF-16 LE/BE and ISO-8859-1 (upgrading Latin-1 to UTF-8 if characters outside Latin-1 are added) as well as dominant line endings (`LF`, `CRLF`, `CR`).
  - Saves atomically via `.NX-` staging and `Files.place(..., replacing: true)` inside `Files.write`, preserving the existing file on failure or cancellation. Blocks in-place editing of ephemeral `Documents/Inbox` copies. Adds **New text file** in the pane `⋯` menu and **Edit text** in both `ViewerView` and row context menus.
- **Interactive Storage review (`App/Files.swift`, `App/Views.swift`, `App/Browser.swift`)**:
  - `ScanReport` now ranks the top 25 `largestFiles` and records `groupSizes` alongside `groups`, `emptyFolders` and `reclaimable` (skipping `.NX-` staging items and symbolic links).
  - `ReportView` lets the user tap any duplicate copy or largest file to preview it in `ViewerView`, or confirm deletion of individual files and still-empty folders (`ScanReport.deleteFile` / `ScanReport.deleteEmptyFolder` verify `PaneSpot.path` containment, non-symlink status and directory emptiness before removal, then rescan and reload affected panes).
- **SHA-256 and MD5 checksums (`App/Info.swift`)**:
  - `MediaInfo.checksums(_:)` streams a file once in 1 MB chunks through both `SHA256` and `Insecure.MD5` with `Task.checkCancellation()`.
  - `InfoView` renders `File`/`Image`/`Video` metadata immediately, auto-computes checksums in the background for files up to 64 MB, and offers an on-demand **Calculate SHA-256 and MD5** button above 64 MB, with text selection and context-menu Copy.
- **Bug sweep (`App/FileActions.swift`, `App/ShareRecovery.swift`, `App/Browser.swift`, `App/Locations.swift`, `App/Transfer.swift`)**:
  - **Case-only renames (`readme.txt` → `README.txt`)**: Local `.folder` checks `fileResourceIdentifierKey` to distinguish the same underlying file on case-insensitive APFS from a distinct sibling on case-sensitive volumes, applying atomic `Darwin.rename` (with staged rollback fallback). SMB `.share` checks sibling collisions excluding `entry.name` and runs case-only renames through durable `ShareRecovery.renameCaseOnly` so a mid-rename disconnect restores the original filename. `ShareRecovery.records()` also skips corrupt `.json` files via `compactMap`.
  - **Non-destructive row `Delete…`**: Context-menu **Delete…** uses `Pane.deleteTargets(forContextRow:)` (`[row]`) without overwriting `pane.marked`, preserving active multi-selections across confirmation or cancellation.
  - **`DeepSearch` viewer grouping & same-SMB-folder `Send` guard**: `Pane.viewerSiblings(for:)` groups swipeable subfolder-search files by `Location.sameContainer(as:)` on `homes[id]` rather than `row.note`, and `SendRule.allows` skips offering **Send to** when both panes show the same SMB folder.
  - **1× SMB staging progress**: `Transfer.toShare` stages non-disk sources (archives, Photos, cross-share) with `hooks.meter.cancellationOnly()` so Cancel still aborts staging immediately without double-counting progress bytes before `upload`.
- **Regression coverage (`Tests/DailyPolishTests.swift`)**: Added 8 unit/integration tests in `66b532e` and refined simulator container/disconnect handling in `a11eb92` (cleaning up any test-created `Documents/Inbox` directory so UI tests start with an empty `App files` pane, and exercising both transient single-drop in-line rollback and persistent disconnect + relaunched `ShareRecovery` reconciliation on SMB case-only renames).

### Build 22 (`0.15.22`) — Multi-root Storage review, batch duplicate deletion & build-number version suffix (`dev/v0.15.0`)

- **Physical-device feedback on build 21**: Amine tested build 21 on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) and confirmed **Preview now / Browse archive**, the **plain-text / config / G-code editor**, **SHA-256 / MD5 checksums**, local **case-only renames**, and **multi-selection preservation on Delete…** all worked (Windows share checks are still pending). He reported two Storage review gaps:
  1. **Find duplicates and empty folders** was unavailable on **On My iPhone** and **iCloud Drive** roots (`.place`), requiring opening an inner folder such as `Downloads` first.
  2. Deleting duplicates one by one was inconvenient when many duplicate files were found; multi-selection with a single **Delete selected** action was requested.
- **Versioning rule (`<major>.<minor>.<build>`)**: Amine requested appending the build number to the end of every app and IPA version (so build `22` is **`0.15.22`**, packaged as `Newexplorer-v0.15.22-unsigned.ipa` in artifact `Newexplorer-v0.15.22-unsigned`). Enforced in `Scripts/generate_project.py`, `Scripts/package_ipa.py`, `.github/workflows/simulator.yml`, `AGENTS.md`, and `DailyPolishTests.testAppVersionEndsWithBuildNumber`.
- **Changes in build 22 (`App/Places.swift`, `App/Files.swift`, `App/Views.swift`, `App/Browser.swift`, `Tests/DailyPolishTests.swift`)**:
  - **Scanning `On My iPhone` and `iCloud Drive` roots**: Added `Places.scanRoots(for:)` and multi-root `ScanReport.scan(_ roots: [ScanRoot])`, enabled **Find duplicates and empty folders** in the `⋯` menu on `.place` locations as well as `.folder`, deduplicated overlapping grants by canonical resolved path so a single file reachable through two grants is never reported as a duplicate of itself, and skipped `.name.icloud` stubs / `.notDownloaded` ubiquitous items (reporting `notDownloaded` separately so `iCloud Drive` scans never trigger unwanted cloud downloads or group stub files).
  - **Multi-select batch deletion in `ReportView`**: Added per-row selection checkboxes across **Identical file contents**, **Largest files** and **Empty folders** alongside tap-to-preview, one-tap **Select extra copies** (`ScanReport.recommendedExtraCopies()`, which keeps one preferred clean original per duplicate group unselected and ticks numbered/copy extras), **Select all empty folders**, an orange warning when all copies in a duplicate group are ticked (`fullySelectedGroupCount`), and a sticky bottom **Delete selected…** bar executing `ScanReport.deleteSelection(files:emptyFolders:in:)` followed by a single rescan and subtree pane reload (`reloadScannedPanes`).
  - **Regression coverage**: Added `testPlaceRootsScanFindsCrossFolderDuplicatesDeduplicatesOverlapsAndSkipsCloudStubs`, `testBatchDeleteSelectionHandlesManyDuplicatesAndNestedEmptyFolders`, and `testAppVersionEndsWithBuildNumber` in `Tests/DailyPolishTests.swift` (**79 total tests**), plus a retry guard on the post-sheet Photos tap in `UITests/LocationChoiceTests.swift`.
- **Build 22 (`0.15.22`) verification**:
  - **Candidate source**: `530bce1` on `dev/v0.15.0` ([draft PR #21](https://github.com/aminmigo88/Newexplorer/pull/21)).
  - **Simulator results**: Both [PR run 46402041922](https://github.com/aminmigo88/Newexplorer/actions/runs/46402041922) (`78` passed, `1` expected failure) and [branch run 46402034893](https://github.com/aminmigo88/Newexplorer/actions/runs/46402034893) (`77` passed, `1` expected failure in `testSystemFilesPickerDeliversSingleFile()`, `1` reported non-blocking simulator warning in `testPhotoFoldersViewerSwipeInfoSendAndArchives()`) succeeded on Attempt 1 across all **79 tests** (`0` skipped).
  - **Package validation**: `Newexplorer-v0.15.22-unsigned.ipa` ([artifact 15374010676](https://github.com/aminmigo88/Newexplorer/actions/runs/46402034893/artifacts/15374010676), `13,597,657` bytes, version `0.15.22`, build `22`, custom `BUNDLE_ID` embedded, `AMSMB2.framework` verified, SHA-256 `62f820474dc1aa54d0a912481ad3de39f7f19cbe34357bae4490122c504f11d1`). Supersedes the pre-rename `0.15.0 (22)` run on `f782c60` ([branch run 46389317675](https://github.com/aminmigo88/Newexplorer/actions/runs/46389317675)).
  - **Physical device check (next step)**: Install `Newexplorer-v0.15.22-unsigned.ipa` via KravaSigner on iPhone 17 Pro Max (iOS 27.2.1) and verify `Version 0.15.22` in `⚙︎`, **Find duplicates and empty folders** directly on **On My iPhone** and **iCloud Drive** roots, **Select extra copies** + **Delete selected…**, and Windows share checks when convenient. Keep PR #21 in draft until approved.

### Build 21 verification (superseded by build 22)

- **Candidate source**: `a11eb92` on `dev/v0.15.0` ([draft PR #21](https://github.com/aminmigo88/Newexplorer/pull/21)).
- **Simulator results**: Both [branch run 46307508860](https://github.com/aminmigo88/Newexplorer/actions/runs/46307508860) and [PR run 46307514914](https://github.com/aminmigo88/Newexplorer/actions/runs/46307514914) succeeded across all **76 tests** (0 skipped): **74 passed**, **1 expected failure** (`testSystemFilesPickerDeliversSingleFile()`), and **1 reported non-blocking simulator warning** (`testPhotoFoldersViewerSwipeInfoSendAndArchives()`).
- **Package validation**: `Newexplorer-v0.15.0-unsigned.ipa` (`13,564,239` bytes, version `0.15.0`, build `21`, SHA-256 `41009c21bca4718adfd8c87eb44e5ff5344665b7f714c019ffae3dc08d7d8506`).
- **Physical device results**: Amine confirmed on iPhone 17 Pro Max (iOS 27.2.1) that incoming preview/archive browsing, text editor, checksums, local case-only rename, and multi-selection delete worked; Windows share was not tested yet; Storage review needed Place-root support and multi-select batch deletion (addressed in build 22).

## Prior milestones

### v0.14.0 (merged to `main` at `d468d68`, build 20)

- **Build 20 RAR / non-ASCII archive fix (`ee10231`)**: Replaced `LibArchive.ArchiveReader` wrapper calls with direct `CArchive` readers (`ensureUTF8Locale()` + `archive_entry_pathname_utf8`), single-pass `.NX-` streaming and purgeable-aware APFS free-space checks.
  - **Simulator results**: Both [branch run 46298939624](https://github.com/aminmigo88/Newexplorer/actions/runs/46298939624) and [PR run 46298944286](https://github.com/aminmigo88/Newexplorer/actions/runs/46298944286) passed all **68 tests**.
  - **Package validation**: `Newexplorer-v0.14.0-unsigned.ipa` (`13,399,748` bytes, build 20, SHA-256 `562a375db66f2087383e0506cd296802c4115aedbfb796813e0200c00442afd4`).
  - **Physical device results**: Amine confirmed on iPhone 17 Pro Max (iOS 27.2.1, signed with KravaSigner) that build 20 fixes opening `SuperMarioMaker2-BASE-NSP-Romsim.com.rar`.
  - **Known limits**: Encrypted RAR headers/entries and multi-volume `.part01.rar` sets remain unsupported by libarchive and surface readable `ExplorerError` messages.
- **Build 19 (`d813b9f`)**: Added persistent favorites, extra tabs, session transfer queue, plain and encrypted 7z/ZIP extraction, and SFTP browser (`Scripts/citadel-sftp-v3.patch`). Superseded by build 20 after physical-device RAR testing.

Development branch `dev/v0.13.0`, candidate build 18, based on build 17 at `73a6234`. STEP uses XDE occurrence labels, inherited colors and model-space coordinates. Tests/ColoredAssembly.step is a synthetic nested assembly with three placed boxes. Check component picking, hide/isolate, Show all, dimensions and surface measurement on iPhone. Device testing is pending.

Previous milestone: v0.12.0 candidate build 17. Baseline is v0.11.0 build 16 at `ca2c62f`. The README contains the release history. AGENTS.md has the shared development rules.

## Verification on the intended device

Install with KravaSigner. Compare the same representative STEP and IGES files on builds 16 and 17, including peak memory, shape counts and appearance. Close a complex CAD load, open another file and confirm the viewer responds. Disconnect Wi-Fi during Replace on a disposable Windows share, reconnect using the same address and account, then verify destination and source contents. Pick a Files folder, relaunch, and export a picture from Photos. Record the device, build, files and results here.

## Engineering evidence

- Five fixtures (STEP box, IGES box, IGES wire, 500-sphere STEP and IGES assemblies) produced byte-identical coordinate buffers against build 16. Assembly counts were 324,000 and 220,000 triangles respectively. Native Linux OCCT 7.8.1 test, separate from the iOS build's OCCT 7.9.3.
- A Swift 5.10.1 Linux harness compared the old and new coordinate lifetimes through CPU-side geometry buffer preparation. Five fresh processes per format and version, alternating order. Median peak RSS was 106.3 to 94.8 MiB for STEP and 93.3 to 86.2 MiB for IGES. SceneKit, GPU and iPhone memory are outside these measurements.
- In-flight native STEP reads returned cancellation when requested at 10, 80 and 150 ms, and the following box opened successfully. OCCT's initial ReadFile call checks the token on return. Do not promise instantaneous interruption in that phase.
- Recovery records are written under Application Support before remote changes. Reconciliation runs on listing the same host, account, share and folder. An ambiguous publication preserves the old item under a visible recovery name. Records from installations before build 17 do not exist.
- Device validation, comparison of rendered output on iPhone and live Windows disconnect checks are pending. Simulator and IPA evidence belongs to the candidate's GitHub Actions run.

First-launch correction: create the recovery directory before enumerating its records. Regression coverage now starts with a missing directory. The previous candidate's PR simulator run passed; its branch run stopped at the system Files folder picker before packaging. Keep both results visible.
