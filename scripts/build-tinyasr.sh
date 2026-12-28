#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TINYASR_DIR="$ROOT_DIR/vendor/tinyasr"
TINYASR_REV="39021c5372df3d311c9968583c60331e03ab097b"

mkdir -p "$ROOT_DIR/vendor" "$ROOT_DIR/lib" "$ROOT_DIR/Sources/CTinyASR/include"

if [ ! -d "$TINYASR_DIR/.git" ]; then
  echo "Cloning dkaraush/tinyasr (sparse, without models/web)..."
  git clone --depth 1 --filter=blob:none --sparse https://github.com/dkaraush/tinyasr.git "$TINYASR_DIR"
  (cd "$TINYASR_DIR" && git sparse-checkout set src include)
fi

if [ -f "$ROOT_DIR/patches/tinyasr-context.patch" ]; then
  if (cd "$TINYASR_DIR" && git apply --check "$ROOT_DIR/patches/tinyasr-context.patch" 2>/dev/null); then
    echo "Applying patches/tinyasr-context.patch..."
    (cd "$TINYASR_DIR" && git apply "$ROOT_DIR/patches/tinyasr-context.patch")
  else
    echo "Patch already applied (or workspace already patched)."
  fi
fi

echo "Building libtinyasr.a (release, c-api)..."
(cd "$TINYASR_DIR" && cargo build --release --features c-api)

cp "$TINYASR_DIR/target/release/libtinyasr.a" "$ROOT_DIR/lib/libtinyasr.a"
cp "$TINYASR_DIR/include/tinyasr.h" "$ROOT_DIR/Sources/CTinyASR/include/tinyasr.h"
cp "$TINYASR_DIR/include/tinylid.h" "$ROOT_DIR/Sources/CTinyASR/include/tinylid.h"

echo "Done: $ROOT_DIR/lib/libtinyasr.a (pinned base: $TINYASR_REV)"
