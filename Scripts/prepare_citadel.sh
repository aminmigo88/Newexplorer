#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dependency="$root/Vendor/Citadel"
revision=ae8562f895de06ccb86fdb1cbb65fd99c8976e12
patch_file="$root/Scripts/citadel-sftp-v3.patch"
if [[ ! -d "$dependency/.git" ]]; then
    git clone --quiet --depth 1 --branch 0.12.1 https://github.com/orlandos-nl/Citadel.git "$dependency"
fi
[[ $(git -C "$dependency" rev-parse HEAD) == "$revision" ]]
if ! git -C "$dependency" apply --reverse --check "$patch_file" 2>/dev/null; then
    git -C "$dependency" apply "$patch_file"
fi
