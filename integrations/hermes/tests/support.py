from __future__ import annotations

import importlib
import importlib.util
import itertools
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

PLUGIN = Path(__file__).resolve().parents[1]
REPOSITORY = PLUGIN.parents[1]
SDK = REPOSITORY / "sdk" / "python" / "src"
PACKAGE = "osmates_hermes"
HERMES_VERSION = "0.23.1"
# Hermes' official plugins test against a checkout of hermes-agent the same way.
HERMES = os.environ.get("HERMES_AGENT_REPO", "")

for path in (str(SDK), HERMES):
    if path and path not in sys.path:
        sys.path.insert(0, path)


# Hermes imports a directory plugin as a package; the tests do the same under a name of their own.
def plugin() -> Any:
    if PACKAGE not in sys.modules:
        spec = importlib.util.spec_from_file_location(
            PACKAGE, PLUGIN / "__init__.py", submodule_search_locations=[str(PLUGIN)]
        )
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        sys.modules[PACKAGE] = module
        spec.loader.exec_module(module)
    return sys.modules[PACKAGE]


def submodule(name: str) -> Any:
    plugin()
    return importlib.import_module(f"{PACKAGE}.{name}")


def has_hermes() -> bool:
    try:
        importlib.import_module("agent.terminal_env_provider")
        importlib.import_module("tools.environments.base")
    except Exception:
        return False
    return True


HAS_HERMES = has_hermes()
NEEDS_HERMES = (
    f"needs Hermes Agent v{HERMES_VERSION}: HERMES_AGENT_REPO=<its checkout>, run with the Python Hermes runs on"
)


class Clock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


def client(fake: Any) -> Any:
    from osmates import OSMates

    clock = Clock()
    return OSMates(fake, clock=clock, sleep=clock.sleep)


def machine_answers(fake: Any, home: str = "/root", home_result: Any = None) -> Any:
    from osmates.testing import exec_result, failure

    return (
        fake.default("vm_clone", lambda arguments: {"name": arguments["name"], "operatingSystem": "linux"})
        .default("vm_start", lambda arguments: {"name": arguments["name"], "state": "running"})
        .default("vm_stop", {"outcome": "forcedOff"})
        .default("vm_delete", failure("noSuchMachine", kind="wrongInput"))
        .answer("vm_exec", home_result if home_result is not None else exec_result(home))
    )


# The guest is this Mac's own shell: vm_exec starts the program, job_status reports it, job_cancel kills it.
class HostGuest:
    def __init__(self, fake: Any) -> None:
        self.fake = fake
        self.started: list[dict[str, Any]] = []
        self._jobs: dict[str, dict[str, Any]] = {}
        self._ids = itertools.count(1)
        self._lock = threading.Lock()
        fake.default("vm_exec", self._exec)
        fake.default("job_status", self._status)
        fake.default("job_cancel", self._cancel)
        fake.default("job_output", self._output)

    def _exec(self, arguments: dict[str, Any]) -> Any:
        job = f"job-{next(self._ids)}"
        process = subprocess.Popen(
            arguments["argv"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=arguments.get("cwd"),
            start_new_session=True,
        )
        entry: dict[str, Any] = {"process": process, "cancelled": False, "done": threading.Event()}

        def communicate() -> None:
            stdin = arguments.get("stdin")
            entry["stdout"], entry["stderr"] = process.communicate(stdin.encode() if stdin is not None else None)
            entry["done"].set()

        threading.Thread(target=communicate, daemon=True).start()
        with self._lock:
            self._jobs[job] = entry
            self.started.append(arguments)
        if arguments.get("background"):
            return {"job": job, "state": "running"}
        entry["done"].wait(60)
        return self._result(job, entry)

    def _result(self, job: str, entry: dict[str, Any]) -> Any:
        from osmates.testing import exec_result, failure

        if entry["cancelled"]:
            return failure("jobCancelled", job=job, state="cancelled")
        code = entry["process"].returncode
        result = exec_result(entry["stdout"], entry["stderr"], exit_code=max(code, 0), job=job)
        if code < 0:
            result["exitCode"], result["signal"] = None, -code
        return result

    def _status(self, arguments: dict[str, Any]) -> Any:
        job = arguments["job"]
        entry = self._jobs[job]
        if not entry["done"].wait(min(arguments.get("wait_seconds", 0), 1)):
            return {"job": job, "state": "running"}
        return self._result(job, entry)

    # A cancelled job's program is killed with everything it started, as the guest agent ends a job.
    def _cancel(self, arguments: dict[str, Any]) -> Any:
        entry = self._jobs[arguments["job"]]
        entry["cancelled"] = True
        self._kill(entry)
        return {"job": arguments["job"], "state": "cancelled"}

    def _kill(self, entry: dict[str, Any]) -> None:
        try:
            os.killpg(entry["process"].pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def _output(self, arguments: dict[str, Any]) -> Any:
        empty = {"guestData": "", "bytes": 0, "shown": 0}
        return {"job": arguments["job"], "data": empty, "nextOffset": 0, "end": True}

    def running(self) -> int:
        return sum(entry["process"].poll() is None for entry in self._jobs.values())

    def stopped(self, limit: float = 10) -> bool:
        deadline = time.monotonic() + limit
        while self.running() and time.monotonic() < deadline:
            time.sleep(0.05)
        return self.running() == 0

    def close(self) -> None:
        for entry in self._jobs.values():
            self._kill(entry)
            entry["done"].wait(10)


class HermesHome(unittest.TestCase):
    # Hermes reads and writes its home: each test gets its own, never the person's ~/.hermes.
    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.home, ignore_errors=True)
        (self.home / "config.yaml").write_text("approvals:\n  mode: manual\n")
        names = (
            "HERMES_INTERACTIVE",
            "HERMES_EXEC_ASK",
            "HERMES_GATEWAY_SESSION",
            "HERMES_SINGLE_QUERY_SESSION",
            "HERMES_CRON_SESSION",
            "HERMES_YOLO_MODE",
        )
        patcher = mock.patch.dict(os.environ, {"HERMES_HOME": str(self.home)})
        patcher.start()
        self.addCleanup(patcher.stop)
        for name in names:
            os.environ.pop(name, None)
        from agent import terminal_env_registry

        self.addCleanup(terminal_env_registry._reset_for_tests)
