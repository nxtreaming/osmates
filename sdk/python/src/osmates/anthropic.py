from __future__ import annotations

import asyncio
from typing import Any

from anthropic.tools import ToolError
from anthropic.tools.computer import (
    BetaAbstractComputerToolset20260801,
    BetaAsyncAbstractComputerToolset20260801,
    BetaComputerConfirmContext,
    BetaComputerCursorPositionResult,
    BetaScreenshotResult,
    BetaToolConfigs,
    BetaToolsetCallContext,
)
from anthropic.types.beta import BetaComputerToolsetConfigsParam

from .approval import HostApproval
from .client import Machine, OSMates
from .computer import Computer, ComputerError
from .errors import OSMatesError

# Built on anthropic 2.8.0's BetaAbstractComputerToolset20260801 (src/anthropic/lib/tools/_toolsets/_computer.py).


def _input(name: str, value: Any) -> dict[str, Any]:
    fields = value.to_dict(exclude_none=True) if hasattr(value, "to_dict") else dict(value or {})
    return {"action": name, **fields}


def _result(
    computer: Computer, name: str, value: Any
) -> BetaScreenshotResult | BetaComputerCursorPositionResult | str | None:
    if name == "screenshot":
        shot = computer.screenshot()
        return BetaScreenshotResult(
            data=shot.base64(), media_type="image/png" if shot.media_type == "image/png" else "image/jpeg"
        )
    if name == "zoom":
        shot = computer.zoom(list(getattr(value, "region", None) or []))
        return BetaScreenshotResult(
            data=shot.base64(), media_type="image/png" if shot.media_type == "image/png" else "image/jpeg"
        )
    if name == "cursor_position":
        x, y = computer.cursor_position()
        return BetaComputerCursorPositionResult(x=x, y=y)
    if name == "type":
        return computer.type(str(getattr(value, "text", ""))) or None
    if name == "wait":
        computer.wait(float(getattr(value, "duration", 0)))
        return None
    return Computer.line(computer.perform(_input(name, value)).verification) or None


def _computer(
    machine: Machine | str,
    client: OSMates | None,
    max_long_edge: int,
    image_format: str,
    approval: HostApproval | None,
) -> Computer:
    if isinstance(machine, str):
        machine = (client or OSMates()).machine(machine)
    return Computer(machine, max_long_edge=max_long_edge, image_format=image_format, approval=approval)


class OSMatesComputer(BetaAbstractComputerToolset20260801):
    def __init__(
        self,
        machine: Machine | str,
        *,
        client: OSMates | None = None,
        max_long_edge: int = 1280,
        image_format: str = "png",
        approval: HostApproval | None = None,
        release_on_close: bool = True,
        configs: BetaComputerToolsetConfigsParam | None = None,
        tool_configs: BetaToolConfigs | None = None,
    ) -> None:
        self.computer = _computer(machine, client, max_long_edge, image_format, approval)
        self.release_on_close = release_on_close
        super().__init__(configs=configs, confirm=self._confirm, tool_configs=tool_configs)

    def _confirm(self, context: BetaComputerConfirmContext) -> bool:
        try:
            allowed = self.computer.confirm(context.member)
        except ComputerError as error:
            raise ToolError(error.phrase) from None
        if not allowed:
            raise ToolError(self.computer.approval.reason or "The person on the Mac did not allow it.")
        return True

    def execute(self, context: BetaToolsetCallContext, name: Any, input: Any) -> Any:
        try:
            return _result(self.computer, name, input)
        except ComputerError as error:
            raise ToolError(error.phrase) from None

    def close(self) -> None:
        super().close()
        _release(self.computer, self.release_on_close)


class AsyncOSMatesComputer(BetaAsyncAbstractComputerToolset20260801):
    def __init__(
        self,
        machine: Machine | str,
        *,
        client: OSMates | None = None,
        max_long_edge: int = 1280,
        image_format: str = "png",
        approval: HostApproval | None = None,
        release_on_close: bool = True,
        configs: BetaComputerToolsetConfigsParam | None = None,
        tool_configs: BetaToolConfigs | None = None,
    ) -> None:
        self.computer = _computer(machine, client, max_long_edge, image_format, approval)
        self.release_on_close = release_on_close
        super().__init__(configs=configs, confirm=self._confirm, tool_configs=tool_configs)

    async def _confirm(self, context: BetaComputerConfirmContext) -> bool:
        try:
            allowed = await asyncio.to_thread(self.computer.confirm, context.member)
        except ComputerError as error:
            raise ToolError(error.phrase) from None
        if not allowed:
            raise ToolError(self.computer.approval.reason or "The person on the Mac did not allow it.")
        return True

    async def execute(self, context: BetaToolsetCallContext, name: Any, input: Any) -> Any:
        try:
            return await asyncio.to_thread(_result, self.computer, name, input)
        except ComputerError as error:
            raise ToolError(error.phrase) from None

    async def close(self) -> None:
        await super().close()
        await asyncio.to_thread(_release, self.computer, self.release_on_close)


def _release(computer: Computer, release: bool) -> None:
    if release and computer.approval.driving:
        try:
            computer.machine.release_control()
        except OSMatesError:
            pass
