from __future__ import annotations

import importlib
import sys
import types
import unittest
from abc import ABC, abstractmethod

from support import Clock

from osmates import OSMates, OSMatesError
from osmates.testing import FakeTransport, exec_result, failure, screenshot


def install_base() -> None:
    # The two classes of OSWorld's desktop_env/providers/base.py, without OSWorld's dependencies.
    if importlib.util.find_spec("desktop_env") is not None:
        return

    class Provider(ABC):
        def __init__(self, region: str | None = None) -> None:
            self.region = region

        @abstractmethod
        def start_emulator(self, path_to_vm: str, headless: bool): ...

        @abstractmethod
        def get_ip_address(self, path_to_vm: str) -> str: ...

        @abstractmethod
        def save_state(self, path_to_vm: str, snapshot_name: str): ...

        @abstractmethod
        def revert_to_snapshot(self, path_to_vm: str, snapshot_name: str) -> str: ...

        @abstractmethod
        def stop_emulator(self, path_to_vm: str): ...

    class VMManager(ABC):
        checked_and_cleaned = False

        @abstractmethod
        def initialize_registry(self, **kwargs): ...

        @abstractmethod
        def add_vm(self, vm_path, **kwargs): ...

        @abstractmethod
        def delete_vm(self, vm_path, **kwargs): ...

        @abstractmethod
        def occupy_vm(self, vm_path, pid, **kwargs): ...

        @abstractmethod
        def list_free_vms(self, **kwargs): ...

        @abstractmethod
        def check_and_clean(self, **kwargs): ...

        @abstractmethod
        def get_vm_path(self, **kwargs): ...

    base = types.ModuleType("desktop_env.providers.base")
    base.Provider = Provider
    base.VMManager = VMManager
    for name in ("desktop_env", "desktop_env.providers"):
        sys.modules.setdefault(name, types.ModuleType(name))
    sys.modules["desktop_env.providers.base"] = base


install_base()
from osmates import osworld

RUNNING = {"status": {"name": "osworld-linux-1", "id": "A", "state": "running"}}
STOPPED = {"status": {"name": "osworld-linux-1", "id": "A", "state": "stopped"}}
SIP_ON = exec_result("System Integrity Protection status: enabled.\n")


def info(*, address: str = "192.168.64.7", accessibility: bool = True, state: str = "running") -> dict:
    return {
        "status": {"name": "m", "id": "A", "state": state},
        "agent": {
            "guest": {"addresses": [{"address": "fe80::1"}, {"address": "127.0.0.1"}, {"address": address}]},
            "session": {"isAccessibilityAllowed": accessibility},
        },
    }


def provider(fake: FakeTransport, **options: object) -> osworld.OSMatesProvider:
    clock = Clock()
    client = OSMates(fake, clock=clock, sleep=clock.sleep)
    return osworld.OSMatesProvider(client=client, clock=clock, sleep=clock.sleep, **options)


class ProviderTests(unittest.TestCase):
    def tearDown(self) -> None:
        osworld._CLONES.clear()
        osworld._SAVED.clear()

    def test_it_is_osworlds_provider(self) -> None:
        self.assertTrue(issubclass(osworld.OSMatesProvider, sys.modules["desktop_env.providers.base"].Provider))
        self.assertTrue(issubclass(osworld.OSMatesVMManager, sys.modules["desktop_env.providers.base"].VMManager))

    def test_start_boots_the_machine_and_sets_the_exact_screen(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_info", STOPPED)
            .answer("vm_start", {"name": "dev", "state": "running"})
            .answer("vm_resize", {"width": 1920, "height": 1080})
            .answer("screen_capture", screenshot(1920, 1080, scale=1))
        )
        provider(fake, screen_size=(1920, 1080)).start_emulator("dev", headless=True, os_type="Ubuntu")
        self.assertEqual(
            fake.arguments("vm_start"), [{"name": "dev", "open_window": False, "wait_for": "agent", "wait_seconds": 30}]
        )
        self.assertEqual(fake.arguments("vm_resize"), [{"vm": "dev", "width": 1920, "height": 1080, "scale": 1}])

    def test_a_clone_the_manager_made_saves_its_first_state_with_memory(self) -> None:
        osworld._CLONES["osworld-linux-1"] = (1280, 720)
        fake = (
            FakeTransport()
            .default("vm_info", RUNNING)
            .default("vm_resize", {})
            .default("screen_capture", screenshot(1280, 720, scale=1))
            .answer("vm_snapshot", {"name": "init_state", "id": "S", "includesMemory": True})
        )
        chosen = provider(fake)
        chosen.start_emulator("osworld-linux-1", headless=True, os_type="Ubuntu")
        chosen.start_emulator("osworld-linux-1", headless=True, os_type="Ubuntu")
        self.assertEqual(
            fake.arguments("vm_snapshot"),
            [{"vm": "osworld-linux-1", "name": "init_state", "include_memory": True, "wait_seconds": 30}],
        )
        self.assertEqual(
            fake.arguments("vm_resize")[0], {"vm": "osworld-linux-1", "width": 1280, "height": 720, "scale": 1}
        )

    def test_a_screen_that_does_not_match_fails(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_info", RUNNING)
            .answer("vm_resize", {"width": 1920, "height": 1080})
            .answer("screen_capture", screenshot(1280, 720, scale=1))
        )
        with self.assertRaises(RuntimeError):
            provider(fake, screen_size=(1920, 1080)).start_emulator("dev", headless=True, os_type="Windows")

    def test_macos_keeps_sip_on_and_its_accessibility_grant(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_info", RUNNING, info())
            .answer("vm_exec", SIP_ON)
            .answer("vm_resize", {"width": 1920, "height": 1080})
            .answer("screen_capture", screenshot(1920, 1080, scale=1))
        )
        provider(fake, screen_size=(1920, 1080)).start_emulator("mac", headless=False, os_type="macOS")
        self.assertEqual(fake.arguments("vm_exec")[0]["argv"], ["/usr/bin/csrutil", "status"])
        self.assertEqual(fake.arguments("vm_resize"), [{"vm": "mac", "width": 1920, "height": 1080}])

    def test_macos_with_sip_off_is_refused(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_info", RUNNING)
            .answer("vm_exec", exec_result("System Integrity Protection status: disabled.\n"))
        )
        with self.assertRaises(RuntimeError) as raised:
            provider(fake).start_emulator("mac", headless=True, os_type="macOS")
        self.assertIn("System Integrity Protection", str(raised.exception))
        self.assertNotIn("vm_resize", fake.tools())

    def test_macos_without_the_accessibility_grant_is_refused(self) -> None:
        fake = FakeTransport().answer("vm_info", RUNNING, info(accessibility=False)).answer("vm_exec", SIP_ON)
        with self.assertRaises(RuntimeError) as raised:
            provider(fake).start_emulator("mac", headless=True, os_type="macOS")
        self.assertIn("OSMates Agent", str(raised.exception))

    def test_the_address_is_the_guests_ipv4(self) -> None:
        fake = FakeTransport().answer("vm_info", {"agent": {"guest": {"addresses": []}}}, info(address="192.168.64.9"))
        self.assertEqual(provider(fake).get_ip_address("dev"), "192.168.64.9")

    def test_no_address_in_time_fails(self) -> None:
        fake = FakeTransport({"vm_info": {"agent": {}}})
        with self.assertRaises(RuntimeError):
            provider(fake, timeout=10).get_ip_address("dev")

    def test_state_is_a_snapshot_with_memory(self) -> None:
        fake = FakeTransport().answer("vm_snapshot", failure("memoryNotSaved"), {"name": "init_state", "id": "S"})
        provider(fake).save_state("dev", "init_state")
        self.assertEqual(
            [arguments.get("include_memory") for arguments in fake.arguments("vm_snapshot")], [True, False]
        )

    def test_revert_restores_the_snapshot_and_the_screen(self) -> None:
        fake = (
            FakeTransport()
            .answer("vm_revert", {"job": "j", "status": {}})
            .answer("vm_info", RUNNING)
            .answer("vm_resize", {})
            .answer("screen_capture", screenshot(1920, 1080, scale=1))
        )
        self.assertEqual(provider(fake, screen_size=(1920, 1080)).revert_to_snapshot("dev", "init_state"), "dev")
        self.assertEqual(fake.arguments("vm_revert"), [{"vm": "dev", "snapshot": "init_state", "wait_seconds": 30}])

    def test_stop_deletes_only_the_clones_it_made(self) -> None:
        osworld._CLONES["osworld-linux-1"] = (1920, 1080)
        fake = (
            FakeTransport()
            .answer("vm_info", RUNNING, RUNNING)
            .answer("vm_stop", {"outcome": "shutdown"}, {"outcome": "shutdown"})
            .answer("vm_delete", {"job": "j"})
        )
        chosen = provider(fake)
        chosen.stop_emulator("osworld-linux-1")
        chosen.stop_emulator("my-machine")
        self.assertEqual(
            fake.arguments("vm_stop"),
            [{"vm": "osworld-linux-1", "force": True, "discard_memory": True}, {"vm": "my-machine"}],
        )
        self.assertEqual(fake.arguments("vm_delete"), [{"vm": "osworld-linux-1", "wait_seconds": 30}])
        self.assertNotIn("osworld-linux-1", osworld._CLONES)

    def test_a_clone_is_deleted_when_its_stop_fails_or_is_cut_off(self) -> None:
        def interrupted(arguments: dict) -> dict:
            raise KeyboardInterrupt

        for stop, raised in ((failure("machineRequestRefused"), OSMatesError), (interrupted, KeyboardInterrupt)):
            with self.subTest(raised=raised.__name__):
                osworld._CLONES["osworld-linux-1"] = (1920, 1080)
                fake = (
                    FakeTransport()
                    .answer("vm_info", RUNNING)
                    .answer("vm_stop", stop)
                    .answer("vm_delete", {"job": "j"})
                )
                with self.assertRaises(raised):
                    provider(fake).stop_emulator("osworld-linux-1")
                self.assertEqual(fake.tools(), ["vm_info", "vm_stop", "vm_delete"])
                self.assertNotIn("osworld-linux-1", osworld._CLONES)

    def test_a_clone_already_gone_counts_as_deleted(self) -> None:
        osworld._CLONES["osworld-linux-1"] = (1920, 1080)
        fake = FakeTransport().answer("vm_info", STOPPED).answer("vm_delete", failure("noSuchMachine"))
        provider(fake).stop_emulator("osworld-linux-1")
        self.assertNotIn("osworld-linux-1", osworld._CLONES)


class ManagerTests(unittest.TestCase):
    def tearDown(self) -> None:
        osworld._CLONES.clear()
        osworld._SAVED.clear()

    def test_a_new_path_is_a_clone_of_the_template_for_its_system(self) -> None:
        fake = FakeTransport().default("vm_clone", lambda arguments: {"name": arguments["name"]})
        manager = osworld.OSMatesVMManager(client=OSMates(fake), templates={"windows": "win-bench"})
        path = manager.get_vm_path(os_type="Windows", screen_size=(1280, 720))
        self.assertTrue(path.startswith("osworld-windows-"))
        self.assertEqual(fake.arguments("vm_clone"), [{"source": "win-bench", "name": path, "bind_to_session": True}])
        self.assertEqual(osworld.screen_size(path), (1280, 720))
        self.assertEqual(manager.list_free_vms(), [path])
        manager.occupy_vm(path, 1)
        self.assertEqual(manager.list_free_vms(), [])

    def test_an_unknown_system_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            osworld.os_family("Solaris")


if __name__ == "__main__":
    unittest.main()
