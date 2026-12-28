#!/usr/bin/env python3
"""
Convert intfloat/multilingual-e5-small to a quantized CoreML .mlmodelc bundle
and export its HuggingFace Unigram tokenizer.json into models/semantic/.

Usage:
  uv run --python 3.12 --with torch --with transformers --with coremltools \
         --with sentencepiece --with numpy scripts/build-semantic-model.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from transformers import AutoModel, AutoTokenizer

MODEL_ID = "intfloat/multilingual-e5-small"
MAX_SEQ_LEN = 128
EMBEDDING_DIM = 384

ROOT_DIR = Path(__file__).resolve().parent.parent
OUTPUT_DIR = ROOT_DIR / "models" / "semantic"
MLMODELC_NAME = "MultilingualE5Small.mlmodelc"
MLPACKAGE_NAME = "MultilingualE5Small.mlpackage"
TOKENIZER_FILENAME = "tokenizer.json"


class MultilingualE5Wrapper(nn.Module):
    """Wraps BERT encoder with masked mean pooling and L2 normalization."""

    def __init__(self, encoder: nn.Module) -> None:
        super().__init__()
        self.encoder = encoder

    def forward(
        self, input_ids: torch.Tensor, attention_mask: torch.Tensor
    ) -> torch.Tensor:
        outputs = self.encoder(
            input_ids=input_ids,
            attention_mask=attention_mask,
            return_dict=False,
        )
        token_embeddings = outputs[0]  # [B, L, 384]
        mask = attention_mask.unsqueeze(-1).to(token_embeddings.dtype)  # [B, L, 1]
        summed = (token_embeddings * mask).sum(dim=1)  # [B, 384]
        counts = mask.sum(dim=1).clamp(min=1.0)  # [B, 1]
        pooled = summed / counts
        return F.normalize(pooled, p=2, dim=1, eps=1e-5)


def dir_size_bytes(path: Path) -> int:
    total = 0
    for root, _, files in os.walk(path):
        for fname in files:
            total += (Path(root) / fname).stat().st_size
    return total


def cosine_sim(a: np.ndarray, b: np.ndarray) -> float:
    a = np.asarray(a, dtype=np.float32).reshape(-1)
    b = np.asarray(b, dtype=np.float32).reshape(-1)
    denom = float(np.linalg.norm(a) * np.linalg.norm(b))
    if denom < 1e-12:
        return 0.0
    return float(np.dot(a, b) / denom)


def tokenize_fixed(
    tokenizer, text: str, max_length: int = MAX_SEQ_LEN
) -> tuple[np.ndarray, np.ndarray]:
    encoded = tokenizer(
        text,
        padding="max_length",
        truncation=True,
        max_length=max_length,
        return_tensors="np",
    )
    input_ids = encoded["input_ids"].astype(np.int32)
    attention_mask = encoded["attention_mask"].astype(np.int32)
    return input_ids, attention_mask


def export_tokenizer(tokenizer, output_path: Path) -> None:
    with tempfile.TemporaryDirectory() as tmp_dir:
        tokenizer.save_pretrained(tmp_dir)
        src = Path(tmp_dir) / TOKENIZER_FILENAME
        if not src.exists():
            raise FileNotFoundError(
                f"Expected {TOKENIZER_FILENAME} in {tmp_dir}, got: {list(Path(tmp_dir).iterdir())}"
            )
        shutil.copy2(src, output_path)

    # Sanity-check tokenizer.json structure
    with output_path.open("r", encoding="utf-8") as f:
        data = json.load(f)
    model_type = data.get("model", {}).get("type")
    vocab_len = len(data.get("model", {}).get("vocab", []))
    print(
        f"[tokenizer] Exported {output_path} "
        f"({output_path.stat().st_size / 1e6:.2f} MB, type={model_type}, vocab={vocab_len})"
    )


def build_and_quantize_coreml(
    traced_model: torch.jit.ScriptModule,
) -> ct.models.MLModel:
    print("[coreml] Converting TorchScript model to CoreML mlprogram (macOS 14+)...")
    mlmodel = ct.convert(
        traced_model,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(
                name="input_ids",
                shape=(1, MAX_SEQ_LEN),
                dtype=np.int32,
            ),
            ct.TensorType(
                name="attention_mask",
                shape=(1, MAX_SEQ_LEN),
                dtype=np.int32,
            ),
        ],
        outputs=[
            ct.TensorType(
                name="embedding",
                dtype=np.float32,
            )
        ],
    )

    print("[coreml] Applying INT8 per-channel symmetric linear weight quantization...")
    op_config = ct.optimize.coreml.OpLinearQuantizerConfig(
        mode="linear_symmetric",
        dtype="int8",
        granularity="per_channel",
        weight_threshold=512,
    )
    opt_config = ct.optimize.coreml.OptimizationConfig(global_config=op_config)
    quantized = ct.optimize.coreml.linear_quantize_weights(mlmodel, config=opt_config)
    return quantized


def compile_mlpackage(mlpackage_path: Path, output_dir: Path) -> Path:
    target_mlmodelc = output_dir / MLMODELC_NAME
    if target_mlmodelc.exists():
        shutil.rmtree(target_mlmodelc)

    cmd = [
        "xcrun",
        "coremlcompiler",
        "compile",
        str(mlpackage_path),
        str(output_dir),
    ]
    print(f"[compile] Running: {' '.join(cmd)}")
    subprocess.run(cmd, check=True)

    if not target_mlmodelc.exists():
        raise RuntimeError(f"Expected compiled model at {target_mlmodelc}")
    return target_mlmodelc


def verify_model(
    pt_wrapper: nn.Module,
    mlmodel_compiled_path: Path,
    tokenizer,
) -> dict:
    print(f"[verify] Loading compiled model from {mlmodel_compiled_path}...")
    coreml_model = ct.models.CompiledMLModel(
        str(mlmodel_compiled_path),
        compute_units=ct.ComputeUnit.ALL,
    )

    # Verify I/O contract from compiled model description (inspect via mlpackage spec or prediction)
    test_texts = [
        "query: включи фокус",
        "passage: Focus",
        "passage: погода в Москве",
        "query: что мы решили по деньгам",
        "passage: обсудили бюджет и смету проекта",
        "passage: рецепт борща",
    ]

    pt_embeds: dict[str, np.ndarray] = {}
    cm_embeds: dict[str, np.ndarray] = {}
    parity_scores: dict[str, float] = {}

    for text in test_texts:
        input_ids, attention_mask = tokenize_fixed(tokenizer, text)

        with torch.no_grad():
            pt_out = (
                pt_wrapper(
                    torch.from_numpy(input_ids),
                    torch.from_numpy(attention_mask),
                )
                .cpu()
                .numpy()
            )
        cm_res = coreml_model.predict(
            {
                "input_ids": input_ids,
                "attention_mask": attention_mask,
            }
        )
        cm_out = np.asarray(cm_res["embedding"], dtype=np.float32)

        assert cm_out.shape == (1, EMBEDDING_DIM), (
            f"Unexpected CoreML output shape: {cm_out.shape}"
        )
        norm = float(np.linalg.norm(cm_out))
        assert abs(norm - 1.0) < 1e-2, f"Embedding not L2-normalized: norm={norm}"

        pt_embeds[text] = pt_out
        cm_embeds[text] = cm_out
        parity_scores[text] = cosine_sim(pt_out, cm_out)

    print("\n=== FP32 PyTorch vs CoreML INT8 Parity ===")
    for text, score in parity_scores.items():
        print(f"  parity={score:.6f}  | {text}")
    min_parity = min(parity_scores.values())
    mean_parity = float(np.mean(list(parity_scores.values())))
    print(f"  min_parity={min_parity:.6f}, mean_parity={mean_parity:.6f}")

    # Semantic pair checks
    pairs = [
        ("query: включи фокус", "passage: Focus"),
        ("query: включи фокус", "passage: погода в Москве"),
        ("query: что мы решили по деньгам", "passage: обсудили бюджет и смету проекта"),
        ("query: что мы решили по деньгам", "passage: рецепт борща"),
    ]
    print("\n=== Semantic Cosine Similarity (CoreML vs PyTorch FP32) ===")
    pair_results = []
    for a, b in pairs:
        cm_s = cosine_sim(cm_embeds[a], cm_embeds[b])
        pt_s = cosine_sim(pt_embeds[a], pt_embeds[b])
        pair_results.append((a, b, cm_s, pt_s))
        print(f"  CoreML={cm_s:.4f} (PT={pt_s:.4f})  | '{a}' <-> '{b}'")

    # Latency benchmark (warmup + 50 runs)
    bench_ids, bench_mask = tokenize_fixed(tokenizer, "query: включи фокус")
    bench_in = {"input_ids": bench_ids, "attention_mask": bench_mask}
    for _ in range(10):
        coreml_model.predict(bench_in)

    latencies_ms = []
    for _ in range(50):
        t0 = time.perf_counter()
        coreml_model.predict(bench_in)
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)

    median_ms = float(np.median(latencies_ms))
    p95_ms = float(np.percentile(latencies_ms, 95))
    mean_ms = float(np.mean(latencies_ms))
    print(
        f"\n=== CoreML Inference Latency (50 runs, ComputeUnit.ALL) ===\n"
        f"  median={median_ms:.2f} ms, mean={mean_ms:.2f} ms, p95={p95_ms:.2f} ms"
    )

    if min_parity < 0.985:
        raise RuntimeError(
            f"Quantized model parity dropped below 0.985 (min_parity={min_parity:.6f})"
        )

    # Check CoreML vs PyTorch similarity parity and semantic separation
    for a, b, cm_s, pt_s in pair_results:
        assert abs(cm_s - pt_s) < 0.005, (
            f"Cosine mismatch for '{a}' <-> '{b}': CoreML={cm_s:.4f} vs PT={pt_s:.4f}"
        )
    assert pair_results[0][2] > pair_results[1][2] + 0.05, (
        "Expected 'включи фокус' <-> 'Focus' > 'погода в Москве'"
    )
    assert pair_results[2][2] > pair_results[3][2] + 0.01, (
        "Expected 'что мы решили по деньгам' <-> 'обсудили бюджет...' > 'рецепт борща'"
    )

    return {
        "min_parity": min_parity,
        "mean_parity": mean_parity,
        "pairs": pair_results,
        "median_ms": median_ms,
        "mean_ms": mean_ms,
        "p95_ms": p95_ms,
    }


def main() -> int:
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    print(f"[info] PyTorch={torch.__version__}, coremltools={ct.__version__}")
    print(f"[info] Loading {MODEL_ID}...")

    tokenizer = AutoTokenizer.from_pretrained(MODEL_ID, use_fast=True)
    encoder = AutoModel.from_pretrained(MODEL_ID, attn_implementation="eager")
    encoder.eval()

    wrapper = MultilingualE5Wrapper(encoder)
    wrapper.eval()

    # Export tokenizer.json first
    tokenizer_path = OUTPUT_DIR / TOKENIZER_FILENAME
    export_tokenizer(tokenizer, tokenizer_path)

    # Trace / export with dummy int32 [1, 128] inputs
    dummy_ids = torch.ones((1, MAX_SEQ_LEN), dtype=torch.int32)
    dummy_mask = torch.ones((1, MAX_SEQ_LEN), dtype=torch.int32)
    with torch.no_grad():
        if hasattr(torch.jit, "trace"):
            print("[trace] Tracing MultilingualE5Wrapper with torch.jit.trace...")
            traced = torch.jit.trace(wrapper, (dummy_ids, dummy_mask))
        else:
            print("[export] Exporting MultilingualE5Wrapper with torch.export.export...")
            traced = torch.export.export(wrapper, (dummy_ids, dummy_mask))
            traced = traced.run_decompositions()

    mlmodel = build_and_quantize_coreml(traced)

    # Verify spec contract before compiling
    spec = mlmodel.get_spec()
    print("[spec] Model inputs:")
    for inp in spec.description.input:
        print(
            f"  - {inp.name}: shape={list(inp.type.multiArrayType.shape)}, "
            f"dtype={inp.type.multiArrayType.dataType}"
        )
    print("[spec] Model outputs:")
    for out in spec.description.output:
        print(
            f"  - {out.name}: shape={list(out.type.multiArrayType.shape)}, "
            f"dtype={out.type.multiArrayType.dataType}"
        )

    # Save temporary .mlpackage, compile to .mlmodelc, remove temporary .mlpackage
    with tempfile.TemporaryDirectory() as tmp_dir:
        mlpackage_path = Path(tmp_dir) / MLPACKAGE_NAME
        print(f"[save] Saving temporary {mlpackage_path}...")
        mlmodel.save(str(mlpackage_path))
        pkg_mb = dir_size_bytes(mlpackage_path) / (1024 * 1024)
        print(f"[save] Temporary .mlpackage size: {pkg_mb:.2f} MiB")

        mlmodelc_path = compile_mlpackage(mlpackage_path, OUTPUT_DIR)

    # Ensure no stray .mlpackage in OUTPUT_DIR
    stray_pkg = OUTPUT_DIR / MLPACKAGE_NAME
    if stray_pkg.exists():
        shutil.rmtree(stray_pkg)

    modelc_mb = dir_size_bytes(mlmodelc_path) / (1024 * 1024)
    tok_mb = tokenizer_path.stat().st_size / (1024 * 1024)
    print(f"[size] {mlmodelc_path}: {modelc_mb:.2f} MiB")
    print(f"[size] {tokenizer_path}: {tok_mb:.2f} MiB")

    stats = verify_model(wrapper, mlmodelc_path, tokenizer)
    print("\n[done] Build and verification succeeded!")
    print(
        f"  Model: {mlmodelc_path} ({modelc_mb:.2f} MiB)\n"
        f"  Tokenizer: {tokenizer_path} ({tok_mb:.2f} MiB)\n"
        f"  Min FP32 parity: {stats['min_parity']:.6f}\n"
        f"  Median latency: {stats['median_ms']:.2f} ms (p95: {stats['p95_ms']:.2f} ms)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
