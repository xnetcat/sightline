import time, numpy as np, onnxruntime as ort, pathlib
R = pathlib.Path(__file__).resolve().parent.parent
x = np.random.randn(1, 3, 224, 224).astype(np.float32)
for n, p in (("resnet18", R/"Models/gaze_xgaze_resnet18.onnx"), ("unigaze-b16", R/"tools/downloads/unigaze/models-b16/gaze_xgaze_resnet18.onnx")):
    s = ort.InferenceSession(str(p), providers=["CPUExecutionProvider"])
    for _ in range(5): s.run(None, {"input": x})
    t = []
    for _ in range(50):
        a = time.perf_counter(); s.run(None, {"input": x}); t.append((time.perf_counter()-a)*1000)
    print(n, "ORT CPU median %.1f ms (p90 %.1f)" % (np.median(t), np.percentile(t, 90)), "size %.1f MB" % (p.stat().st_size/1e6))
