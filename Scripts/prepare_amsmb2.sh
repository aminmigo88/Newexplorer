#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dependency="$root/Vendor/AMSMB2"
revision=1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0
patch_file="$root/Scripts/amsmb2-transfer-trace.patch"
if [[ ! -d "$dependency/.git" ]]; then
    git clone --quiet --depth 1 --branch 4.0.3 https://github.com/amosavian/AMSMB2.git "$dependency"
fi
[[ $(git -C "$dependency" rev-parse HEAD) == "$revision" ]]
git -C "$dependency" submodule update --init --depth 1
if ! git -C "$dependency" apply --reverse --check "$patch_file" 2>/dev/null; then
    git -C "$dependency" apply "$patch_file"
fi
