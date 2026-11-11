from __future__ import annotations

import asyncio
from typing import Any

from openai import AsyncComputerToolset, ComputerToolset
from openai.types.responses.response_computer_tool_call_output_screenshot_param import (
    ResponseComputerToolCallOutputScreenshotParam as ScreenshotParam,
)

from .approval import HostApproval
from .client import Machine, OSMates
from .computer import Computer, ComputerError
from .errors import OSMatesError

# Built on openai 3.49.0's ComputerToolset (src/openai/lib/computer.py).


class ActionRefused(RuntimeError):
    pass


def _fields(action: Any) -> dict[str, Any]:
    fields = action.to_dict(exclude_none=True) if hasattr(action, "to_dict") else dict(action)
    fields["action"] = fields.pop("type")
    return fields


def _screenshot(computer: Computer) -> ScreenshotParam:
    return {"type": "computer_screenshot", "image_url": computer.screenshot().data_url()}


class OSMatesComputerDriver:
    def __init__(
        self,
        machine: Machine | str,
        *,
        client: OSMates | None = None,
        max_long_edge: int = 1280,
        image_format: str = "png",
        approval: HostApproval | None = None,
        wait_timeout: int = 3,
    ) -> None:
        if isinstance(machine, str):
            machine = (client or OSMates()).machine(machine)
        self.computer = Computer(machine, max_long_edge=max_long_edge, image_format=image_format, approval=approval)
        self.wait_timeout = wait_timeout

    # ActionRefused carries OSMates' reason, which an answer of False would lose.
    def before_action(self, action: Any) -> bool:
        try:
            allowed = self.computer.confirm(str(getattr(action, "type", "")))
        except ComputerError as error:
            raise ActionRefused(error.phrase) from None
        if not allowed:
            raise ActionRefused(self.computer.approval.reason or "The person on the Mac did not allow it.")
        return True

    def _perform(self, action: Any) -> None:
        try:
            self.computer.perform(_fields(action))
        except ComputerError as error:
            raise ActionRefused(error.phrase) from None

    def click(self, action: Any) -> None:
        self._perform(action)

    def double_click(self, action: Any) -> None:
        self._perform(action)

    def drag(self, action: Any) -> None:
        self._perform(action)

    def keypress(self, action: Any) -> None:
        self._perform(action)

    def move(self, action: Any) -> None:
        self._perform(action)

    def scroll(self, action: Any) -> None:
        self._perform(action)

    def type(self, action: Any) -> None:
        try:
            self.computer.type(str(action.text))
        except ComputerError as error:
            raise ActionRefused(error.phrase) from None

    def wait(self, action: Any) -> None:
        try:
            self.computer.settle(self.wait_timeout)
        except ComputerError as error:
            raise ActionRefused(error.phrase) from None

    def screenshot(self) -> ScreenshotParam:
        try:
            return _screenshot(self.computer)
        except ComputerError as error:
            raise ActionRefused(error.phrase) from None

    def release(self) -> None:
        if self.computer.approval.driving:
            try:
                self.computer.machine.release_control()
            except OSMatesError:
                pass

    def toolset(self) -> ComputerToolset:
        return ComputerToolset(self)


class AsyncOSMatesComputerDriver:
    def __init__(self, machine: Machine | str, **options: Any) -> None:
        self.sync = OSMatesComputerDriver(machine, **options)

    async def before_action(self, action: Any) -> bool:
        return await asyncio.to_thread(self.sync.before_action, action)

    async def click(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.click, action)

    async def double_click(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.double_click, action)

    async def drag(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.drag, action)

    async def keypress(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.keypress, action)

    async def move(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.move, action)

    async def scroll(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.scroll, action)

    async def type(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.type, action)

    async def wait(self, action: Any) -> None:
        await asyncio.to_thread(self.sync.wait, action)

    async def screenshot(self) -> ScreenshotParam:
        return await asyncio.to_thread(self.sync.screenshot)

    async def release(self) -> None:
        await asyncio.to_thread(self.sync.release)

    def toolset(self) -> AsyncComputerToolset:
        return AsyncComputerToolset(self)
