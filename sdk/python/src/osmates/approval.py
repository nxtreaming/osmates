from __future__ import annotations

import time
from typing import Callable

from .client import APPROVAL_TIMEOUT, Machine
from .errors import (
    ApprovalExpiredError,
    ApprovalPendingError,
    ApprovalRefusedError,
    ControlEndedError,
    ControlHeldError,
    ControlPausedError,
    NotPermittedError,
    OSMatesError,
)

# Actions that only read the screen or wait; OSMates still asks for `observe` on the call itself.
READS: frozenset[str] = frozenset({"screenshot", "zoom", "cursor_position", "wait"})
# Scopes that do not let a session change a machine, so they give it no lease (ADR-0077 point 3).
NOT_CHANGING: frozenset[str] = frozenset({"observe", "network"})
# Errors after which the session has to take the machine's lease again before it acts.
LEASE_ERRORS = (ControlPausedError, ControlHeldError, ControlEndedError, ApprovalRefusedError, NotPermittedError)


class HostApproval:
    # The Mac decides: a change takes the lease, and with nothing allowed yet the action itself asks in the sheet.
    def __init__(
        self,
        machine: Machine,
        *,
        timeout: float = APPROVAL_TIMEOUT,
        poll: float = 2.0,
        lease_minutes: int | None = None,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.machine = machine
        self.timeout = timeout
        self.poll = poll
        self.lease_minutes = lease_minutes
        self._clock = clock
        self._sleep = sleep
        self._driving = False
        self.reason: str | None = None

    @property
    def driving(self) -> bool:
        return self._driving

    def confirm(self, action: str) -> bool:
        if action in READS or self._driving:
            return True
        deadline = self._clock() + self.timeout
        while True:
            try:
                self.machine.acquire_control(minutes=self.lease_minutes, wait_seconds=30)
            except ControlPausedError:
                # The person took the machine; the session waits until they hand it back (ADR-0077 point 9).
                if self._clock() >= deadline:
                    return self._refuse("The person on the Mac has the machine.")
                self._sleep(self.poll)
                continue
            except ControlHeldError:
                return self._refuse("Another agent's session drives the machine.")
            except ApprovalRefusedError:
                return self._refuse("The person on the Mac did not allow it.")
            except (ApprovalExpiredError, ApprovalPendingError):
                return self._refuse("Nobody answered OSMates' question on the Mac.")
            except NotPermittedError:
                if self._allowed_nothing_changing():
                    self.reason = None
                    return True
                return self._refuse("OSMates does not allow this agent to change the machine.")
            self._driving = True
            self.reason = None
            return True

    def performed(self, action: str) -> None:
        if action not in READS:
            self._driving = True

    def failed(self, error: OSMatesError) -> None:
        if isinstance(error, LEASE_ERRORS):
            self._driving = False

    def _allowed_nothing_changing(self) -> bool:
        access = self.machine.info().get("access")
        scopes = set(access.get("scopes", ())) if isinstance(access, dict) else set()
        return not (scopes - NOT_CHANGING)

    def _refuse(self, reason: str) -> bool:
        self.reason = reason
        self._driving = False
        return False
