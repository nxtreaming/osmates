from __future__ import annotations

import json
import subprocess
import unittest
from collections.abc import Sequence

import support  # noqa: F401

from osmates import errors
from osmates.trajectories import Trajectories

RUN = {
    "task": {"id": "open-files", "instruction": "Open Files.", "machine": "ubuntu"},
    "source": "ubuntu",
    "folder": "/runs/one",
    "started": "2027-01-15T08:00:00Z",
    "elapsed": 61000,
    "concurrent": 2,
    "passed": 1,
    "failed": 1,
    "collected": 2,
    "clones": [
        {
            "index": 1,
            "clone": "traj-1234abcd-1",
            "outcome": {"result": "passed", "score": 1, "judge": "check", "exitCode": 0},
            "entries": ["traj-1234abcd-1"],
            "deleted": True,
            "problems": [],
            "elapsed": 30000,
        },
        {
            "index": 2,
            "clone": "traj-1234abcd-2",
            "outcome": {"result": "failed", "score": 0, "judge": "check", "exitCode": 1},
            "entries": ["traj-1234abcd-2", "traj-1234abcd-2-2"],
            "deleted": True,
            "problems": [],
            "elapsed": 31000,
        },
    ],
}


class Runner:
    def __init__(self, status: int, stdout: str = "", stderr: str = "") -> None:
        self.status, self.stdout, self.stderr = status, stdout, stderr
        self.argv: list[str] = []

    def __call__(self, argv: Sequence[str]) -> subprocess.CompletedProcess[str]:
        self.argv = list(argv)
        return subprocess.CompletedProcess(list(argv), self.status, self.stdout, self.stderr)


class TrajectoryRunTests(unittest.TestCase):
    def test_runs_the_persons_command_with_the_agent_after_the_terminator(self) -> None:
        runner = Runner(0, json.dumps(RUN))
        run = Trajectories("/bin/osmates", runner=runner).run(
            "ubuntu", "Open Files.", ["./agent.sh", "--fast"], count=2, task_id="open-files", check="check.sh",
            parallel=2, timeout=600, to="/runs/one",
        )
        self.assertEqual(
            runner.argv,
            [
                "/bin/osmates", "trajectory", "run", "ubuntu", "--task", "Open Files.", "--count", "2", "--json",
                "--task-id", "open-files", "--check", "check.sh", "--parallel", "2", "--timeout", "600",
                "--to", "/runs/one", "--", "./agent.sh", "--fast",
            ],
        )
        self.assertTrue(run.complete)
        self.assertEqual(run.task_id, "open-files")
        self.assertEqual([clone.outcome for clone in run.clones], ["passed", "failed"])
        self.assertEqual([clone.score for clone in run.clones], [1, 0])
        self.assertTrue(all(clone.collected for clone in run.clones))
        self.assertEqual(
            run.entries(), ["/runs/one/traj-1234abcd-1", "/runs/one/traj-1234abcd-2", "/runs/one/traj-1234abcd-2-2"]
        )

    def test_a_run_that_left_a_clone_short_still_gives_its_result(self) -> None:
        short = dict(RUN, collected=1)
        short["clones"] = [RUN["clones"][0], dict(RUN["clones"][1], entries=[], outcome={"result": "error"})]
        error = json.dumps({"error": {"code": "checkFailed", "kind": "failed", "message": "1 of 2", "actions": []}})
        run = Trajectories("/bin/osmates", runner=Runner(1, json.dumps(short), error + "\n")).run(
            "ubuntu", "Open Files.", ["agent"]
        )
        self.assertFalse(run.complete)
        self.assertFalse(run.clones[1].collected)
        self.assertIsNone(run.clones[1].score)

    def test_a_refusal_is_the_commands_error(self) -> None:
        error = json.dumps(
            {"error": {"code": "editionRequired", "kind": "failed", "message": "needs OSMates Pro", "actions": []}}
        )
        with self.assertRaises(errors.OSMatesError) as raised:
            Trajectories("/bin/osmates", runner=Runner(1, "", "progress\n" + error + "\n")).run("ubuntu", "x", ["a"])
        self.assertEqual(raised.exception.code, "editionRequired")

    def test_a_wrong_command_line_and_a_signal(self) -> None:
        with self.assertRaises(errors.CommandLineError):
            Trajectories("/bin/osmates", runner=Runner(64, "", "Error: --count is 1 to 64.")).run("u", "x", ["a"])
        with self.assertRaises(errors.InterruptedCallError):
            Trajectories("/bin/osmates", runner=Runner(130, "", "")).run("u", "x", ["a"])
        with self.assertRaises(ValueError):
            Trajectories("/bin/osmates", runner=Runner(0, "{}")).run("u", "x", [])


class TrajectoryExportTests(unittest.TestCase):
    def test_exports_with_the_outcomes_asked_for(self) -> None:
        result = {
            "folder": "/data",
            "manifest": "/data/manifest.json",
            "checksums": "/data/SHA256SUMS",
            "entries": 3,
            "files": 31,
            "bytes": 4096,
            "skipped": [{"path": "/runs/one/traj-1", "problem": "events.jsonl differs"}],
        }
        runner = Runner(1, json.dumps(result))
        export = Trajectories("/bin/osmates", runner=runner).export(["/runs/one"], to="/data", outcomes=["passed"])
        self.assertEqual(
            runner.argv,
            ["/bin/osmates", "trajectory", "export", "/runs/one", "--json", "--to", "/data", "--outcome", "passed"],
        )
        self.assertEqual(export.checksums, "/data/SHA256SUMS")
        self.assertEqual(export.skipped, (("/runs/one/traj-1", "events.jsonl differs"),))


if __name__ == "__main__":
    unittest.main()
