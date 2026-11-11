from __future__ import annotations

import asyncio
import posixpath
import re
import shlex
import shutil
import uuid
from pathlib import Path
from typing import Any

from harbor.environments.base import BaseEnvironment, ExecResult
from harbor.environments.capabilities import EnvironmentCapabilities

from .client import Machine, OSMates

# harbor 0.25.0 from PyPI passes `--ek key=value` options as keyword arguments (harbor/environments/factory.py).

COMPOSE_FILES = ("docker-compose.yaml", "docker-compose.yml", "compose.yaml", "compose.yml")


def machine_name(session_id: str) -> str:
    name = re.sub(r"[^a-z0-9-]+", "-", session_id.lower()).strip("-")
    return f"harbor-{name[:40].strip('-')}-{uuid.uuid4().hex[:6]}"


def return_code(content: dict[str, Any], exit_code: int | None, timed_out: bool) -> int:
    if timed_out:
        return 124
    signal = content.get("signal")
    if isinstance(signal, int):
        return 128 + signal
    return exit_code if exit_code is not None else 1


class OSMatesEnvironment(BaseEnvironment):
    # workdir stands in for a Dockerfile's WORKDIR when the task names no folder.
    def __init__(
        self,
        *args: Any,
        source: str | None = None,
        workdir: str | None = None,
        keep: bool = False,
        shell: str = "bash",
        client: OSMates | None = None,
        **kwargs: Any,
    ) -> None:
        if not isinstance(keep, bool):
            raise TypeError("keep must be true or false.")
        self.source = source
        self.workdir = workdir
        self.keep = keep
        self.shell = shell
        self.client = client or OSMates()
        self.machine: Machine | None = None
        self._accounts: dict[int, str] = {}
        super().__init__(*args, **kwargs)

    @staticmethod
    def type() -> str:
        return "osmates"

    @property
    def capabilities(self) -> EnvironmentCapabilities:
        return EnvironmentCapabilities(disable_internet=True)

    # OSMates clones a machine; it builds no image, so a task's Dockerfile needs a template that holds what it makes.
    def _validate_definition(self) -> None:
        folder = Path(self.environment_dir)
        if any((folder / name).exists() for name in COMPOSE_FILES):
            raise ValueError("OSMates runs one machine a trial, not a Compose project.")
        if (folder / "Dockerfile").exists() and self.source is None:
            raise ValueError(
                "This task builds an image from environment/Dockerfile. Make an OSMates template with what it "
                "installs and pass --ek source=<template>."
            )

    async def start(self, force_build: bool) -> None:
        await asyncio.to_thread(self._start)
        await self._upload_environment_dir_after_start()

    def _start(self) -> None:
        name = machine_name(self.session_id)
        self.machine = self.client.clone(
            self.source,
            name,
            bind_to_session=True,
            egress_mode="blocked" if self._network_disabled else None,
        )
        self.machine.start(open_window=False, wait_for="agent")

    async def stop(self, delete: bool) -> None:
        await asyncio.to_thread(self._stop, delete)

    def _stop(self, delete: bool) -> None:
        machine = self.machine
        if machine is None:
            return
        try:
            if machine.status().state not in {"stopped", "offline"}:
                machine.stop()
        finally:
            if delete and not self.keep:
                machine.delete()
                self.machine = None

    def _running(self) -> Machine:
        if self.machine is None:
            raise RuntimeError("The OSMates environment has not started.")
        return self.machine

    def _account(self, user: str | int | None) -> str | None:
        if user is None or isinstance(user, str):
            return user
        if user == 0:
            return "root"
        if user not in self._accounts:
            found = self._running().exec(["id", "-nu", str(user)], timeout=60)
            if not found.ok:
                raise ValueError(f"No account in the machine has uid {user}.")
            self._accounts[user] = found.stdout_text.strip()
        return self._accounts[user]

    async def exec(
        self,
        command: str,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        timeout_sec: int | None = None,
        user: str | int | None = None,
    ) -> ExecResult:
        env = self._merge_env(env)
        account = await asyncio.to_thread(self._account, self._resolve_user(user))
        result = await asyncio.to_thread(
            self._running().exec,
            [self.shell, "-c", command],
            cwd=cwd or self.task_env_config.workdir or self.workdir,
            env=env,
            user=account,
            timeout=timeout_sec,
        )
        return ExecResult(
            stdout=result.stdout_text,
            stderr=result.stderr_text,
            return_code=return_code(result.raw, result.exit_code, result.timed_out),
        )

    def _shell(self, script: str) -> None:
        result = self._running().exec(["sh", "-c", script], timeout=600)
        if not result.ok:
            raise RuntimeError(f"The machine could not prepare a copy: {result.stderr_text.strip()[:500]}")

    async def upload_file(self, source_path: Path | str, target_path: str) -> None:
        await asyncio.to_thread(self._upload_file, Path(source_path), target_path)

    def _upload_file(self, source: Path, target: str) -> None:
        self._shell(f"mkdir -p {shlex.quote(posixpath.dirname(target) or '/')}")
        self._running().push(str(source.resolve()), target)

    async def upload_dir(self, source_dir: Path | str, target_dir: str) -> None:
        await asyncio.to_thread(self._upload_dir, Path(source_dir), target_dir)

    # vm_push puts a folder at a path that does not exist yet; the copy then merges into target_dir.
    def _upload_dir(self, source: Path, target: str) -> None:
        stage = f"/tmp/osmates-harbor-{uuid.uuid4().hex}"
        self._running().push(str(source.resolve()), stage)
        quoted = shlex.quote(target)
        self._shell(f"mkdir -p {quoted} && cp -a {stage}/. {quoted}/ && rm -rf {stage}")

    async def download_file(self, source_path: str, target_path: Path | str) -> None:
        await asyncio.to_thread(self._download, source_path, Path(target_path), False)

    async def download_dir(self, source_dir: str, target_dir: Path | str) -> None:
        await asyncio.to_thread(self._download, source_dir, Path(target_dir), True)

    # vm_pull into a new folder beside the target, a folder the person allows copies into once for the job.
    def _download(self, source: str, target: Path, folder: bool) -> None:
        target = target.resolve()
        parent = target if folder else target.parent
        parent.mkdir(parents=True, exist_ok=True)
        stage = parent / f".osmates-{uuid.uuid4().hex}"
        stage.mkdir()
        try:
            self._running().pull(source, str(stage))
            arrived = stage / posixpath.basename(source.rstrip("/"))
            if folder:
                shutil.copytree(arrived, target, dirs_exist_ok=True)
            else:
                if target.is_dir():
                    shutil.rmtree(target)
                shutil.move(str(arrived), str(target))
        finally:
            shutil.rmtree(stage, ignore_errors=True)
