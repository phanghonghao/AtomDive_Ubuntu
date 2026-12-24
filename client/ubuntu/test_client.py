"""Isolated-screen integration tests. Run with xvfb-run and ATOMDIVE_TEST_X11=1."""

import json
import os
import time
import unittest
from ctypes import c_int, c_uint, c_ulong, c_void_p
from io import BytesIO
from unittest.mock import Mock

if os.environ.get("ATOMDIVE_TEST_X11") == "1":
    from PIL import Image

    from .__main__ import Client, Gdk, GLib, Gtk, Input, Soup
    from .actions import Rectangle
    from .x11 import bind


@unittest.skipUnless(os.environ.get("ATOMDIVE_TEST_X11") == "1", "requires an isolated Xvfb display")
class ClientTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(Gtk.init_check([])[0])
        self.server = Soup.Server()
        self.server.add_websocket_handler("/v1/realtime", None, None, self.connected, None)
        self.assertTrue(self.server.listen_local(0, Soup.ServerListenOptions.IPV4_ONLY))
        self.connection = None
        self.controls = []
        self.frames = 0
        self.clicks = 0

        self.target = Gtk.Window(title="Synthetic target")
        self.target_button = Gtk.Button(label="Synthetic target")
        self.target_button.connect("clicked", self.target_clicked)
        self.target.add(self.target_button)
        self.target.set_default_size(160, 120)
        self.target.move(690, 400)
        self.target.show_all()

        self.input = Input()
        port = self.server.get_uris()[0].get_port()
        self.client = Client(Gdk.Display.get_default(), self.input, port, "stub")
        self.client.window.move(0, 0)
        self.client.window.show_all()
        self.client.goal.set_text("Click the synthetic target")
        self.client.share.clicked()
        self.wait_for(lambda: self.frames >= 2)

    def tearDown(self):
        self.client.window.destroy()
        self.target.destroy()
        self.input.close()
        self.server.disconnect()

    def wait_for(self, predicate):
        context = GLib.MainContext.default()
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            while context.pending():
                context.iteration(False)
            if predicate():
                return
            time.sleep(0.01)
        self.fail(f"Timed out with status {self.client.status.get_text()!r} and {self.controls!r}")

    def send(self, kind, **fields):
        self.connection.send_text(json.dumps({"type": kind, **fields}))

    def connected(self, _server, _message, _path, connection, _data):
        self.connection = connection
        self.frames = 0
        connection.connect("message", self.receive)
        self.send("session.created", session={"id": "stub", "model": "stub", "mode": "agent"})

    def receive(self, _connection, kind, data):
        if kind == Soup.WebsocketDataType.BINARY:
            self.packet = data.get_data()
            self.frames += 1
            self.send("input_video_frame.accepted", frame_id=self.frames)
            return
        event = json.loads(data.get_data())
        self.controls.append(event)
        if event["type"] == "session.update":
            self.send("session.updated", session={"id": "stub", "model": "stub", "mode": "agent"})

    def target_clicked(self, _button):
        self.clicks += 1

    def offer_click(self, x=750, y=600):
        self.send("action.created", action_id="test-click", frame_id=self.frames, revision=1,
                  action={"type": "click", "x": x, "y": y})
        self.wait_for(lambda: self.client.approve.get_sensitive())

    def received(self, status):
        return any(event.get("status") == status for event in self.controls)

    def test_waiting_explains_the_next_step_and_preserves_click_approval(self):
        self.send("inference.started", frame_id=self.frames)
        self.wait_for(lambda: "analyzing" in self.client.status.get_text())
        self.send("agent.say", text="Enter the search term by hand.")
        self.send("agent.waiting", frame_id=self.frames, needs_refresh=False, wait_ms=0)
        self.wait_for(lambda: self.client.status.get_text() ==
                      "Waiting for the screen to change.\nEnter the search term by hand.")
        self.offer_click()
        self.send("agent.waiting", frame_id=self.frames, needs_refresh=True, wait_ms=0)
        self.send("inference.started", frame_id=self.frames)
        old_frames = self.frames
        self.wait_for(lambda: self.frames > old_frames)
        self.assertIn("Review the marked target", self.client.status.get_text())
        self.assertTrue(self.client.approve.get_sensitive())

    def test_offset_primary_is_selected_and_removed_display_cancels_approval(self):
        self.client.stop("Changing display layout")
        secondary, primary = Mock(), Mock()
        for monitor, name, bounds in (
            (secondary, "Secondary", Rectangle(0, 0, 600, 768)),
            (primary, "Primary output", Rectangle(600, 0, 424, 768)),
        ):
            monitor.get_geometry.return_value = bounds
            monitor.get_model.return_value = name
            monitor.get_scale_factor.return_value = 1
            monitor.get_width_mm.return_value = 200
            monitor.get_height_mm.return_value = 300
        display = self.client.display = Mock()
        display.get_n_monitors.return_value = 2
        display.get_monitor.side_effect = (secondary, primary).__getitem__
        display.get_primary_monitor.return_value = primary
        self.client.update_displays()
        self.assertEqual(self.client.display_count.get_text(), "Displays: 2")
        self.assertEqual(self.client.monitors.get_active(), 1)
        self.assertIn("(secondary)", self.client.monitors.get_model()[0][0])
        self.assertEqual(self.client.monitors.get_active_text(),
                         "Display 2 (primary) · Primary output · 424 × 768 · 14.2 in")

        self.client.share.clicked()
        self.wait_for(lambda: self.client.sharing and self.client.actions.last_frame_id >= 2)
        with Image.open(BytesIO(self.packet)) as image:
            self.assertEqual(image.size, (424, 768))
        self.offer_click(x=350, y=600)
        self.assertEqual(self.client.actions.proposal.target, (748, 460))
        self.client.approve.clicked()
        self.wait_for(lambda: self.received("started"))

        display.get_n_monitors.return_value = 1
        display.get_primary_monitor.return_value = secondary
        self.send("action.acknowledged", action_id="test-click", status="started")
        self.wait_for(lambda: not self.client.sharing and self.received("cancelled"))
        self.assertEqual(self.clicks, 0)
        self.assertIsNone(self.client.actions.proposal)
        self.assertEqual(self.client.display_count.get_text(), "Displays: 1")
        self.assertIn("(primary) · Secondary", self.client.monitors.get_active_text())

    def test_user_approval_and_server_ack_gate_the_x11_click(self):
        self.offer_click()
        self.assertEqual(self.clicks, 0)
        self.client.approve.clicked()
        self.wait_for(lambda: self.received("started"))
        self.assertEqual(self.clicks, 0)
        self.send("action.acknowledged", action_id="test-click", status="started")
        self.wait_for(lambda: self.received("completed") and self.clicks == 1)
        self.assertTrue(self.client.sharing)
        outside_input = Input()
        try:
            outside_input.click(970, 700)
        finally:
            outside_input.close()
        self.wait_for(lambda: not self.client.sharing)
        self.assertIsNone(self.client.preview)

    def test_screen_changes_cancel_an_approved_click(self):
        self.offer_click()
        self.client.approve.clicked()
        self.wait_for(lambda: self.received("started"))
        self.target_button.set_label("Changed target")
        self.wait_for(lambda: self.received("cancelled"))
        self.send("action.acknowledged", action_id="test-click", status="started")
        old_frames = self.frames
        self.wait_for(lambda: self.frames > old_frames)
        self.assertFalse(self.received("completed"))
        self.assertEqual(self.clicks, 0)

    def test_double_escape_pauses_sharing_and_revokes_proposal(self):
        self.offer_click()
        outside_input = Input()
        try:
            send_key = bind(outside_input.xtest, "XTestFakeKeyEvent", c_int, c_void_p, c_uint, c_int, c_ulong)

            def press_escape():
                self.assertTrue(send_key(outside_input.display, outside_input.escape, 1, 0))
                self.assertTrue(send_key(outside_input.display, outside_input.escape, 0, 0))
                outside_input.sync(outside_input.display, 0)

            press_escape()
            self.wait_for(lambda: self.received("cancelled"))
            self.assertTrue(self.client.sharing)
            press_escape()
            self.wait_for(lambda: not self.client.sharing)
        finally:
            outside_input.close()
        self.assertIsNone(self.client.preview)
        self.assertEqual(self.clicks, 0)
