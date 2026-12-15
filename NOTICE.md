# Third-party material

Sightline's own code is under the MIT licence (see [LICENSE](LICENSE)). The parts below keep their own licences. This file records what each source states; it is not legal advice.

## In this repository and in the released app

| Part | Where | Source | Licence |
|---|---|---|---|
| Face landmark model | `Models/face_landmarks.onnx` | MediaPipe Face Landmarker (Google), converted to ONNX | Apache-2.0 |
| Canonical face geometry | `Models/canonical_face.json` | MediaPipe `canonical_face_model.obj` | Apache-2.0 |
| Gaze network weights | `Models/gaze_xgaze_resnet18.onnx` | ETH-XGaze ResNet-18 weights published with hysts/pytorch_mpiigaze_demo (code MIT), converted to ONNX | **Non-commercial**: trained on the ETH-XGaze dataset, CC BY-NC-SA 4.0 |

`Models/SOURCES.md` has download locations, checksums and conversion steps. The Apache-2.0 text is in
[LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt); the released app carries all of these files in
`Sightline.app/Contents/Resources/Licenses/`, and the disk image has a `Licenses` folder.

Attribution for the gaze network weights: trained on **ETH-XGaze** (Xucong Zhang, Seonwook Park, Thabo Beeler, Derek Bradley, Siyu Tang, Otmar Hilliges: "ETH-XGaze: A Large Scale Dataset for Gaze Estimation under Extreme Head Pose and Gaze Variation", ECCV 2020, https://ait.ethz.ch/xgaze), licensed under Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (https://creativecommons.org/licenses/by-nc-sa/4.0/). The weights were published by hysts (https://github.com/hysts/pytorch_mpiigaze_demo) and converted to ONNX without retraining; the converted file is distributed under the same CC BY-NC-SA 4.0 terms.

The MediaPipe models are Copyright The MediaPipe Authors, licensed under the Apache License 2.0; they were converted from TFLite to ONNX (see `Models/SOURCES.md` for the exact changes).
**Because of the gaze network, a build of Sightline with the bundled models may only be used non-commercially.** The MIT licence covers the code; it does not extend to these weights. For commercial use, replace the gaze network with one whose licence allows it (the app loads any ONNX model with the same input and output).

## In the released app only

| Part | Source | Licence |
|---|---|---|
| ONNX Runtime 1.32.0 (`libonnxruntime`) | https://github.com/microsoft/onnxruntime, downloaded by `scripts/fetch-deps.sh` | MIT; its third-party notices ship in the ONNX Runtime release archive |

## Test data in this repository

`Tests/SightlineVisionTests/Fixtures/SOURCES.md` lists every test photo with its source and licence. In short: two photos are from Pexels (free to use) and three frames are from the MPIIFaceGaze dataset (Xucong Zhang, Yusuke Sugano, Mario Fritz, Andreas Bulling: "It's Written All Over Your Face: Full-Face Appearance-Based Gaze Estimation", CVPRW 2017, https://www.mpi-inf.mpg.de/departments/computer-vision-and-machine-learning/research/gaze-based-human-computer-interaction/its-written-all-over-your-face-full-face-appearance-based-gaze-estimation), which is **CC BY-NC-SA 4.0** (https://creativecommons.org/licenses/by-nc-sa/4.0/): non-commercial, with attribution, under the same licence. The frames are unmodified apart from JPEG re-encoding.

## Not in this repository

- **MPIIFaceGaze benchmark subset** (`BenchData/`, fetched by `tools/bench/fetch_mpiifacegaze.py`): CC BY-NC-SA 4.0.
- **UniGaze** (evaluated in `tools/notes/unigaze-trial.md`, not shipped): weights and code under the ModelGo MG-NC-RAI-2.0 non-commercial licence.
