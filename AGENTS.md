# Working on NewExplorer

Read HANDOVER.md and inspect the current branch, main and open pull requests before editing. Use one development branch per milestone. Keep working UI and file behavior unless Amine approves a change. Review the diff and test results before merging.

Trace failures through the production entry point. Preserve files on failure or cancellation, including after relaunch. Use a regression test for each reproducible fix. Reuse Scripts/generate_project.py whenever Swift files or build settings change. End every app and IPA version with its build number (`<major>.<minor>.<build>`, such as `0.15.22` for build `22`), and keep the version, build number, packaging assertions, workflow artifact name and README release history in sync.

For visual changes, preserve SwiftUI pane identity, accessibility identifiers and companion dashboard event bindings. Check both appearances and narrow layouts.

Update HANDOVER.md with decisions, evidence, open issues and the next check. Report simulator, package validation, performance measurements and physical device results separately. Device target is iPhone 17 Pro Max, iOS 27.2.1, signed with KravaSigner. Keep signing material and credentials out of git.

For archive changes, exercise both wrong and correct passwords, inspect extracted bytes, read libarchive entry paths as UTF-8 (`archive_entry_pathname_utf8` with `LC_CTYPE` set to UTF-8) and test non-ASCII entry names under `LC_CTYPE = "C"`. For SFTP changes, verify host keys before sending credentials and preserve destination files on transfer failure.


For SMB benchmark changes, use random bounded payloads, measure directions separately, verify the round-trip digest, never replace user files, and keep cleanup recoverable after an interrupted session. Distinguish SMB throughput from raw LAN speed. App-folder naming must never change grants, physical folders or existing manual aliases.

For SMB timing changes, verify the pinned AMSMB2 patch and compare same-direction whole-run timings with the independent LAN peer.

For SMB read-size comparisons, use the same payload and session, verify each pass separately, and compare whole-download times. Record the actual returned size because SMB credits can shorten a read.
