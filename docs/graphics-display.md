# Graphics display mode

This document describes the `graphicsDisplay` ("Grafikscreen") mode contract used by the iPad app, the desktop server, and the Krita plugin. It is intentionally protocol/contract focused so the server and iPad implementations can evolve independently on their branches.

## Overview

`graphicsTablet` (original mode) forwards Apple Pencil input to the computer and draws in Krita. The iPad is a blank input surface.

`graphicsDisplay` ("Grafikscreen") keeps the same input path and adds a live view of the computer canvas back to the iPad. The computer captures the Krita canvas region, encodes JPEG frames, and streams them to the iPad over the existing encrypted InkWand session. The iPad draws the frames under the stylus so the pen lands on the pixels Krita renders.

## Protocol

Protocol version: **3** (`inkWandProtocolVersion = 3`, `Packages/InkWandCore/Sources/InkWandCore/Protocol/ProtocolVersion.swift`).

The display types live in `Packages/InkWandCore/Sources/InkWandCore/Protocol/Display.swift` and are carried as `InkMessage` cases in `InkMessage.swift`.

### Messages

| Direction | `InkMessage` case | Payload | Purpose |
| --- | --- | --- | --- |
| iPad → computer | `.displayControl(DisplayControl)` | `action`, `maxWidth`, `maxHeight`, `framesPerSecond`, `quality` | Start, update, or stop the video feed. |
| computer → iPad | `.displayFrame(DisplayFrame)` | `sequence`, `width`, `height`, `capturedAt`, `jpeg` | One MJPEG-style frame (a single JPEG image). |
| computer → iPad | `.displayStatus(DisplayStatus)` | `streaming`, `sourceX/Y/Width/Height`, `message?` | Explains current feed state / why nothing arrives. |

`DeviceMode` selects the behavior:

- `graphicsTablet` (`"tablet"`, title `Grafiktablet`) — input only.
- `graphicsDisplay` (`"display"`, title `Grafikscreen`) — input + live canvas feed.

`TabletHello.mode` carries the selected mode. Older clients that do not send `mode` default to `graphicsTablet`.

### `DisplayControl`

```json
{"action":"start","maxWidth":1600,"maxHeight":1200,"framesPerSecond":15,"quality":0.55}
```

- `action`: `"start" | "update" | "stop"`.
- `maxWidth` / `maxHeight`: upper bounds for the streamed frame size in pixels.
- `framesPerSecond`: target capture rate (default 15).
- `quality`: JPEG quality in `0...1` (default 0.55).

`DisplayControl.stopControl` is `{action:"stop", maxWidth:0, maxHeight:0, framesPerSecond:0, quality:0}`.

### `DisplayFrame`

```json
{"sequence":42,"width":1600,"height":900,"capturedAt":773000000.123,"jpeg":"<base64 data>"}
```

- `sequence`: monotonic frame counter (`UInt64`).
- `width` / `height`: pixel size of the encoded frame.
- `capturedAt`: capture time as seconds since 2001-01-01 (Foundation reference date).
- `jpeg`: JPEG bytes (encoded as JSON data by Swift `Codable`).

### `DisplayStatus`

```json
{"streaming":true,"sourceX":0,"sourceY":0,"sourceWidth":1920,"sourceHeight":1080,"message":null}
```

Sent when the mode changes and whenever streaming starts or fails. The iPad should surface `message` when `streaming` is false so an empty/black display is explained.

## Capture architecture

1. iPad selects `Grafikscreen` and sends `.displayControl(action:start, ...)`.
2. Server resolves the Krita canvas region. The Krita plugin can report canvas geometry over the local bridge socket (`127.0.0.1:24819` by default) with a one-line JSON request:
   ```json
   {"action":"canvasGeometry"}
   ```
   Expected one-line JSON response:
   ```json
   {"x":0,"y":0,"width":1920,"height":1080}
   ```
   All four fields are integers (screen/canvas region coordinates; `width`/`height` > 0).
3. Server captures that region repeatedly:
   - Linux/Wayland/Hyprland: `grim -g "x,y wxh" -t jpeg -q <quality> -`; Linux/X11 fallback: `ffmpeg -f x11grab` at the region offset.
   - macOS: `screencapture -x -t jpg -R x,y,w,h <file>` (native tool; Screen Recording permission applies), transcoded by `ffmpeg` when a scaled frame is wanted; `ffmpeg -f avfoundation -i "1:none"` + crop as fallback.
   - Windows: `ffmpeg -f gdigrab -video_size wxh -offset_x x -offset_y y -i desktop`; PowerShell/GDI one-shot screenshot as fallback when `ffmpeg` is missing.
   - Captures run in a small pool (see [Transport profiles](#transport-profiles)) because a single in-flight capture waits for the compositor and tops out near 30 fps on a 60 Hz output.
4. Server sends each encoded frame as `.displayFrame` over the existing encrypted JSON-line session (same secure channel as input messages).
5. On stop/mode change, server sends `.displayControl` handling result / `.displayStatus(streaming:false, ...)` and stops capture.

The capture loop is MJPEG (independent JPEG frames). There is no inter-frame codec, no hardware decode requirement, and no separate media socket.

### Transport profiles

`DisplayControl` is a wish, not a command: the server clamps it to what the current transport can carry (`Apps/Server/Sources/InkWandServer/Display/DisplayProfile.swift`). The defaults below were measured on a 1920x1080 Hyprland output.

| Transport | Max frame | Target fps | Quality | Concurrent captures |
| --- | --- | --- | --- | --- |
| USB | 1600x1200 | 45 | 0.50 | 4 |
| Wi-Fi (default) | 1600x1200 | 30 | 0.60 | 2 |

- Capture cost is dominated by the compositor's frame cadence: one `grim` call takes 16–33 ms of wall clock, so a single capture cannot reach 60 fps. Parallel captures sustain the rate (3 in parallel already reached ~60 fps at roughly 0.6 core of CPU; USB runs 4 for headroom).
- Frames are handed off in **completion order**, not capture-start order: the newest finished frame replaces a still-waiting one, a pacer emits at the target rate, and a freed capture slot is refilled immediately. Sending in start order lost about a quarter of the frames, because a slow capture lane delayed every newer frame behind it.
- Scaled sizes only cost extra: 1280x720 (factor 0.6667) measured 83 ms per capture against 17–33 ms at 1600x900 (factor 0.8333), because `grim` re-samples off the compositor's frame boundaries. Prefer native or near-native sizes.
- Frame bytes at 1920x1080: q50 ≈ 230 KB, q60 ≈ 258 KB. At 1600x900: q50 ≈ 108 KB, q60 ≈ 120 KB.
- A safety net lowers quality by 0.10, then the frame rate by 5 fps, when the **delivered** rate (frames the socket writer actually wrote) stays below 60% of the target for two consecutive 2-second windows — or immediately when over 15% of emitted frames are dropped in the writer queue. It never raises them again within a session.

Video frames are the only droppable traffic on the session: `TabletClient.enqueueDisplayFrame` keeps just the newest pending frame and writes it from a dedicated writer, so a slow socket discards old video instead of delaying stylus input behind a video backlog.

## Coordinate mapping

- The streamed frame represents the **captured screen region** (the whole monitor when the Krita window covers it), not a separate canvas rendering.
- The iPad maps the pen from `0...1` across the video rectangle and the server maps that onto the captured region (`TabletMapper`), so the two rectangles must be identical: `SurfaceGeometry.contentRect` is the single source of the rectangle, used by both `PencilSurfaceView.activeArea` and the video view in `ContentView`.
- The rectangle's aspect ratio is always `SurfaceGeometry.defaultAspectRatio` (16:9), in both modes. The video stretches to fill it (`.scaleToFill`) — the Grafikscreen deliberately behaves like the tablet rectangle with a picture stretched into it, instead of letterboxing — so pen and pixels share the rectangle by construction.
- `DisplayStatus.sourceX/Y/Width/Height` report the captured source region in screen coordinates for diagnostics.
- In `graphicsDisplay` the iPad draws **no local trail**: the streamed frame is the feedback, and a local stroke would appear as a second, offset line. Switching back to `graphicsTablet` ends any open trail and restores the local one.

## Environment requirements

- Linux/Wayland/Hyprland capture path: `hyprctl` (to locate Krita window) and `grim` (to capture JPEG frames).
- Linux/X11 capture path: `ffmpeg` (`x11grab`) when `grim` is missing.
- macOS capture path: the built-in `screencapture` tool (Screen Recording permission for the server app/terminal required); `ffmpeg` for downscaling/quality, AVFoundation capture as fallback. Region = main display (`CGDisplayBounds`).
- Windows capture path: `ffmpeg` (`gdigrab`) or the PowerShell/GDI fallback. Region = primary display (`GetSystemMetrics`).
- Krita plugin installed and enabled (`Apps/KritaPlugin/install.sh`), listening on `127.0.0.1:24819` (or `INKWAND_KRITA_BRIDGE_PORT`).
- Use `Apps/Server/scripts/display-check.sh` to verify capture prerequisites and print a ready-to-use `grim` geometry.

## Failure modes and log lines

Look for these signals when diagnosing graphics-display mode:

| Symptom | Where to look | What to look for |
| --- | --- | --- |
| Grafikscreen stays black | iPad UI status | `DisplayStatus.streaming == false` with a `message` explaining the failure (e.g. capture source not found). |
| Krita window not found | `display-check.sh` / server logs | `Krita window: not found via hyprctl`; server status message indicating canvas/window geometry unavailable. |
| `grim` missing or failing | `display-check.sh` | `ERROR: neither 'grim' nor 'ffmpeg' is installed` or `Capture: FAILED (...)` with stderr. Run `grim -g "x,y wxh" -t jpeg -q 80 /tmp/test.jpg` manually. |
| Krita plugin not reachable | `~/.local/state/inkwand/krita-bridge.log` | Missing `listening on 127.0.0.1:24819` after Krita restart; server falls back / reports geometry unavailable. |
| Bridge geometry request/response mismatch | Krita bridge log / server logs | Bad/unknown action lines in bridge log; malformed JSON errors. Geometry response must be one JSON line with integer `x,y,width,height`. |
| Choppy stream | server/iPad logs, network | Check the `display frame stats` line (`sent`, `delivered`, `replaced`, `socketDropped`): if `delivered` lags `sent` far behind, the socket writer is the bottleneck — over USB that is the iproxy/usbmuxd tunnel (~5 MB/s measured), which can make a 60 fps target *choppier* than Wi-Fi's plain 30. The streamer adapts quality, then frame rate, against the delivered rate; the profile values are only the starting point. Wi-Fi clamps to 1600x1200 @ 30 fps q0.60; USB starts at 1600x1200 @ 45 fps q0.50. |
| Stylus offset from the pixels | iPad layout | Video and pen area must both use `SurfaceGeometry.contentRect` at `SurfaceGeometry.defaultAspectRatio` (16:9), with the video stretched to fill. Any divergence between the two rectangles shifts the stroke. |
| Shadow stroke under the pen | iPad, `graphicsDisplay` | A local trail is still drawn; `PencilSurfaceView` must skip `updateTrail` while `isDisplayMode`. |
| Mode resets after restart | iPad local state | Persistence key is `inkwand.deviceMode`; missing/failed restore falls back to `graphicsTablet`. |
| Protocol mismatch | server logs | `protocolVersion` incompatibility (server expects version 3). Old clients that omit `TabletHello.mode` are treated as `graphicsTablet`. |

## Limitations

- MJPEG over the existing encrypted JSON-line session: simple and robust, but not bandwidth-efficient.
- Latency depends on capture time, encode size, Wi-Fi/USB throughput, and iPad decode/draw.
- No hardware video decoding/encoding pipeline; frames are independent JPEGs.
- Capture paths: Linux/Wayland (Hyprland + `grim`, `x11grab` fallback), macOS (`screencapture` + AVFoundation fallback), Windows (`gdigrab` + PowerShell/GDI fallback). On macOS/Windows the mirrored region is the primary display; only the Hyprland path mirrors the monitor showing the Krita window. Windows pen input is `SendInput` mouse emulation, so pressure/tilt/eraser are not exposed to Windows apps (the Krita plugin still receives PEN/ERASE); macOS posts real tablet events including pressure, tilt and eraser.
- The feature is only active while the iPad is in `Grafikscreen` mode and the server is receiving `DisplayControl` start/update requests.

## Localisation

Every user-visible iPad string is written as `L("English source text")` (`Apps/iPad/InkWand/App/Localization.swift`). The tables under `Apps/iPad/InkWand/Resources/<lang>.lproj/Localizable.strings` are **generated**, never edited:

```bash
python3 Tools/localize.py scan                  # list keys found in the sources
python3 Tools/localize.py sync --languages de   # translate missing keys, rewrite tables
python3 Tools/localize.py check --languages de  # non-zero exit if anything is missing
```

`sync` calls a public translation API (Google's translate endpoint, MyMemory as fallback) and caches results in `Tools/.localization-cache.json`, so a repeat run costs no requests. Format placeholders (`%@`) are masked before the request and restored after; if a provider loses one, the source text is kept and reported instead of writing a broken format string. A new language also has to be declared in `CFBundleLocalizations` in `Apps/iPad/xtool-Info.plist` — the script warns when it is missing.

