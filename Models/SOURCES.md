# Model sources

Regenerate everything with `tools/export_models.py` (see `tools/HANDOFF.md`).

## face_landmarks.onnx
- Source: `face_landmarks_detector.tflite` inside
  https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task
  (task sha256 `64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff`,
  tflite sha256 `c7d54204ce0448474c7f3fa9af494787c0965cbdd6f20fc72867e43046bd43d5`).
- Converted with tf2onnx 1.17 (`from_tflite`, opset 17), tensors renamed, batch fixed to 1.
- Licence: Apache-2.0 (MediaPipe).
- sha256 `db017e533807c058be324de431419b26512db8cf7cfff949fae929ad1de2e018`
- I/O: `input` float32 [1,256,256,3] NHWC, RGB in [0,1] → `landmarks` [1,1,1,1434] (478 × x,y,z in 256-px crop units),
  `presence` [1,1,1,1] logit (apply sigmoid), `aux` [1,1] unused.

## gaze_xgaze_resnet18.onnx
- Source: https://github.com/hysts/pytorch_mpiigaze_demo/releases/download/v0.2.2/eth-xgaze_resnet18.pth
  (sha256 `9cad8d47ae99e769732c8eeda54f58a0d644c983b5269aa74b45f08d013ba63f`), `timm.create_model("resnet18", num_classes=2)`
  as in ptgaze, exported with `torch.onnx.export` (TorchScript exporter, opset 17).
- Licence: weights trained on ETH-XGaze, whose dataset licence is research / non-commercial only
  (CC BY-NC-SA 4.0, https://ait.ethz.ch/xgaze); ptgaze code MIT (hysts).
- sha256 `382e0eda878f0bb6a0e1972e66647a5e945f3ab13f28dc2c63a23b9f14fb694d`
- I/O: `input` float32 [1,3,224,224] NCHW, RGB, ImageNet mean/std normalised, ETH-XGaze-normalised face patch →
  `gaze` [1,2] = (pitch, yaw) radians in the normalised camera frame.

## canonical_face.json
- Source: https://raw.githubusercontent.com/google-ai-edge/mediapipe/master/mediapipe/modules/face_geometry/data/canonical_face_model.obj
  (sha256 `8bac80443397e113f41a8b565ea72c59390bc031d9defab289dba7bc0c54e618`). Licence: Apache-2.0 (MediaPipe).
- 468 vertices in millimetres, **head-frame axes**: +x toward the subject's left ear, +y toward the chin,
  +z toward the back of the head (OBJ is cm with +x subject's left, +y up, +z out of the face; scaled by (10, −10, −10)).
  Origin unchanged from the OBJ.
- sha256 `22be84fd6970885d982bb9a6bf5b9db8210f032511d33d7332576c25b01a1797`

## Test fixture images (`Tests/SightlineVisionTests/Fixtures/`)
- `woman.jpg`, `man.jpg`: cropped/resized from hysts/pytorch_mpiigaze_demo `assets/inputs/image00.jpg`, `image01.jpg`
  (Pexels photos, Pexels licence).
- `mpii_p00.jpg`, `mpii_p05.jpg`, `mpii_p10.jpg`: MPIIFaceGaze (CC BY-NC-SA 4.0, non-commercial).
