# VectoSlate

Use an iPad with Apple Pencil as a native graphics tablet on Linux and macOS, or as a pen/mouse input device on Windows. The iPad app is published as **VectoSlate**; the protocol, packages and server binary keep the `InkWand` name.

**Status:** actively developed fork of [LorenzoFerri/InkWand](https://github.com/LorenzoFerri/InkWand), published as `cage-99/VectoSlate`. This fork keeps the original iPad + desktop-server design and adds Linux-focused build/runtime fixes, a Krita plugin bridge for the iPad control deck, layout-aware pad bindings, pairing hardening, and a Windows server backend.

## Features

- **Apple Pencil input** with pressure and tilt (altitude/azimuth mapped to tablet tilt).
- **Pen and eraser tools** (`PencilTool.pen` / `PencilTool.eraser`): with the Krita plugin the PEN/ERASE buttons set Krita's eraser mode directly; without it they switch the virtual pen/eraser tool tip (`BTN_TOOL_RUBBER`).
- **Touch input** forwarded as a separate virtual touch surface (multitouch frames).
- **Pad actions** from the iPad control deck: undo, redo, brush smaller/larger, opacity lower/higher, and pan (hold/release). Every deck button reacts over its whole surface, not just the icon.
- **Krita plugin bridge**: pad actions are delivered to Krita as native Krita actions over loopback (`127.0.0.1:24819`), independent of keyboard layout and shortcuts; virtual key strokes remain the fallback (`Apps/KritaPlugin/`).
- **Encrypted pairing & trusted devices**: 6-digit one-time pairing code or on-server approval for an incoming request, X25519 + HKDF-SHA256 + AES-256-GCM secure channel (`SecureChannel`), HMAC-based auth proof, and a persistent trusted-peer store.
- **Wi-Fi and USB transports**: Wi-Fi discovery/connection (Bonjour/mDNS service `_inkwand._tcp` + UDP discovery) and USB via `iproxy`/usbmuxd tunnel (best-effort local tunnel on `port + 1`).
- **Server UI**: desktop settings window + tray/status item (SwiftCrossUI; GTK backend on Linux, AppKit backend on macOS, optional WinUI window on Windows) showing status, pending pairing requests, trusted iPads, and virtual-device info.
- **Windows server**: Winsock transport, UDP discovery, USB via `iproxy.exe`, headless by default with an optional WinUI settings window (`--ui`). Input is emulated with `SendInput` mouse events, so pressure, tilt and the native eraser tip are not available there; PEN/ERASE still work through the Krita plugin.
- **Linux and Windows autostart**: optional “Launch at login” entry (a user autostart desktop file on Linux, a Startup `.cmd` on Windows).

Only features present in this checkout are listed above.

## Architecture

| Path | What it is |
| --- | --- |
| `Apps/iPad/` | SwiftUI iPad app (Xcode project). Captures Apple Pencil/touch input and sends InkWand protocol messages. |
| `Apps/Server/` | Desktop server app (`InkWandServer`, SwiftCrossUI). Receives messages, authenticates peers, and injects input events (uinput on Linux, CoreGraphics on macOS, `SendInput` on Windows). |
| `Packages/InkWandCore/` | Shared Swift package: protocol/messages, discovery constants, pairing/secure channel, input mapping, pad bindings, paths, and tests (`InkWandCoreTests`). |

**Message flow (high level):**

1. iPad discovers a server over Wi-Fi (Bonjour `_inkwand._tcp` and/or UDP discovery request `INKWAND_DISCOVER_V1` / response `INKWAND_SERVER_V2`) or connects over USB.
2. iPad and server perform pairing/auth (`authRequest`/`authResponse` or `pairingRequest`/`pairingResponse`), then establish an encrypted session (`encrypted` `InkMessage` envelopes).
3. iPad sends a `hello` (`TabletHello`, includes `protocolVersion`) and then input messages (`sample`, `tool`, `pad`, `touchFrame`, `cancel`).
4. The server maps samples to virtual input devices and emits events.

**Protocol version:** `inkWandProtocolVersion = 3` (`Packages/InkWandCore/Sources/InkWandCore/Protocol/ProtocolVersion.swift`). The server rejects incompatible hello versions. Version 3 adds `graphicsDisplay` (Grafikscreen) messages (`displayControl`/`displayFrame`/`displayStatus`) and `TabletHello.mode` (older clients omit `mode` and mean `graphicsTablet`).

## Requirements

### Linux (server)

- Linux with `/dev/uinput` available and permission to open it.
- `uinput` kernel module loaded.
- Swift toolchain compatible with `swift-tools-version: 6.0` (Swift 6.x). The server package declares `.macOS(.v15)` for macOS; Linux builds use the same SwiftPM manifest.
- GTK 3 development/runtime libraries for the SwiftCrossUI GTK backend (`GtkBackend` dependency in `Apps/Server/Package.swift`).
- For USB mode: `iproxy` (from libimobiledevice/usbmuxd tooling) and a working usbmuxd setup.
- For Wi-Fi discovery publishing on Linux: `avahi-publish-service`.
- Krita with Python plugin support (Krita 5 or 6) for the pad bridge; see [Using with Krita](#using-with-krita).

Example packages on Arch-like systems (names may vary by distro):

```bash
sudo pacman -S swift gtk3 libimobiledevice usbmuxd avahi
sudo modprobe uinput
```

### iPad app

- An iPad that supports Apple Pencil.
- Xcode (the project is `Apps/iPad/InkWand.xcodeproj`; iPad deployment target is iOS/iPadOS 17.0 as configured in the project).
- Apple Developer signing for local install/sideloading (there is no App Store build in this repo). Open the project in Xcode and set your signing team.

### macOS (server, supported by code)

- macOS 15+ (package platform). The server uses the AppKit backend and CoreGraphics input posting; macOS will prompt for input-related permissions on first use.

### Windows (server)

- Windows 10/11 with a Swift 6 toolchain (the manifest is shared with Linux/macOS).
- The server runs **headless** by default. `--ui` opens the WinUI settings window; that window requires the Windows App Runtime 1.5 (DDLM) and is otherwise unavailable.
- Input is emulated with `SendInput` mouse events: the pen moves the cursor and presses the left mouse button. Pressure, tilt and the native eraser tip are not exposed — PEN/ERASE still work through the Krita plugin (see [Using with Krita](#using-with-krita)).
- For USB mode: `iproxy.exe` (libimobiledevice) on `PATH`.
- Discovery uses the UDP responder only; the server does not register a Bonjour/mDNS service on Windows. Make sure UDP port `24817` reaches the server.
- Graphics display (Grafikscreen) capture uses `ffmpeg`'s `gdigrab` device (PowerShell/GDI fallback when `ffmpeg` is missing). The mirrored region is the primary display, asked from Windows itself.

## Build

### Server

```bash
swift build --package-path Apps/Server -c release --product InkWandServer
```

The release binary is produced by SwiftPM under:

```text
Apps/Server/.build/release/InkWandServer
```

Run it during development with:

```bash
Apps/Server/.build/release/InkWandServer
```

For a Swift Bundler run/bundle (metadata in `Apps/Server/Bundler.toml`):

```bash
cd Apps/Server
swift bundler run InkWandServer
# or: swift bundler bundle InkWandServer
```

### Windows server

The same package builds on Windows with the Swift 6 toolchain:

```powershell
swift build --package-path Apps\Server -c release --product InkWandServer
```

The server starts headless. Add `--ui` to try the WinUI settings window (needs the Windows App Runtime 1.5). A debug build writes `InkWandServer.exe` under `Apps\Server\.build\debug\`; the ignored `InkWandServer-Windows-Debug/` folder is only for local bundles.

### Shared package tests

```bash
swift test --package-path Packages/InkWandCore
```

### iPad app

1. Open `Apps/iPad/InkWand.xcodeproj` in Xcode.
2. Select your signing team.
3. Build and run/install on a connected iPad.

The iPad app declares Bonjour service `_inkwand._tcp` and local-network usage in `Apps/iPad/InkWand/Info.plist`.

## Linux permissions (`/dev/uinput`)

The Linux server creates virtual input devices through `/dev/uinput`. If access is denied, the server reports a uinput permission error.

Load the module:

```bash
sudo modprobe uinput
```

For a quick local check you can run the server with appropriate permissions, but the safer persistent setup is a udev rule / group-based access matching your distro policy. A common pattern is to grant the `input` (or a dedicated) group access to uinput and add your user to that group:

```bash
sudo usermod -aG input $USER
```

You may need a distro-specific udev rule that gives the chosen group write access to `/dev/uinput`, then log out/in (or reload udev rules) before retrying. Verify with:

```bash
ls -l /dev/uinput
```

## Pairing & first connection

1. Start `InkWandServer` on the desktop. The server listens for Wi-Fi on TCP/UDP port `24817` (default), publishes `_inkwand._tcp` for local discovery, and starts USB tunnel handling best-effort.
2. Open InkWand on the iPad. The iPad can discover servers over local network (Bonjour/UDP discovery) and also supports USB mode.
3. Select the target server in the iPad connection UI.
4. Pair/trust:
   - **Code pairing:** start pairing on the server and enter the 6-digit code on the iPad.
   - **Approval pairing:** send a pairing request from the iPad; the server shows a pending request (settings window / tray) and you accept or reject it.
5. After pairing, the server stores a trusted peer record and future connections authenticate with the stored trust token. The server rejects input until the iPad is authenticated.

Trusted peers are stored locally by the server at:

- Linux: `~/.local/share/inkwand/trusted-peers.json` (or `$XDG_DATA_HOME/inkwand/trusted-peers.json`)
- macOS: `~/Library/Application Support/InkWand/trusted-peers.json`
- Windows: `%LOCALAPPDATA%\InkWand\trusted-peers.json`

(See `ProductPaths.default` in `Packages/InkWandCore/Sources/InkWandCore/Support/ProductPaths.swift`.)

## Using with Krita

Pad buttons reach Krita through the **InkWand Krita plugin**. The server sends the action name over a loopback socket (`127.0.0.1:24819`) and the plugin runs the matching Krita action, so the result does not depend on the keyboard layout, the XKB mapping or your Krita shortcut configuration.

### Install the Krita plugin

```bash
Apps/KritaPlugin/install.sh
```

That links `Apps/KritaPlugin/inkwand` and `kritapykrita_inkwand.desktop` into `${XDG_DATA_HOME:-~/.local/share}/krita/pykrita`. Then:

1. Restart Krita.
2. Enable **InkWand** in *Settings → Configure Krita → Python Plugin Manager*.
3. Restart Krita once more.

On Windows the installer is a bash script, so copy `Apps/KritaPlugin/inkwand/` and `Apps/KritaPlugin/kritapykrita_inkwand.desktop` into `%APPDATA%\krita\pykrita` by hand (create the folder if it is missing), then follow the same restart/enable steps.

The plugin logs to `$XDG_STATE_HOME/inkwand/krita-bridge.log` (default `~/.local/state/inkwand/krita-bridge.log`); after a restart the first line reads `listening on 127.0.0.1:24819`.

### What the plugin maps

| Pad action | Krita action |
| --- | --- |
| Undo | `edit_undo` |
| Redo | `edit_redo` |
| Brush smaller | `decrease_brush_size` |
| Brush larger | `increase_brush_size` |
| Opacity lower | `decrease_opacity` |
| Opacity higher | `increase_opacity` |
| PEN | `setEraserMode(false)` |
| ERASE | `setEraserMode(true)` |

The server logs how each press was delivered: `pad undo via krita-plugin` / `pad undo via virtual-keys`, and `tool eraser via krita-plugin` / `via virtual-stylus`.

PEN/ERASE switch Krita's eraser mode directly. While the plugin owns that state the virtual stylus stays a pen, so the native eraser tip cannot flip the same switch a second time. Without the plugin they fall back to switching the virtual stylus between pen and eraser tip (`BTN_TOOL_RUBBER`), like a real tablet stylus.

Bridge settings (set them for both the server and Krita):

- `INKWAND_KRITA_BRIDGE=0` — turn the bridge off and type keys for every pad button.
- `INKWAND_KRITA_BRIDGE_PORT=<port>` — move the bridge off `24819`.

### Fallback: virtual key strokes

Without the plugin — or with `INKWAND_KRITA_BRIDGE=0` — the pad types key strokes through a virtual keyboard device (`InkWand Pad`). The defaults mirror Krita's shortcuts, and pan stays on this path because it is a held key:

| Pad action | Krita action | Krita shortcut |
| --- | --- | --- |
| Undo | Undo | `Ctrl+Z` |
| Redo | Redo | `Ctrl+Shift+Z` |
| Brush smaller | Decrease brush size | `[` |
| Brush larger | Increase brush size | `]` |
| Opacity lower | Decrease opacity | `I` |
| Opacity higher | Increase opacity | `O` |
| Pan | Hold/release | `Space` (held while panning) |

#### Keyboard layouts

`uinput` delivers key *positions*, which the compositor translates through the active XKB layout — so the same key code types a different character on `us` and on `de`. InkWand therefore resolves its defaults per layout:

| Pad action | `us` (evdev) | `de` (evdev) |
| --- | --- | --- |
| Undo | `29, 44` (Ctrl+Z) | `29, 21` (Ctrl+Z on QWERTZ) |
| Redo | `29, 42, 44` | `29, 42, 21` |
| Brush smaller | `26` (`[`) | `100, 9` (AltGr+8) |
| Brush larger | `27` (`]`) | `100, 10` (AltGr+9) |
| Opacity lower | `23` (`I`) | `23` (`I`) |
| Opacity higher | `24` (`O`) | `24` (`O`) |

The layout is detected at server start, in this order: `INKWAND_KEYBOARD_LAYOUT`, `XKB_DEFAULT_LAYOUT`, `localectl status` (`X11 Layout:`), `setxkbmap -query` (`layout:`), then `us`. The resolved layout is logged at startup, e.g. `Keyboard layout for pad bindings: de`.

Force a layout when detection guesses wrong (e.g. in a compositor that reports nothing):

```bash
INKWAND_KEYBOARD_LAYOUT=de Apps/Server/.build/release/InkWandServer
```

Bindings and the resolved layout are stored in:

```text
~/.config/inkwand/pad-bindings.json   # or $XDG_CONFIG_HOME/inkwand/pad-bindings.json
%APPDATA%\InkWand\pad-bindings.json   # Windows
```

Bindings you edit by hand survive a layout change; the rest are rebuilt from the new layout's defaults. Delete the file to start over. Source of truth: `Packages/InkWandCore/Sources/InkWandCore/Input/PadBindings.swift`, path from `ProductPaths.default.bindingStoreURL`.

If your layout differs from what is detected, or your Krita shortcuts are customized, adjust the key codes in that file — a stroke is simply the list of evdev key codes pressed in order and released in reverse.

## Graphics screen mode

Grafikscreen (`graphicsDisplay`) turns the iPad into a graphics display: it keeps the same Apple Pencil/touch input path as the original tablet mode, but also streams the computer's screen back to the iPad as live JPEG frames. The iPad shows the real pixels the computer renders, and the pen lands on them: video rectangle and pen rectangle come from one shared geometry, and no local trail is drawn in this mode.

### How to switch

On the iPad, open the options panel and choose **Modus → Grafikscreen**. Switching back to **Grafiktablet** restores the original blank-surface input mode (with the local ink trail). The selected mode is stored locally on the iPad (`inkwand.deviceMode`) and restored on reconnect.

### Performance profile

The stream is tuned per transport, and the server clamps whatever the iPad requests:

| Transport | Frame | FPS | JPEG quality | Parallel captures |
| --- | --- | --- | --- | --- |
| USB | up to 1600x1200 | 45 | 0.50 | 4 |
| Wi-Fi | up to 1600x1200 | 30 | 0.60 | 2 |

Captures run in a pool because one `grim` call waits for a compositor frame (16–33 ms on a 60 Hz output), and frames are handed off in completion order — the newest finished frame replaces a waiting one and a pacer emits at the target rate — so a slow capture lane cannot stall the feed. Video frames are the only droppable traffic on the session, so a slow link throws old video away instead of delaying stylus input. Details and measurements: [`docs/graphics-display.md`](docs/graphics-display.md).

### What the computer needs

- **Linux/Wayland + Hyprland** with `grim` installed (capture path used now). `hyprctl` is used to locate the Krita window.
- **Linux/X11** with `ffmpeg` (`x11grab`) when `grim` is missing.
- **macOS** with the built-in `screencapture` tool (Screen Recording permission required; `ffmpeg` used to downscale, AVFoundation capture as fallback). The mirrored region is the main display.
- **Windows** with `ffmpeg` (`gdigrab`; a PowerShell/GDI screenshot is the fallback when `ffmpeg` is missing). The mirrored region is the primary display.
- The **InkWand Krita plugin** installed and enabled in Krita, so the server can ask Krita for the canvas geometry over the local bridge (`127.0.0.1:24819`). See [Using with Krita](#using-with-krita).
- The normal InkWand server/iPad pairing and connection (Wi-Fi or USB).

You can verify the capture prerequisites on this machine with:

```bash
Apps/Server/scripts/display-check.sh
```

It reports the detected Krita window region, checks `grim`/`ffmpeg`, captures one JPEG frame, and prints the byte size and elapsed milliseconds. Use `--json` for machine-readable output.

### What the iPad shows

- The live screen region as an MJPEG stream (`displayFrame` messages over the existing encrypted session), on the exact rectangle the stylus uses.
- A status message when the feed is not available (for example, capture backend missing), instead of a silent black surface.

### Limitations

- **Capture paths per platform:** Linux/Wayland via `grim` (+ `x11grab` fallback), macOS via `screencapture` (+ AVFoundation fallback), Windows via `gdigrab` (+ PowerShell/GDI fallback). On macOS/Windows the mirrored region is the primary display; only Linux/Hyprland mirrors the monitor that shows the Krita window.
- **Windows pen limits:** input is injected as `SendInput` mouse events, so pressure, tilt and the native eraser tip are not exposed to Windows apps (PEN/ERASE still work through the Krita plugin). macOS posts real tablet events with pressure, tilt and eraser.
- **MJPEG transport:** frames are independent JPEG images sent over the existing encrypted JSON-line session (no separate media socket).
- **No hardware video decode/encode:** latency depends on capture, JPEG size, USB/Wi-Fi throughput, and iPad draw time. Prefer USB for lower jitter.
- **Protocol v3:** display control/frame/status messages require protocol version 3. Older clients that do not send a mode default to Grafiktablet.

### Translated UI

Every iPad string is generated, not written twice: `python3 Tools/localize.py sync --languages de` translates the `L("…")` keys through a public API and rewrites `Apps/iPad/InkWand/Resources/<lang>.lproj/Localizable.strings` (cached in `Tools/.localization-cache.json`). Add a language with `--languages de,fr` and declare it in `CFBundleLocalizations` in `Apps/iPad/xtool-Info.plist`; the script warns if you forget.


## Troubleshooting

- **No pressure / pen behaves like a mouse:** check `/dev/uinput` permissions and confirm the `uinput` module is loaded. The server creates `InkWand Virtual Pen`, `InkWand Touch Surface`, and `InkWand Pad`; if it cannot open `/dev/uinput`, it cannot inject tablet events.
- **Pad buttons do nothing in Krita:** check that the plugin is linked *and* enabled (restart Krita twice: once after `Apps/KritaPlugin/install.sh`, once after enabling it in the Python Plugin Manager). If `~/.local/state/inkwand/krita-bridge.log` has no `listening on 127.0.0.1:24819` line, the plugin is not loaded; if the server logs `via virtual-keys`, the plugin was not reachable and the key-stroke fallback ran instead.
- **Grafikscreen stays black:** the server could not capture a canvas region. Confirm Krita is running, the InkWand plugin is enabled, and `~/.local/state/inkwand/krita-bridge.log` shows `listening on 127.0.0.1:24819`. Run `Apps/Server/scripts/display-check.sh` — it should find the Krita window and capture one JPEG frame. If the check fails, make sure `grim` works on your Hyprland/Wayland session (`grim -g "0,0 100x100" /tmp/test.jpg`).
- **Graphics stream is choppy:** lower the stream cost (smaller max frame, lower JPEG quality, or fewer frames per second) and prefer USB over Wi-Fi. The default is 15 fps MJPEG over the existing encrypted session; Wi-Fi jitter and large canvases increase latency.
- **Mode resets after restart:** the iPad stores the selected mode in `inkwand.deviceMode`. If it falls back to Grafiktablet, reselect **Modus → Grafikscreen** and confirm the iPad build includes display-mode persistence.
- **Server window does not appear (Linux):** ensure GTK 3 runtime/libraries required by the SwiftCrossUI GTK backend are installed.
- **iPad cannot find the server on Wi-Fi:** make sure both devices are on the same network, allow local-network access on iPad, and allow TCP/UDP port `24817` through the firewall. Linux discovery publishing also needs `avahi-publish-service`.
- **USB connection does not work:** install/check `iproxy` (libimobiledevice). InkWand starts an `iproxy` tunnel best-effort (`local port = server port + 1` to device port), but can also use an existing tunnel.
- **Linux/macOS build/backend pitfall:** the server manifest selects backends per platform — `GtkBackend` on Linux, `AppKitBackend` on macOS, `WinUIBackend` on Windows, each behind `#if os(...)`. Do not add an unconditional WinUI import or default backend: it pulls Windows headers (e.g. `ShObjIdl.h`) and breaks Linux/macOS builds.
- **Windows: no pressure, tilt or native eraser tip:** the Windows backend injects `SendInput` mouse events, so the pen behaves like a mouse. PEN/ERASE still switch Krita through the plugin.
- **Windows: `--ui` window does not open:** the WinUI settings window needs the Windows App Runtime 1.5 (DDLM). Run without `--ui` for the headless server, or install the runtime.
- **Windows: iPad cannot find the server:** Windows does not publish Bonjour/mDNS; discovery relies on the UDP responder. Allow TCP **and** UDP port `24817` through Windows Firewall, or use USB with `iproxy.exe` on `PATH`.
- **Port already in use:** the server reports when port `24817` is occupied. Stop the conflicting process or run with a different port.
- **Stale autostart entry after moving an AppImage:** InkWand detects stale autostart paths; disable/re-enable “Launch at login” to rewrite `~/.config/autostart/inkwand.desktop`.

## Project layout

```text
.
├── Apps/
│   ├── iPad/
│   │   ├── InkWand.xcodeproj/      # iPad Xcode project
│   │   └── InkWand/                # SwiftUI app (App/Canvas/Connection/Controls)
│   ├── KritaPlugin/
│   │   ├── inkwand/                # pykrita plugin: loopback listener + action map
│   │   └── install.sh              # links the plugin into ~/.local/share/krita/pykrita
│   └── Server/
│       ├── Package.swift           # InkWandServer executable (SwiftPM)
│       ├── Bundler.toml            # Swift Bundler metadata
│       └── Sources/InkWandServer/
│           ├── App/                # SwiftCrossUI app/settings UI
│           ├── Input/              # Linux uinput / macOS / Windows input backends
│           ├── Runtime/            # Server lifecycle/runtime
│           ├── Session/            # Auth + session coordination
│           ├── Support/            # Logging/errors/shutdown helpers
│           └── Transport/          # Wi-Fi listener, UDP discovery, USB tunnel, Bonjour/Winsock
├── Packages/
│   └── InkWandCore/
│       ├── Package.swift
│       ├── Sources/InkWandCore/    # Protocol, Security, Input, Support
│       └── Tests/InkWandCoreTests/
├── Assets/
└── demo.gif
```

## Contributing

Issues and pull requests are welcome. Keep changes focused, and run the shared core tests before opening a PR when possible:

```bash
swift test --package-path Packages/InkWandCore
```

## Credits

- Original project and concept: [Lorenzo Ferri / InkWand](https://github.com/LorenzoFerri/InkWand).
- This fork (`cage-99/VectoSlate`) adds its own fixes and workflow improvements, including Linux server build/backend selection fixes, layout-aware pad-binding work, the Krita pad bridge (including PEN/ERASE), whole-surface iPad deck buttons, pairing hardening, and a Windows server backend.

## License

There is **no LICENSE file** in this fork, and no license file is present in the upstream repository snapshot referenced by this project. All rights remain with the original author(s). Reuse, redistribution, or commercial use beyond what the original author permits requires the original author's permission.
