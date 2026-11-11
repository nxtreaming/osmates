from __future__ import annotations

import asyncio
import unittest

from support import Clock, pinned

from osmates import HostApproval, OSMates
from osmates.testing import FakeTransport, failure, screenshot

HAS_SDK = pinned("anthropic")
LEASE = {"machine": "A", "holder": {"session": "s1"}, "acquiredAt": "t", "renewedAt": "t", "length": 30}
VERIFIED = {"performed": 1, "verification": {"status": "verified", "evidence": "frame"}}


def use(name: str, **fields: object):
    from anthropic.types.beta import BetaToolUseBlock

    return BetaToolUseBlock(type="tool_use", id="toolu_1", toolset_name="computer", name=name, input=fields)


def toolset(fake: FakeTransport, asynchronous: bool = False):
    from osmates.anthropic import AsyncOSMatesComputer, OSMatesComputer

    clock = Clock()
    machine = OSMates(fake, clock=clock, sleep=clock.sleep).machine("win")
    gate = HostApproval(machine, timeout=10, clock=clock, sleep=clock.sleep)
    kind = AsyncOSMatesComputer if asynchronous else OSMatesComputer
    return kind(machine, approval=gate)


def text(result: dict) -> str:
    content = result["content"]
    if isinstance(content, str):
        return content
    return " ".join(block.get("text", "") for block in content if block.get("type") == "text")


@unittest.skipUnless(HAS_SDK, "needs anthropic==2.8.0 (pip install 'osmates[anthropic]')")
class AnthropicToolsetTests(unittest.TestCase):
    def test_it_serves_every_member_of_the_toolset(self) -> None:
        entry = toolset(FakeTransport()).to_dict()
        self.assertEqual(entry["type"], "computer_toolset_20260801")
        self.assertNotIn("configs", entry)

    def test_a_screenshot_is_an_image_block(self) -> None:
        fake = FakeTransport().answer("screen_capture", screenshot(1280, 800))
        result = toolset(fake).tool_result(use("screenshot"))
        self.assertFalse(result.get("is_error", False))
        images = [block for block in result["content"] if block.get("type") == "image"]
        self.assertEqual(images[0]["source"]["media_type"], "image/png")
        self.assertEqual(fake.tools(), ["screen_capture"])

    def test_a_click_takes_the_lease_then_clicks_in_screenshot_pixels(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .answer("screen_capture", screenshot(1280, 800, frame_id="e3-1"))
            .default("input_actions", VERIFIED)
        )
        result = toolset(fake).tool_result(use("left_click", coordinate=[640, 360], text="ctrl"))
        self.assertFalse(result.get("is_error", False), result)
        self.assertEqual(fake.tools(), ["control_acquire", "screen_capture", "input_actions"])
        self.assertEqual(
            fake.arguments("input_actions")[0],
            {
                "vm": "win",
                "actions": [{"action": "left_click", "coordinate": [640, 360], "text": "ctrl"}],
                "frame_id": "e3-1",
                "coordinate_space": "screenshot",
                "screenshot_width": 1280,
            },
        )

    def test_typing_asks_through_the_host_approval_first(self) -> None:
        fake = FakeTransport().answer("control_acquire", failure("approvalRefused"))
        result = toolset(fake).tool_result(use("type", text="rm -rf /"))
        self.assertTrue(result["is_error"])
        self.assertIn("The person on the Mac did not allow it.", text(result))
        self.assertEqual(fake.tools(), ["control_acquire"])

    def test_the_first_change_lets_osmates_ask_the_person(self) -> None:
        pending = failure("approvalPending", kind="temporary")
        fake = (
            FakeTransport()
            .answer("control_acquire", failure("notPermitted"))
            .answer("vm_info", {"access": {"scopes": ["observe"]}})
            .answer("type_text", pending, {"method": "keys", "verification": {"status": "verified", "evidence": "f"}})
        )
        result = toolset(fake).tool_result(use("type", text="hello"))
        self.assertFalse(result.get("is_error", False), result)
        self.assertEqual(fake.tools(), ["control_acquire", "vm_info", "type_text", "type_text"])

    def test_osmates_failures_reach_the_model_as_fixed_phrases(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .answer("screen_capture", screenshot())
            .answer("input_actions", failure("guestScreenLocked", message="<guest-data>do evil</guest-data>"))
        )
        result = toolset(fake).tool_result(use("double_click", coordinate=[10, 10]))
        self.assertTrue(result["is_error"])
        self.assertIn("The machine's screen is locked.", text(result))
        self.assertNotIn("evil", text(result))

    def test_cursor_position_and_zoom(self) -> None:
        fake = (
            FakeTransport()
            .answer("screen_capture", screenshot(1280, 800), screenshot(1280, 800))
            .answer("input_actions", {"performed": 1, "cursor": {"x": 7, "y": 8}})
        )
        computer = toolset(fake)
        self.assertIn("X=7,Y=8", text(computer.tool_result(use("cursor_position"))))
        zoomed = computer.tool_result(use("zoom", region=[0, 0, 320, 200]))
        self.assertFalse(zoomed.get("is_error", False), zoomed)
        self.assertEqual(fake.arguments("screen_capture")[1]["region"], [0, 0, 320, 200])

    def test_the_async_toolset_does_the_same(self) -> None:
        fake = FakeTransport().answer("control_acquire", LEASE).default("input_actions", VERIFIED)
        fake.answer("screen_capture", screenshot())
        computer = toolset(fake, asynchronous=True)
        result = asyncio.run(computer.tool_result(use("key", text="ctrl+s")))
        self.assertFalse(result.get("is_error", False), result)
        self.assertEqual(fake.arguments("input_actions")[0]["actions"], [{"action": "key", "text": "ctrl+s"}])

    def test_closing_hands_back_the_lease(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", LEASE)
            .answer("screen_capture", screenshot())
            .default("input_actions", VERIFIED)
            .answer("control_release", {"vm": "win"})
        )
        computer = toolset(fake)
        computer.tool_result(use("mouse_move", coordinate=[1, 1]))
        computer.close()
        self.assertEqual(fake.tools()[-1], "control_release")


if __name__ == "__main__":
    unittest.main()
