#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="${1:-$ROOT_DIR/models}"
BASE_URL="https://raw.githubusercontent.com/dkaraush/tinyasr/main/models"

mkdir -p "$MODELS_DIR"

FILES=(
  "en-ru-uk.tzf.gz"
  "silero_vad.onnx.gz"
  "tinypar.tpar.gz"
  "tinylid.bin.gz"
)

for gz in "${FILES[@]}"; do
  out="${gz%.gz}"
  if [ -f "$MODELS_DIR/$out" ]; then
    echo "Already present: $MODELS_DIR/$out"
    continue
  fi
  echo "Downloading $gz..."
  curl -fL "$BASE_URL/$gz" -o "$MODELS_DIR/$gz"
  gunzip -f "$MODELS_DIR/$gz"
done

ls -lh "$MODELS_DIR"
