#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

manifold_dir="$root/Vendor/manifold"
manifold_rev=98b8142519d35c13e0e25cfa9fd6e3a271403be6
if [[ ! -d "$manifold_dir/.git" ]]; then
    rm -rf "$manifold_dir"
    git clone --quiet --depth 1 --branch v3.0.1 https://github.com/elalish/manifold.git "$manifold_dir"
fi
[[ $(git -C "$manifold_dir" rev-parse HEAD) == "$manifold_rev" ]]

clipper_dir="$root/Vendor/Clipper2"
clipper_rev=6901921c4be75126d1de60bfd24bd86a61319fd0
if [[ ! -d "$clipper_dir/.git" ]]; then
    rm -rf "$clipper_dir"
    git clone --quiet --depth 1 --branch Clipper2_1.5.2 https://github.com/AngusJohnson/Clipper2.git "$clipper_dir"
fi
[[ $(git -C "$clipper_dir" rev-parse HEAD) == "$clipper_rev" ]]
