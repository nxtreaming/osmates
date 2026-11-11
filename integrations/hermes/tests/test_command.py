from __future__ import annotations

import threading
import time
import unittest

from support import HostGuest, client, submodule

from osmates import ExecResult
from osmates.testing import FakeTransport, exec_result, failure

clone = submodule("clone")
LIMIT = 10


def task(fake: FakeTransport, *, user: str | None = None):
    return clone.TaskClone(client(fake).machine("hermes-t-1"), source="debian", user=user, home="/root")


def finish(command, limit: float = LIMIT) -> tuple[str, int]:
    box: dict = {}
    reader = threading.Thread(target=lambda: box.setdefault("output", command.stdout.read()), daemon=True)
    reader.start()
    reader.join(limit)
    if reader.is_alive():
        raise AssertionError("The command's output never ended.")
    command.wait(limit)
    command.stdout.close()
    return box["output"], command.returncode


def eventually(check, limit: float = LIMIT) -> bool:
    deadline = time.monotonic() + limit
    while not check() and time.monotonic() < deadline:
        time.sleep(0.02)
    return bool(check())


def started(command, limit: float = LIMIT) -> str:
    ready = threading.Event()
    for _ in range(int(limit / 0.05)):
        if command.job is not None:
            return command.job
        ready.wait(0.05)
    raise AssertionError("The command's job never started.")


class ArgumentTests(unittest.TestCase):
    def test_a_command_runs_in_bash_with_both_streams_on_one(self) -> None:
        self.assertEqual(
            clone.shell_argv("echo hi", login=False),
            ["sh", "-c", 'exec 2>&1; exec "$@"', "sh", "bash", "-c", "echo hi"],
        )
        self.assertEqual(clone.shell_argv("x", login=True)[4:], ["bash", "-l", "-c", "x"])

    def test_statuses_read_as_a_shell_gives_them(self) -> None:
        def result(exit_code: int | None, *, signal: int | None = None, timed_out: bool = False) -> ExecResult:
            return ExecResult(exit_code, b"", b"", timed_out, signal, "job-1", {})

        self.assertEqual(clone.exit_status(result(3)), 3)
        self.assertEqual(clone.exit_status(result(None, signal=9)), 137)
        self.assertEqual(clone.exit_status(result(None, timed_out=True)), 124)
        self.assertEqual(clone.exit_status(result(None)), 125)

    def test_the_guest_limit_comes_after_hermes_own(self) -> None:
        self.assertEqual(clone.guest_limit(180), 185)
        self.assertIsNone(clone.guest_limit(3599))
        self.assertIsNone(clone.guest_limit(None))
        self.assertIsNone(clone.guest_limit(0))


class CommandTests(unittest.TestCase):
    def test_a_command_starts_as_a_job_and_hands_its_output_and_status_to_hermes(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-7", "state": "running"})
            .answer("job_status", exec_result("out\n", "late\n", exit_code=4, job="job-7"))
        )
        command = task(fake, user="dev").run("printf out", login=True, timeout=30, stdin="data")
        output, status = finish(command)
        self.assertEqual((output, status), ("out\nlate\n", 4))
        self.assertEqual(command.job, "job-7")
        started = fake.arguments("vm_exec")[-1]
        self.assertEqual(
            started,
            {
                "vm": started["vm"],
                "argv": clone.shell_argv("printf out", login=True),
                "user": "dev",
                "stdin": "data",
                "timeout_seconds": 35,
                "background": True,
            },
        )

    def test_poll_says_nothing_until_the_program_ends(self) -> None:
        release = threading.Event()

        def running(arguments: dict) -> dict:
            release.wait(LIMIT)
            return exec_result("done", job="job-1")

        fake = FakeTransport().answer("vm_exec", {"job": "job-1", "state": "running"}).answer("job_status", running)
        command = task(fake).run("sleep 1")
        self.assertIsNone(command.poll())
        release.set()
        self.assertEqual(finish(command), ("done", 0))
        self.assertEqual(command.poll(), 0)

    def test_kill_cancels_the_running_job(self) -> None:
        fake = FakeTransport()
        guest = HostGuest(fake)
        self.addCleanup(guest.close)
        command = task(fake).run("sleep 30")
        job = started(command)
        command.kill()
        self.assertEqual(command.poll(), clone.CANCELLED)
        self.assertEqual(finish(command), ("", clone.CANCELLED))
        self.assertEqual(fake.arguments("job_cancel"), [{"job": job}])
        self.assertTrue(guest.stopped())

    def test_a_kill_before_the_job_starts_cancels_it_once_it_has(self) -> None:
        release = threading.Event()

        def starting(arguments: dict) -> dict:
            release.wait(LIMIT)
            return {"job": "job-2", "state": "running"}

        fake = (
            FakeTransport()
            .answer("vm_exec", starting)
            .answer("job_cancel", {"job": "job-2", "state": "cancelled"})
            .answer("job_status", failure("jobCancelled", job="job-2", state="cancelled"))
        )
        command = task(fake).run("make")
        command.kill()
        self.assertEqual(finish(command), ("", clone.CANCELLED))
        self.assertNotIn("job_cancel", fake.tools())
        release.set()
        self.assertTrue(eventually(lambda: "job_cancel" in fake.tools()))
        self.assertEqual(fake.arguments("job_cancel"), [{"job": "job-2"}])

    def test_a_job_someone_else_cancelled_says_so(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-3", "state": "running"})
            .answer("job_status", failure("jobCancelled", job="job-3", state="cancelled"))
        )
        output, status = finish(task(fake).run("make"))
        self.assertEqual(status, clone.CANCELLED)
        self.assertIn("cancelled", output)

    def test_a_command_osmates_cannot_run_fails_with_its_reason(self) -> None:
        fake = FakeTransport().answer("vm_exec", failure("machineNotRunning", message="debian-x is not running."))
        output, status = finish(task(fake).run("ls"))
        self.assertEqual(status, clone.CANNOT_RUN)
        self.assertIn("debian-x is not running.", output)

    def test_output_larger_than_a_pipe_arrives_whole(self) -> None:
        big = "x" * 300_000
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-4", "state": "running"})
            .answer("job_status", exec_result(big, job="job-4"))
        )
        self.assertEqual(finish(task(fake).run("yes")), (big, 0))

    def test_the_host_guest_runs_the_program_it_is_given(self) -> None:
        fake = FakeTransport()
        self.addCleanup(HostGuest(fake).close)
        output, status = finish(task(fake).run("echo out; echo err >&2; exit 3"))
        self.assertEqual((output, status), ("out\nerr\n", 3))


if __name__ == "__main__":
    unittest.main()
