"""GTK client for AtomDive Realtime on Ubuntu X11."""

import argparse
import json
import logging
import os
import sys
from math import tau
from time import monotonic
from urllib.parse import urlencode

# GDK initializes GTK on import. Keep its capture coordinates in XTEST pixels.
os.environ.setdefault("GDK_SCALE", "1")

import gi

gi.require_version("Gdk", "3.0")
gi.require_version("GdkX11", "3.0")
gi.require_version("Gtk", "3.0")
gi.require_version("Soup", "3.0")
from gi.repository import Gdk, GdkPixbuf, GdkX11, Gio, GLib, Gtk, Pango, Soup

from .actions import Actions
from .desktop import capture, control_bounds, displays, encode
from .x11 import Input


INSTRUCTIONS = (
    "The shared desktop runs Ubuntu. This client executes single left clicks after user approval. "
    "For typing, keyboard shortcuts, or other input, tell the user the specific step in say and return wait. "
    "Local keyboard or pointer input outside the controls pauses sharing.\n\n"
)
LOG = logging.getLogger(__name__)


class Client:
    def __init__(self, display, desktop_input, port: int, model: str) -> None:
        self.display = display
        self.input = desktop_input
        self.url = f"ws://127.0.0.1:{port}/v1/realtime?{urlencode({'model': model})}"
        self.http = Soup.Session(timeout=20)
        self.http.set_proxy_resolver(Gio.SimpleProxyResolver.new(None, None))
        self.connection = None
        self.connecting = None
        self.sharing = False
        self.layout = ()
        self.monitor = None
        self.preview = None
        self.latest_frame = None
        self.actions = Actions()
        self.decision_message = ""
        self.last_escape = -2.0
        self.make_window()
        self.screen = self.display.get_default_screen()
        self.monitor_signal = self.screen.connect("monitors-changed", self.update_displays)
        self.update_displays()
        self.timer = GLib.timeout_add(250, self.tick)
        self.input_watch = GLib.io_add_watch(self.input.fd, GLib.PRIORITY_DEFAULT, GLib.IO_IN, self.on_input)

    def make_window(self) -> None:
        self.window = Gtk.Window(title="AtomDive")
        self.window.set_resizable(False)
        self.window.set_keep_above(True)
        self.window.connect("destroy", self.quit)
        self.window.connect("unmap", self.hidden)
        form = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, border_width=12)
        self.window.add(form)

        self.display_count = Gtk.Label(label="Displays: 0", xalign=0)
        form.pack_start(self.display_count, False, False, 0)
        self.monitors = Gtk.ComboBoxText()
        self.monitors.get_accessible().set_name("Display to share")
        form.pack_start(self.monitors, False, False, 0)
        self.goal = Gtk.Entry(placeholder_text="Enter a task", max_length=2048)
        self.goal.get_accessible().set_name("Task")
        form.pack_start(self.goal, False, False, 0)

        self.view = Gtk.DrawingArea()
        self.view.set_size_request(416, 208)
        self.view.get_accessible().set_name("Shared display preview")
        self.view.connect("draw", self.draw_preview)
        form.pack_start(self.view, False, False, 0)

        self.status = Gtk.Label(label="Select a display and enter a task to start sharing.", xalign=0)
        self.status.set_ellipsize(Pango.EllipsizeMode.END)
        self.status.set_line_wrap(True)
        self.status.set_lines(2)
        # Keep the capture mask stable as the status text changes.
        self.status.set_width_chars(58)
        self.status.set_max_width_chars(58)
        self.status.set_size_request(-1, 34)
        form.pack_start(self.status, False, False, 0)
        buttons = Gtk.Box(spacing=8)
        form.pack_start(buttons, False, False, 0)
        self.share = Gtk.Button(label="Start sharing")
        self.approve = Gtk.Button(label="Approve click", sensitive=False)
        self.reject = Gtk.Button(label="Reject", sensitive=False)
        self.share.connect("clicked", self.toggle)
        self.approve.connect("clicked", self.approve_click)
        self.reject.connect("clicked", self.reject_click)
        buttons.pack_start(self.share, True, True, 0)
        buttons.pack_start(self.reject, False, False, 0)
        buttons.pack_start(self.approve, False, False, 0)

    def notice(self, text: str) -> None:
        self.status.set_text(text)

    def update_displays(self, *_args) -> None:
        layout = displays(self.display)
        if layout == self.layout:
            return
        if self.monitor is not None:
            reason = "Display layout changed. Select a display to resume."
            self.cancel_proposal(reason)
            self.stop(reason)
        self.layout = layout
        self.display_count.set_text(f"Displays: {len(layout)}")
        self.monitors.remove_all()
        for index, monitor in enumerate(layout):
            self.monitors.append_text(monitor.label(index))
        if layout:
            self.monitors.set_active(next((i for i, monitor in enumerate(layout) if monitor.primary), 0))

    def toggle(self, *_args) -> None:
        if self.monitor is None:
            self.start()
        else:
            self.stop("Screen sharing paused.")

    def start(self, *_args) -> None:
        if self.monitor is not None:
            return
        self.update_displays()
        goal = self.goal.get_text().strip()
        if not goal:
            self.notice("Enter a task before sharing.")
            return
        index = self.monitors.get_active()
        if index < 0:
            self.notice("Select a display to share.")
            return
        monitor = self.layout[index]
        if monitor.scale != 1:
            self.notice("This client needs a 1× GDK scale. Restart with GDK_SCALE=1.")
            return
        self.monitor = monitor
        self.instructions = INSTRUCTIONS + goal
        self.connecting = Gio.Cancellable()
        self.deadline = monotonic() + 20
        self.goal.set_sensitive(False)
        self.monitors.set_sensitive(False)
        self.window.set_accept_focus(False)
        self.share.set_label("Pause sharing")
        self.notice("Connecting to local Basalt…")
        request = Soup.Message.new("GET", self.url)
        self.http.websocket_connect_async(request, None, None, GLib.PRIORITY_DEFAULT,
                                          self.connecting, self.connected, self.connecting)

    def connected(self, session, result, attempt) -> None:
        try:
            connection = session.websocket_connect_finish(result)
        except GLib.Error as error:
            if self.connecting is attempt:
                self.stop(f"Connection failed: {error.message}")
            return
        if self.connecting is not attempt:
            connection.close(Soup.WebsocketCloseCode.NORMAL, None)
            return
        self.connecting = None
        self.connection = connection
        self.ready = False
        connection.set_max_incoming_payload_size(512 * 1024)
        connection.set_keepalive_interval(15)
        connection.connect("message", self.message)
        connection.connect("closed", self.disconnected)
        connection.connect("error", self.connection_error)

    def send(self, kind: str, **fields) -> None:
        if self.connection is not None and self.connection.get_state() == Soup.WebsocketState.OPEN:
            self.connection.send_text(json.dumps({"type": kind, **fields}))

    def ack(self, action_id: str, status: str, feedback: str = "") -> None:
        LOG.info("Click acknowledgement: %s", status)
        self.send("action.ack", action_id=action_id, status=status, feedback=feedback)

    def message(self, connection, message_type, data) -> None:
        if connection is not self.connection:
            return
        try:
            if message_type != Soup.WebsocketDataType.TEXT:
                raise ValueError("Expected a Realtime text event")
            event = json.loads(data.get_data())
            if not isinstance(event, dict):
                raise ValueError("Invalid Realtime event")
            self.event(event)
        except (KeyError, ValueError, RuntimeError) as error:
            self.stop(f"Sharing stopped: {error}")

    def event(self, event: dict) -> None:
        kind = event["type"]
        if kind == "session.created" and not self.ready:
            self.ready = True
            self.send("session.update", session={"mode": "agent", "instructions": self.instructions})
        elif kind == "session.updated" and self.ready:
            self.sharing = True
            LOG.info("Realtime session started")
            self.notice("Sharing selected display. Waiting for Basalt to analyze it.")
        elif kind == "input_video_frame.accepted":
            self.actions.accepted(event["frame_id"])
        elif kind == "input_video_frame.rejected":
            raise ValueError("Basalt rejected a shared screen image")
        elif kind == "inference.started" and self.sharing:
            LOG.info("Basalt is analyzing frame %s", event.get("frame_id"))
            self.decision_message = ""
            if self.actions.proposal is None:
                self.notice("Basalt is analyzing the shared screen…")
        elif kind == "inference.done" and event.get("status") == "cancelled" and self.sharing:
            LOG.info("Analysis cancelled for frame %s", event.get("frame_id"))
            if self.actions.proposal is None:
                self.notice("Analysis interrupted. Waiting for a fresh view.")
        elif kind == "action.created" and self.sharing:
            self.offer(event)
        elif kind == "action.acknowledged" and event.get("status") == "started":
            self.perform(event["action_id"])
        elif kind in ("action.cancelled", "action.ignored"):
            if self.actions.take(event["action_id"]) is not None:
                LOG.info("Basalt withdrew the pending click")
                self.update_proposal()
                self.notice("The click was cancelled. Waiting for the next proposal.")
        elif kind == "agent.say" and isinstance(event.get("text"), str):
            self.decision_message = event["text"].strip()
            if self.decision_message and self.actions.proposal is None:
                self.notice(self.decision_message)
        elif kind == "agent.waiting" and self.sharing:
            LOG.info("Basalt is waiting (refresh=%s, wait_ms=%s)", event.get("needs_refresh"), event.get("wait_ms"))
            if self.actions.proposal is None:
                if event.get("needs_refresh"):
                    status = "Waiting for a fresh screen image."
                elif event.get("wait_ms"):
                    status = "Basalt is waiting before trying again."
                else:
                    status = "Waiting for the screen to change."
                self.notice(f"{status}\n{self.decision_message}" if self.decision_message else status)
        elif kind == "agent.done":
            LOG.info("Basalt marked the task complete")
            self.stop(str(event.get("text") or "Task complete."))
        elif kind in ("error", "session.stopped"):
            self.stop(str(event.get("message") or "Basalt ended the session."))

    def offer(self, event: dict) -> None:
        ident = event.get("action_id")
        if not isinstance(ident, str) or not 0 < len(ident.encode()) <= 128:
            raise ValueError("Missing or invalid action ID")
        if self.actions.proposal is not None:
            raise ValueError("Basalt sent an overlapping proposal")
        try:
            proposal = self.actions.propose(event, monotonic())
        except ValueError as error:
            LOG.info("Click proposal rejected: %s", error)
            self.ack(ident, "cancelled", str(error))
            self.notice(str(error))
            return
        if proposal.frame != self.latest_frame:
            self.cancel_proposal("The proposed click came from an older screen image.")
            return
        self.update_proposal()
        x, y = proposal.target
        LOG.info("Click proposal ready for approval")
        self.notice(f"Left click at ({x}, {y}). Review the marked target.")

    def update_proposal(self) -> None:
        proposal = self.actions.proposal
        self.approve.set_sensitive(proposal is not None and not proposal.approved)
        self.reject.set_sensitive(proposal is not None)
        self.view.queue_draw()

    def draw_preview(self, widget, context) -> None:
        if self.preview is None:
            return
        width, height = self.preview.get_width(), self.preview.get_height()
        scale = min(widget.get_allocated_width() / width, widget.get_allocated_height() / height)
        context.translate((widget.get_allocated_width() - width * scale) / 2,
                          (widget.get_allocated_height() - height * scale) / 2)
        context.scale(scale, scale)
        Gdk.cairo_set_source_pixbuf(context, self.preview, 0, 0)
        context.paint()
        if proposal := self.actions.proposal:
            context.arc(proposal.x * (width - 1) / 1000, proposal.y * (height - 1) / 1000, 7 / scale, 0, tau)
            context.set_source_rgb(1, 1, 1)
            context.set_line_width(4 / scale)
            context.stroke_preserve()
            context.set_source_rgb(0.82, 0.14, 0.17)
            context.set_line_width(2 / scale)
            context.stroke()

    def snapshot(self):
        return capture(self.monitor.bounds, control_bounds(self.window, margin=32))

    def tick(self) -> bool:
        self.update_displays()
        if self.monitor is None:
            return GLib.SOURCE_CONTINUE
        if not self.sharing:
            if monotonic() >= self.deadline:
                self.stop("Basalt did not start the session within 20 seconds.")
            return GLib.SOURCE_CONTINUE
        try:
            frame, image = self.snapshot()
            self.latest_frame = frame
            proposal = self.actions.proposal
            if proposal is not None and not proposal.matches(frame, monotonic()):
                self.cancel_proposal("The screen changed or the proposal expired.")
            if len(self.actions.awaiting_acceptance) < 2:
                packet = encode(image)
                preview = GdkPixbuf.PixbufLoader.new_with_type("jpeg")
                preview.write(packet)
                preview.close()
                self.preview = preview.get_pixbuf()
                self.view.queue_draw()
                self.actions.awaiting_acceptance.append(frame)
                self.connection.send_binary(packet)
        except (RuntimeError, OSError, ValueError, GLib.Error) as error:
            self.stop(f"Sharing stopped: {error}")
        return GLib.SOURCE_CONTINUE

    def approve_click(self, *_args) -> None:
        proposal = self.actions.proposal
        if proposal is None or proposal.approved:
            return
        if monotonic() >= proposal.expires:
            self.cancel_proposal("The proposal expired.")
            return
        proposal.approved = True
        self.update_proposal()
        self.ack(proposal.action_id, "started")

    def reject_click(self, *_args) -> None:
        self.cancel_proposal("You rejected the click.")

    def cancel_proposal(self, reason: str) -> None:
        if proposal := self.actions.proposal:
            self.actions.take(proposal.action_id)
            self.ack(proposal.action_id, "cancelled", reason)
            self.update_proposal()
            self.notice(reason)

    def perform(self, action_id: str) -> None:
        self.update_displays()
        proposal = self.actions.proposal
        if not self.sharing or proposal is None or not proposal.approved or proposal.action_id != action_id:
            return
        frame, _image = self.snapshot()
        self.handle_input()
        if self.actions.proposal is not proposal:
            return
        if not proposal.matches(frame, monotonic()):
            self.cancel_proposal("The approved target changed before execution.")
            return
        self.actions.take(action_id)
        self.update_proposal()
        try:
            self.input.click(*proposal.target)
        except RuntimeError as error:
            self.ack(action_id, "failed", str(error))
            raise
        self.ack(action_id, "completed")
        self.notice("Click completed. Waiting for the next decision.")
        self.handle_input(injected_click=True)

    def handle_input(self, *, injected_click: bool = False) -> None:
        bounds = control_bounds(self.window)
        for kind, point in self.input.events(injected_click=injected_click):
            if self.monitor is None:
                continue
            if kind == "escape":
                now = monotonic()
                if now - self.last_escape < 1:
                    self.stop("Screen sharing paused by Escape.")
                else:
                    self.cancel_proposal("Click cancelled by Escape.")
                self.last_escape = now
            elif kind == "key" or bounds is None or point is None or not bounds.contains(*point):
                self.stop("Screen sharing paused after local input.")

    def on_input(self, *_args) -> bool:
        self.handle_input()
        return GLib.SOURCE_CONTINUE

    def disconnected(self, connection) -> None:
        if connection is self.connection:
            self.stop("Basalt disconnected.")

    def connection_error(self, connection, error) -> None:
        if connection is self.connection:
            self.stop(f"Basalt connection error: {error.message}")

    def stop(self, message: str) -> None:
        if self.monitor is not None:
            LOG.info("Sharing stopped")
        self.sharing = False
        self.monitor = None
        self.actions = Actions()
        if self.connecting is not None:
            self.connecting.cancel()
            self.connecting = None
        connection = self.connection
        self.connection = None
        if connection is not None and connection.get_state() == Soup.WebsocketState.OPEN:
            connection.send_text('{"type":"session.stop"}')
            connection.close(Soup.WebsocketCloseCode.NORMAL, None)
        self.preview = None
        self.latest_frame = None
        self.decision_message = ""
        self.last_escape = -2.0
        self.update_proposal()
        self.window.set_accept_focus(True)
        self.share.set_label("Start sharing")
        self.monitors.set_sensitive(True)
        self.goal.set_sensitive(True)
        self.notice(message)

    def hidden(self, *_args) -> None:
        if self.monitor is not None:
            self.stop("Screen sharing paused because the controls were hidden.")

    def quit(self, *_args) -> None:
        self.stop("Screen sharing stopped.")
        GLib.source_remove(self.timer)
        GLib.source_remove(self.input_watch)
        self.screen.disconnect(self.monitor_signal)
        if Gtk.main_level():
            Gtk.main_quit()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8080, help="Basalt's loopback port")
    parser.add_argument("--model", default="Qwen4-35B-A3B", help="Basalt model alias")
    parser.add_argument("--verbose", action="store_true", help="Log session states to the terminal")
    args = parser.parse_args()
    if args.verbose:
        logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S")
    if not 1 <= args.port <= 65535 or not args.model.strip():
        parser.error("supply a port in 1..65535 and a nonblank model alias")
    if os.environ.get("XDG_SESSION_TYPE") == "wayland" or not Gtk.init_check([])[0]:
        print("Start AtomDive from an Ubuntu X11 desktop session.", file=sys.stderr)
        return 1
    display = Gdk.Display.get_default()
    if not isinstance(display, GdkX11.X11Display):
        print("AtomDive needs an X11 display.", file=sys.stderr)
        return 1
    try:
        desktop_input = Input()
    except RuntimeError as error:
        print(error, file=sys.stderr)
        return 1
    try:
        client = Client(display, desktop_input, args.port, args.model)
        client.window.show_all()
        Gtk.main()
    finally:
        desktop_input.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
