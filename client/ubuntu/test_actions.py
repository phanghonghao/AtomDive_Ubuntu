import unittest

from .actions import Actions, Frame, Rectangle


class ActionsTests(unittest.TestCase):
    def setUp(self):
        self.actions = Actions()
        self.frame = Frame(Rectangle(100, 50, 801, 601), Rectangle(100, 50, 200, 100), b"pixels")
        self.actions.awaiting_acceptance.append(self.frame)
        self.actions.accepted(1)
        self.event = {"action_id": "click-1", "frame_id": 1, "action": {"type": "click", "x": 500, "y": 500}}

    def test_click_uses_shared_display_origin_and_expires(self):
        proposal = self.actions.propose(self.event, 2)
        self.assertEqual(proposal.target, (500, 350))
        self.assertTrue(proposal.matches(self.frame, 13))
        self.assertFalse(proposal.matches(self.frame, 14))
        changed = Frame(self.frame.display, self.frame.excluded, b"changed")
        self.assertFalse(proposal.matches(changed, 3))

    def test_click_in_control_region_is_rejected(self):
        self.event["action"].update(x=100, y=100)
        with self.assertRaisesRegex(ValueError, "controls"):
            self.actions.propose(self.event, 2)

    def test_unknown_frame_and_invalid_coordinates_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "expired screen image"):
            self.actions.propose({**self.event, "frame_id": 3}, 2)
        self.event["action"].update(x=True)
        with self.assertRaisesRegex(ValueError, "outside"):
            self.actions.propose(self.event, 2)

    def test_frame_acceptance_requires_the_next_id_and_a_sent_frame(self):
        with self.assertRaisesRegex(ValueError, "frame acknowledgement"):
            self.actions.accepted(2)
        self.actions.awaiting_acceptance.append(self.frame)
        with self.assertRaisesRegex(ValueError, "frame acknowledgement"):
            self.actions.accepted(3)
        self.actions.accepted(2)
        self.assertEqual(self.actions.frames[2], self.frame)

    def test_cancellation_removes_only_the_matching_proposal(self):
        proposal = self.actions.propose(self.event, 2)
        self.assertIsNone(self.actions.take("different"))
        self.assertIs(self.actions.take("click-1"), proposal)
        self.assertIsNone(self.actions.take("click-1"))
