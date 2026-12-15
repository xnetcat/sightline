"""Bench one compute unit. args: package ALL|CPU_AND_NE|CPU_AND_GPU   (copies package to a fresh path to force cold compile)
Prints cold load, warm load, RSS, agreement, latency."""
import sys, time, shutil, pathlib, tempfile, resource, subprocess, os, numpy as np, coremltools as ct
DL = pathlib.Path(__file__).resolve().parent/"downloads/unigaze"
pkg, cu = sys.argv[1], sys.argv[2]
tmp = tempfile.mkdtemp(); dst = pathlib.Path(tmp)/pathlib.Path(pkg).name; shutil.copytree(pkg, dst)
units = getattr(ct.ComputeUnit, cu)
def rss(): return int(subprocess.check_output(["ps","-o","rss=","-p",str(os.getpid())]))/1024
t=time.perf_counter(); m = ct.models.MLModel(str(dst), compute_units=units); cold=time.perf_counter()-t
t=time.perf_counter(); m2 = ct.models.MLModel(str(dst), compute_units=units); warm=time.perf_counter()-t; del m2
X = np.load(DL/"patches.npy"); Y = np.load(DL/"patches_ref.npy")
for i in range(20): m.predict({"input": X[i%50:i%50+1]})
t=[]; out=[]
for i in range(200):
    x = X[i%50:i%50+1]; a=time.perf_counter(); o=m.predict({"input": x})["gaze"]; t.append((time.perf_counter()-a)*1000)
    if i<50: out.append(o[0])
d = np.degrees(np.abs(np.array(out)-Y)); 
print(f"{pathlib.Path(pkg).name} {cu}: cold {cold:.2f}s warm {warm:.2f}s RSS {rss():.0f}MB lat median {np.median(t):.2f} p95 {np.percentile(t,95):.2f} ms | agree vs torch max {d.max():.4f} mean {d.mean():.4f} deg")
shutil.rmtree(tmp)
