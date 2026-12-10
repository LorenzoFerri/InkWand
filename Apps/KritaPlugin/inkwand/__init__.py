"""Krita side of the InkWand pad bridge.

Pad buttons used to be typed as key strokes, which only reaches Krita when the
keyboard layout, the XKB mapping and the user's shortcuts all agree. The InkWand
server now sends the action over a loopback socket instead, and this plugin runs
the matching Krita action directly.

The plugin listens on 127.0.0.1 only and appends to
``$XDG_STATE_HOME/inkwand/krita-bridge.log`` (default ``~/.local/state/...``).
"""

import os
import time
import traceback

_server = None


def _log(message):
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    path = os.path.join(state, "inkwand", "krita-bridge.log")
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("{} {}\n".format(stamp, message))
    except OSError:
        pass


_log("plugin import started")

try:
    from krita import Extension, Krita

    from .bridge import InkBridgeServer
except Exception:  # pragma: no cover - surfaces import problems in the log
    _log("plugin import failed:\n" + traceback.format_exc())
    raise


def _bridge():
    """Start the loopback listener once and keep a reference to it."""
    global _server
    if _server is None:
        _server = InkBridgeServer()
        _server.start()
    return _server


class InkWandExtension(Extension):
    def __init__(self, parent):
        super().__init__(parent)
        _bridge()

    def setup(self):
        _bridge()

    def createActions(self, window):
        pass


try:
    Krita.instance().addExtension(InkWandExtension(Krita.instance()))
    _log("plugin registered")
except Exception:  # pragma: no cover
    _log("plugin registration failed:\n" + traceback.format_exc())
    raise
