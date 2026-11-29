# NewExplorer handover

## Release roadmap

| Version | Approved scope |
| --- | --- |
| 0.12.0 | Optimize CAD memory, cancel CAD loading, recover interrupted SMB transfers, improve regression testing, establish shared AI handover. |
| 0.13.0 | Original STEP colors, assembly hierarchy, individual component selection, hide and isolate components, dimensions and measurement tools. |
| 0.14.0 | 7z and encrypted archives, transfer queue, favorite locations, additional tabs, SFTP support. |

## Current work

v0.14.0 starts from build 18 at `ff3966a` on `dev/v0.14.0`. Amine reported that v0.13.0 works on his iPhone. Individual feature results were not supplied. The scope is the five file-management items in the roadmap above.

Build 19 added persistent favorites and extra tabs, a session transfer queue, plain and encrypted 7z extraction, encrypted ZIP extraction, and an SFTP browser with pinned host key verification. The loopback test found that Citadel 0.12.1 appended a flags field to an SFTP v3 rename request; `Scripts/prepare_citadel.sh` applies `Scripts/citadel-sftp-v3.patch` to the pinned upstream revision before Xcode resolves packages.

### Build 20 — RAR / non-ASCII archive fix

- **Device issue reported on build 19**: Opening `SuperMarioMaker2-BASE-NSP-Romsim.com.rar` on iPhone failed in `Directory.list(.archive(...))` with `Couldn’t open SuperMarioMaker2-BASE-NSP-Romsim.com.rar. The operation couldn’t be completed. (LibArchive.ArchiveError error 11.)`.
- **Root cause**: `LibArchive.ArchiveError` case tag `11` is `.invalidEntryPath` (Swift multi-payload enum layout places the 9 payload cases at `0...8` and the 3 empty cases at `9...11`), thrown when `archive_entry_pathname(entry)` returns `NULL`. On iOS, GUI apps start with `LC_CTYPE = "C"` (US-ASCII) and `CArchive.xcframework` (libarchive 3.8.7) is compiled with `-DENABLE_ICONV=OFF`. When RAR5 sets a non-ASCII UTF-8 entry name (such as `™` or `—` via `archive_entry_update_pathname_utf8`), `best_effort_strncat_in_locale` fails without setting `errno = EILSEQ`, causing `archive_entry_pathname` to return `NULL` while `archive_entry_pathname_utf8` holds the valid UTF-8 path. In `"C"` locale, ZIP/RAR4/TAR Unicode headers also return `ARCHIVE_WARN` (`-20`), which `LibArchive.ArchiveReader` and `ProtectedArchives.zip` previously rejected.
- **Native Linux reproduction**: Built libarchive 3.8.7 natively with the exact `CArchive.xcframework` CMake flags (`-DENABLE_ICONV=OFF`) under `setlocale(LC_CTYPE, "C")`. Confirmed `archive_entry_pathname` returns `NULL` (`errno = 0`) on `"Super Mario Maker™ 2 [01009B90006DC000][v0].nsp"` in RAR5 and `hdr = -20` (`ARCHIVE_WARN`) in ZIP, whereas `LC_CTYPE` set to UTF-8 plus `archive_entry_pathname_utf8` succeeds with `hdr = 0` and exact UTF-8 paths.
- **Changes in build 20 (`App/ArchiveTools.swift`, `App/ProtectedArchives.swift`, `Tests/FileManagementTests.swift`)**:
  - Replaced `LibArchive.ArchiveReader` wrapper calls with direct `CArchive` readers in `ArchiveTools` (`items`, `unpack`, `extract`) and updated `ProtectedArchives.zip`.
  - Added thread-safe `ArchiveTools.ensureUTF8Locale()` (`LC_CTYPE` only; `LC_NUMERIC` stays untouched) and `ArchiveTools.entryPath(_:)` reading `archive_entry_pathname_utf8` before falling back to `archive_entry_pathname`, tolerating `ARCHIVE_WARN` and surfacing `archive_error_string` via `ExplorerError`.
  - Made `ArchiveTools.extract` and `ArchiveTools.unpack` single-pass streaming operations into `.NX-` staging (avoiding double decompression on solid RAR archives) and switched free-space checks to `volumeAvailableCapacityForImportantUsageKey` (with fallback to `volumeAvailableCapacityKey`) so multi-GB RAR/7z/ZIP archives are not rejected when APFS holds purgeable cache space.
  - Added `FileManagementTests.testRARWithUnicodePathsBrowsesUnpacksAndExtractsInCLocale` and extended `testEncryptedArchivesVerifyPasswordBeforePublishing` with a non-ASCII encrypted ZIP (`café™.txt`), resetting `setlocale(LC_CTYPE, "C")` before each production call and verifying wrong-password rejection, clean staging and exact extracted bytes.

### Build 20 verification

- **Candidate source**: `ee10231` on `dev/v0.14.0` ([PR #20](https://github.com/aminmigo88/Newexplorer/pull/20)).
- **Simulator results**: The [branch simulator and packaging run](https://github.com/aminmigo88/Newexplorer/actions/runs/46298939624) passed all **68 tests** (0 failures, 0 expected failures, 0 skipped), including `testRARWithUnicodePathsBrowsesUnpacksAndExtractsInCLocale`, wrong- and right-password encrypted 7z/ZIP byte checks under `LC_CTYPE = "C"`, and the loopback SFTP round trip. (Duplicate [PR simulator run](https://github.com/aminmigo88/Newexplorer/actions/runs/46298944286) was also triggered on `ee10231`.)
- **Package validation**: Unsigned arm64 Release IPA (`Newexplorer-v0.14.0-unsigned.ipa`, `13,399,748` bytes) passed `Scripts/package_ipa.py` and independent artifact verification: `CFBundleShortVersionString = 0.14.0`, `CFBundleVersion = 20`, embedded `AMSMB2.framework`, valid ZIP structure and SHA-256 `562a375db66f2087383e0506cd296802c4115aedbfb796813e0200c00442afd4`.
- **Open issues / known limits**: Encrypted RAR headers/entries and multi-volume `.part01.rar` sets remain unsupported by libarchive; they now return readable `ExplorerError` messages instead of opaque `LibArchive.ArchiveError` codes.
- **Physical device check (next step)**:
  1. Download **Newexplorer-v0.14.0-unsigned** from [Actions run 46298939624](https://github.com/aminmigo88/Newexplorer/actions/runs/46298939624), sign with KravaSigner, and install on iPhone 17 Pro Max (iOS 27.2.1).
  2. Open, browse, selectively copy from and extract `SuperMarioMaker2-BASE-NSP-Romsim.com.rar` on device.
  3. Confirm live SFTP uploads/downloads against Amine’s server, Favorites, extra tabs, transfer queue and 7z/encrypted ZIP extraction on device before merging PRs #18 → #19 → #20 into `main` or scoping v0.15.0.

### Build 19 verification (superseded by build 20)

Candidate source `d813b9f`, PR #20. [PR simulator run](https://github.com/aminmigo88/Newexplorer/actions/runs/46293159491) passed all 67 tests. The [device packaging run](https://github.com/aminmigo88/Newexplorer/actions/runs/46293154089) recorded 66 passes and one expected failure when the simulator kept the Files picker open. The unsigned arm64 IPA had version 0.14.0, build 19, and SHA-256 `8643d957c684d218387eba2b3b6bb92d06b03cf8057d757569696555b0406c1a`. Physical-device check on iPhone exposed the RAR `LibArchive.ArchiveError error 11` bug fixed in build 20.

## Prior milestone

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
