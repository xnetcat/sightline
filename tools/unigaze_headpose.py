import sys, numpy as np, csv
def load(p):
    r = list(csv.DictReader(open(p))); return {k: np.array([float(x[k]) for x in r]) for k in r[0]}
def fit(x, y):
    A = np.polyfit(x, y, 1); res = y - np.polyval(A, x)
    return A[0], 1 - res.var() / y.var()
for name, p in (("resnet18", "tools/downloads/unigaze/dump-resnet.csv"), ("unigaze-b16", "tools/downloads/unigaze/dump-unigaze.csv")):
    d = load(p); D = np.degrees
    print(name, "n", len(d["person"]), "corr(net,label) yaw %.3f pitch %.3f" % (np.corrcoef(d["netYaw"], d["labelYaw"])[0,1], np.corrcoef(d["netPitch"], d["labelPitch"])[0,1]),
          "| mean abs err yaw %.2f pitch %.2f deg" % (D(abs(d["netYaw"]-d["labelYaw"])).mean(), D(abs(d["netPitch"]-d["labelPitch"])).mean()))
    ey, ep = D(d["netYaw"]-d["labelYaw"]), D(d["netPitch"]-d["labelPitch"]); hy, hp = D(d["headYaw"]), D(d["headPitch"])
    print("  head yaw sd %.1f pitch sd %.1f deg" % (hy.std(), hp.std()))
    s, r2 = fit(hy, ey); print("  pooled yaw-err vs head yaw: slope %.3f R2 %.3f" % (s, r2))
    s, r2 = fit(hp, ep); print("  pooled pitch-err vs head pitch: slope %.3f R2 %.3f" % (s, r2))
    sy, sp = [], []
    for i in range(15):
        m = d["person"] == i
        sy.append(fit(hy[m], ey[m])); sp.append(fit(hp[m], ep[m]))
    print("  per-person yaw slope mean %.3f (min %.2f max %.2f) mean R2 %.3f" % (np.mean([a for a,_ in sy]), min(a for a,_ in sy), max(a for a,_ in sy), np.mean([b for _,b in sy])))
    print("  per-person pitch slope mean %.3f (min %.2f max %.2f) mean R2 %.3f" % (np.mean([a for a,_ in sp]), min(a for a,_ in sp), max(a for a,_ in sp), np.mean([b for _,b in sp])))
