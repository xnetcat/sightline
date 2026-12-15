# UniGaze-B trial (measurement only, not integrated)

Checkpoint: `unigaze_b16_joint.safetensors` (HF UniGaze/UniGaze-models, 346 MB). Trained jointly on ETH-XGaze, GazeCapture,
MPIIFaceGaze, EyeDiap, Gaze360 -> MPII numbers are optimistic (in-domain). The HF repo has no ViT-B cross-dataset
(ETH-XGaze-only) checkpoint; the only non-MPII one is `unigaze_h14_cross_X` (ViT-H, 2.5 GB, not downloaded).
Export: `tools/unigaze_export.py` -> `tools/downloads/unigaze/models-b16/gaze_xgaze_resnet18.onnx` (same I/O as the ResNet-18:
`input` [1,3,224,224] ImageNet-normalised RGB, `gaze` [1,2] pitch,yaw rad). ONNX vs PyTorch max |d| <= 9e-7 rad on 6 face crops.
Obs: `BenchData/obs-unigaze-b16/`. Bench logs: `tools/downloads/unigaze/bench-*.txt`. Slopes: `tools/unigaze_headpose.py`. Latency: `tools/unigaze_latency.py`.

| | uncal | 16 samples | 100 samples | yaw-err vs head yaw slope (R2) | pitch-err vs head pitch slope (R2) | ORT CPU | size |
|---|---|---|---|---|---|---|---|
| ETH-XGaze ResNet-18 | 7.08 | 4.44 | 3.78 | -0.137 (0.023) | +0.065 (0.009) | 4.5 ms | 44.7 MB |
| UniGaze-B/16 joint  | 4.97 | 2.48 | 2.08 | -0.076 (0.015) | -0.057 (0.019) | 40.9 ms | 343 MB |

Slopes pooled over 2998 photos (error = raw network output - label, degrees per degree of head yaw/pitch; head pose sd is only
5.8/8.5 deg here, so R2 is tiny). Per person mean slope: yaw -0.18 -> -0.14, pitch +0.01 -> -0.05.
Core ML fp16: conversion failed (coremltools int-cast error in timm ViT trace, two attempts); skipped.

## Core ML spike (UniGaze-B/16, M4, macOS 27; coremltools 9.0, torch 2.7.1)
Int-cast error fixed by tracing a fixed-shape forward (`tools/unigaze_coreml.py`): patch_embed.proj -> flatten/transpose, cat cls + constant
pos_embed, per-block attention reshaped with literal (1,197,3,12,64) and `F.scaled_dot_product_attention`, no timm dynamic-size path. Converts in ~11 s.
Commands: `tools/.venv-unigaze/bin/python -I tools/unigaze_coreml.py fp16|fp32`, `-I tools/unigaze_patches.py` (50 MPII crops + torch ref),
`-I tools/unigaze_coreml_bench.py <pkg> ALL|CPU_AND_NE|CPU_AND_GPU` (200 runs after 20 warm-up), `swiftc -O tools/unigaze_coreml_bench.swift`.
Logs: `tools/downloads/unigaze/coreml-bench.log`, `swift-bench.log`. Models: `UniGazeB16_fp16.mlpackage` (164 MB), `UniGazeB16_fp32.mlpackage` (327 MB).

| model | units | median ms | p95 ms | load cold/warm s | RSS MB | max/mean abs diff vs torch (deg, 50 crops) |
|---|---|---|---|---|---|---|
| fp16 | ALL | 5.44 | 10.78 | 2.83/2.83 | 353 | 0.075 / 0.022 |
| fp16 | CPU_AND_NE | 4.41 | 4.89 | 2.26/2.18 | 341 | 0.075 / 0.022 |
| fp16 | CPU_AND_GPU | 16.20 | 16.87 | 0.47/0.43 | 535 | 0.029 / 0.010 |
| fp32 | ALL | 19.67 | 29.66 | 0.86/0.90 | 709 | 0 / 0 |
| fp32 | CPU_AND_NE | 57.38 | 60.05 | 0.80/0.76 | 672 | 0 / 0 |
| fp32 | CPU_AND_GPU | 27.44 | 32.61 | 0.93/0.92 | 702 | 0 / 0 |

Swift (fp16, MLModel.compileModel then predict, patch0): ALL 5.35/6.61 ms, CPU_AND_NE 4.98/5.58, CPU_AND_GPU 26.4/31.8; gaze deg (-17.9329, -0.8830)
== Python Core ML (-17.9329, -0.8830); torch (-17.8964, -0.8977). Python bench copies the package to a fresh path, but the OS caches the ANE
compile, so "cold" is not a first-ever install load (first-ever not measured). ORT CoreML EP not tried (route 1 met target).
