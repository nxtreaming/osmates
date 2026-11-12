from __future__ import annotations

import threading
import time
import unittest

from support import HAS_HERMES, NEEDS_HERMES, HermesHome, HostGuest, client, machine_answers, submodule

from osmates.testing import FakeTransport

LIMIT = 30


@unittest.skipUnless(HAS_HERMES, NEEDS_HERMES)
class EnvironmentTests(HermesHome):
    def setUp(self) -> None:
        super().setUp()
        self.fake = FakeTransport()
        self.guest = HostGuest(machine_answers(self.fake, home=str(self.home)))
        self.addCleanup(self.guest.close)
        task = submodule("clone").TaskClone.make(client(self.fake), source="debian", task_id="sess-1")
        self.environment = submodule("environment").OSMatesEnvironment(task, cwd="~", timeout=60)
        self.addCleanup(self.environment.cleanup)

    def test_a_command_runs_in_the_clone_from_its_home(self) -> None:
        result = self.environment.execute("echo hello; pwd")
        self.assertEqual(result["returncode"], 0)
        self.assertEqual(result["output"].split(), ["hello", str(self.home)])
        self.assertEqual(self.environment.execute("exit 7")["returncode"], 7)

    def test_the_folder_and_exported_variables_carry_over_between_commands(self) -> None:
        (self.home / "project").mkdir()
        self.environment.execute("cd project && export GREETING=hi")
        result = self.environment.execute('pwd; echo "$GREETING"')
        self.assertEqual(result["output"].split(), [str(self.home / "project"), "hi"])
        self.assertEqual(self.environment.cwd, str(self.home / "project"))

    def test_standard_input_reaches_the_program(self) -> None:
        result = self.environment.execute("cat", stdin_data="line one\nline two")
        self.assertEqual(result["output"], "line one\nline two")
        self.assertEqual(self.fake.arguments("vm_exec")[-1]["stdin"], "line one\nline two")

    def test_hermes_deadline_cancels_the_job(self) -> None:
        started = time.monotonic()
        result = self.environment.execute("sleep 30", timeout=2)
        self.assertLess(time.monotonic() - started, LIMIT)
        self.assertEqual(result["returncode"], 124)
        self.assertTrue(result.get("hermes_timed_out"))
        self.assertEqual(self.fake.arguments("vm_exec")[-1]["timeout_seconds"], 7)
        self.assertEqual(len(self.fake.arguments("job_cancel")), 1)
        self.assertTrue(self.guest.stopped())

    def test_an_interrupt_cancels_the_job(self) -> None:
        from tools.interrupt import set_interrupt

        box: dict = {}

        def run() -> None:
            box["result"] = self.environment.execute("sleep 30", timeout=LIMIT)

        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        deadline = time.monotonic() + LIMIT
        while not self.guest.running() and time.monotonic() < deadline:
            time.sleep(0.05)
        set_interrupt(True, worker.ident)
        try:
            worker.join(LIMIT)
        finally:
            set_interrupt(False, worker.ident)
        self.assertFalse(worker.is_alive())
        self.assertEqual(box["result"]["returncode"], 130)
        self.assertEqual(len(self.fake.arguments("job_cancel")), 1)
        self.assertTrue(self.guest.stopped())

    def test_cleanup_deletes_the_clone_once(self) -> None:
        name = self.fake.arguments("vm_clone")[0]["name"]
        self.environment.cleanup()
        self.environment.cleanup()
        self.assertEqual(self.fake.arguments("vm_stop"), [{"vm": name, "force": True}])
        self.assertEqual(self.fake.arguments("vm_delete"), [{"vm": name, "wait_seconds": 30}])


if __name__ == "__main__":
    unittest.main()
