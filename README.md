# InkWand

Use an iPad with Apple Pencil as a native Linux graphics tablet (and macOS desktop pen input).

![InkWand running on iPad Pro](demo.gif)

**Status:** actively developed fork of [LorenzoFerri/InkWand](https://github.com/LorenzoFerri/InkWand), published as `cage-99/VectoSlate`. This fork keeps the original iPad + desktop-server design and adds Linux-focused build/runtime fixes, layout-aware pad bindings, and pairing hardening.

## Features

- **Apple Pencil input** with pressure and tilt (altitude/azimuth mapped to tablet tilt).
- **Pen and eraser tools** (`PencilTool.pen` / `PencilTool.eraser`): with the Krita plugin the PEN/ERASE buttons set Krita's eraser mode directly; without it they switch the virtual pen/eraser tool tip (`BTN_TOOL_RUBBER`).
- **Touch input** forwarded as a separate virtual touch surface (multitouch frames).
- **Pad actions** from the iPad control deck: undo, redo, brush smaller/larger, opacity lower/higher, and pan (hold/release).
- **Krita plugin bridge**: pad actions are delivered to Krita as native Krita actions over loopback (`127.0.0.1:24819`), independent of keyboard layout and shortcuts; virtual key strokes remain the fallback (`Apps/KritaPlugin/`).
- **Encrypted pairing & trusted devices**: 6-digit one-time pairing code or on-server approval for an incoming request, X25519 + HKDF-SHA256 + AES-256-GCM secure channel (`SecureChannel`), HMAC-based auth proof, and a persistent trusted-peer store.
- **Wi-Fi and USB transports**: Wi-Fi discovery/connection (Bonjour/mDNS service `_inkwand._tcp` + UDP discovery) and USB via `iproxy`/usbmuxd tunnel (best-effort local tunnel on `port + 1`).
- **Server UI**: desktop settings window + tray/status item (SwiftCrossUI; GTK backend on Linux, AppKit backend on macOS) showing status, pending pairing requests, trusted iPads, and virtual-device info.
- **Linux autostart**: optional “Launch at login” entry written as a user autostart desktop file.

Only features present in this checkout are listed above.

## Architecture

| Path | What it is |
| --- | --- |
| `Apps/iPad/` | SwiftUI iPad app (Xcode project). Captures Apple Pencil/touch input and sends InkWand protocol messages. |
| `Apps/Server/` | Desktop server app (`InkWandServer`, SwiftCrossUI). Receives messages, authenticates peers, and injects input events. |
| `Packages/InkWandCore/` | Shared Swift package: protocol/messages, discovery constants, pairing/secure channel, input mapping, pad bindings, paths, and tests (`InkWandCoreTests`). |

**Message flow (high level):**

1. iPad discovers a server over Wi-Fi (Bonjour `_inkwand._tcp` and/or UDP discovery request `INKWAND_DISCOVER_V1` / response `INKWAND_SERVER_V2`) or connects over USB.
2. iPad and server perform pairing/auth (`authRequest`/`authResponse` or `pairingRequest`/`pairingResponse`), then establish an encrypted session (`encrypted` `InkMessage` envelopes).
3. iPad sends a `hello` (`TabletHello`, includes `protocolVersion`) and then input messages (`sample`, `tool`, `pad`, `touchFrame`, `cancel`).
4. The server maps samples to virtual input devices and emits events.

**Protocol version:** `inkWandProtocolVersion = 2` (`Packages/InkWandCore/Sources/InkWandCore/Protocol/ProtocolVersion.swift`). The server rejects incompatible hello versions.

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
```

Bindings you edit by hand survive a layout change; the rest are rebuilt from the new layout's defaults. Delete the file to start over. Source of truth: `Packages/InkWandCore/Sources/InkWandCore/Input/PadBindings.swift`, path from `ProductPaths.default.bindingStoreURL`.

If your layout differs from what is detected, or your Krita shortcuts are customized, adjust the key codes in that file — a stroke is simply the list of evdev key codes pressed in order and released in reverse.

## Troubleshooting

- **No pressure / pen behaves like a mouse:** check `/dev/uinput` permissions and confirm the `uinput` module is loaded. The server creates `InkWand Virtual Pen`, `InkWand Touch Surface`, and `InkWand Pad`; if it cannot open `/dev/uinput`, it cannot inject tablet events.
- **Pad buttons do nothing in Krita:** check that the plugin is linked *and* enabled (restart Krita twice: once after `Apps/KritaPlugin/install.sh`, once after enabling it in the Python Plugin Manager). If `~/.local/state/inkwand/krita-bridge.log` has no `listening on 127.0.0.1:24819` line, the plugin is not loaded; if the server logs `via virtual-keys`, the plugin was not reachable and the key-stroke fallback ran instead.
- **Server window does not appear (Linux):** ensure GTK 3 runtime/libraries required by the SwiftCrossUI GTK backend are installed.
- **iPad cannot find the server on Wi-Fi:** make sure both devices are on the same network, allow local-network access on iPad, and allow TCP/UDP port `24817` through the firewall. Linux discovery publishing also needs `avahi-publish-service`.
- **USB connection does not work:** install/check `iproxy` (libimobiledevice). InkWand starts an `iproxy` tunnel best-effort (`local port = server port + 1` to device port), but can also use an existing tunnel.
- **Linux build/backend pitfall:** do not add a default SwiftCrossUI backend that pulls WinUI/Windows headers on Linux. The server manifest selects `GtkBackend` on Linux and `AppKitBackend` on macOS conditionally; adding an unconditional default backend can cause Windows-header build failures (e.g. `ShObjIdl.h`) on non-Windows systems.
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
│           ├── Input/              # Linux uinput / macOS input backends
│           ├── Runtime/            # Server lifecycle/runtime
│           ├── Session/            # Auth + session coordination
│           ├── Support/            # Logging/errors/shutdown helpers
│           └── Transport/          # Wi-Fi listener, UDP discovery, USB tunnel, Bonjour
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
- This fork (`cage-99/VectoSlate`) adds its own Linux-focused fixes and workflow improvements, including Linux server build/backend selection fixes, layout-aware pad-binding work, and pairing hardening.

## License

There is **no LICENSE file** in this fork, and no license file is present in the upstream repository snapshot referenced by this project. All rights remain with the original author(s). Reuse, redistribution, or commercial use beyond what the original author permits requires the original author's permission.
