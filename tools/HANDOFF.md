# Vision phase 1 hand-off: models and Python reference

## Environment
`uv venv --python 3.12 tools/.venv && uv pip install --python tools/.venv/bin/python -r tools/requirements.txt`
(mediapipe 1.4 needs numpy 2; tf2onnx 1.17 works with numpy 2.2). Downloads land in `tools/downloads/` (untrusted, never executed).

1. `tools/.venv/bin/python -I tools/export_models.py` writes `Models/*` and checks every conversion.
2. `tools/.venv/bin/python -I tools/reference.py` writes `Tests/SightlineVisionTests/Fixtures/<name>.{jpg,json}`.

## Models (details and sha256 in `Models/SOURCES.md`)
| File | Input | Outputs |
|---|---|---|
| `face_landmarks.onnx` (MediaPipe face mesh v2, tf2onnx opset 17) | `input` f32 [1,256,256,3] NHWC RGB, [0,1] | `landmarks` [1,1,1,1434] = 478×(x,y,z) in 256-px crop units; `presence` [1,1,1,1] logit (sigmoid → score); `aux` [1,1] unused |
| `gaze_xgaze_resnet18.onnx` (timm resnet18, 2 outputs, opset 17) | `input` f32 [1,3,224,224] NCHW RGB, (x/255 − mean)/std, ImageNet mean/std | `gaze` [1,2] = (pitch, yaw) rad, normalised camera frame |
| `canonical_face.json` | — | 468 vertices, mm, head-frame axes (+x subject's left ear, +y chin, +z back of head) |

Verification: ONNX vs tflite max |Δ| 5.4e-4 (crop units of 256 px) on random input and a real face crop; presence 5e-5.
ONNX vs PyTorch gaze max |Δ| 2.7e-7.

## Conventions confirmed (geometrically, on the fixtures)
- MediaPipe preprocessing for the mesh (CPU ImageToTensor): `cv2.boxPoints` of the rotated ROI → dst corners
  (0,256),(0,0),(256,0),(256,256), `getPerspectiveTransform` + bilinear `warpPerspective` (pixel centres at integer
  coordinates, i.e. output pixel i samples ROI fraction i/256), RGB float in [0,1]. Border: replicate is the
  ImageToTensor default; zero vs replicate made no difference on the fixtures.
  Landmark decode: x,y,z / 256 → ROI fraction, rotate by ROI angle, scale by ROI size (z by ROI width) → pixels.
  Reproducing MediaPipe's last tracked frame from its ROI with this recipe + the ONNX model gives 0.003–0.011 px
  median error. A half-pixel ROI shift changes the landmarks by ~1.3 px, so the ROI convention matters.
- ROI from landmarks (tasks `face_landmarks_detector_graph`): axis-aligned bbox of all landmarks, rotation from
  landmark 33 → 263 (target 0°), then ×1.5 and square on the long side (in pixels).
- 33/133 = user's RIGHT eye (outer/inner corner; image-left), 263/362 = user's LEFT eye (outer/inner; image-right).
- Iris: 468 = user's right iris centre, 469..472 its edge points; 473 = left iris centre, 474..477 edges.
  Edge order is (+x, −y, −x, +y) around the centre, so the opposite pairs are (469,471) horizontal and (470,472)
  vertical — NOT MediaPipe iris-model's (1,2)/(3,4) pairing. Vertical diameter comes out ~13 % smaller than horizontal.
- Lids: 159/145 (right eye upper/lower), 386/374 (left eye upper/lower).
- ptgaze `FaceModelMediaPipe` = canonical OBJ × (1, −1, −1) / 100, origin moved to landmark 1 (nose tip), metres.

## How the reference was produced (`tools/reference.py`)
- Landmarks: official `mediapipe` FaceLandmarker, `face_landmarker.task` float16/1, num_faces 1.
  `landmarks` = VIDEO mode, the same image fed 6 times 1000 s apart (the smoothing filter then passes raw values
  through), i.e. the tracking fixed point; `roi` = the ROI of that last frame (from the previous frame's landmarks).
  `landmarksImageMode` = IMAGE mode (BlazeFace ROI → one pass); it differs from the tracked result by 1–2.5 px
  median, which is why the Swift pipeline refines the ROI on acquisition frames.
- Gaze (computed from the tracked `landmarks`): exactly ptgaze's ETH-XGaze path: `cv2.solvePnP(ITERATIVE, guess rvec 0, tvec (0,0,1 m))` of the ptgaze
  template on the first 468 landmarks; face centre = mean of model points [33,133,362,263,240,460];
  normalising rotation z = centre/|centre|, y = z × head_x, x = y × z; warp = K_n · diag(1,1,0.6/|centre|) · R · K⁻¹ with
  K_n = [[960,0,112],[0,960,112]], `cv2.warpPerspective` bilinear, zero border; BGR→RGB, ImageNet normalisation;
  vector = −(cos p sin y, sin p, cos p cos y); camera vector = vectorᵀ · R.
- Intrinsics: MPIIFaceGaze images use the dataset calibration (distortion ignored); others assume a 60° horizontal FOV
  with a centred principal point.
- Fixture JSON keys: `image`, `imageSize`, `intrinsics` {fx,fy,cx,cy,note}, `landmarks` (478×[x px, y px, z px]),
  `roi` {center px, size px, rotation rad}, `landmarksImageMode`,
  `ptgaze` {headRotation (row-major head→camera), headTranslationMM (nose-tip origin), faceCenterMM,
  normalizingRotation, warpMatrix, gazePitchYawNormalized, gazeVectorCamera, patchMean}.
- Fixtures: woman, man (640×480 crops of the ptgaze demo images), mpii_p00/p05/p10 (1280×720,
  face-masked MPIIFaceGaze frames).
