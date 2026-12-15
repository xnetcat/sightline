#!/usr/bin/env python3
"""Fetch a deterministic subset of MPIIFaceGaze via HTTP range requests and convert annotations to JSON.
Re-runnable: skips images already on disk. Run with tools/bench/.venv/bin/python."""
import io, json, sys, threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import numpy as np, scipy.io
from PIL import Image
from remotezip import RemoteZip

URL = "https://datasets.d2.mpi-inf.mpg.de/MPIIGaze/MPIIFaceGaze.zip"
N = int(sys.argv[1]) if len(sys.argv) > 1 else 200
ROOT = Path(__file__).resolve().parents[2] / "BenchData" / "MPIIFaceGaze"
tl = threading.local()

def zf():
    if not hasattr(tl, "z"): tl.z = RemoteZip(URL)
    return tl.z

def mat(z, p, name):
    return scipy.io.loadmat(io.BytesIO(z.read(f"MPIIFaceGaze/{p}/Calibration/{name}.mat")))

def rodrigues(r):
    import math
    r = np.asarray(r, float).ravel(); th = np.linalg.norm(r)
    if th < 1e-12: return np.eye(3)
    k = r / th; K = np.array([[0, -k[2], k[1]], [k[2], 0, -k[0]], [-k[1], k[0], 0]])
    return np.eye(3) + math.sin(th) * K + (1 - math.cos(th)) * K @ K

def fetch_one(args):
    p, rel, dest = args
    if dest.exists() and dest.stat().st_size > 0: return
    data = zf().read(f"MPIIFaceGaze/{p}/{rel}")
    tmp = dest.with_suffix(".tmp"); tmp.write_bytes(data); tmp.rename(dest)

def main():
    z = RemoteZip(URL)
    jobs = []; per = {}
    for i in range(15):
        p = f"p{i:02d}"; out = ROOT / p; (out / "images").mkdir(parents=True, exist_ok=True)
        cam, mp, sc = mat(z, p, "Camera"), mat(z, p, "monitorPose"), mat(z, p, "screenSize")
        K = cam["cameraMatrix"]; rv = np.asarray(mp.get("rvecs", mp.get("rvects"))).ravel(); tv = np.asarray(mp["tvecs"]).ravel()
        calib = {"camera": {"fx": float(K[0, 0]), "fy": float(K[1, 1]), "cx": float(K[0, 2]), "cy": float(K[1, 2]),
                            "distortion": np.asarray(cam["distCoeffs"]).ravel().tolist()},
                 "screen": {"widthPx": int(sc["width_pixel"].item()), "heightPx": int(sc["height_pixel"].item()),
                            "widthMM": float(sc["width_mm"].item()), "heightMM": float(sc["height_mm"].item())},
                 "monitorPose": {"rvec": rv.tolist(), "tvec": tv.tolist(), "R": rodrigues(rv).tolist()}}
        (out / "calibration.json").write_text(json.dumps(calib, indent=1))
        lines = [l for l in z.read(f"MPIIFaceGaze/{p}/{p}.txt").decode().splitlines() if l.strip()]
        k = max(1, len(lines) // N); sel = lines[::k][:N]
        per[p] = (calib, sel, len(lines))
        for l in sel:
            rel = l.split()[0]; day, fn = rel.split("/")
            jobs.append((p, rel, out / "images" / f"{day}_{fn}"))
    with ThreadPoolExecutor(8) as ex:
        for n, _ in enumerate(ex.map(fetch_one, jobs)):
            if n % 300 == 0: print(f"{n}/{len(jobs)}", flush=True)
    for p, (calib, sel, total) in per.items():
        cm = calib["camera"]; rows = []
        for l in sel:
            t = l.split(); rel = t[0]; day, fn = rel.split("/"); num = t[1:]
            f = [float(x) for x in num[:26]]
            img = (ROOT / p / "images" / f"{day}_{fn}").resolve()
            w, h = Image.open(img).size
            rows.append({"id": f"{p}/{day}/{fn[:-4]}", "image": str(img), "imageWidth": w, "imageHeight": h,
                         "gazeScreenPx": f[0:2], "landmarksPx": [f[2 + 2 * j:4 + 2 * j] for j in range(6)],
                         "headRvec": f[14:17], "headTvec": f[17:20], "faceCenter": f[20:23], "gazeTarget": f[23:26],
                         "evalEye": t[27], "fx": cm["fx"], "fy": cm["fy"], "cx": cm["cx"], "cy": cm["cy"]})
        (ROOT / p / "samples.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
        print(p, len(rows), "of", total)

if __name__ == "__main__": main()
