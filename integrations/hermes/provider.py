from __future__ import annotations

import logging
from typing import Any, Callable, Optional

from agent.terminal_env_provider import TerminalEnvironmentProvider
from osmates import CommandLine, OSMates, OSMatesNotFoundError

from .clone import TaskClone
from .settings import Settings, flag, read_settings

logger = logging.getLogger(__name__)

NOT_FOUND = "The osmates command was not found. Turn on osmates in Terminal in OSMates > Settings… > Command Line."
PERSISTENT = (
    "terminal.container_persistent is true, which keeps a sandbox for a whole session. The osmates backend makes a "
    "new clone for each task and deletes it when the task ends: run `hermes config set "
    "terminal.container_persistent false`."
)


def find_command() -> Optional[str]:
    try:
        return CommandLine().executable
    except OSMatesNotFoundError:
        return None


class OSMatesProvider(TerminalEnvironmentProvider):
    is_remote = True
    is_container = True
    # With container_persistent false, Hermes keys each task's sandbox apart and ends it with the task.
    session_isolated_when_nonpersistent = True

    def __init__(
        self,
        *,
        client: Optional[Callable[[], OSMates]] = None,
        settings: Callable[[], Settings] = read_settings,
        command: Callable[[], Optional[str]] = find_command,
    ) -> None:
        self._make_client = client or OSMates
        self._client: Optional[OSMates] = None
        self._settings = settings
        self._command = command

    @property
    def name(self) -> str:
        return "osmates"

    @property
    def display_name(self) -> str:
        return "OSMates"

    @property
    def description(self) -> str:
        return "A new clone of an OSMates machine on this Mac for each task, deleted when the task ends."

    # Hermes asks before a dangerous command exactly as it does with the local backend.
    @property
    def skip_container_guards(self) -> bool:
        return False

    @property
    def default_cwd(self) -> Optional[str]:
        return "~"

    @property
    def env_description(self) -> str:
        return f"a disposable OSMates clone of {self._current().source}"

    def is_available(self) -> bool:
        return self._command() is not None

    def check_requirements(self, config: dict[str, Any]) -> bool:
        if self._command() is None:
            logger.error(NOT_FOUND)
            return False
        if flag(config.get("container_persistent", True), True):
            logger.error(PERSISTENT)
            return False
        return True

    def probe(self) -> tuple[str, str]:
        if self._command() is None:
            return ("needs_setup", NOT_FOUND)
        if self._current().persistent:
            return ("needs_setup", "Set terminal.container_persistent to false.")
        return ("ready", "")

    def setup_instructions(self) -> list[str]:
        settings = self._current()
        command = self._command()
        lines = [f"Found {command}." if command else NOT_FOUND]
        lines.append(
            f"Each task gets a new clone of {settings.source}. Name the machine with `hermes config set "
            "plugins.entries.osmates.settings.machine <name>`."
        )
        if settings.persistent:
            lines.append("Run `hermes config set terminal.container_persistent false`.")
        return lines

    def doctor_checks(self) -> list[tuple[bool, str, str]]:
        settings = self._current()
        command = self._command()
        return [
            (command is not None, "OSMates command line", f"({command})" if command else f"({NOT_FOUND})"),
            (True, "Machine each task clones", f"({settings.source})"),
            (
                not settings.persistent,
                "A clone per task",
                "(terminal.container_persistent is false)"
                if not settings.persistent
                else "(set terminal.container_persistent to false)",
            ),
        ]

    # Pickers, doctor and the prompt read this while painting; a config Hermes cannot read gives the defaults.
    def _current(self) -> Settings:
        try:
            return self._settings()
        except Exception as error:
            logger.debug("Could not read the osmates plugin's settings: %s", error)
            return Settings()

    def client(self) -> OSMates:
        if self._client is None:
            self._client = self._make_client()
        return self._client

    # A batch run's per-task image names the machine that task clones.
    def create_environment(
        self,
        *,
        cwd: str,
        timeout: int,
        task_id: str = "default",
        image: Optional[str] = None,
        container_config: Optional[dict[str, Any]] = None,
        **kwargs: Any,
    ) -> Any:
        from .environment import OSMatesEnvironment

        settings = self._settings()
        override = (image or "").strip()
        if override:
            source, snapshot = override, None
        else:
            source = settings.machine or None
            snapshot = settings.snapshot or None if source else None
        clone = TaskClone.make(
            self.client(),
            source=source,
            task_id=task_id,
            snapshot=snapshot,
            sandbox=settings.sandbox,
            user=settings.user or None,
        )
        try:
            return OSMatesEnvironment(clone, cwd=cwd, timeout=timeout)
        except BaseException:
            clone.delete()
            raise
