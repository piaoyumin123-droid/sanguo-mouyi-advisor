#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ZNCC (Zero-mean Normalized Cross-Correlation) Card Template Matching Benchmark.
Compares naive Python nested-loop ZNCC vs vectorized NumPy ZNCC on 32 card templates
(simulating the 4-faction x 8-rank deck recognition pipeline).
"""

from __future__ import annotations

import math
import time
import numpy as np


def zncc_naive(patch: list[list[float]], tmpl: list[list[float]]) -> float:
    h, w = len(patch), len(patch[0])
    n = h * w
    mean_p = sum(sum(r) for r in patch) / n
    mean_t = sum(sum(r) for r in tmpl) / n
    num = den_p = den_t = 0.0
    for y in range(h):
        for x in range(w):
            dp = patch[y][x] - mean_p
            dt = tmpl[y][x] - mean_t
            num += dp * dt
            den_p += dp * dp
            den_t += dt * dt
    denom = math.sqrt(den_p * den_t)
    return num / denom if denom > 1e-9 else 0.0


def main() -> None:
    rng = np.random.default_rng(42)
    num_templates = 32
    h, w = 24, 18  # Downsampled grayscale card rank/faction ROI

    templates = rng.random((num_templates, h, w), dtype=np.float32)
    patch = templates[7] + rng.normal(0, 0.05, size=(h, w)).astype(np.float32)

    # Pre-normalize templates (offline / startup)
    t_flat = templates.reshape(num_templates, -1)
    t_centered = t_flat - t_flat.mean(axis=1, keepdims=True)
    t_norm = t_centered / (np.linalg.norm(t_centered, axis=1, keepdims=True) + 1e-9)

    # 1. Naive Python loop benchmark (10 iterations)
    patch_py = patch.tolist()
    tmpls_py = [t.tolist() for t in templates]
    t0 = time.perf_counter()
    for _ in range(10):
        scores = [zncc_naive(patch_py, tp) for tp in tmpls_py]
        best_naive = int(np.argmax(scores))
    naive_ms = ((time.perf_counter() - t0) * 1000) / 10

    # 2. Vectorized NumPy batch ZNCC benchmark (1,000 iterations)
    t1 = time.perf_counter()
    for _ in range(1000):
        p_flat = patch.reshape(-1)
        p_centered = p_flat - p_flat.mean()
        p_norm = p_centered / (np.linalg.norm(p_centered) + 1e-9)
        scores_vec = t_norm @ p_norm
        best_vec = int(np.argmax(scores_vec))
    vec_ms = ((time.perf_counter() - t1) * 1000) / 1000

    assert best_naive == 7 and best_vec == 7, f"Mismatch: {best_naive} vs {best_vec}"
    print(f"templates={num_templates} roi={w}x{h}")
    print(f"naive_python_ms={naive_ms:.3f} ms/card")
    print(f"vectorized_zncc_ms={vec_ms:.4f} ms/card")
    print(f"speedup={naive_ms / vec_ms:.1f}x")


if __name__ == "__main__":
    main()
