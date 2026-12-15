# Sightline gaze stream

Sightline serves gaze over a WebSocket on the loopback interface only: `ws://127.0.0.1:7878`
(port configurable). Every message is one JSON text frame.

- On connect: `{"type":"hello","version":1,"screen":{"widthPoints":..,"heightPoints":..,"widthMM":..,"heightMM":..}}`.
  The same message is sent again whenever the built-in display changes mode (resolution); use the latest one.
- At most 32 clients at a time: further connections are refused (HTTP error during the handshake, or a close frame
  with code 1013 "try again later").
- About 30 times a second while tracking:
  `{"type":"gaze","t":<seconds>,"status":"tracking","x":..,"y":..,"xNorm":0..1,"yNorm":0..1,"rawX":..,"rawY":..,"confidence":0..1,"fixation":true,"fixationDuration":<s>,"onScreen":true,"head":{"yaw":..,"pitch":..,"roll":..,"distanceMM":..},"lidAngle":..}`
  (`head` and `lidAngle` are omitted when unavailable).
- Without gaze (about 5 times a second): `{"type":"gaze","t":..,"status":"searching"}` (also `eyesClosed`, `stopped`, ...).
- `x`, `y`, `rawX`, `rawY` are points on the built-in display, origin top-left; `rawX/rawY` are unsmoothed.

To try `web-demo.html`, serve this folder from your Mac. Opening the file directly does not work: the stream refuses pages that have no web address, on purpose, so that a stray file cannot read your gaze.

```sh
cd examples
python3 -m http.server --bind 127.0.0.1 8000
```

Then open http://localhost:8000/web-demo.html in a browser while Sightline is open and "Data stream for other apps" is switched on. If you changed the port in Sightline, change it in `web-demo.html` too.

```python
# pip install websockets
import asyncio, json, websockets

async def main():
    async with websockets.connect("ws://127.0.0.1:7878") as ws:
        async for text in ws:
            m = json.loads(text)
            if m["type"] == "gaze" and m["status"] == "tracking":
                print(f'{m["x"]:.0f}, {m["y"]:.0f}  fixation={m["fixation"]}')

asyncio.run(main())
