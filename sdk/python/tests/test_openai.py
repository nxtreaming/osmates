from __future__ import annotations

import asyncio
import unittest

from support import Clock, pinned

from osmates import HostApproval, OSMates
from osmates.testing import FakeTransport, failure, screenshot

HAS_SDK = pinned("openai")
LEASE = {"machine": "A", "holder": {"session": "s1"}, "acquiredAt": "t", "renewedAt": "t", "length": 30}
VERIFIED = {"performed": 1, "verification": {"status": "verified", "evidence": "frame"}}


def call(*actions: dict):
    from openai.types.responses import ResponseComputerToolCall

    return ResponseComputerToolCall.model_validate(
        {
            "id": "cu_1",
            "call_id": "call_1",
            "type": "computer_call",
            "status": "completed",
            "pending_safety_checks": [],
            "actions": list(actions),
        }
    )


def driver(fake: FakeTransport, asynchronous: bool = False):
    from osmates.openai import AsyncOSMatesComputerDriver, OSMatesComputerDriver

    clock = Clock()
    machine = OSMates(fake, clock=clock, sleep=clock.sleep).machine("win")
    gate = HostApproval(machine, timeout=10, clock=clock, sleep=clock.sleep)
    kind = AsyncOSMatesComputerDriver if asynchronous else OSMatesComputerDriver
    return kind(machine, approval=gate)


@unittest.skipUnless(HAS_SDK, "needs openai==3.49.0 (pip install 'osmates[openai]')")
class OpenAIToolsetTests(unittest.TestCase):
    def test_a_call_runs_each_action_after_its_approval_and_answers_with_a_screenshot(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .default("screen_capture", screenshot(1280, 800, frame_id="e1-2"))
            .default("input_actions", VERIFIED)
            .answer("type_text", {"method": "keys", "verification": {"status": "verified", "evidence": "f"}})
        )
        computer = driver(fake)
        output = computer.toolset().execute(
            call(
                {"type": "click", "button": "left", "x": 100, "y": 200},
                {"type": "type", "text": "notepad"},
                {"type": "keypress", "keys": ["ENTER"]},
            ),
            before_action=computer.before_action,
        )
        self.assertEqual(output["type"], "computer_call_output")
        self.assertTrue(output["output"]["image_url"].startswith("data:image/png;base64,"))
        self.assertEqual(
            fake.tools(),
            ["control_acquire", "screen_capture", "input_actions", "type_text", "input_actions", "screen_capture"],
        )
        self.assertEqual(
            [arguments["actions"] for arguments in fake.arguments("input_actions")],
            [[{"action": "click", "button": "left", "x": 100, "y": 200}], [{"action": "keypress", "keys": ["ENTER"]}]],
        )
        self.assertEqual(fake.arguments("input_actions")[0]["coordinate_space"], "screenshot")

    def test_a_refusal_on_the_mac_stops_the_call_before_any_input(self) -> None:
        fake = FakeTransport().answer("control_acquire", failure("approvalRefused"))
        computer = driver(fake)
        with self.assertRaises(Exception) as raised:
            computer.toolset().execute(call({"type": "type", "text": "x"}), before_action=computer.before_action)
        self.assertIn("did not allow", str(raised.exception))
        self.assertEqual(fake.tools(), ["control_acquire"])

    def test_scroll_drag_and_wait(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .default("screen_capture", screenshot())
            .default("input_actions", VERIFIED)
            .answer("screen_wait", {"frameId": "e1-3"})
        )
        computer = driver(fake)
        computer.toolset().execute(
            call(
                {"type": "scroll", "x": 10, "y": 10, "scroll_x": 0, "scroll_y": 300},
                {"type": "drag", "path": [{"x": 1, "y": 1}, {"x": 20, "y": 30}]},
                {"type": "wait"},
            ),
            before_action=computer.before_action,
        )
        self.assertEqual(
            [arguments["actions"][0]["action"] for arguments in fake.arguments("input_actions")], ["scroll", "drag"]
        )
        self.assertEqual(fake.arguments("screen_wait")[0]["until"], "stable")

    def test_the_async_driver_does_the_same(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .default("screen_capture", screenshot())
            .default("input_actions", VERIFIED)
        )
        computer = driver(fake, asynchronous=True)
        output = asyncio.run(
            computer.toolset().execute(
                call({"type": "double_click", "x": 5, "y": 5}), before_action=computer.before_action
            )
        )
        self.assertEqual(output["call_id"], "call_1")
        self.assertEqual(fake.arguments("input_actions")[0]["actions"][0]["action"], "double_click")


if __name__ == "__main__":
    unittest.main()
