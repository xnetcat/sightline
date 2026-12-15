"""Regenerates the models in Models/ from their public sources and verifies the conversions.

    uv venv --python 3.12 tools/.venv
    uv pip install --python tools/.venv/bin/python -r tools/requirements.txt
    tools/.venv/bin/python -I tools/export_models.py

Outputs:
    Models/face_landmarks.onnx          MediaPipe face mesh v2 (478 landmarks incl. iris), from face_landmarker.task
    Models/gaze_xgaze_resnet18.onnx     ETH-XGaze ResNet-18 (hysts/pytorch_mpiigaze_demo v0.2.2 weights)
    Models/canonical_face.json          MediaPipe canonical face model, mm, head-frame axes
Downloads go to tools/downloads/ (untrusted data; nothing in there is executed).
"""

import hashlib
import json
import pathlib
import urllib.request
import zipfile

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parent.parent
DL = ROOT / "tools" / "downloads"
MODELS = ROOT / "Models"

URLS = {
    "face_landmarker.task": "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task",
    "eth-xgaze_resnet18.pth": "https://github.com/hysts/pytorch_mpiigaze_demo/releases/download/v0.2.2/eth-xgaze_resnet18.pth",
    "canonical_face_model.obj": "https://raw.githubusercontent.com/google-ai-edge/mediapipe/master/mediapipe/modules/face_geometry/data/canonical_face_model.obj",
    # Only used by tools/reference.py (the 3D template ptgaze fits with solvePnP); parsed as text, never imported.
    "face_model_mediapipe.py": "https://raw.githubusercontent.com/hysts/pytorch_mpiigaze_demo/main/ptgaze/common/face_model_mediapipe.py",
}


def fetch(name: str) -> pathlib.Path:
    DL.mkdir(parents=True, exist_ok=True)
    path = DL / name
    if not path.exists():
        print("downloading", URLS[name])
        urllib.request.urlretrieve(URLS[name], path)
    return path


def sha256(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


# ---------------------------------------------------------------------------------------------
# Face mesh
# ---------------------------------------------------------------------------------------------

def tflite_interpreter(path: pathlib.Path):
    try:
        from ai_edge_litert.interpreter import Interpreter  # type: ignore
    except ImportError:
        import tensorflow as tf

        Interpreter = tf.lite.Interpreter
    it = Interpreter(model_path=str(path))
    it.allocate_tensors()
    return it


def run_tflite(it, x: np.ndarray) -> list[np.ndarray]:
    it.set_tensor(it.get_input_details()[0]["index"], x)
    it.invoke()
    return [it.get_tensor(d["index"]).copy() for d in it.get_output_details()]


def export_face_mesh() -> None:
    import onnx
    import onnxruntime as ort
    import tf2onnx

    task = fetch("face_landmarker.task")
    tdir = DL / "task"
    with zipfile.ZipFile(task) as z:
        z.extractall(tdir)
    tfl = tdir / "face_landmarks_detector.tflite"

    out = MODELS / "face_landmarks.onnx"
    model_proto, _ = tf2onnx.convert.from_tflite(str(tfl), opset=17)
    # Stable tensor names: input "input" [1,256,256,3] NHWC RGB in [0,1];
    # outputs "landmarks" [1,1,1,1434], "presence" [1,1,1,1] (logit), "aux" [1,1] (unused).
    names = {"Identity": "landmarks", "Identity_1": "presence", "Identity_2": "aux"}
    g = model_proto.graph
    old_in = g.input[0].name
    for node in g.node:
        node.input[:] = ["input" if i == old_in else i for i in node.input]
        node.output[:] = [names.get(o, o) for o in node.output]
    g.input[0].name = "input"
    for o in g.output:
        o.name = names.get(o.name, o.name)
    for v in list(g.input) + list(g.output):  # static batch 1
        v.type.tensor_type.shape.dim[0].ClearField("dim_param")
        v.type.tensor_type.shape.dim[0].dim_value = 1
    onnx.checker.check_model(model_proto)
    onnx.save(model_proto, out)

    # Verify against the tflite interpreter.
    it = tflite_interpreter(tfl)
    sess = ort.InferenceSession(str(out), providers=["CPUExecutionProvider"])
    rng = np.random.default_rng(0)
    inputs = [rng.random((1, 256, 256, 3), dtype=np.float32)]
    portrait = ROOT / "Tests" / "SightlineVisionTests" / "Fixtures" / "woman.jpg"
    if portrait.exists():
        import cv2

        img = cv2.imread(str(portrait))[:, :, ::-1]
        h, w = img.shape[:2]
        s = min(h, w)
        crop = cv2.resize(img[(h - s) // 2:(h + s) // 2, (w - s) // 2:(w + s) // 2], (256, 256))
        inputs.append((crop.astype(np.float32) / 255.0)[None])
    for x in inputs:
        ref = run_tflite(it, x)
        got = sess.run(None, {"input": x})
        for r, o, n in zip(ref, got, ["landmarks", "presence", "aux"]):
            print(f"  face mesh {n}: shape {o.shape}, max |onnx - tflite| = {np.abs(r - o).max():.2e}")
            assert np.abs(r - o).max() < 1e-2, n
    print("wrote", out)


# ---------------------------------------------------------------------------------------------
# Gaze network
# ---------------------------------------------------------------------------------------------

def export_gaze() -> None:
    import onnxruntime as ort
    import timm
    import torch

    pth = fetch("eth-xgaze_resnet18.pth")
    ck = torch.load(pth, map_location="cpu", weights_only=False)
    model = timm.create_model("resnet18", num_classes=2)  # what ptgaze.models.create_model builds for ETH-XGaze
    model.load_state_dict(ck["model"])
    model.eval()

    out = MODELS / "gaze_xgaze_resnet18.onnx"
    x = torch.randn(1, 3, 224, 224)
    torch.onnx.export(model, (x,), str(out), input_names=["input"], output_names=["gaze"], opset_version=17,
                      dynamo=False, do_constant_folding=True)

    sess = ort.InferenceSession(str(out), providers=["CPUExecutionProvider"])
    for seed in range(3):
        x = torch.randn(1, 3, 224, 224, generator=torch.Generator().manual_seed(seed))
        with torch.no_grad():
            ref = model(x).numpy()
        got = sess.run(None, {"input": x.numpy()})[0]
        print(f"  gaze: pytorch {ref.ravel()}, max |onnx - torch| = {np.abs(ref - got).max():.2e}")
        assert np.abs(ref - got).max() < 1e-4
    print("wrote", out)


# ---------------------------------------------------------------------------------------------
# Canonical face
# ---------------------------------------------------------------------------------------------

def export_canonical() -> None:
    obj = fetch("canonical_face_model.obj")
    verts = np.array([[float(t) for t in line.split()[1:4]] for line in obj.read_text().splitlines()
                      if line.startswith("v ")])
    assert verts.shape == (468, 3)
    # OBJ: centimetres, +x = the subject's left, +y = up, +z = out of the face (toward a viewer in front).
    # Check the x direction geometrically: 263 (left eye outer corner) must be on +x, 33 on -x.
    assert verts[263, 0] > 0 > verts[33, 0]
    assert verts[10, 1] > verts[152, 1]  # forehead above chin
    assert verts[1, 2] > verts[234, 2]  # nose tip in front of the cheek edge
    head = verts * np.array([10.0, -10.0, -10.0])  # mm, head-frame axes
    out = MODELS / "canonical_face.json"
    out.write_text(json.dumps({
        "description": "MediaPipe canonical face model (468 vertices) in millimetres, head-frame axes: "
                       "+x = toward the subject's left ear, +y = toward the chin, +z = toward the back of the head. "
                       "Origin as in the source OBJ (near the centre of the head, behind the nose). "
                       "Obtained from the OBJ (cm, +x subject's left, +y up, +z out of the face) by scaling (10, -10, -10).",
        "source": URLS["canonical_face_model.obj"],
        "units": "mm",
        "vertices": [[round(float(v), 4) for v in p] for p in head],
    }))
    print("wrote", out)


def write_sources() -> None:
    rows = []
    for f in ["face_landmarks.onnx", "gaze_xgaze_resnet18.onnx", "canonical_face.json"]:
        rows.append(f"- `{f}`: sha256 `{sha256(MODELS / f)}`")
    print("\n".join(rows))


if __name__ == "__main__":
    MODELS.mkdir(exist_ok=True)
    export_face_mesh()
    export_gaze()
    export_canonical()
    fetch("face_model_mediapipe.py")
    write_sources()
