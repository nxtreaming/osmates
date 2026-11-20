from __future__ import annotations

import asyncio
import tempfile
import unittest
from pathlib import Path

from support import Clock, pinned

from osmates import OSMates
from osmates.testing import FakeTransport, exec_result

HAS_HARBOR = pinned("harbor")


def environment(fake: FakeTransport, folder: Path, **options: object):
    from harbor.models.task.config import EnvironmentConfig, NetworkMode, NetworkPolicy
    from harbor.models.trial.paths import TrialPaths

    from osmates.harbor import OSMatesEnvironment

    clock = Clock()
    (folder / "environment").mkdir(exist_ok=True)
    policy = NetworkPolicy(network_mode=NetworkMode.NO_NETWORK) if options.pop("offline", False) else None
    return OSMatesEnvironment(
        environment_dir=folder / "environment",
        environment_name="hello",
        session_id="hello-world__bZZeEkw__env",
        trial_paths=TrialPaths(trial_dir=folder / "trial"),
        task_env_config=EnvironmentConfig(),
        network_policy=policy,
        client=OSMates(fake, clock=clock, sleep=clock.sleep),
        **options,
    )


@unittest.skipUnless(HAS_HARBOR, "needs harbor==0.25.0 (pip install 'osmates[harbor]', Python 3.12 or later)")
class HarborEnvironmentTests(unittest.TestCase):
    def setUp(self) -> None:
        self.folder = Path(tempfile.mkdtemp())

    def test_a_trial_runs_in_a_clone_that_is_deleted_at_the_end(self) -> None:
        fake = (
            FakeTransport()
            .default("vm_clone", lambda arguments: {"name": arguments["name"]})
            .answer("vm_start", {"name": "x", "state": "running"})
            .answer("vm_exec", exec_result("hi\n", "warn\n", exit_code=2))
            .answer("vm_info", {"status": {"name": "x", "state": "running"}})
            .answer("vm_stop", {"outcome": "shutdown"})
            .answer("vm_delete", {"job": "j"})
        )
        env = environment(fake, self.folder, source="base")
        asyncio.run(env.start(force_build=False))
        clone = fake.arguments("vm_clone")[0]
        self.assertEqual(clone["source"], "base")
        self.assertTrue(clone["name"].startswith("harbor-hello-world-bzzeekw-env-"))
        self.assertTrue(clone["bind_to_session"])
        result = asyncio.run(env.exec("echo hi; exit 2", cwd="/app", env={"A": "1"}, timeout_sec=30, user="tester"))
        self.assertEqual((result.stdout, result.stderr, result.return_code), ("hi\n", "warn\n", 2))
        self.assertEqual(
            fake.arguments("vm_exec")[-1],
            {
                "vm": clone["name"],
                "argv": ["bash", "-c", "echo hi; exit 2"],
                "cwd": "/app",
                "env": ["A=1"],
                "user": "tester",
                "timeout_seconds": 30,
                "wait_seconds": 30,
            },
        )
        asyncio.run(env.stop(delete=True))
        self.assertEqual(fake.tools()[-2:], ["vm_stop", "vm_delete"])

    def test_commands_run_in_the_workdir_when_the_task_names_none(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_exec", {"job": "job-1", "state": "running"})
            .answer("job_status", exec_result("Done!\n"))
        )
        env = environment(fake, self.folder, workdir="/app")
        env.machine = env.client.machine("harbor-x")
        asyncio.run(env.exec("bash /solution/solve.sh"))
        self.assertEqual(fake.arguments("vm_exec")[0]["cwd"], "/app")
        self.assertIs(fake.arguments("vm_exec")[0]["background"], True)

    def test_keep_leaves_the_clone(self) -> None:
        fake = FakeTransport().answer("vm_info", {"status": {"state": "stopped"}})
        env = environment(fake, self.folder, keep=True)
        env.machine = env.client.machine("harbor-x")
        asyncio.run(env.stop(delete=True))
        self.assertNotIn("vm_delete", fake.tools())

    def test_no_network_blocks_the_clone_from_its_first_packet(self) -> None:
        fake = (
            FakeTransport()
            .default("vm_clone", lambda arguments: {"name": arguments["name"]})
            .answer("vm_start", {"state": "running"})
        )
        env = environment(fake, self.folder, offline=True)
        asyncio.run(env.start(force_build=False))
        self.assertEqual(fake.arguments("vm_clone")[0]["egress_mode"], "blocked")
        self.assertNotIn("source", fake.arguments("vm_clone")[0])

    def test_a_dockerfile_needs_a_template(self) -> None:
        (self.folder / "environment").mkdir()
        (self.folder / "environment" / "Dockerfile").write_text("FROM ubuntu\n")
        with self.assertRaises(ValueError):
            environment(FakeTransport(), self.folder)
        environment(FakeTransport(), self.folder, source="hello-template")

    def test_compose_is_refused(self) -> None:
        (self.folder / "environment").mkdir()
        (self.folder / "environment" / "docker-compose.yaml").write_text("services: {}\n")
        with self.assertRaises(ValueError):
            environment(FakeTransport(), self.folder, source="t")

    def test_a_timeout_and_a_signal_give_shell_statuses(self) -> None:
        from osmates.harbor import return_code

        self.assertEqual(return_code({}, None, True), 124)
        self.assertEqual(return_code({"signal": 9}, None, False), 137)
        self.assertEqual(return_code({}, 0, False), 0)

    def test_a_folder_goes_in_through_a_new_path_and_merges(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_push", {"job": "j", "bytes": 1, "files": 1, "destination": "/tmp/x", "verification": {}})
            .default("vm_exec", exec_result())
        )
        env = environment(fake, self.folder)
        env.machine = env.client.machine("harbor-x")
        source = self.folder / "tests"
        source.mkdir()
        asyncio.run(env.upload_dir(source, "/tests"))
        stage = fake.arguments("vm_push")[0]["guest_path"]
        self.assertTrue(stage.startswith("/tmp/osmates-harbor-"))
        self.assertEqual(fake.arguments("vm_push")[0]["host_path"], str(source.resolve()))
        self.assertIn(f"cp -a {stage}/. /tests/", fake.arguments("vm_exec")[0]["argv"][2])

    def test_a_folder_comes_out_beside_its_target(self) -> None:
        target = self.folder / "trial" / "verifier"

        def pull(arguments: dict) -> dict:
            arrived = Path(arguments["host_path"]) / "verifier"
            arrived.mkdir()
            (arrived / "reward.txt").write_text("1\n")
            return {"job": "j", "bytes": 2, "files": 1, "destination": str(arrived), "verification": {}}

        fake = FakeTransport().answer("vm_pull", pull)
        env = environment(fake, self.folder)
        env.machine = env.client.machine("harbor-x")
        asyncio.run(env.download_dir("/logs/verifier", target))
        self.assertEqual((target / "reward.txt").read_text(), "1\n")
        self.assertEqual(Path(fake.arguments("vm_pull")[0]["host_path"]).parent, target.resolve())
        self.assertEqual([path.name for path in target.iterdir()], ["reward.txt"])


if __name__ == "__main__":
    unittest.main()
