"""UniGaze-B/16 (joint) -> ONNX with the same interface as Models/gaze_xgaze_resnet18.onnx.

    tools/.venv/bin/python -I tools/unigaze_export.py

Model re-created from UniGaze's MAE_Gaze (timm ViT-B/16, cls-token output after final norm, linear 768->2).
Weights are loaded from the .safetensors file (no pickle). Output (pitch, yaw) radians, ETH-XGaze normalised frame,
input RGB ImageNet mean/std, 224x224 - identical convention to the ResNet-18 (UniGaze predict_gaze_video.py feeds the
prediction straight into pitchyaw_to_vector with the same normaliser).
"""
import functools, pathlib, shutil, sys
import numpy as np, torch, torch.nn as nn, timm
from safetensors.torch import load_file

ROOT = pathlib.Path(__file__).resolve().parent.parent
DL = ROOT / "tools" / "downloads" / "unigaze"
OUT = DL / "models-b16"
MEAN = torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1)
STD = torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1)


class UniGazeB16(nn.Module):
    def __init__(self):
        super().__init__()
        self.vit = timm.models.vision_transformer.VisionTransformer(
            patch_size=16, embed_dim=768, depth=12, num_heads=12, mlp_ratio=4, qkv_bias=True,
            norm_layer=functools.partial(nn.LayerNorm, eps=1e-6), global_pool="")
        self.gaze_fc = nn.Linear(768, 2)

    def forward(self, x):  # x already normalised
        t = self.vit.forward_features(x)  # [B,197,768], final norm applied
        return self.gaze_fc(t[:, 0])


class Wrapped(nn.Module):  # the ONNX interface: `input` as the ResNet export takes it (already (x/255-mean)/std)
    def __init__(self, m):
        super().__init__(); self.m = m
    def forward(self, input):
        return self.m(input)


def main():
    m = UniGazeB16()
    sd = load_file(DL / "unigaze_b16_joint.safetensors")
    print(m.load_state_dict(sd, strict=True))
    m.eval()
    OUT.mkdir(parents=True, exist_ok=True)
    path = OUT / "gaze_xgaze_resnet18.onnx"
    x = torch.randn(1, 3, 224, 224)
    torch.onnx.export(Wrapped(m), (x,), str(path), input_names=["input"], output_names=["gaze"], opset_version=17, dynamo=False)
    # merge any external data into one file
    import onnx
    mod = onnx.load(str(path), load_external_data=True)
    onnx.save(mod, str(path), save_as_external_data=False)
    for f in OUT.glob("*.data"): f.unlink()
    for n in ("face_landmarks.onnx", "canonical_face.json"):
        shutil.copy(ROOT / "Models" / n, OUT / n)
    print("saved", path, path.stat().st_size / 1e6, "MB")

    import onnxruntime as ort
    s = ort.InferenceSession(str(path), providers=["CPUExecutionProvider"])
    s0 = ort.InferenceSession(str(ROOT / "Models" / "gaze_xgaze_resnet18.onnx"), providers=["CPUExecutionProvider"])
    print("in", [(i.name, i.shape) for i in s.get_inputs()], "out", [(o.name, o.shape) for o in s.get_outputs()])
    # real face crop: square around the MPII fixture landmarks, resized to 224, RGB ImageNet normalisation
    import cv2, json
    fx = ROOT / "Tests" / "SightlineVisionTests" / "Fixtures"
    for name in ("mpii_p00", "mpii_p05", "mpii_p10", "man", "woman"):
        img = cv2.imread(str(fx / f"{name}.jpg"))
        lm = np.array(json.load(open(fx / f"{name}.json"))["landmarks"])[:, :2]
        c = (lm.min(0) + lm.max(0)) / 2; side = (lm.max(0) - lm.min(0)).max() * 1.3
        M = np.array([[224 / side, 0, 112 - c[0] * 224 / side], [0, 224 / side, 112 - c[1] * 224 / side]])
        crop = cv2.warpAffine(img, M, (224, 224), flags=cv2.INTER_LINEAR)[:, :, ::-1].astype(np.float32) / 255
        inp = ((crop - [0.485, 0.456, 0.406]) / [0.229, 0.224, 0.225]).transpose(2, 0, 1)[None].astype(np.float32)
        with torch.no_grad(): ref = m(torch.from_numpy(inp)).numpy()
        o = s.run(None, {"input": inp})[0]; o0 = s0.run(None, {"input": inp})[0]
        print(f"{name:10s} onnx-vs-torch max|d|={np.abs(o - ref).max():.2e}  unigaze(p,y)deg={np.degrees(o[0]).round(1)}  resnet18={np.degrees(o0[0]).round(1)}")


if __name__ == "__main__":
    main()
