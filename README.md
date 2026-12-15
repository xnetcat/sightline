# Sightline

Eye tracking for a MacBook with no extra hardware. Sightline works out where on the screen you are looking from the built-in camera, and uses two more sensors the Mac already has access to: the lid angle sensor and, optionally, AirPods head motion.

Everything runs on the Mac. Video is processed in memory and nothing is sent anywhere. No images are saved unless you turn on the optional "Keep calibration photos" setting (see [Features](#features)).

![The Sightline window while tracking](docs/screenshots/dashboard.png)

*Screenshots are rendered in demo mode (`Sightline --mock`), which simulates a face, so they show no real person. [Full window](docs/screenshots/dashboard-full.png).*

## What to expect

A webcam tracker is not a Tobii. A Tobii bar uses infrared illumination and reaches about 0.5°; a webcam sees a 25-pixel iris in visible light. Sightline is measured, not guessed:

| Condition (15 people, public laptop-webcam photos, 720p) | Error | On screen |
|---|---|---|
| No calibration | 7.1° | 63 mm |
| Calibrated with 9 looks | 4.9° | 44 mm |
| Calibrated with 16 looks | 4.4° | 39 mm |
| Calibrated with 30 looks | 4.1° | 37 mm |
| Calibrated with 100 looks | 3.7° | 33 mm |

Those photos span many days, rooms and lighting conditions per person, with one photo per look and 2012-era cameras. A single sitting on a 1080p MacBook camera, where each calibration dot gets about 20 frames, does better: replaying one benchmark participant through the whole engine that way gives 2.6° (24 mm).

Live results so far come from one person on one MacBook Pro 14" (M4), so read them as an example, not a guarantee:

| Live session (held-out check dots) | Error |
|---|---|
| Calibration A | 1.2° |
| Calibration B | 1.5° |
| Calibration B, 23 spots looked at later after sitting 13 cm further back | 1.7° |

Expect about 1.5–3° in good light: enough to tell which window, paragraph or button region you are looking at, not which word. The app measures your own accuracy at the end of every calibration and shows it.

Reproduce the table: `make bench` (see [Benchmark](#benchmark)).

## Install and run

Requirements: an Apple silicon MacBook, macOS 14 or later.

**Download:** get `Sightline-<version>-arm64.dmg` from the GitHub Releases page, check it against the `.sha256` file next to it (`shasum -a 256 -c Sightline-<version>-arm64.dmg.sha256`), open it and drag Sightline to Applications. Notarized releases open normally; a release marked "not notarized" says in its notes how to open it.

**Build from source** (Command Line Tools, `xcode-select --install`, are enough; full Xcode also works):

```sh
make deps     # downloads ONNX Runtime into Vendor/ (the models are already in Models/)
make app      # builds dist/Sightline.app (version from VERSION)
make run      # builds and opens it
make install  # copies it to /Applications
make test     # runs the test suite
```

A source build is signed ad hoc, so macOS asks for camera permission again after each rebuild. Signed, notarized builds and DMGs: see [docs/RELEASING.md](docs/RELEASING.md).

Upgrading from a build before 0.1.0: the bundle identifier changed from `dev.sightline.app` to `io.github.xnetcat.sightline`. Your calibration and sessions (in `~/Library/Application Support/Sightline/`) and logs are found as before, and app settings are copied over on first launch, but macOS asks again for camera and AirPods motion access because privacy permissions are tied to the identifier.

First run:

1. **Allow the camera.**
2. **Measure your camera** (optional, 20 seconds). macOS does not tell apps the camera's field of view, which Sightline needs to judge distance. Hold your head still and tilt the screen back and forth; the lid angle sensor and the way your face moves in the image pin it down. Do this before calibrating, because a changed value resets the calibration.
3. **Calibrate** (about two minutes). Follow 13 dots with your eyes, then 6 check dots that are held out to measure accuracy, then 3 dots where you keep looking at the dot while turning your head left, right, up and down and holding each turn for a moment (this teaches the tracker to separate head movement from eye movement). The last step shows where Sightline thinks you are looking next to where you are asked to look; fix any spot that is off until the two match, then press Done.

![The last calibration step: the dot you look at and where Sightline thinks you look](docs/screenshots/refine.png)

![Calibration results](docs/screenshots/results.png)

Tips: face a window or lamp, sit 45–70 cm away, avoid strong reflections on glasses, and turn off Center Stage (Sightline does this itself) and Portrait mode.

## Features

- **Gaze overlay**: a ring or a spotlight that follows your gaze over any app. Click-through.
- **Cursor control**: jump the pointer to where you look with ⌃⌥Space, or let the pointer jump to your gaze when you start moving the mouse and finish the movement by hand.
- **Data stream**: a WebSocket on `ws://127.0.0.1:7878` that sends one JSON message per frame (gaze point, fixation state, head pose, lid angle). By default only native apps and pages served from this Mac (`http://localhost`) may connect; a page opened straight from a file is refused. There is an "any website" option if you need it. Clients cannot send commands, at most 32 can be connected, and a new `hello` message is sent when the display mode changes. See [examples/](examples/README.md).
- **Recording**: record a session and export a heatmap (PNG), raw samples (CSV and JSON) and fixations (JSON).
- **Learn from clicks**: when you click, you were almost certainly looking at the click point; Sightline uses that to correct slow drift.
- **Check accuracy**: re-measure accuracy with 6 dots without recalibrating.
- **Refine calibration**: reopen the last calibration step at any time and fix spots that have drifted.
- **AirPods status**: settings show whether head motion from your AirPods is arriving and being used, and say so when the AirPods have switched to another device.
- **Keep calibration photos** (off by default): saves the small face image the gaze network saw for each calibration frame, on this Mac only (about 50 MB per calibration, newest 3 kept), so that two gaze networks can be compared on the same frames.
- **Self-test**: runs the real camera for ten seconds and reports whether tracking works on this Mac (see [Self-test](#self-test)).

## How it works

```
camera frame (1080p, 30 fps)
  → face mesh with iris (MediaPipe face landmarker, 478 points)
  → head pose (rigid fit of a canonical face) and metric eye position (iris diameter = 11.7 mm)
  → gaze direction from an appearance network (ETH-XGaze ResNet-18) on a pose-normalised face crop
  → AirPods gyro fused into the head rotation (optional)
  → personal model: corrects the network's gaze angles using iris offsets, head rotation, eyelid opening
  → ray from the eyes to the screen plane (the camera sits in the display, so the geometry is known)
  → drift correction from clicks → saccade-aware smoothing → gaze point
```

The personal model works in angle space and the last step is geometry, so moving your head closer or sideways is handled by projection rather than learned. With little or poor calibration data it shrinks back toward the uncalibrated network, and a session whose data does not match the dots is not applied (its measurements are still kept in `sessions/` for diagnosis).

One correction is built in from data rather than learned per person: the gaze network under-reports vertical gaze change when the eyes move relative to the camera (sitting lower or further back, or tilting the lid) by about a quarter. The personal model starts from that population value, which is what keeps a calibration usable after you change posture.

### What each sensor contributes

- **Camera**: everything essential. Tracking works with the camera alone.
- **Lid angle sensor** (reads whole degrees, no permission needed):
  - measures the camera's field of view once per Mac (the lid sweep);
  - when the screen is tilted, the camera turns with it: head-pose fusion briefly trusts the camera more, and drift correction adapts faster for two minutes;
  - warns when the angle differs from the one you calibrated at.
- **AirPods** (Pro, Max, 3rd generation or later, with head tracking): the gyro is fused with the camera's head rotation. The mounting orientation and Bluetooth lag are estimated automatically from a few seconds of natural head movement. In simulation this cuts head-rotation noise about 3.6×. With real AirPods Pro the motion arrives at 50 Hz and lines up with the camera within a few seconds; how much it improves accuracy on real sessions has not been measured (on the one session compared, camera-only and fused head rotation gave 1.42° and 1.46°). It also tells calibration when your head is actually still. AirPods that have switched to your iPhone send no motion to the Mac; Sightline says so in settings.

The Mac's own accelerometer and gyro exist but need root access, so Sightline does not use them.

## Project layout

| Path | What it is |
|---|---|
| `Sources/SightlineTypes` | Coordinate conventions and shared types. Read `Types.swift` first. |
| `Sources/SightlineVision` | Camera frame → `FaceObservation`: face mesh, head pose, gaze network (ONNX Runtime, CPU, about 10–13 ms per frame at 1080p on an M4). |
| `Sources/SightlineCore` | Calibration, filtering, AirPods fusion, lid-sweep solver, click-based drift correction. Pure math. |
| `Sources/SightlineSensors` | Camera capture, lid angle sensor, AirPods motion. |
| `Sources/SightlineEngine` | Ties the above together; calibration data collection; profile storage. |
| `Sources/SightlineKit` | The engine interface the UI uses, plus a mock engine (`Sightline --mock`). |
| `Sources/SightlineUI` | Design system and the full-screen calibration flow. |
| `Sources/SightlineIntegrations` | Cursor control, WebSocket stream, recording, click learning. |
| `Sources/Sightline` | The app: main window, menu bar item, overlay. |
| `Models/` | ONNX models; `SOURCES.md` lists origins, licences and checksums. `tools/export_models.py` regenerates them. |

Your calibration is stored in `~/Library/Application Support/Sightline/profile.json`. A diagnostics log is written to `~/Library/Logs/Sightline/engine.log`. If the profile ever cannot be read, Sightline does not overwrite it: it moves it aside as `profile.corrupt-<time>.json` (or, if it cannot be moved, saves to `profile.recovered.json` next to it) and says so in the window.

## Self-test

```sh
open -n -W --stdout out.txt --stderr err.txt /Applications/Sightline.app --args --selftest 10 --out report.json
```

This starts the real engine and the camera for the given number of seconds, then writes a short report and exits: app version, camera permission, camera format, frames received, average frame rate, time per frame, how often a face and a gaze estimate were found, whether a calibration is loaded, the lid angle, the built-in display, the AirPods state, and any problems seen. No images are kept, nothing is sent anywhere, and your calibration and settings are not changed.

Exit code 0 means frames arrived at 20 per second or more; 2 means camera access was not granted; 3 means the camera is not available; 4 means the engine could not be created; 1 means anything else. macOS only grants camera access to a program launched as an app, so start it with `open` as shown; running the binary directly from a terminal does not work.

## Tests

```sh
make test
```

- Core math against a simulated user (calibration, filters, fusion, lid-sweep solver).
- Vision against reference outputs from MediaPipe and the original gaze-network code (landmarks within 0.4 px in the median, iris points within 0.7 px, gaze within 0.2°).
- An end-to-end engine test that replays benchmark photos as camera frames (needs `BenchData/`).
- Integrations (stream protocol, cursor decision logic, recording, heatmap).

## Benchmark

`BenchData/MPIIFaceGaze` is a 3,000-photo subset of the MPIIFaceGaze dataset (15 people, laptop webcams, on-screen ground truth). Fetch it with `tools/bench/fetch_mpiifacegaze.py`, then:

```sh
make bench
```

For each person, N random photos calibrate and the rest test; error is the angle at the true eye position between the true target and the predicted screen point. Calibration settings were chosen on half of the people and confirmed on the other half.


### Replaying your own sessions

Every calibration, accuracy check and refinement saves its per-frame measurements (numbers only) to `~/Library/Application Support/Sightline/sessions/` (newest 20 kept; with "Keep calibration photos" on, the face crops of the newest 3 calibrations are stored in `.patches` folders next to them), and every field-of-view measurement saves its samples to `~/Library/Logs/Sightline/lid-sweep-*.csv`. Both can be re-run offline:

```
.build/release/sightline-bench session ~/Library/Application\ Support/Sightline/sessions/calibration-*.json
.build/release/sightline-bench sweep ~/Library/Logs/Sightline/lid-sweep-<date>.csv
```

`session` prints the error per validation dot, leave-one-dot-out error per feature set, and the fit with camera-only versus AirPods-fused head rotation. With several files it also fits on each and tests on the others.

## Limitations

- Accuracy is region-level (see the table). Glasses with reflections, dim light and strong side light make it worse.
- 30 fps camera: fast eye movements are reported one or two frames late, and small movements (under about 3°) are smoothed rather than followed.
- Only the built-in display is tracked, because only its position relative to the camera is known.
- One face at a time (the largest one when tracking starts).
- Only the built-in camera is used; an external webcam or iPhone camera sits somewhere else, so the geometry would be wrong.
- Posture changes are handled better than before but not fully: expect the error to grow by a few tenths of a degree when you sit back or slouch, and re-run "Check accuracy" or "Refine calibration" when it feels off. Changing the lid angle after calibrating has not been measured yet.
- Apple silicon only (the bundled ONNX Runtime build is arm64).

## Licence

Sightline's own code is under the MIT licence; see [LICENSE](LICENSE).

**The bundled gaze network is for non-commercial use only.** Its weights were trained on the ETH-XGaze dataset (CC BY-NC-SA 4.0), and three test photos come from MPIIFaceGaze under the same terms. Replace the gaze network and those fixtures before any commercial use. [NOTICE.md](NOTICE.md) lists every third-party part and its licence.
