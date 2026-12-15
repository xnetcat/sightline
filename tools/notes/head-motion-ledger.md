# Head-motion ledger

Question: "when moving head it breaks". Data: one real session (calibration-20261215-000549, AirPods fusion on and
aligned), 13 still fit dots, 3 head-sweep dots (519 frames offered, 491 usable, 243 kept, 212 dropped `headTooFast`),
6 validation dots. Tools: `sightline-bench session <file> --head` (per-frame error vs speed / pose / position,
signed-error slopes), `--head-exp` (fit variants, leave-one-sweep-out, live `GazeFilter` replay), `--dump` (per-frame
CSV for offline analysis; write it outside the repo). "heldout" = model fitted by `CalibrationRun` without that sweep dot.
Errors are per-frame angular errors unless "dot" (error of the mean prediction).

## Confirmed (numbers before the fix; fused / vision-only head rotation)

- Still baseline: validation dots 1.46° / 1.42° (dot), 1.65° / 1.59° per frame; live filter brings per-frame to 1.39°.
- During head motion the model breaks: held-out sweep per-frame 4.59° / 4.38° (in-sample 3.9°, model fitted without
  any sweep 6.1°, raw network 9.6°). Mean prediction over a sweep is fine (1.22° / 1.43°): it is not a constant offset.
- Error vs head speed (fused, held out): 0–5 °/s 1.00° (n 34), 5–10 1.91°, 10–20 3.66°, 20–40 3.98°, 40–80 5.00°
  (n 239), 80–160 5.37° (n 132). Kept frames 4.28°, frames ≥70 °/s (dropped) 5.00°: dropped fast frames are only
  ~0.7° worse than kept ones.
- The user's sweeps were large and fast: yaw −32…+35°, pitch −24…+27° (5–95 %), median 56–72 °/s, p90 83–110 °/s.
  The collector asks for 16° × 10°.
- Pose vs speed separated by regression over sweep frames: held-out |err| = 1.54° + 0.054·|yaw| + 0.151·|pitch| +
  0.054·|roll| (per degree of offset from the still pose) + 0.0071·speed (per °/s) (vision-only: 1.30 + 0.057 / 0.179 /
  0.018 + 0.0082). Pitch offset is the largest term (15° pitch ≈ +2.3°); 70 °/s ≈ +0.5°.
- Raw network has a big pose-dependent bias: signed yaw error −0.41° per degree of head yaw (R² 0.77), pitch error
  +0.18° per degree of head pitch, +0.13° yaw error per degree of roll. The personal model removes most of it: held-out
  residual slopes −0.08 (yaw/yaw), −0.10 (pitch/pitch), R² 0.11. Without sweep data the model over/under-corrects
  (+0.14 yaw/yaw, +0.19 pitch/pitch): sweeps are what teach the head terms.
- Residual left after the model is not linear in pose and not white: even an in-sample per-frame least-squares fit of
  the personal features on all sweep frames leaves 3.1° (LOSO 3.6°). Autocorrelation of that residual: lag 1 0.5–0.8,
  lag 3 0.1–0.6, lag 10 ≈ 0 (correlated over ~100–300 ms). Could be motion blur, network instability off-axis, or the
  user not holding fixation perfectly while turning fast; one session cannot separate these.
- No timing lag: signed error regressed on head rate gives +0.006 s (yaw) → ≤0.5° at 70 °/s.
- Fused vs vision-only rotation: vision-only is slightly better on sweeps (4.38 vs 4.59) and still (1.42 vs 1.46).
  Fusion is not what breaks.
- Live `GazeFilter` replayed on the sweep frames (held-out model): 4.59° raw → 3.79° filtered (head ≥40 °/s: 5.13 →
  4.13), output steps >2° on 3.3 % of frames; still validation 1.63 → 1.39, no steps. The filter helps, does not cause it.
- Head translation (x, y, z offsets up to ±40 mm) shows error rising from ~3° to ~5°, but translation is coupled to
  rotation during the sweeps, so it is not separable here.
- Live path (code reading): no head-speed input anywhere live (confidence, filter, refiner); `OnlineRefiner` offset is
  a constant camera-frame angle, not keyed by head pose, relaxes over 1 h; `contextChanged` only on lid moves;
  FacePipeline depth scale is a 3 s low-pass; head pose itself is not smoothed.

## Fix (adopted)

- Personal-map regression runs on group means; a sweep was split into 4 quadrant bins, which averages away most of
  its pose variation. Now 3×3 quantile bins of head yaw × pitch, bin weight 4/9 (a sweep still weighs four targets):
  `CalibrationOptions.sweepBinsPerAxis = 3`, `sweepBinWeight = 4/9`.
  Held-out sweep per-frame 4.59 → 4.26° (fused), 4.38 → 4.00° (vision); every sweep improves (100: 3.87→3.69,
  101: 4.84→4.58, 102: 5.05→4.55 fused). Still validation 1.46 → 1.21° / 1.42 → 1.20°. LODO still dots 1.15 → 1.16° /
  1.13 → 1.18°. With the live filter: sweeps 3.79 → 3.49° / 3.59 → 3.22°.

## Ruled out (with evidence)

- Sweep weight ×2 or ×0.5 with quadrants: sweep per-frame unchanged (4.58–4.59), still val moves ±0.1 the wrong way
  or LODO worse.
- Wider prior (priorScale 2): sweep unchanged, still val 1.46 → 1.63.
- Leave-one-target-out noise CV (bins of one sweep held out together): no change (≤0.02°).
- Quadratic head terms / head position terms (offline per-frame oracle): in-sample −0.1 to −0.4°, LOSO worse
  (3.6 → 3.8–4.1°). Not supported by one session.
- Raising the collector's sweep speed limit 70 → 120 °/s with its early completion re-simulated: 4.21 → 4.10° fused,
  3.95 → 4.00° vision; noise. The gain seen when simply adding the fast frames (4.26 → 3.97) comes from more frames per
  sweep, not from fast frames as such.
- Filter: doubling the saccade threshold while the head moves >30 °/s: 3.79 → 3.64° on sweeps, steps 3.3 → 3.1 %;
  too small for the risk of smoothing real gaze shifts that come with head turns (not measurable on this data).

## Open leads

- No slow frames at offset poses: slow (<20 °/s) sweep frames are almost all within ±3° of the still pose, so error
  "at a new pose, head still" is only inferred from the regression above. Needs held sweeps (see recommendation).
- More sweep frames help (adding the 212 fast frames: 4.26 → 3.97°): longer sweeps or more sweep dots.
- OnlineRefiner learned at one pose, applied at another: unmeasured (no clicks in the session).
- Verified after the fix: MPII `--splits 6` 7.08 / 4.44 (16) / 3.78 (100), unchanged; engine replay 2.899°, unchanged;
  SightlineCoreTests 28/28 pass.
- Remaining ~3.5–4° per-frame error in motion is not explained by any feature tried; a second session with slower,
  held head poses would tell model error from fixation error.

## Follow-up (2026-12-15): local correction at taught spots; head-speed-aware filter

Tools: `sightline-bench session <file> --anchors` (residual correlation, kernel width / shrinkage, weak anchors,
taught-spot split, head-pose width); engine replay test (MPII photos, refinement section).

### Confirmed
- Refinement barely moved the taught point with the global model alone (MPII replay 1.73 → 1.34°, 5.17 → 4.54°).
- Held-out (LODO) residual vectors of the 19 still dots, by separation of predicted gaze: correlation +0.27 at 0–4°
  (6 pairs), −0.11 at 4–7°, ≈0 at 7–10°, −0.18 at 10–14°, ≈0 beyond (fused; vision-only alike). The residual left
  after the personal model does not transfer between calibration dots.
- One taught anchor, effect on each held-out dot (mean Δ dot error): ≥4° away nothing at widths ≤2–3°; at 4–7° +0.04°
  (width 4°), +0.11° (6°), +0.26° (14°). Never helps at any separation.
- Fresh frames at the taught dot (anchor from the first half of its frames, error on the second half), dot error
  0.92° → 0.65° (width 0.75°), 0.64° (1°), 0.69° (1.5°), 0.72° (2°); noise 0.3 instead of 0.04 changes it ≤0.04°.
  The floor (~0.6°) is within-dot drift between halves, not the kernel.
- MPII replay, validation after teaching a 5.1° residual (same fit without the correction 2.97°): width 2° 3.32°,
  1.5° 3.17°, 1° 3.02°. Point 3: 2.86° without, 3.25 / 3.11 / 2.93°.
- Adopted: Gaussian kernel-ridge (GP posterior mean) over predicted gaze, width 1°, taught-anchor noise 0.04, clamped
  to the largest anchor residual. Taught point after refit (MPII): 1.73 → 0.13°, 5.13 → 0.17°, 0.32 → 0.01°;
  real session, each fit dot taught in turn: in-sample 0.90 → 0.25°, validation 1.213° → mean 1.217°, worst 1.261°.

### Ruled out
- All dots as weak anchors (LODO, 8 widths × 6 noises): widths ≤4° gain ≤0.01° (fused 1.155° base), up to +0.14°
  worse; best of grid 1.104° at 14°/noise 1 (−0.05°, best-of-48 pick); vision-only best −0.045°. Not shipped.
- Head pose in the kernel (5, 10, 20°): MPII validation 3.20 / 3.29 / 3.31° vs 3.32° (width 2°); real session
  taught-spot and sweep anchors unchanged (≤0.005°). Code kept, off (`anchorHeadWidthDegrees = nil`).
- Head-speed-aware `GazeFilter` (fixation gain ÷ (1 + g·v), saccade threshold × (1 + t·v), v = recorded head speed,
  optional 10 °/s dead zone), held-out sweep frames through the filter, as shipped 3.49° fused / 3.22° vision:
  gain alone 0.01: 3.38 / 3.01; threshold alone 0.01: 3.36 / 3.02; g 0.025 + t 0.01: 2.72 / 2.43 (dz: 2.77 / 2.48);
  g 0.05 + t 0.025: 2.50 / 2.26; g 0.01 + t 0.01 dz: 3.06 / 2.73; g 0.025 + t 0.005 dz: 3.14 / 2.44. Still
  validation unchanged (1.24 / 1.22–1.23). Step of the true gaze at 40 °/s head speed, 30 Hz, AR(1) noise lag-1 0.65,
  coverage at 250 ms: today 3° clean 72 %, 3° σ2 91 %, 6° σ2 99 %, 6° σ3.4 105 %; g 0.025 + t 0.01 dz: 53 / 65 / 79
  (333 ms to 80 %) / 88 %; g 0.01 + t 0.01 dz: 63 / 75 / 86 / 92 %; g 0.025 + t 0.005 dz: 53 / 68 / 86 / 100 %.
  Under "6° steps reach 80 % within ~250 ms" the best fused gain is −12 % (3.49 → 3.06), below the 15 % bar, and every
  variant slows 3° shifts (91 % → 68–75 %). Not shipped. The sweep data is "eyes on the dot while the head moves", so
  it rewards holding the output still; the gains above are an upper bound. Experiment code (filter knobs + step
  simulation) was removed from the tree.

### Open
- Whether a taught correction holds on another day / at another pose: one session, no repeat visits to a spot.
- Real gaze shifts made together with head turns are not in any recorded data; the step test is synthetic.

## Follow-up (2026-12-15): turn-and-hold session B worse than A (1.78° vs 1.21° still validation)

Hypothesis tested: bad sweep frames (over-turning to yaw ±37°, pitch −22…+28°; slow frames with 10–20° error) are
kept, averaged into the sweep bins and pull the fit. Tool: `sightline-bench session A.json B.json --robust
[--refined <later file>]` (per-dot pose/bias table; sweep-frame filter variants; later-refinement test). Data: A
(free sweeps, 000549) and B (turn and hold, 011046), copies outside the repo (the originals were pruned); later test
set: `BenchData/user-sessions/calibration-20261215-011509.json`, 23 still + 1 head-sweep refinement targets taught
over the next 4 minutes, model fitted on B's base targets only (no taught targets, no local correction).

### Confirmed (premise falsified)
- B without any sweep data: still validation 1.81° (dx −4, dy +100 pt) vs 1.78° (−46, +95) with them. The vertical
  bias is there without sweeps. A without sweeps: 1.48° (sweeps help A, 1.21°).
- Cause: B's validation dots were looked at with the head pitched up (chin up) +7.5…+13° from the pose of all 13 fit
  dots (vision-only rotation agrees: +7.7…+13.0°, so not AirPods drift); head position y −11 → −3 mm. In A the
  validation pitch offset was +1.5…+3°. Both sessions record validation right after the sweeps; in B the user did
  not come back to the start pose. The fit dots span pitch offset −0.9…+2.5° only.
- Not the head-pose terms extrapolating: the no-sweep model with every validation frame's head rotation replaced by
  a still fit frame's gives the same per-dot dy (+192, +60, +149, +7, +130, +54 vs +201, +58, +148, +8, +131, +53 pt).
  The shift is in what the eye/network features read at that pose. LODO on B (validation dots in training) still
  splits fit dy −32 vs validation +59 pt (A: +27 vs −26).
- Later-refinement test (the user had moved: z 700 mm vs ~570, head y +60 mm vs −10, pitch +7.8°; uncalibrated dy
  +509 pt vs +297 at calibration): B as shipped, still targets 2.78° (dx −5, dy +176 pt), per frame 3.01° / 2.86
  median; sweep target 3.26°, per frame 5.72°. Every way of thinning the sweep data is worse on the still targets:
  no sweeps 3.24°, |yaw|,|pitch| ≤ 8/10/12/15/20°: 3.23/3.22/3.33/3.50/2.82°, yaw ≤ 20 & pitch ≤ 15: 3.09°, gross
  frames removed (error under the no-sweep model > 5° / > 8°): 4.00 / 4.01°. The far-turned and "gross" sweep frames
  carry real pose information.

### Ruled out (with evidence)
- Sweep pose limits as a fix: B validation swings 1.36–3.40° with the limit (8°: 1.44, 10: 1.74, 12: 3.19, 15: 3.40,
  20: 2.45, 20/15: 1.36), A 1.04–1.41; cross-session and later-refinement tests get worse with every limit (above).
  Six validation dots at an extrapolated pitch make this a noise pick.
- Per-bin residual cleaning (3.5/2.5/2σ inside each 3×3 sweep bin, tried as a calibrator option, then removed):
  B val 1.65–1.67° (dy +86…+88), A 1.17–1.23°, LODO unchanged, cross-session unchanged. Not the cause.
- Oracle removal of high-error sweep frames: B val 1.77 / 2.01°, later still targets 4.0° (worse).

### Open
- The real problem is generalisation to a head pose / viewing position the still dots never covered (validation chin
  up +8–13°, refinement 13 cm further back). Candidates: ask the user to return to the start pose before the
  validation dots (or wait for the head to come back near it), and/or record validation before the sweeps; measure
  whether sweeps that include a held "chin up" pose fix the pitch shift. Over-turning guidance does not address it.

## Follow-up (2026-12-15): does the calibration hold at another posture (sitting back / lower / chin up)?

Tool: `sightline-bench session A.json B.json --posture B-plus-24.json [--geometry-only] [--skip-fit] [--no-sweep-check]`
(`Sources/sightline-bench/PostureExperiment.swift`): per-target pose/error table, geometry variants (applied to fit
and test data alike, errors judged as angles from the ORIGINAL eye position so a depth change cannot shrink the
error by moving the eye away), fit variants, upper bound (B + n later targets), posture-cluster protocol. Test set:
23 still refinement targets of `session-B-plus-24-refine-points.json` (+1 head-sweep target, reported apart), model
fitted on B's base dots only, no local correction. Lid angle: stored once per session header (A 114°, B 111°, later
file 111° copied from B), not per frame, so lid changes cannot be seen in the data.

### Confirmed
- The drift is pitch only: B model signed pitch error +0.01° at B's dots → −2.48° on the later targets (yaw −0.15 →
  −0.10). Uncalibrated −4.67° → −6.88°. Later targets fall in three posture clusters: 14 at z ≈ 730 mm / eye 42 mm
  below the camera, 4 at z ≈ 450 / y ≈ 35, 5 at z ≈ 780 / y ≈ 125 (B: z 566, y −8). Head pitch +6…+11° vs B.
- MPIIFaceGaze, per person (N = 100, weak prior): the gaze correction per degree of eye-to-camera direction
  (`GazeAngles(vector: -headPosition)`), pitch←pitch +0.31 +0.09 +0.24 +0.10 −0.15 +0.32 +0.09 +0.68 +0.26 0.00
  +0.39 +0.11 +0.41 +0.37 +0.20: mean +0.23, 13 of 15 > 0, even people +0.22 / odd +0.24, RMS about the mean 0.18;
  yaw←yaw mean −0.03. The network reports only ~77 % of the vertical gaze change caused by the eye moving relative
  to the camera. (`SIGHTLINE_BENCH_COEF=1 SIGHTLINE_OPT_cameraRayPriorSD=2.1 sightline-bench mpii …`.)
- A calibration cannot learn that term itself: it spans ~1–2° of the direction. Zero-mean prior (sd 0.52 °/°):
  coefficient +0.62 on B, −0.20 on A, −0.45 / −0.31 on B / A without sweeps (same user, same day).
- Adopted: `GazeFeatureSet.personalCameraRay` = `.personal` + eye-to-camera (pitch, yaw), prior mean (0.23, 0) °/°,
  sd own 0.18 / cross 0.17 (`CalibrationOptions.cameraRayPriorMean/SD`; the fit solves for the deviation from the
  mean). Old `.personal` models still decode and predict as before.

| fit on B base → 23 later targets | per target | per frame | dx, dy pt | later sweep target | A val | B val |
|---|---|---|---|---|---|---|
| before (`.personal`) | 2.78° | 3.01° | −5, +176 | 3.26° | 1.213° | 1.78° |
| shipped (`.personalCameraRay`) | 1.71° | 2.07° | −25, +12 | 1.44° | 1.242° | 1.471° |
| same, mean 0.23 sd 0.09 | 1.76° | 2.14° | −25, +55 | 1.89° | 1.25° | 1.53° |
| same, coefficient fixed 0.23 | 1.83° | 2.19° | −6, +76 | 2.11° | 1.28° | 1.55° |
| zero-mean prior sd 0.52 | 2.11° | 2.38° | −21, −99 | 0.60° | 1.14° | 1.26° |

  Shipped also: vision-only rotation A 1.20 → 1.258°, B 1.43°; held-out sweep frames A 4.00 → 4.04°, B 5.71 →
  5.57°. MPII (existing obs, `--splits 6`): uncal 7.08°; N 5 5.34 → 5.31, 9 5.00 → 4.93, 16 4.44 → 4.36, 30
  4.19 → 4.12, 60 3.93 → 3.84, 100 3.78 → 3.69 (the prior mean was estimated on these same 15 people). Simulator test
  `calibrationHoldsAtANewPosture` (network leaks 0.25 of the eye-to-camera pitch): 1.27° → 0.55° at a posture 65 mm
  lower and 130 mm further back, 0.66° unchanged at the calibration posture.
- Verified after the change: `./scripts/bench.sh --splits 6` uncalibrated 7.08°, 16 samples 4.35°, 100 samples
  3.69° (was 7.08 / 4.44 / 3.78); engine replay test 2.899° → 2.570°; SightlineCoreTests 32/32, SightlineEngineTests
  8/8 pass.

### Ruled out (with evidence; all fit on B base, tested on the 23 later targets, before = 2.78°)
- H1 structured head term: network angles taken relative to the head's facing direction 2.80° (A 1.28, B 1.65);
  same with free head terms off 2.76° (dx −31; A 1.47); relative to the eye-to-camera ray 4.11° (wrong direction).
- H2 depth scale (iris size): k 0.8 / 0.9 / 1.1 / 1.2 → 2.13 / 2.42 / 3.20 / 3.66°, A val 1.34 / 1.27 / 1.16 / 1.12.
  Only shrinking helps, at A's cost, and the B-model pitch error is largest at the CLOSE cluster (z 450: −4.2° vs
  −1.8° at z 730), not growing with distance. (Judged in degrees at the transformed depth, k 1.3 looked like
  A 0.85° / B 1.54°: a metric artefact, fixed in the tool.)
- H3 geometry: camera tilt ±3/±6° 2.74–2.88°; camera 15/30 mm lower 2.56 / 2.37° but B val 1.82 / 1.86; 15/30 mm
  higher 3.04 / 3.30°; screen plane ±30 mm 2.73 / 2.83°; focal length ×0.8 / 0.9 / 1.1 / 1.25 with view directions
  rotated accordingly 2.04 / 2.38 / 3.18 / 3.74° (×0.8 = a 75° FOV vs the 64.5° measured; A 1.38); x,y scale 0.8
  2.01° (A 1.32). Every geometric change that helps later costs A ≥ +0.05° and none is a plausible calibration error.
- H4 regularisation: head-term prior ×0.01 / 0.5 / 2 → 3.89 / 2.82 / 2.71°; openness ×0.01 / 3 → 3.02 / 2.80°;
  network-gain prior ×0.5 / 2 → 2.96 / 2.75°. Nothing near 15 %.
- A second-posture calibration block with the shipped model: posture-cluster protocol (B + one later cluster in
  the fit, the other clusters tested), shipped B-only → with the block: close 1.51 → 1.86°, far 2.36 → 2.74°,
  far+low 1.59 → 1.84° (dy −73…+79: the block pins the camera-ray coefficient and it overshoots at the third
  posture). With the coefficient fixed at 0.23 the block is neutral (1.55 → 1.56, 2.26 → 2.14, 1.91 → 1.86°).
  Random splits (B + n later targets from all clusters), shipped: n 2 / 4 / 6 / 12 → 1.78 / 1.75 / 1.64 / 1.45°.

### Upper bound (before the change, `.personal`)
- B + n later targets as fit dots, 8 random splits: n 2 / 4 / 6 / 12 → 2.23 / 1.93 / 1.70 / 1.52° (B-only on the
  same targets 2.72–2.80°), B val 1.51 / 1.39 / 1.37 / 1.25°. Posture clusters: close 2.45 → 1.62°, far 3.66 →
  2.27°, far+low 2.70 → 2.06°. The shipped term without any second-posture data (1.71°) matches n ≈ 6 later dots.

### Open
- One user, one later recording; the 0.23 mean comes from MPII (another camera, many people). A second user/session
  with deliberate posture changes would confirm the size of the term.
- Lid-angle changes are not recorded per frame; whether a lid change behaves like this posture change is unmeasured.
- Remaining later-target error 1.71° (B's own still validation 1.47°); the close cluster (z 450) keeps the largest
  residual. A free coefficient overfits second-posture data: if a second-posture block is ever added, fix or tighten
  the camera-ray prior for it.
