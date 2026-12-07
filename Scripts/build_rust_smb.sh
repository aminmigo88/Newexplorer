#!/bin/bash
# Builds the pure-Rust SMB2/3 engine (RustSMB wrapping vdavid/smb2 0.43.4) as static libraries for
# iPhone (arm64) and iPhone Simulator into Vendor/rust-smb, where Newexplorer.xcodeproj links it.
set -euo pipefail

export PATH="$HOME/.cargo/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/RustSMB/Cargo.toml"
OUT="$ROOT/Vendor/rust-smb"
SIM_TARGET="aarch64-apple-ios-sim"
if [ "$(uname -m)" = "x86_64" ]; then
  SIM_TARGET="x86_64-apple-ios"
fi

if ! command -v cargo >/dev/null 2>&1 || ! command -v rustup >/dev/null 2>&1; then
  echo "error: rustup and cargo are required to build RustSMB (install via https://rustup.rs)." >&2
  exit 1
fi

# vdavid/smb2 0.43.4 requires Rust >= 1.90.
if ! rustc --version >/dev/null 2>&1; then
  echo "Installing Rust stable toolchain..."
  rustup toolchain install stable --no-self-update
  rustup default stable
fi
RUST_VER="$(rustc --version | awk '{print $2}')"
RUST_MAJOR="$(echo "$RUST_VER" | cut -d. -f1)"
RUST_MINOR="$(echo "$RUST_VER" | cut -d. -f2)"
echo "Found rustc $RUST_VER (sim target: $SIM_TARGET)"
if [ "$RUST_MAJOR" -lt 1 ] || { [ "$RUST_MAJOR" -eq 1 ] && [ "$RUST_MINOR" -lt 90 ]; }; then
  echo "Updating Rust toolchain to stable (>= 1.90 required by smb2 0.43.4)..."
  rustup update stable --no-self-update
  rustup default stable
  rustc --version
fi

rustup target add aarch64-apple-ios "$SIM_TARGET"

# Run host Rust unit tests first so FFI/path/JSON/error logic is verified before cross-compiling.
cargo test --manifest-path "$MANIFEST"

export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --release --manifest-path "$MANIFEST" --target aarch64-apple-ios
cargo build --release --manifest-path "$MANIFEST" --target "$SIM_TARGET"

rm -rf "$OUT"
mkdir -p "$OUT/iphoneos/lib" "$OUT/iphonesimulator/lib" "$OUT/include"
cp "$ROOT/RustSMB/target/aarch64-apple-ios/release/libnx_smb_rust.a" "$OUT/iphoneos/lib/libnx_smb_rust.a"
cp "$ROOT/RustSMB/target/$SIM_TARGET/release/libnx_smb_rust.a" "$OUT/iphonesimulator/lib/libnx_smb_rust.a"
cp "$ROOT/RustSMB/include/nx_smb_rust.h" "$OUT/include/nx_smb_rust.h"

lipo -info "$OUT/iphoneos/lib/libnx_smb_rust.a" "$OUT/iphonesimulator/lib/libnx_smb_rust.a"
ls -lh "$OUT/iphoneos/lib/libnx_smb_rust.a" "$OUT/iphonesimulator/lib/libnx_smb_rust.a"
