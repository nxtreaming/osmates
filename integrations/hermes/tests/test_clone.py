from __future__ import annotations

import re
import unittest

from support import Clock, client, machine_answers, submodule

from osmates import ApprovalRefusedError, InterruptedCallError, OSMatesError
from osmates.testing import FakeTransport, exec_result, failure

clone = submodule("clone")


def made(fake: FakeTransport, **options: object):
    clock = Clock()
    return clone.TaskClone.make(client(fake), task_id="sess-1", clock=clock, sleep=clock.sleep, **options)


class NameTests(unittest.TestCase):
    def test_a_clone_is_named_after_its_task_within_osmates_rules(self) -> None:
        name = clone.clone_name("cron:Nightly Build:" + "x" * 80)
        self.assertRegex(name, r"^hermes-cron-nightly-build-x+-[0-9a-f]{8}$")
        self.assertLessEqual(len(name), 63)
        self.assertNotEqual(clone.clone_name("t"), clone.clone_name("t"))
        self.assertRegex(clone.clone_name("::"), r"^hermes-[0-9a-f]{8}$")


class MakeTests(unittest.TestCase):
    def test_a_task_gets_an_ephemeral_clone_bound_to_this_session(self) -> None:
        fake = machine_answers(FakeTransport(), home="/home/dev")
        task = made(fake, source="debian", user="dev")
        arguments = fake.arguments("vm_clone")[0]
        self.assertEqual(arguments["source"], "debian")
        self.assertTrue(arguments["ephemeral"])
        self.assertTrue(arguments["bind_to_session"])
        self.assertNotIn("preset", arguments)
        self.assertTrue(re.match(r"^hermes-sess-1-[0-9a-f]{8}$", arguments["name"]))
        self.assertEqual(task.name, arguments["name"])
        self.assertEqual(
            fake.arguments("vm_start"),
            [{"name": task.name, "open_window": False, "wait_for": "agent", "wait_seconds": 30}],
        )
        self.assertEqual(fake.arguments("vm_exec")[0]["user"], "dev")
        self.assertEqual(task.home, "/home/dev")

    def test_a_sandbox_and_a_snapshot_reach_the_clone(self) -> None:
        fake = machine_answers(FakeTransport())
        made(fake, source="mac", snapshot="clean", sandbox=True)
        arguments = fake.arguments("vm_clone")[0]
        self.assertEqual((arguments["snapshot"], arguments["preset"]), ("clean", "agent-sandbox"))

    def test_no_machine_clones_the_template_for_agents(self) -> None:
        fake = machine_answers(FakeTransport())
        made(fake, source=None)
        self.assertNotIn("source", fake.arguments("vm_clone")[0])

    def test_a_clone_that_does_not_start_is_deleted(self) -> None:
        fake = machine_answers(FakeTransport()).answer("vm_start", failure("guestAgentNeverAnswered"))
        with self.assertRaises(OSMatesError):
            made(fake, source="debian")
        name = fake.arguments("vm_clone")[0]["name"]
        self.assertEqual(fake.tools()[-2:], ["vm_stop", "vm_delete"])
        self.assertEqual(fake.arguments("vm_stop"), [{"vm": name, "force": True}])

    def test_a_clone_whose_home_cannot_be_read_is_deleted(self) -> None:
        fake = machine_answers(FakeTransport(), home_result=exec_result("", "sh: not found", exit_code=127))
        with self.assertRaises(OSMatesError):
            made(fake, source="debian")
        self.assertIn("vm_delete", fake.tools())

    def test_an_interrupt_while_starting_deletes_the_clone(self) -> None:
        def interrupted(arguments: dict) -> dict:
            raise KeyboardInterrupt

        fake = machine_answers(FakeTransport()).answer("vm_start", interrupted)
        with self.assertRaises(KeyboardInterrupt):
            made(fake, source="debian")
        self.assertEqual(fake.tools()[-2:], ["vm_stop", "vm_delete"])

    def test_a_clone_call_cut_off_on_its_way_back_is_cleaned_up_by_name(self) -> None:
        fake = machine_answers(FakeTransport()).answer("vm_clone", InterruptedCallError("vm_clone timed out"))
        with self.assertRaises(InterruptedCallError):
            made(fake, source="debian")
        self.assertEqual(fake.tools(), ["vm_clone", "vm_stop", "vm_delete"])

    def test_a_refused_clone_leaves_nothing_to_delete(self) -> None:
        fake = machine_answers(FakeTransport()).answer("vm_clone", failure("approvalRefused"))
        with self.assertRaises(ApprovalRefusedError):
            made(fake, source="debian")
        self.assertEqual(fake.tools(), ["vm_clone"])


class DeleteTests(unittest.TestCase):
    def task(self, fake: FakeTransport):
        return made(machine_answers(fake), source="debian")

    def test_delete_stops_the_clone_at_once_and_deletes_it_once(self) -> None:
        fake = FakeTransport().answer("vm_delete", {"job": "j", "deleted": True})
        task = self.task(fake)
        task.delete()
        task.delete()
        self.assertEqual(fake.tools().count("vm_stop"), 1)
        self.assertEqual(fake.arguments("vm_delete"), [{"vm": task.name, "wait_seconds": 30}])

    def test_a_clone_osmates_already_deleted_counts_as_gone(self) -> None:
        fake = FakeTransport().answer("vm_stop", failure("noSuchMachine"))
        task = self.task(fake)
        task.delete()
        self.assertNotIn("vm_delete", fake.tools())

    def test_delete_waits_while_the_forced_stop_is_still_deleting_it(self) -> None:
        fake = FakeTransport().answer(
            "vm_delete",
            failure("machineBeingDeleted"),
            failure("machineRunning", kind="wrongInput"),
            failure("noSuchMachine", kind="wrongInput"),
        )
        task = self.task(fake)
        self.assertTrue(clone.remove(task.machine, clock=Clock(), sleep=lambda seconds: None))
        self.assertEqual(fake.tools().count("vm_delete"), 3)

    def test_a_failed_delete_is_logged_with_the_command_that_finishes_it(self) -> None:
        fake = FakeTransport().answer("vm_delete", failure("noSpace", message="The disk is full."))
        task = self.task(fake)
        with self.assertLogs(clone.logger, "WARNING") as logged:
            task.delete()
        self.assertIn(f"osmates vm delete {task.name}", logged.output[0])
        self.assertIn("The disk is full.", logged.output[0])

    def test_a_delete_that_never_ends_gives_up_at_its_limit(self) -> None:
        clock = Clock()
        fake = FakeTransport()
        task = self.task(fake)
        fake.default("vm_delete", failure("machineBeingDeleted"))
        with self.assertRaises(OSMatesError):
            clone.remove(task.machine, clock=clock, sleep=clock.sleep, wait=10)
        self.assertEqual(fake.tools().count("vm_delete"), 11)


if __name__ == "__main__":
    unittest.main()
