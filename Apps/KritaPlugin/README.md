# InkWand Krita plugin

Krita side of the pad bridge. The InkWand server sends one JSON line per pad press
to `127.0.0.1:24819`; the plugin runs the matching Krita action. Nothing is typed
through the keyboard, so the pad works regardless of keyboard layout, XKB mapping
or customised Krita shortcuts.

| Pad action (`PadAction`) | Krita action |
| --- | --- |
| `undo` | `edit_undo` |
| `redo` | `edit_redo` |
| `brushSmaller` | `decrease_brush_size` |
| `brushLarger` | `increase_brush_size` |
| `opacityLower` | `decrease_opacity` |
| `opacityHigher` | `increase_opacity` |
| `pen` (tool) | `setEraserMode(false)` |
| `eraser` (tool) | `setEraserMode(true)` |

Pan (`panBegan`/`panEnded`) is a held key and stays on the virtual-keyboard path in
the server. PEN/ERASE arrive as `{"action":"tool","tool":"pen"|"eraser"}`; Krita keeps
the virtual stylus a pen while the plugin owns that state.

## Install

```bash
./install.sh               # or ./install-krita-plugin.sh from the repository root
```

Then restart Krita, enable **InkWand** in *Settings → Configure Krita → Python
Plugin Manager*, and restart Krita again. The script only links files, so the
repository stays the source of truth.

## Log

```text
$XDG_STATE_HOME/inkwand/krita-bridge.log     # default ~/.local/state/inkwand/...
```

The first line after a restart is `listening on 127.0.0.1:24819`; one line per pad
press follows. The same file records unknown actions and missing Krita actions.

## Environment

| Variable | Meaning |
| --- | --- |
| `INKWAND_KRITA_BRIDGE_PORT` | Move the bridge off `24819`. Set it for Krita **and** the server. |
| `INKWAND_KRITA_BRIDGE=0` | Server side: disable the bridge, type keys for every pad button. |

## Protocol

One JSON object per line, UTF-8, then the connection is closed:

```json
{"action":"undo"}
```

The server opens a short-lived connection per press, so a closed Krita costs
nothing: the connect fails immediately and the server falls back to virtual keys.
