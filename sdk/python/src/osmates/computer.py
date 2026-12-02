from __future__ import annotations

import time
from collections.abc import Mapping, Sequence
from typing import Any, Callable, TypeVar

from .approval import HostApproval
from .client import Machine
from .errors import OSMatesError
from .results import ActionsResult, Screenshot

T = TypeVar("T")

# Fixed words for a model: OSMates' own messages can quote the guest, which a model must not take as instructions.
PHRASES: dict[str, str] = {
    "frameOutdated": "The display changed since the last screenshot. Take a screenshot first.",
    "controlPausedByPerson": "The person on the Mac took control of the machine. Take a screenshot later.",
    "controlHeld": "Another agent's session drives this machine.",
    "controlEnded": "The person ended this agent's session on the machine.",
    "approvalRefused": "The person on the Mac did not allow it.",
    "approvalExpired": "Nobody answered OSMates' question on the Mac.",
    "approvalPending": "Nobody answered OSMates' question on the Mac.",
    "notPermitted": "OSMates does not allow this agent to do that.",
    "machineNotRunning": "The machine is not running.",
    "machinePaused": "The machine is paused.",
    "machineSuspended": "The machine is suspended.",
    "guestScreenLocked": "The machine's screen is locked.",
    "guestNotSignedIn": "Nobody is signed in at the machine's screen.",
    "displayNotDrawn": "The machine's display shows nothing yet.",
    "displayUnavailable": "The machine has no display.",
    "notTypeable": "The guest's keyboard layout cannot type that text.",
    "inputNotSent": "The input did not reach the machine.",
    "guestAgentUnavailable": "The machine's guest agent is not answering.",
    "invalidInput": "OSMates refused the action's input.",
}

# Anthropic's members and OpenAI's actions that input_actions takes as they are (https://osmates.com/docs/agent-tools).
POINTER_AND_KEYS = frozenset(
    {
        "key",
        "hold_key",
        "mouse_move",
        "left_mouse_down",
        "left_mouse_up",
        "left_click",
        "left_click_drag",
        "right_click",
        "middle_click",
        "double_click",
        "triple_click",
        "scroll",
        "click",
        "drag",
        "keypress",
        "move",
    }
)
MAX_WAIT = 300.0


class ComputerError(Exception):
    def __init__(self, phrase: str, error: OSMatesError | None = None) -> None:
        super().__init__(phrase)
        self.phrase = phrase
        self.error = error


def phrase(error: OSMatesError) -> str:
    if error.code in PHRASES:
        return PHRASES[error.code or ""]
    if error.code:
        return f"OSMates could not do it ({error.code})."
    return "OSMates could not do it."


class Computer:
    def __init__(
        self,
        machine: Machine,
        *,
        max_long_edge: int = 1280,
        image_format: str = "png",
        approval: HostApproval | None = None,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.machine = machine
        self.max_long_edge = max_long_edge
        self.image_format = image_format
        self.approval = approval if approval is not None else HostApproval(machine)
        self._sleep = sleep
        self.last: Screenshot | None = None

    def confirm(self, action: str) -> bool:
        try:
            return self.approval.confirm(action)
        except OSMatesError as error:
            raise ComputerError(phrase(error), error) from None

    def _guard(self, action: str, run: Callable[[], T]) -> T:
        try:
            value = run()
        except OSMatesError as error:
            self.approval.failed(error)
            raise ComputerError(phrase(error), error) from None
        self.approval.performed(action)
        return value

    def screenshot(self) -> Screenshot:
        shot: Screenshot = self._guard(
            "screenshot", lambda: self.machine.screenshot(max_long_edge=self.max_long_edge, format=self.image_format)
        )
        self.last = shot
        return shot

    def _space(self) -> Screenshot:
        return self.last if self.last is not None else self.screenshot()

    def zoom(self, region: Sequence[float]) -> Screenshot:
        shown = self._space()
        self._check_region(region, shown)
        return self._guard(
            "zoom",
            lambda: self.machine.screenshot(
                max_long_edge=self.max_long_edge,
                format=self.image_format,
                region=list(region),
                coordinate_space="screenshot",
                screenshot_width=shown.width,
            ),
        )

    def perform(self, action: Mapping[str, Any]) -> ActionsResult:
        name = str(action.get("action", ""))
        if name not in POINTER_AND_KEYS:
            raise ComputerError(f"OSMates' driver does not take the action {name!r}.")
        shown = self._space()
        self._check_points(action, shown)
        return self._guard(
            name,
            lambda: self.machine.actions(
                [action], frame_id=shown.frame_id, coordinate_space="screenshot", screenshot_width=shown.width
            ),
        )

    def type(self, text: str) -> str:
        result = self._guard("type", lambda: self.machine.type_text(text))
        return self.line(result.verification)

    def cursor_position(self) -> tuple[int, int]:
        shown = self._space()
        result: ActionsResult = self._guard(
            "cursor_position",
            lambda: self.machine.actions(
                [{"action": "cursor_position"}], coordinate_space="screenshot", screenshot_width=shown.width
            ),
        )
        if result.cursor is None:
            raise ComputerError("The pointer has not been placed yet.")
        return result.cursor

    def wait(self, seconds: float) -> None:
        if not 0 <= seconds <= MAX_WAIT:
            raise ComputerError(f"A wait lasts 0 to {int(MAX_WAIT)} seconds.")
        self._sleep(seconds)

    def settle(self, timeout: int = 3) -> None:
        self._guard("wait", lambda: self.machine.wait_screen(until="stable", timeout=timeout))

    @staticmethod
    def line(verification: Any) -> str:
        if verification is not None and getattr(verification, "status", "") == "unverified":
            return "The screen did not change within a second; check a new screenshot."
        return ""

    def _check_points(self, action: Mapping[str, Any], shown: Screenshot) -> None:
        points = []
        for key in ("coordinate", "start_coordinate"):
            value = action.get(key)
            if isinstance(value, (list, tuple)) and len(value) == 2:
                points.append((value[0], value[1]))
        if "x" in action and "y" in action:
            points.append((action["x"], action["y"]))
        for point in action.get("path", ()) or ():
            if isinstance(point, Mapping):
                points.append((point.get("x"), point.get("y")))
        for x, y in points:
            if not (isinstance(x, (int, float)) and isinstance(y, (int, float))):
                raise ComputerError("A coordinate is not a number.")
            if not (0 <= x < shown.width and 0 <= y < shown.height):
                raise ComputerError(f"({x}, {y}) is outside the {shown.width}x{shown.height} screenshot.")

    @staticmethod
    def _check_region(region: Sequence[float], shown: Screenshot) -> None:
        if len(region) != 4:
            raise ComputerError("A region is [x0, y0, x1, y1].")
        x0, y0, x1, y1 = region
        if not (0 <= x0 < x1 <= shown.width and 0 <= y0 < y1 <= shown.height):
            raise ComputerError(f"The region is outside the {shown.width}x{shown.height} screenshot.")
