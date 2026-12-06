from __future__ import annotations

import base64
import unittest

from support import Clock

from osmates import ApprovalPendingError, OSMates, errors
from osmates.testing import FakeTransport, exec_result, failure, screenshot


def client(transport: FakeTransport, clock: Clock | None = None) -> OSMates:
    clock = clock or Clock()
    return OSMates(transport, clock=clock, sleep=clock.sleep)


class ApprovalWaitTests(unittest.TestCase):
    def test_a_pending_question_is_asked_again_until_the_person_answers(self) -> None:
        pending = failure("approvalPending", kind="temporary")
        fake = FakeTransport().answer("vm_info", pending, pending, {"status": {"name": "dev"}})
        content = client(fake).call("vm_info", {"vm": "dev"})
        self.assertEqual(content, {"status": {"name": "dev"}})
        self.assertEqual(fake.arguments("vm_info"), [{"vm": "dev"}] * 3)

    def test_it_stops_asking_when_the_question_would_have_expired(self) -> None:
        clock = Clock()
        fake = FakeTransport({"vm_info": failure("approvalPending", kind="temporary")})
        osmates = OSMates(fake, approval_timeout=5, clock=clock, sleep=clock.sleep)
        with self.assertRaises(ApprovalPendingError):
            osmates.call("vm_info", {"vm": "dev"})
        self.assertEqual(len(fake.calls), 6)

    def test_a_refusal_is_not_asked_again(self) -> None:
        fake = FakeTransport().answer("input_actions", failure("approvalRefused"))
        with self.assertRaises(errors.ApprovalRefusedError):
            client(fake).call("input_actions", {"vm": "dev", "actions": []})
        self.assertEqual(len(fake.calls), 1)


class JobTests(unittest.TestCase):
    def test_a_long_call_follows_its_job(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_create", {"job": "job-1", "state": "running"})
            .answer("job_status", {"job": "job-1", "state": "running"}, {"job": "job-1", "name": "web", "id": "x"})
        )
        machine = client(fake).create("web", image="debian-13", cpus=2)
        self.assertEqual(machine.name, "web")
        self.assertEqual(
            fake.arguments("vm_create"), [{"name": "web", "image": "debian-13", "cpus": 2, "wait_seconds": 30}]
        )
        self.assertEqual(fake.arguments("job_status"), [{"job": "job-1", "wait_seconds": 30}] * 2)

    def test_a_failed_job_raises(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_delete", {"job": "job-2", "state": "running"})
            .answer("job_status", failure("machineBeingDeleted", job="job-2", state="failed"))
        )
        with self.assertRaises(errors.OSMatesError) as raised:
            client(fake).machine("dev").delete()
        self.assertEqual(raised.exception.job, "job-2")


class MachineTests(unittest.TestCase):
    def test_lists_machines_and_templates(self) -> None:
        listing = {
            "machines": [{"name": "dev", "id": "A", "state": "running", "canSuspend": True, "updatedAt": "t"}],
            "templates": [{"name": "base", "id": "B", "operatingSystem": "windows", "machines": []}],
            "creations": [],
        }
        fake = FakeTransport({"vm_list": listing})
        osmates = client(fake)
        self.assertEqual([(m.name, m.state) for m in osmates.machines()], [("dev", "running")])
        self.assertEqual([(t.name, t.operating_system) for t in osmates.templates()], [("base", "windows")])
        self.assertEqual(fake.arguments("vm_list")[0], {"include_stopped": True})

    def test_a_machine_from_a_template_is_its_clone(self) -> None:
        fake = FakeTransport().answer("vm_clone", {"name": "web", "id": "C"})
        machine = client(fake).create("web", template="base", ephemeral=True)
        self.assertEqual(machine.name, "web")
        self.assertEqual(fake.arguments("vm_clone"), [{"source": "base", "name": "web", "ephemeral": True}])

    def test_an_image_and_a_template_together_are_refused(self) -> None:
        with self.assertRaises(ValueError):
            client(FakeTransport()).create("web", image="debian-13", template="base")

    def test_clone_without_a_source_takes_the_template_for_agents(self) -> None:
        fake = FakeTransport().answer("vm_clone", {"name": "scratch"})
        client(fake).clone(None, "scratch", preset="agent-sandbox")
        self.assertEqual(fake.arguments("vm_clone"), [{"name": "scratch", "preset": "agent-sandbox"}])

    def test_lifecycle_calls(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_start", {"name": "dev", "id": "A", "state": "running", "job": "j"})
            .answer("vm_snapshot", {"name": "clean", "id": "S", "includesMemory": True, "createdAt": "t"})
            .answer("vm_snapshots", {"snapshots": [{"record": {"name": "clean", "id": "S"}, "hasScreen": True}]})
            .answer("vm_revert", {"job": "j", "status": {}})
            .answer("vm_stop", {"outcome": "shutdown"})
        )
        machine = client(fake).machine("dev")
        self.assertEqual(machine.start(open_window=False, wait_for="agent").state, "running")
        self.assertTrue(machine.snapshot("clean", include_memory=True).includes_memory)
        self.assertEqual([s.name for s in machine.snapshots()], ["clean"])
        machine.revert("clean")
        self.assertEqual(machine.stop().outcome, "shutdown")
        self.assertEqual(
            fake.calls,
            [
                ("vm_start", {"name": "dev", "open_window": False, "wait_for": "agent", "wait_seconds": 30}),
                ("vm_snapshot", {"vm": "dev", "name": "clean", "include_memory": True, "wait_seconds": 30}),
                ("vm_snapshots", {"vm": "dev"}),
                ("vm_revert", {"vm": "dev", "snapshot": "clean", "wait_seconds": 30}),
                ("vm_stop", {"vm": "dev"}),
            ],
        )


class ExecTests(unittest.TestCase):
    def test_a_program_returns_its_status_and_output(self) -> None:
        fake = FakeTransport().answer("vm_exec", exec_result("hello\n", exit_code=3))
        result = client(fake).machine("dev").exec(["sh", "-c", "echo hello; exit 3"], env={"A": "1"}, cwd="/tmp")
        self.assertEqual((result.exit_code, result.stdout, result.ok), (3, b"hello\n", False))
        self.assertEqual(
            fake.arguments("vm_exec"),
            [
                {
                    "vm": "dev",
                    "argv": ["sh", "-c", "echo hello; exit 3"],
                    "cwd": "/tmp",
                    "env": ["A=1"],
                    "timeout_seconds": 600,
                    "wait_seconds": 30,
                }
            ],
        )

    def test_output_past_what_the_result_shows_is_read_from_the_job(self) -> None:
        first = exec_result("a" * 10)
        first["stdout"]["bytes"] = 25
        fake = (
            FakeTransport()
            .answer("vm_exec", first)
            .answer(
                "job_output",
                {
                    "job": "job-1",
                    "data": {"guestData": "b" * 10, "bytes": 10, "shown": 10},
                    "nextOffset": 20,
                    "end": False,
                },
                {
                    "job": "job-1",
                    "data": {
                        "guestData": base64.b64encode(b"\x1b[0m!").decode(),
                        "encoding": "base64",
                        "bytes": 5,
                        "shown": 5,
                    },
                    "nextOffset": 25,
                    "end": True,
                },
            )
        )
        result = client(fake).machine("dev").exec(["cat", "big"])
        self.assertEqual(result.stdout, b"a" * 10 + b"b" * 10 + b"\x1b[0m!")
        self.assertEqual(
            fake.arguments("job_output"),
            [
                {"job": "job-1", "stream": "stdout", "offset": 10, "max_bytes": 32768},
                {"job": "job-1", "stream": "stdout", "offset": 20, "max_bytes": 32768},
            ],
        )

    def test_base64_output_is_decoded(self) -> None:
        result = exec_result()
        result["stderr"] = {
            "guestData": base64.b64encode(b"\x00\x01").decode(),
            "encoding": "base64",
            "bytes": 2,
            "shown": 2,
        }
        fake = FakeTransport().answer("vm_exec", result)
        self.assertEqual(client(fake).machine("dev").exec(["x"]).stderr, b"\x00\x01")

    def test_no_time_limit_runs_in_the_background(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-9", "state": "running"})
            .answer("job_status", {"job": "job-9", "state": "running"}, exec_result("done", job="job-9"))
        )
        result = client(fake).machine("dev").exec(["make"], timeout=None)
        self.assertEqual(result.stdout, b"done")
        self.assertEqual(fake.arguments("vm_exec"), [{"vm": "dev", "argv": ["make"], "background": True}])

    def test_a_limit_past_an_hour_cancels_the_job_at_its_end(self) -> None:
        clock = Clock()
        clock.now = 0

        def running(arguments: dict) -> dict:
            clock.now += 2000
            return {"job": "job-5", "state": "running"}

        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-5", "state": "running"})
            .answer("job_status", running, running, failure("jobCancelled", job="job-5", state="cancelled"))
            .answer("job_cancel", {"job": "job-5", "state": "cancelled"})
            .default(
                "job_output",
                {"job": "job-5", "data": {"guestData": "", "bytes": 0, "shown": 0}, "nextOffset": 0, "end": True},
            )
        )
        result = client(fake, clock).machine("dev").exec(["sleep", "9999"], timeout=4000)
        self.assertTrue(result.timed_out)
        self.assertIn("job_cancel", fake.tools())
        self.assertEqual(fake.arguments("vm_exec")[0]["background"], True)
        self.assertNotIn("timeout_seconds", fake.arguments("vm_exec")[0])

    def test_a_job_timeout_bounds_each_wait_it_asks_for(self) -> None:
        clock = Clock()

        def running(arguments: dict) -> dict:
            clock.now += arguments["wait_seconds"]
            return {"job": "job-6", "state": "running"}

        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-6", "state": "running"})
            .answer("job_status", running, failure("jobCancelled", job="job-6", state="cancelled"))
            .answer("job_cancel", {"job": "job-6", "state": "cancelled"})
            .default(
                "job_output",
                {"job": "job-6", "data": {"guestData": "", "bytes": 0, "shown": 0}, "nextOffset": 0, "end": True},
            )
        )
        started = client(fake, clock).machine("dev").start_exec(["sleep", "9999"])
        result = started.result(timeout=5)
        self.assertTrue(result.timed_out)
        self.assertEqual([arguments["wait_seconds"] for arguments in fake.arguments("job_status")], [5, 0])

    def test_a_started_program_runs_on_as_a_job_until_its_result_is_asked(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-3", "state": "running"})
            .answer("job_status", {"job": "job-3", "state": "running"}, exec_result("out", exit_code=2, job="job-3"))
        )
        started = client(fake).machine("dev").start_exec(["sh", "-c", "exit 2"], stdin="in", user="dev", timeout=90.5)
        self.assertEqual(started.job, "job-3")
        self.assertEqual(
            fake.arguments("vm_exec"),
            [
                {
                    "vm": "dev",
                    "argv": ["sh", "-c", "exit 2"],
                    "user": "dev",
                    "stdin": "in",
                    "timeout_seconds": 91,
                    "background": True,
                }
            ],
        )
        self.assertNotIn("job_status", fake.tools())
        result = started.result()
        self.assertEqual((result.exit_code, result.stdout, result.job), (2, b"out", "job-3"))
        self.assertEqual(fake.arguments("job_status"), [{"job": "job-3", "wait_seconds": 30}] * 2)

    def test_a_cancelled_program_raises_when_its_result_is_asked(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-4", "state": "running"})
            .answer("job_cancel", {"job": "job-4", "state": "cancelled"})
            .answer("job_status", failure("jobCancelled", job="job-4", state="cancelled"))
        )
        started = client(fake).machine("dev").start_exec(["sleep", "60"])
        started.cancel()
        with self.assertRaises(errors.JobCancelledError):
            started.result()
        self.assertEqual(fake.arguments("job_cancel"), [{"job": "job-4"}])
        self.assertNotIn("timeout_seconds", fake.arguments("vm_exec")[0])

    def test_a_start_past_what_vm_exec_limits_is_refused_before_any_call(self) -> None:
        fake = FakeTransport()
        with self.assertRaises(ValueError):
            client(fake).machine("dev").start_exec(["make"], timeout=3601)
        self.assertEqual(fake.calls, [])

    def test_run_copies_in_and_out(self) -> None:
        answer = {**exec_result("ok"), "clone": "dev-run-1", "machine": "dev", "copiedOut": []}
        fake = FakeTransport().answer("vm_run", answer)
        result = client(fake).run(
            ["make", "test"],
            source="dev",
            copy_in=[("/Users/me/src", "/srv/src")],
            copy_out=[("/srv/out", "/Users/me/out")],
        )
        self.assertEqual((result.clone, result.exit_code), ("dev-run-1", 0))
        self.assertEqual(
            fake.arguments("vm_run"),
            [
                {
                    "argv": ["make", "test"],
                    "source": "dev",
                    "copy_in": [{"host_path": "/Users/me/src", "guest_path": "/srv/src"}],
                    "copy_out": [{"guest_path": "/srv/out", "host_path": "/Users/me/out"}],
                    "wait_seconds": 30,
                }
            ],
        )


class ScreenAndInputTests(unittest.TestCase):
    def test_a_screenshot_carries_its_image_and_frame(self) -> None:
        fake = FakeTransport().answer("screen_capture", screenshot(1280, 800, frame_id="e2-7"))
        shot = client(fake).machine("win").screenshot(max_long_edge=1280, format="png")
        self.assertEqual((shot.width, shot.height, shot.frame_id, shot.display_width), (1280, 800, "e2-7", 1920))
        self.assertTrue(shot.data_url().startswith("data:image/png;base64,"))
        self.assertEqual(fake.arguments("screen_capture"), [{"vm": "win", "max_long_edge": 1280, "format": "png"}])

    def test_input_builds_the_actions_osmates_agent_builds(self) -> None:
        fake = FakeTransport(
            {"input_actions": {"performed": 1, "verification": {"status": "verified", "evidence": "x"}}}
        )
        machine = client(fake).machine("alpine")
        machine.click(10, 20, frame_id="5e0c9b21-1")
        machine.click(10, 20, button="right", count=2, holding="shift")
        machine.move(30, 40)
        machine.drag([(1, 2), (3, 4)], holding="ctrl+alt")
        machine.scroll(50, 60, dy=-2)
        machine.key("ctrl+s", repeat=2)
        self.assertEqual(
            [arguments["actions"] for arguments in fake.arguments("input_actions")],
            [
                [{"action": "click", "coordinate": [10, 20]}],
                [{"action": "double_click", "coordinate": [10, 20], "button": "right", "keys": ["shift"]}],
                [{"action": "mouse_move", "coordinate": [30, 40]}],
                [{"action": "left_click_drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["ctrl", "alt"]}],
                [{"action": "scroll", "coordinate": [50, 60], "scroll_x": 0, "scroll_y": -200}],
                [{"action": "key", "text": "ctrl+s", "repeat": 2}],
            ],
        )
        self.assertEqual(fake.arguments("input_actions")[0]["frame_id"], "5e0c9b21-1")

    def test_typing_goes_through_type_text(self) -> None:
        fake = FakeTransport().answer(
            "type_text", {"method": "keys", "verification": {"status": "unverified", "evidence": ""}}
        )
        typed = client(fake).machine("win").type_text("hello", submit=True)
        self.assertEqual(
            (typed.method, typed.verification.status if typed.verification else None), ("keys", "unverified")
        )
        self.assertEqual(fake.arguments("type_text"), [{"vm": "win", "text": "hello", "submit": True}])

    def test_bad_input_is_refused_before_any_call(self) -> None:
        machine = client(FakeTransport()).machine("win")
        with self.assertRaises(ValueError):
            machine.click(1, 1, count=4)
        with self.assertRaises(ValueError):
            machine.drag([(1, 1)])
        with self.assertRaises(ValueError):
            machine.key()


if __name__ == "__main__":
    unittest.main()
