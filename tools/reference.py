"""Produces the parity fixtures for the Swift vision pipeline.

    tools/.venv/bin/python -I tools/reference.py

For each sample image (prepared deterministically into Tests/SightlineVisionTests/Fixtures/<name>.jpg):
  (a) the official MediaPipe FaceLandmarker (face_landmarker.task float16 v1) -> 478 landmarks, both IMAGE mode and
      VIDEO mode converged on the still image (the tracking fixed point), plus the ROI of the last tracked frame;
  (b) ptgaze's ETH-XGaze pipeline: solvePnP of ptgaze's FaceModelMediaPipe template on the first 468 landmarks,
      face centre = mean of model points [33, 133, 362, 263, 240, 460], HeadPoseNormalizer (normalised camera
      f = 960, c = 112, 224x224, distance 0.6 m), BGR->RGB, ImageNet mean/std, Models/gaze_xgaze_resnet18.onnx,
      and the denormalised gaze vector in the camera frame.
Writes Tests/SightlineVisionTests/Fixtures/<name>.json. Run tools/export_models.py first.
"""

import json
import math
import pathlib
import re
import urllib.request

import cv2
import numpy as np
import onnxruntime as ort
from scipy.spatial.transform import Rotation

ROOT = pathlib.Path(__file__).resolve().parent.parent
DL = ROOT / "tools" / "downloads"
FIX = ROOT / "Tests" / "SightlineVisionTests" / "Fixtures"
MPII = ROOT / "BenchData" / "MPIIFaceGaze"

# name -> (source, crop (x, y, w, h) or None, output width or None, intrinsics: "fov60" or "mpii:<pXX>")
SAMPLES = {
    "woman": ("https://raw.githubusercontent.com/hysts/pytorch_mpiigaze_demo/main/assets/inputs/image00.jpg",
              (0, 0, 1280, 960), 640, "fov60"),
    "man": ("https://raw.githubusercontent.com/hysts/pytorch_mpiigaze_demo/main/assets/inputs/image01.jpg",
            (0, 0, 1280, 960), 640, "fov60"),
    "mpii_p00": (str(MPII / "p00/images/day01_0005.jpg"), None, None, "mpii:p00"),
    "mpii_p05": (str(MPII / "p05/images/day08_0203.jpg"), None, None, "mpii:p05"),
    "mpii_p10": (str(MPII / "p10/images/day06_0040.jpg"), None, None, "mpii:p10"),
}

NORM_F, NORM_C, NORM_SIZE, NORM_DIST = 960.0, 112.0, 224, 0.6
ETH_CENTER_IDX = [33, 133, 362, 263, 240, 460]  # ptgaze FaceModelMediaPipe: REYE, LEYE, NOSE indices


def ptgaze_template() -> np.ndarray:
    """LANDMARKS array of ptgaze/common/face_model_mediapipe.py (metres), parsed as text."""
    path = DL / "face_model_mediapipe.py"
    if not path.exists():
        urllib.request.urlretrieve(
            "https://raw.githubusercontent.com/hysts/pytorch_mpiigaze_demo/main/ptgaze/common/face_model_mediapipe.py",
            path)
    text = path.read_text()
    body = text[text.index("np.array(") :]
    rows = re.findall(r"\[\s*(-?[\d.e+-]+),\s*(-?[\d.e+-]+),\s*(-?[\d.e+-]+)\s*\]", body)
    arr = np.array([[float(a), float(b), float(c)] for a, b, c in rows[:468]])
    assert arr.shape == (468, 3)
    return arr


def prepare(name: str, src: str, crop, width) -> pathlib.Path | None:
    out = FIX / f"{name}.jpg"
    if out.exists():
        return out
    if src.startswith("http"):
        raw = DL / "imgs" / (name + "_src.jpg")
        raw.parent.mkdir(parents=True, exist_ok=True)
        if not raw.exists():
            urllib.request.urlretrieve(src, raw)
        src = str(raw)
    if not pathlib.Path(src).exists():
        print("skip", name, "(missing", src, ")")
        return None
    img = cv2.imread(src)
    if crop:
        x, y, w, h = crop
        img = img[y:y + h, x:x + w]
    if width:
        img = cv2.resize(img, (width, round(img.shape[0] * width / img.shape[1])), interpolation=cv2.INTER_AREA)
    if crop is None and width is None:
        out.write_bytes(pathlib.Path(src).read_bytes())
    else:
        cv2.imwrite(str(out), img, [cv2.IMWRITE_JPEG_QUALITY, 90])
    return out


def intrinsics(spec: str, w: int, h: int) -> dict:
    if spec == "fov60":
        f = (w / 2) / math.tan(math.radians(30))
        return {"fx": f, "fy": f, "cx": w / 2, "cy": h / 2, "note": "assumed: 60 deg horizontal FOV, centred"}
    cal = json.loads((MPII / spec.split(":")[1] / "calibration.json").read_text())["camera"]
    return {"fx": cal["fx"], "fy": cal["fy"], "cx": cal["cx"], "cy": cal["cy"],
            "note": "MPIIFaceGaze calibration (lens distortion ignored)"}


def mediapipe_landmarks(path: pathlib.Path, mode: str):
    """IMAGE mode: detector ROI -> one mesh pass. VIDEO mode: the same image fed TRACK_FRAMES times, 1000 s apart
    (so the landmark smoothing filter passes the raw values through); each frame's ROI comes from the previous
    frame's landmarks, which converges to the tracking fixed point. Returns (landmarks, roi used for the last frame)."""
    import mediapipe as mp
    from mediapipe.tasks.python import BaseOptions, vision

    running = vision.RunningMode.IMAGE if mode == "image" else vision.RunningMode.VIDEO
    opts = vision.FaceLandmarkerOptions(base_options=BaseOptions(model_asset_path=str(DL / "face_landmarker.task")),
                                        running_mode=running, num_faces=1)
    image = mp.Image.create_from_file(str(path))
    w, h = image.width, image.height
    frames = []
    with vision.FaceLandmarker.create_from_options(opts) as lm:
        for k in range(1 if mode == "image" else TRACK_FRAMES):
            res = lm.detect(image) if mode == "image" else lm.detect_for_video(image, k * 1_000_000)
            if not res.face_landmarks:
                return None, None
            frames.append(np.array([[p.x * w, p.y * h, p.z * w] for p in res.face_landmarks[0]]))
    roi = roi_from_landmarks(frames[-2]) if len(frames) > 1 else None
    return frames[-1], roi


TRACK_FRAMES = 6


def roi_from_landmarks(lm: np.ndarray) -> dict:
    """MediaPipe FaceLandmarksToRoi (tasks face_landmarks_detector_graph): axis-aligned bbox of all landmarks,
    rotation from 33 -> 263 with target 0, x1.5, square on the long side (pixels)."""
    mn, mx = lm[:, :2].min(0), lm[:, :2].max(0)
    a, b = lm[33], lm[263]
    rot = -math.atan2(-(b[1] - a[1]), b[0] - a[0])
    return {"center": ((mn + mx) / 2).tolist(), "size": float((mx - mn).max() * 1.5), "rotation": rot}


def ptgaze_gaze(img_bgr: np.ndarray, lm2d: np.ndarray, K: np.ndarray, template: np.ndarray, sess) -> dict:
    _, rvec, tvec = cv2.solvePnP(template, lm2d[:468].astype(np.float64), K, np.zeros((1, 5)),
                                 np.zeros(3), np.array([0, 0, 1.0]), useExtrinsicGuess=True,
                                 flags=cv2.SOLVEPNP_ITERATIVE)
    rot = Rotation.from_rotvec(np.asarray(rvec).reshape(3))
    tvec = np.asarray(tvec).reshape(3)
    model3d = template @ rot.as_matrix().T + tvec
    center = model3d[ETH_CENTER_IDX].mean(axis=0)

    # HeadPoseNormalizer._compute_normalizing_rotation
    z = center / np.linalg.norm(center)
    hx = rot.as_matrix()[:, 0]
    y = np.cross(z, hx); y /= np.linalg.norm(y)
    x = np.cross(y, z); x /= np.linalg.norm(x)
    R = np.vstack([x, y, z])
    S = np.diag([1, 1, NORM_DIST / np.linalg.norm(center)])
    Kn = np.array([[NORM_F, 0, NORM_C], [0, NORM_F, NORM_C], [0, 0, 1]])
    W = Kn @ S @ R @ np.linalg.inv(K)
    patch = cv2.warpPerspective(img_bgr, W, (NORM_SIZE, NORM_SIZE))  # INTER_LINEAR, BORDER_CONSTANT 0

    x_in = patch[:, :, ::-1].astype(np.float32) / 255.0
    x_in = (x_in - np.array([0.485, 0.456, 0.406], np.float32)) / np.array([0.229, 0.224, 0.225], np.float32)
    x_in = x_in.transpose(2, 0, 1)[None].astype(np.float32)
    pitch, yaw = sess.run(None, {"input": x_in})[0][0]
    v_norm = -np.array([math.cos(pitch) * math.sin(yaw), math.sin(pitch), math.cos(pitch) * math.cos(yaw)])
    v_cam = v_norm @ R
    return {
        "headRotation": rot.as_matrix().tolist(),  # head -> camera, row-major
        "headTranslationMM": (tvec * 1000).tolist(),  # ptgaze template origin = nose tip (landmark 1)
        "faceCenterMM": (center * 1000).tolist(),
        "normalizingRotation": R.tolist(),  # row-major, camera -> normalised camera
        "warpMatrix": W.tolist(),
        "gazePitchYawNormalized": [float(pitch), float(yaw)],
        "gazeVectorCamera": v_cam.tolist(),
        "patchMean": float(patch.mean()),
    }


def main() -> None:
    FIX.mkdir(parents=True, exist_ok=True)
    template = ptgaze_template()
    sess = ort.InferenceSession(str(ROOT / "Models" / "gaze_xgaze_resnet18.onnx"), providers=["CPUExecutionProvider"])
    for name, (src, crop, width, spec) in SAMPLES.items():
        path = prepare(name, src, crop, width)
        if path is None:
            continue
        img = cv2.imread(str(path))
        h, w = img.shape[:2]
        intr = intrinsics(spec, w, h)
        K = np.array([[intr["fx"], 0, intr["cx"]], [0, intr["fy"], intr["cy"]], [0, 0, 1]])
        lm_image, _ = mediapipe_landmarks(path, "image")
        lm, roi = mediapipe_landmarks(path, "video")
        if lm is None or lm_image is None:
            print("no face in", name)
            continue
        # Index sanity: 33/133 are the eye on the image left (the user's right eye), 263/362 on the image right;
        # iris 468..472 is the user's right iris, 473..477 the user's left.
        assert lm[33, 0] < lm[263, 0] and lm[133, 0] < lm[362, 0]
        assert abs(lm[468, 0] - (lm[33, 0] + lm[133, 0]) / 2) < abs(lm[473, 0] - (lm[33, 0] + lm[133, 0]) / 2)
        out = {
            "image": path.name,
            "imageSize": [w, h],
            "intrinsics": intr,
            # 478 x (x px, y px, z in px scale of image width), MediaPipe VIDEO mode after TRACK_FRAMES frames of
            # the same image (the converged tracking ROI); `roi` is the ROI that produced them.
            "landmarks": lm.round(3).tolist(),
            "roi": roi,
            "landmarksImageMode": lm_image.round(3).tolist(),
            "landmarkSource": "mediapipe FaceLandmarker, face_landmarker.task float16/1",
            "ptgaze": ptgaze_gaze(img, lm[:, :2], K, template, sess),
        }
        (FIX / f"{name}.json").write_text(json.dumps(out, indent=1))
        g = out["ptgaze"]
        print(f"{name}: {w}x{h}, gaze pitch/yaw (norm) {np.degrees(g['gazePitchYawNormalized']).round(1)} deg, "
              f"face centre {np.round(g['faceCenterMM'], 0)} mm")


if __name__ == "__main__":
    main()
