# Fixture sources

Each `<name>.jpg` is prepared by `tools/reference.py` (crop/resize only) and `<name>.json` is the reference output
computed from it (MediaPipe landmarks and the ptgaze gaze pipeline; see `tools/HANDOFF.md`). The JSON files hold
numbers derived from the image and carry the image's licence.

| Fixture | Source | Licence | Redistribution |
|---|---|---|---|
| `woman.jpg` | 640×480 crop of `assets/inputs/image00.jpg` in hysts/pytorch_mpiigaze_demo, which credits https://www.pexels.com/photo/photography-of-a-beautiful-woman-smiling-1024311/ | Pexels licence (free to use and modify, attribution not required; no selling unaltered copies, no redistribution on stock-photo platforms, people must not be shown in a bad light) | Allowed |
| `man.jpg` | 640×480 crop of `assets/inputs/image01.jpg` in hysts/pytorch_mpiigaze_demo, which credits https://www.pexels.com/photo/laughing-man-wearing-gray-v-neck-t-shirt-936119/ | Pexels licence (as above) | Allowed |
| `mpii_p00.jpg` | MPIIFaceGaze, participant p00, `day01/0005.jpg` (face-masked frame), from https://datasets.d2.mpi-inf.mpg.de/MPIIGaze/MPIIFaceGaze.zip (fetched by `tools/bench/fetch_mpiifacegaze.py`) | CC BY-NC-SA 4.0 (Zhang, Sugano, Fritz, Bulling, "It's Written All Over Your Face: Full-Face Appearance-Based Gaze Estimation", CVPRW 2017) | **Restricted**: non-commercial only, with attribution, and only under the same licence |
| `mpii_p05.jpg` | MPIIFaceGaze, participant p05, `day08/0203.jpg` | CC BY-NC-SA 4.0 (as above) | **Restricted** (as above) |
| `mpii_p10.jpg` | MPIIFaceGaze, participant p10, `day06/0040.jpg` | CC BY-NC-SA 4.0 (as above) | **Restricted** (as above) |

The three `mpii_*` fixtures (and their JSON) are not covered by the project's own licence: they remain
CC BY-NC-SA 4.0 and may not be used commercially. The same restriction already applies to the gaze model's weights
(trained on ETH-XGaze, CC BY-NC-SA 4.0; see `Models/SOURCES.md`). If the project ever needs to be usable
commercially, replace them with frames you have rights to and regenerate the JSON with `tools/reference.py`.
