#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dependency="$root/Vendor/AMSMB2"
libsmb2="$dependency/Dependencies/libsmb2"
revision=1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0
libsmb2_revision=aff9fa6ba9f41cfd3c15d184554601ec3f6d8d03
trace_patch="$root/Scripts/amsmb2-transfer-trace.patch"
pipeline_patch="$root/Scripts/amsmb2-pipelined.patch"
libsmb2_patch="$root/Scripts/libsmb2-pipelined.patch"

if [[ ! -d "$dependency/.git" ]]; then
    git clone --quiet --depth 1 --branch 4.0.3 https://github.com/amosavian/AMSMB2.git "$dependency"
fi
[[ $(git -C "$dependency" rev-parse HEAD) == "$revision" ]]
if [[ ! -d "$libsmb2/.git" && ! -f "$libsmb2/.git" ]]; then
    git -C "$dependency" submodule update --init --depth 1 Dependencies/libsmb2
fi
[[ $(git -C "$libsmb2" rev-parse HEAD) == "$libsmb2_revision" ]]

if ! git -C "$libsmb2" apply --reverse --check "$libsmb2_patch" 2>/dev/null; then
    git -C "$libsmb2" apply "$libsmb2_patch"
fi
if ! git -C "$dependency" apply --reverse --check "$pipeline_patch" 2>/dev/null; then
    if ! git -C "$dependency" apply --reverse --check "$trace_patch" 2>/dev/null; then
        git -C "$dependency" apply "$trace_patch"
    fi
    git -C "$dependency" apply "$pipeline_patch"
fi
