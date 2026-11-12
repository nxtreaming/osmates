from __future__ import annotations

import unittest

from support import Clock

from osmates import HostApproval, OSMates
from osmates.testing import FakeTransport, failure

LEASE = {"machine": "A", "holder": {"session": "s1"}, "acquiredAt": "t", "renewedAt": "t", "length": 30}


def approval(fake: FakeTransport, timeout: float = 600) -> tuple:
    clock = Clock()
    machine = OSMates(fake, clock=clock, sleep=clock.sleep).machine("win")
    return HostApproval(machine, timeout=timeout, poll=2, clock=clock, sleep=clock.sleep), clock


class HostApprovalTests(unittest.TestCase):
    def test_reading_the_screen_takes_no_lease(self) -> None:
        fake = FakeTransport()
        gate, _ = approval(fake)
        for action in ("screenshot", "zoom", "cursor_position", "wait"):
            self.assertTrue(gate.confirm(action))
        self.assertEqual(fake.calls, [])

    def test_a_change_takes_the_lease_once(self) -> None:
        fake = FakeTransport().answer("control_acquire", LEASE)
        gate, _ = approval(fake)
        self.assertTrue(gate.confirm("left_click"))
        self.assertTrue(gate.confirm("type"))
        self.assertEqual(fake.calls, [("control_acquire", {"vm": "win", "wait_seconds": 30})])
        self.assertTrue(gate.driving)

    def test_it_waits_while_the_person_has_the_machine(self) -> None:
        paused = failure("controlPausedByPerson", kind="temporary")
        fake = FakeTransport().answer("control_acquire", paused, paused, LEASE)
        gate, clock = approval(fake)
        self.assertTrue(gate.confirm("key"))
        self.assertEqual(clock.slept, [2, 2])

    def test_it_refuses_when_the_person_keeps_the_machine(self) -> None:
        fake = FakeTransport({"control_acquire": failure("controlPausedByPerson", kind="temporary")})
        gate, _ = approval(fake, timeout=10)
        self.assertFalse(gate.confirm("type"))
        self.assertEqual(gate.reason, "The person on the Mac has the machine.")

    def test_another_session_or_a_refusal_refuses(self) -> None:
        for code, reason in (
            ("controlHeld", "Another agent's session drives the machine."),
            ("approvalRefused", "The person on the Mac did not allow it."),
            ("approvalExpired", "Nobody answered OSMates' question on the Mac."),
        ):
            fake = FakeTransport().answer("control_acquire", failure(code))
            gate, _ = approval(fake)
            self.assertFalse(gate.confirm("left_click"), code)
            self.assertEqual(gate.reason, reason)

    def test_nothing_allowed_yet_lets_the_call_ask_the_person(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", failure("notPermitted"))
            .answer("vm_info", {"access": {"scopes": ["observe"], "folders": [], "isCreator": False}})
        )
        gate, _ = approval(fake)
        self.assertTrue(gate.confirm("left_click"))
        self.assertFalse(gate.driving)
        self.assertEqual(fake.tools(), ["control_acquire", "vm_info"])

    def test_a_refusal_with_a_changing_scope_held_is_the_profile(self) -> None:
        fake = (
            FakeTransport()
            .answer("control_acquire", failure("notPermitted"))
            .answer("vm_info", {"access": {"scopes": ["observe", "exec_user"]}})
        )
        gate, _ = approval(fake)
        self.assertFalse(gate.confirm("left_click"))

    def test_a_lease_failure_takes_the_lease_again(self) -> None:
        fake = FakeTransport().answer("control_acquire", LEASE, LEASE)
        gate, _ = approval(fake)
        gate.confirm("left_click")
        gate.failed(failure("controlPausedByPerson", kind="temporary"))
        gate.confirm("left_click")
        self.assertEqual(fake.tools(), ["control_acquire", "control_acquire"])

    def test_a_performed_change_counts_as_driving(self) -> None:
        gate, _ = approval(FakeTransport())
        gate.performed("screenshot")
        self.assertFalse(gate.driving)
        gate.performed("left_click")
        self.assertTrue(gate.driving)


if __name__ == "__main__":
    unittest.main()
