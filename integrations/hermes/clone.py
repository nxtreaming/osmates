from __future__ import annotations

import logging
import os
import re
import threading
import time
import uuid
from typing import IO, Callable, Optional

from osmates import (
    ExecResult,
    Execution,
    InterruptedCallError,
    JobCancelledError,
    Machine,
    MachineNotRunningError,
    NoSuchMachineError,
    OSMates,
    OSMatesError,
    ProtocolError,
)

logger = logging.getLogger(__name__)

# `osmates run` and `vm exec` exit 125 when OSMates could not run the program (https://osmates.com/docs/api).
CANNOT_RUN = 125
TIMED_OUT = 124
CANCELLED = 130
EXEC_LIMIT = 3600
# Hermes' own deadline ends a command first; the guest's limit only stops a program nobody waits for any more.
GUEST_GRACE = 5
DELETE_WAIT = 180.0
# What vm_delete says while the forced stop of an ephemeral clone is still deleting it.
STILL_GOING = frozenset({"machineBeingDeleted", "machineStopping", "machineRunning", "alreadyRunning"})

HOME_SCRIPT = '[ -n "$HOME" ] && printf "%s" "$HOME" || { u=$(id -un); eval "printf %s ~$u"; }'


def clone_name(task_id: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", task_id.lower()).strip("-")[:40].strip("-")
    suffix = uuid.uuid4().hex[:8]
    return f"hermes-{slug}-{suffix}" if slug else f"hermes-{suffix}"


# One stream in the order the program wrote it, as Hermes' own backends hand it over.
def shell_argv(script: str, *, login: bool) -> list[str]:
    return ["sh", "-c", 'exec 2>&1; exec "$@"', "sh", "bash", *(["-l"] if login else []), "-c", script]


def exit_status(result: ExecResult) -> int:
    if result.timed_out:
        return TIMED_OUT
    if isinstance(result.signal, int):
        return 128 + result.signal
    return result.exit_code if result.exit_code is not None else CANNOT_RUN


def guest_limit(timeout: Optional[float]) -> Optional[int]:
    if timeout is None or timeout <= 0:
        return None
    limit = int(timeout) + GUEST_GRACE
    return limit if limit <= EXEC_LIMIT else None


class GuestCommand:
    # Hermes' process handle for one program in the clone: its output arrives once the program has ended.
    def __init__(self, start: Callable[[], Execution]) -> None:
        read_end, self._write_end = os.pipe()
        self._stdout = os.fdopen(read_end, "r", encoding="utf-8", errors="replace")
        self._lock = threading.Lock()
        self._finishing = threading.Lock()
        self._execution: Optional[Execution] = None
        self._killed = False
        self._returncode: Optional[int] = None
        self._done = threading.Event()
        threading.Thread(target=self._run, args=(start,), name="osmates-command", daemon=True).start()

    @property
    def stdout(self) -> IO[str]:
        return self._stdout

    @property
    def returncode(self) -> Optional[int]:
        return self._returncode

    @property
    def job(self) -> Optional[str]:
        return self._execution.job if self._execution is not None else None

    def poll(self) -> Optional[int]:
        return self._returncode if self._done.is_set() else None

    def wait(self, timeout: Optional[float] = None) -> Optional[int]:
        self._done.wait(timeout)
        return self._returncode

    # Hermes is done with a command it kills, so the handle ends now; the job's own end comes later.
    def kill(self) -> None:
        with self._lock:
            self._killed = True
            execution = self._execution
        if execution is not None:
            _cancel(execution)
        self._finish(b"", CANCELLED)

    def _run(self, start: Callable[[], Execution]) -> None:
        output, status = b"", CANNOT_RUN
        try:
            execution = start()
            with self._lock:
                self._execution = execution
                killed = self._killed
            if killed:
                _cancel(execution)
            result = execution.result()
            output, status = result.stdout + result.stderr, exit_status(result)
        except JobCancelledError:
            status = CANCELLED
            if not self._killed:
                output = b"OSMates: the command's job was cancelled.\n"
        except OSMatesError as error:
            output = f"OSMates could not run the command: {error.message}\n".encode()
        except Exception as error:
            output = f"OSMates could not run the command: {error}\n".encode()
        finally:
            self._finish(output, status)

    # All of the output goes into the pipe before Hermes sees the status, or its reader could stop early.
    def _finish(self, output: bytes, status: int) -> None:
        with self._finishing:
            if self._done.is_set():
                return
            try:
                view = memoryview(output)
                while view and not self._killed:
                    view = view[os.write(self._write_end, view[:65536]) :]
            except OSError:
                pass
            finally:
                os.close(self._write_end)
                self._returncode = status
                self._done.set()


def _cancel(execution: Execution) -> None:
    try:
        execution.cancel()
    except OSMatesError as error:
        logger.debug("OSMates could not cancel job %s: %s", execution.job, error)


class TaskClone:
    # Bound to this process's OSMates session, so OSMates deletes it even when Hermes dies before delete().
    def __init__(
        self,
        machine: Machine,
        *,
        source: Optional[str],
        user: Optional[str],
        home: str,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.machine = machine
        self.source = source
        self.user = user
        self.home = home
        self._clock = clock
        self._sleep = sleep
        self._lock = threading.Lock()
        self._deleted = False

    @property
    def name(self) -> str:
        return self.machine.name

    @classmethod
    def make(
        cls,
        client: OSMates,
        *,
        source: Optional[str],
        task_id: str,
        snapshot: Optional[str] = None,
        sandbox: bool = False,
        user: Optional[str] = None,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> TaskClone:
        name = clone_name(task_id)
        try:
            machine = client.clone(
                source,
                name,
                snapshot=snapshot,
                ephemeral=True,
                bind_to_session=True,
                preset="agent-sandbox" if sandbox else None,
            )
        except OSMatesError as error:
            # A call cut off on its way back may have made the clone; OSMates' own refusals made none.
            if isinstance(error, (InterruptedCallError, ProtocolError)):
                remove(client.machine(name), clock=clock, sleep=sleep, quietly=True)
            raise
        except BaseException:
            remove(client.machine(name), clock=clock, sleep=sleep, quietly=True)
            raise
        logger.info(
            "OSMates: task %s runs in %s, a clone of %s", task_id, machine.name, source or "the template for agents"
        )
        clone = cls(machine, source=source, user=user, home="", clock=clock, sleep=sleep)
        try:
            machine.start(open_window=False, wait_for="agent")
            clone.home = clone._read_home()
        except BaseException:
            clone.delete()
            raise
        return clone

    def _read_home(self) -> str:
        result = self.machine.exec(["sh", "-c", HOME_SCRIPT], user=self.user, timeout=60)
        home = result.stdout_text.strip()
        if not result.ok or not home.startswith("/"):
            raise OSMatesError(
                f"{self.name} did not say where {self.user or 'root'}'s home folder is: "
                f"{(result.stdout_text + result.stderr_text).strip()[:200]}"
            )
        return home

    def run(
        self, script: str, *, login: bool = False, timeout: Optional[float] = None, stdin: Optional[str] = None
    ) -> GuestCommand:
        argv = shell_argv(script, login=login)
        limit = guest_limit(timeout)
        return GuestCommand(
            lambda: self.machine.start_exec(argv, user=self.user, stdin=stdin or None, timeout=limit)
        )

    def delete(self) -> None:
        with self._lock:
            if self._deleted:
                return
            self._deleted = True
        if remove(self.machine, clock=self._clock, sleep=self._sleep, quietly=True):
            logger.info("OSMates: deleted %s", self.name)


# Stops the clone at once, which deletes an ephemeral machine, and waits until OSMates no longer knows it.
def remove(
    machine: Machine,
    *,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
    wait: float = DELETE_WAIT,
    quietly: bool = False,
) -> bool:
    try:
        try:
            machine.stop(force=True)
        except NoSuchMachineError:
            return True
        except MachineNotRunningError:
            pass
        deadline = clock() + wait
        while True:
            try:
                machine.delete()
                return True
            except NoSuchMachineError:
                return True
            except OSMatesError as error:
                if (error.code not in STILL_GOING and not error.temporary) or clock() >= deadline:
                    raise
            sleep(1.0)
    except OSMatesError as error:
        if not quietly:
            raise
        logger.warning(
            "OSMates could not delete clone %s: %s It stops when this Hermes process ends. "
            "To delete it now: osmates vm delete %s",
            machine.name,
            error.message,
            machine.name,
        )
        return False
