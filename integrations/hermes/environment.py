from __future__ import annotations

from typing import Optional

from tools.environments.base import BaseEnvironment

from .clone import GuestCommand, TaskClone


class OSMatesEnvironment(BaseEnvironment):
    # Hermes hands standard input to _run_bash, which gives it to vm_exec.
    _stdin_mode = "payload"
    # A timed-out probe cancels its own job and leaves the clone as it was.
    _passwordless_sudo_probe_supported = True

    def __init__(self, clone: TaskClone, *, cwd: str, timeout: int) -> None:
        self.clone = clone
        super().__init__(cwd=clone.home if cwd in ("", "~") else cwd, timeout=timeout)
        self.init_session()

    def _run_bash(
        self, cmd_string: str, *, login: bool = False, timeout: int = 120, stdin_data: Optional[str] = None
    ) -> GuestCommand:
        return self.clone.run(cmd_string, login=login, timeout=timeout, stdin=stdin_data)

    def cleanup(self) -> None:
        self.clone.delete()
