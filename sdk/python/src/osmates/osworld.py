from __future__ import annotations

import ipaddress
import os
import time
import uuid
from collections.abc import Mapping
from typing import Any, Callable

from desktop_env.providers.base import Provider, VMManager

from .client import Machine, OSMates
from .errors import CheckFailedError, NoSuchMachineError, OSMatesError

# Built on OSWorld 9466ba2c's desktop_env/providers/base.py; path_to_vm is a machine's name in OSMates' library.

TEMPLATES: dict[str, str] = {"linux": "osworld-ubuntu", "windows": "osworld-windows", "macos": "osworld-macos"}
DEFAULT_SIZE: tuple[int, int] = (1920, 1080)
PREFIX = "osworld"
# DesktopEnv's default snapshot_name, which a clone the manager made takes at its first start.
INITIAL_SNAPSHOT = "init_state"

# The clones a manager made in this process, with the screen size OSWorld asked for each.
_CLONES: dict[str, tuple[int, int]] = {}
_SAVED: set[str] = set()


def os_family(os_type: str | None) -> str:
    value = (os_type or "ubuntu").lower()
    if value in {"ubuntu", "linux", "debian"}:
        return "linux"
    if value in {"windows", "win"}:
        return "windows"
    if value in {"macos", "mac", "darwin", "osx"}:
        return "macos"
    raise ValueError(f"OSMates' OSWorld provider runs Ubuntu, Windows or macOS, not {os_type}.")


def screen_size(path_to_vm: str, given: tuple[int, int] | None = None) -> tuple[int, int]:
    if given is not None:
        return given
    if path_to_vm in _CLONES:
        return _CLONES[path_to_vm]
    # DesktopEnv's own default reads these two.
    return (
        int(os.environ.get("SCREEN_WIDTH", DEFAULT_SIZE[0])),
        int(os.environ.get("SCREEN_HEIGHT", DEFAULT_SIZE[1])),
    )


def guest_address(info: Mapping[str, Any]) -> str | None:
    agent = info.get("agent")
    guest = agent.get("guest") if isinstance(agent, Mapping) else None
    for entry in (guest or {}).get("addresses", ()) or ():
        try:
            address = ipaddress.ip_address(str(entry.get("address", "")).split("%")[0].split("/")[0])
        except ValueError:
            continue
        if address.version == 4 and not (address.is_loopback or address.is_link_local or address.is_unspecified):
            return str(address)
    return None


class OSMatesProvider(Provider):
    def __init__(
        self,
        region: str | None = None,
        *,
        client: OSMates | None = None,
        screen_size: tuple[int, int] | None = None,
        include_memory: bool = True,
        timeout: float = 600.0,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        super().__init__(region)
        self.client = client or OSMates()
        self.screen_size = screen_size
        self.include_memory = include_memory
        self.timeout = timeout
        self._clock = clock
        self._sleep = sleep
        self._os: dict[str, str] = {}

    def _machine(self, path_to_vm: str) -> Machine:
        return self.client.machine(path_to_vm)

    def start_emulator(self, path_to_vm: str, headless: bool, os_type: str = "Ubuntu") -> None:
        machine = self._machine(path_to_vm)
        self._os[path_to_vm] = os_family(os_type)
        if machine.status().state != "running":
            machine.start(open_window=not headless, wait_for="agent")
        self.prepare(path_to_vm)
        if path_to_vm in _CLONES and path_to_vm not in _SAVED:
            self.save_state(path_to_vm, INITIAL_SNAPSHOT)
            _SAVED.add(path_to_vm)

    # The benchmark's screen is exact, and a macOS machine keeps SIP on and its template's Accessibility grant.
    def prepare(self, path_to_vm: str) -> None:
        machine = self._machine(path_to_vm)
        family = self._os.get(path_to_vm, "linux")
        width, height = screen_size(path_to_vm, self.screen_size)
        if family == "macos":
            check_macos(machine)
        try:
            machine.resize(width, height, scale=None if family == "macos" else 1)
        except CheckFailedError as error:
            raise RuntimeError(f"{path_to_vm} did not take the screen size {width}x{height}: {error.message}") from None
        shot = machine.screenshot(max_long_edge=min(max(width, height), 2576), format="png")
        if (shot.display_width, shot.display_height) != (width, height):
            raise RuntimeError(
                f"{path_to_vm} shows {shot.display_width}x{shot.display_height}, not the {width}x{height} asked for."
            )

    def get_ip_address(self, path_to_vm: str) -> str:
        machine = self._machine(path_to_vm)
        deadline = self._clock() + self.timeout
        while True:
            address = guest_address(machine.info())
            if address is not None:
                return address
            if self._clock() >= deadline:
                raise RuntimeError(f"{path_to_vm} reported no IPv4 address within {int(self.timeout)} seconds.")
            self._sleep(2.0)

    def save_state(self, path_to_vm: str, snapshot_name: str) -> None:
        machine = self._machine(path_to_vm)
        try:
            machine.snapshot(snapshot_name, include_memory=self.include_memory)
        except OSMatesError as error:
            if not self.include_memory or error.code not in {"cannotSuspend", "memoryNotSaved"}:
                raise
            machine.snapshot(snapshot_name, include_memory=False)

    def revert_to_snapshot(self, path_to_vm: str, snapshot_name: str) -> str:
        machine = self._machine(path_to_vm)
        machine.revert(snapshot_name)
        if machine.status().state != "running":
            machine.start(open_window=False, wait_for="agent")
        self.prepare(path_to_vm)
        return path_to_vm

    def stop_emulator(self, path_to_vm: str, region: str | None = None, *args: Any, **kwargs: Any) -> None:
        machine = self._machine(path_to_vm)
        if path_to_vm not in _CLONES:
            if machine.status().state not in {"stopped", "offline"}:
                machine.stop()
            return
        # A throwaway clone needs no clean shutdown, and goes even when its stop fails or is cut off.
        try:
            if machine.status().state not in {"stopped", "offline"}:
                machine.stop(force=True, discard_memory=True)
        finally:
            try:
                machine.delete()
            except NoSuchMachineError:
                pass
            _CLONES.pop(path_to_vm, None)
            _SAVED.discard(path_to_vm)


def check_macos(machine: Machine) -> None:
    result = machine.exec(["/usr/bin/csrutil", "status"], timeout=60)
    if "enabled" not in result.stdout_text.lower() or "disabled" in result.stdout_text.lower():
        raise RuntimeError(
            f"{machine.name} has System Integrity Protection off; benchmarks run with it on. "
            "Use a template with SIP on."
        )
    session = ((machine.info().get("agent") or {}).get("session")) or {}
    if session.get("isAccessibilityAllowed") is not True:
        raise RuntimeError(
            f"{machine.name} has not allowed OSMates Agent to control the Mac. Allow it once in the template's "
            "Privacy & Security settings (Device Control and Data Access, or Accessibility before macOS 27), "
            "then clone it again."
        )


class OSMatesVMManager(VMManager):
    def __init__(
        self,
        *,
        client: OSMates | None = None,
        templates: Mapping[str, str] | None = None,
        prefix: str = PREFIX,
    ) -> None:
        self.client = client or OSMates()
        self.templates = {**TEMPLATES, **dict(templates or {})}
        self.prefix = prefix
        self._occupied: dict[str, int] = {}

    def initialize_registry(self, **kwargs: Any) -> None:
        return None

    def add_vm(self, vm_path: str, **kwargs: Any) -> None:
        return None

    def delete_vm(self, vm_path: str, **kwargs: Any) -> None:
        self._occupied.pop(vm_path, None)

    def occupy_vm(self, vm_path: str, pid: int, **kwargs: Any) -> None:
        self._occupied[vm_path] = pid

    def list_free_vms(self, **kwargs: Any) -> list[str]:
        return [name for name in _CLONES if self._occupied.get(name) is None or not _alive(self._occupied[name])]

    def check_and_clean(self, **kwargs: Any) -> None:
        for name in list(self._occupied):
            if not _alive(self._occupied[name]):
                self._occupied.pop(name)

    def get_vm_path(
        self,
        os_type: str = "Ubuntu",
        region: str | None = None,
        screen_size: tuple[int, int] = DEFAULT_SIZE,
        **kwargs: Any,
    ) -> str:
        family = os_family(os_type)
        name = f"{self.prefix}-{family}-{uuid.uuid4().hex[:8]}"
        # bind_to_session stops the clone if this process dies; stop_emulator deletes it.
        self.client.clone(self.templates[family], name, bind_to_session=True)
        _CLONES[name] = (int(screen_size[0]), int(screen_size[1]))
        return name


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def create_vm_manager_and_provider(region: str | None = None) -> tuple[OSMatesVMManager, OSMatesProvider]:
    client = OSMates()
    return OSMatesVMManager(client=client), OSMatesProvider(region, client=client)
