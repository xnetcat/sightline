"""UniGaze-B/16 -> Core ML (fixed 224x224, ML Program). Run: tools/.venv-unigaze/bin/python -I tools/unigaze_coreml.py [fp16|fp32]
Fixed-shape ViT forward (no dynamic shapes) so torch.jit.trace yields constants only."""
import sys, pathlib, functools, numpy as np, torch, torch.nn as nn, torch.nn.functional as F, timm, coremltools as ct
from safetensors.torch import load_file
ROOT = pathlib.Path(__file__).resolve().parent.parent
DL = ROOT / "tools/downloads/unigaze"

class FixedViT(nn.Module):
    def __init__(self):
        super().__init__()
        self.vit = timm.models.vision_transformer.VisionTransformer(
            patch_size=16, embed_dim=768, depth=12, num_heads=12, mlp_ratio=4, qkv_bias=True,
            norm_layer=functools.partial(nn.LayerNorm, eps=1e-6), global_pool="")
        self.gaze_fc = nn.Linear(768, 2)
    def forward(self, x):
        v = self.vit
        x = v.patch_embed.proj(x).flatten(2).transpose(1, 2)          # [1,196,768] constant shapes
        x = torch.cat([v.cls_token, x], dim=1) + v.pos_embed
        for b in v.blocks:
            h = b.norm1(x); a = b.attn
            qkv = a.qkv(h).reshape(1, 197, 3, 12, 64).permute(2, 0, 3, 1, 4)
            q, k, vv = qkv[0], qkv[1], qkv[2]
            o = F.scaled_dot_product_attention(q, k, vv).transpose(1, 2).reshape(1, 197, 768)
            x = x + b.ls1(a.proj(o))
            x = x + b.ls2(b.mlp(b.norm2(x)))
        x = v.norm(x)
        return self.gaze_fc(x[:, 0])

def load():
    m = FixedViT(); m.load_state_dict(load_file(DL / "unigaze_b16_joint.safetensors"), strict=True); return m.eval()

if __name__ == "__main__":
    prec = sys.argv[1] if len(sys.argv) > 1 else "fp16"
    m = load()
    x = torch.randn(1, 3, 224, 224)
    ref_model = timm  # noqa
    with torch.no_grad(): tr = torch.jit.trace(m, x)
    ml = ct.convert(tr, inputs=[ct.TensorType(name="input", shape=(1, 3, 224, 224), dtype=np.float32)],
        outputs=[ct.TensorType(name="gaze", dtype=np.float32)], convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16 if prec == "fp16" else ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.ALL, minimum_deployment_target=ct.target.macOS14)
    out = DL / f"UniGazeB16_{prec}.mlpackage"
    ml.save(str(out)); print("saved", out)
