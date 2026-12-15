"""Make 50 real face patches (224x224 ImageNet-normalised) + PyTorch reference output (original timm forward_features path).
tools/.venv-unigaze/bin/python -I tools/unigaze_patches.py"""
import sys, json, pathlib, numpy as np, torch, cv2
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from unigaze_export import UniGazeB16
from safetensors.torch import load_file
ROOT = pathlib.Path(__file__).resolve().parent.parent; DL = ROOT/"tools/downloads/unigaze"
m = UniGazeB16(); m.load_state_dict(load_file(DL/"unigaze_b16_joint.safetensors")); m.eval()
P = []
for p in range(15):
    rows = [json.loads(l) for l in open(ROOT/f"BenchData/MPIIFaceGaze/p{p:02d}/samples.jsonl")]
    for r in rows[::max(1, len(rows)//4)][:4]:
        P.append(r)
P = P[:50]; X = []
for r in P:
    img = cv2.imread(r["image"]); lm = np.array(r["landmarksPx"])
    c = (lm.min(0)+lm.max(0))/2; side = (lm.max(0)-lm.min(0)).max()*2.0
    M = np.array([[224/side,0,112-c[0]*224/side],[0,224/side,112-c[1]*224/side]])
    crop = cv2.warpAffine(img, M, (224,224), flags=cv2.INTER_LINEAR)[:,:,::-1].astype(np.float32)/255
    X.append(((crop-[0.485,0.456,0.406])/[0.229,0.224,0.225]).transpose(2,0,1).astype(np.float32))
X = np.stack(X)
with torch.no_grad(): Y = np.concatenate([m(torch.from_numpy(X[i:i+1])).numpy() for i in range(len(X))])
np.save(DL/"patches.npy", X); np.save(DL/"patches_ref.npy", Y)
X[0:1].astype("<f4").tofile(DL/"patch0.f32"); print(X.shape, "ref deg(p,y) first:", np.degrees(Y[0]), "range", np.degrees(Y).min(0), np.degrees(Y).max(0))
