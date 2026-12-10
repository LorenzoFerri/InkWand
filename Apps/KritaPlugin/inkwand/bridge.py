"""Loopback listener that turns InkWand pad actions into Krita actions."""

import json
import os
import time

from krita import Krita

try:  # Krita 6 ships PyQt6
    from PyQt6.QtCore import QObject
    from PyQt6.QtNetwork import QHostAddress, QTcpServer
except ImportError:  # pragma: no cover - Krita 5 ships PyQt5
    from PyQt5.QtCore import QObject
    from PyQt5.QtNetwork import QHostAddress, QTcpServer

HOST = "127.0.0.1"
DEFAULT_PORT = 24819
PORT_ENV = "INKWAND_KRITA_BRIDGE_PORT"

# Pad action name (InkWand protocol) -> Krita action name.
PAD_ACTIONS = {
    "undo": "edit_undo",
    "redo": "edit_redo",
    "brushSmaller": "decrease_brush_size",
    "brushLarger": "increase_brush_size",
    "opacityLower": "decrease_opacity",
    "opacityHigher": "increase_opacity",
}

# PencilTool name (InkWand protocol) -> Krita eraser mode.
TOOL_ERASER_MODE = {
    "pen": False,
    "eraser": True,
}


def log_path():
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(state, "inkwand", "krita-bridge.log")


def log(message):
    try:
        path = log_path()
        os.makedirs(os.path.dirname(path), exist_ok=True)
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("{} {}\n".format(stamp, message))
    except OSError:
        pass


def _local_host():
    try:
        return QHostAddress(QHostAddress.SpecialAddress.LocalHost)
    except AttributeError:  # pragma: no cover - Qt 5
        return QHostAddress(QHostAddress.LocalHost)


def _configured_port():
    raw = os.environ.get(PORT_ENV)
    if not raw:
        return DEFAULT_PORT
    try:
        return int(raw)
    except ValueError:
        log("ignoring invalid {}={!r}".format(PORT_ENV, raw))
        return DEFAULT_PORT


class InkBridgeServer(QObject):
    """Accepts one JSON line per pad press from the InkWand desktop server."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self._server = QTcpServer(self)
        self._buffers = {}
        self._tool_state = {}
        self._server.newConnection.connect(self._accept)
        self.port = None

    def start(self):
        if self._server.isListening():
            return True
        port = _configured_port()
        if not self._server.listen(_local_host(), port):
            log(
                "cannot listen on {}:{}: {}".format(
                    HOST, port, self._server.errorString()
                )
            )
            return False
        self.port = self._server.serverPort()
        log("listening on {}:{}".format(HOST, self.port))
        return True

    def _accept(self):
        while self._server.hasPendingConnections():
            socket = self._server.nextPendingConnection()
            if socket is None:
                break
            self._buffers[socket] = b""
            socket.readyRead.connect(lambda s=socket: self._read(s))
            socket.disconnected.connect(lambda s=socket: self._forget(s))

    def _read(self, socket):
        if socket not in self._buffers:
            return
        buffer = self._buffers[socket] + bytes(socket.readAll())
        while b"\n" in buffer:
            line, buffer = buffer.split(b"\n", 1)
            self._handle(line)
        self._buffers[socket] = buffer

    def _forget(self, socket):
        self._read(socket)
        self._buffers.pop(socket, None)
        socket.deleteLater()

    def _handle(self, raw):
        text = raw.decode("utf-8", "replace").strip()
        if not text:
            return
        try:
            message = json.loads(text)
        except ValueError as error:
            log("bad message {!r}: {}".format(text, error))
            return
        if not isinstance(message, dict):
            log("ignoring non-object message {!r}".format(text))
            return

        action = message.get("action")
        if action == "tool":
            self._apply_tool(message.get("tool"))
            return

        command = PAD_ACTIONS.get(action)
        if command is None:
            log("unknown action {!r}".format(action))
            return

        instance = Krita.instance()
        window = instance.activeWindow()
        if window is None:
            log("no active Krita window, dropping {}".format(action))
            return
        krita_action = instance.action(command)
        if krita_action is None:
            log("Krita has no action {!r} (for {})".format(command, action))
            return
        krita_action.trigger()
        log(action)

    def _apply_tool(self, tool):
        """Set Krita's eraser mode to match the iPad's PEN/ERASE selection."""
        desired = TOOL_ERASER_MODE.get(tool)
        if desired is None:
            log("unknown tool {!r}".format(tool))
            return

        instance = Krita.instance()
        window = instance.activeWindow()
        if window is None:
            log("no active Krita window, dropping tool {}".format(tool))
            return
        view = window.activeView()
        if view is None:
            log("no active view, dropping tool {}".format(tool))
            return

        setter = getattr(view, "setEraserMode", None)
        if setter is not None:
            # Always apply: Krita propagates the mode through a queued signal, so reading
            # `eraserMode()` right after a previous call can still report the old value.
            # Applying the same mode again is harmless.
            setter(desired)
            self._tool_state[id(view)] = desired
            log("tool {}".format(tool))
            return

        # Older Krita: `erase_action` toggles eraser mode, so only trigger it when the
        # last state we set (or the view reports) differs.
        current = self._tool_state.get(id(view), view.eraserMode())
        if current == desired:
            log("tool {} (already active)".format(tool))
            return
        krita_action = instance.action("erase_action")
        if krita_action is None:
            log("Krita exposes no eraser switch (for tool {})".format(tool))
            return
        krita_action.trigger()
        self._tool_state[id(view)] = desired
        log("tool {}".format(tool))
