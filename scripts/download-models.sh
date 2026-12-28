#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="${1:-$ROOT_DIR/models}"
TINYASR_BASE="https://raw.githubusercontent.com/dkaraush/tinyasr/main/models"
DIAR_BASE="https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/main"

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
  curl -fL "$TINYASR_BASE/$gz" -o "$MODELS_DIR/$gz"
  gunzip -f "$MODELS_DIR/$gz"
done

download_mlmodelc() {
  local model_name="$1"
  local dest="$MODELS_DIR/diarization/$model_name"
  if [ -f "$dest/weights/weight.bin" ] && [ -f "$dest/model.mil" ]; then
    echo "Already present: $dest"
    return
  fi
  echo "Downloading CoreML $model_name..."
  mkdir -p "$dest/weights" "$dest/analytics"
  local rel_files=(
    "coremldata.bin"
    "metadata.json"
    "model.mil"
    "weights/weight.bin"
    "analytics/coremldata.bin"
  )
  for rel in "${rel_files[@]}"; do
    curl -fL "$DIAR_BASE/$model_name/$rel" -o "$dest/$rel" 2>/dev/null || true
  done
}

download_mlmodelc "FBank.mlmodelc"
download_mlmodelc "Embedding.mlmodelc"

ls -lh "$MODELS_DIR" "$MODELS_DIR/diarization"
