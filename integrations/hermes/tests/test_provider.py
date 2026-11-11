from __future__ import annotations

import os
import unittest
from unittest import mock

from support import HAS_HERMES, NEEDS_HERMES, HermesHome, HostGuest, client, machine_answers, plugin, submodule

from osmates.testing import FakeTransport

DANGEROUS = "rm -rf /tmp/osmates-hermes-check"


@unittest.skipUnless(HAS_HERMES, NEEDS_HERMES)
class ProviderTests(HermesHome):
    def provider(self, fake: FakeTransport | None = None, settings=None, command: str | None = "/bin/osmates"):
        provider = submodule("provider")
        read = submodule("settings").Settings() if settings is None else settings
        return provider.OSMatesProvider(
            client=lambda: client(fake or FakeTransport()), settings=lambda: read, command=lambda: command
        )

    def test_it_is_a_terminal_environment_provider_that_keeps_hermes_guards(self) -> None:
        from agent.terminal_env_provider import TerminalEnvironmentProvider

        provider = self.provider()
        self.assertIsInstance(provider, TerminalEnvironmentProvider)
        self.assertEqual((provider.name, provider.display_name), ("osmates", "OSMates"))
        self.assertTrue(provider.is_remote and provider.is_container)
        self.assertFalse(provider.skip_container_guards)
        self.assertTrue(provider.session_isolated_when_nonpersistent)
        self.assertFalse(provider.supports_streams)
        self.assertEqual(provider.default_cwd, "~")
        self.assertIsNone(provider.cache_path_base)
        self.assertEqual(provider.strip_env_keys, frozenset())
        self.assertEqual(provider.env_description, "a disposable OSMates clone of the template for agents")

    def test_register_hands_hermes_the_provider(self) -> None:
        from agent import terminal_env_registry

        context = mock.Mock()
        context.register_terminal_environment_provider.side_effect = terminal_env_registry.register_provider
        plugin().register(context)
        self.assertEqual(terminal_env_registry.plugin_backend_names(), ["osmates"])
        self.assertIs(terminal_env_registry.provider_flag("osmates", "skip_container_guards", True), False)

    def test_a_dangerous_command_asks_as_it_does_with_the_local_backend(self) -> None:
        from agent import terminal_env_registry

        terminal_env_registry.register_provider(self.provider())
        from tools import approval

        asked: list[tuple[str, str]] = []

        def ask(command: str, description: str, **options: object) -> str:
            asked.append((command, description))
            return "deny"

        with mock.patch.dict(os.environ, {"HERMES_INTERACTIVE": "1"}):
            answers = {
                backend: approval.check_all_command_guards(DANGEROUS, backend, approval_callback=ask)
                for backend in ("local", "osmates", "docker")
            }
        self.assertFalse(answers["local"]["approved"])
        self.assertFalse(answers["osmates"]["approved"])
        self.assertEqual(
            {key: value for key, value in answers["osmates"].items()},
            {key: value for key, value in answers["local"].items()},
        )
        self.assertEqual([command for command, _ in asked], [DANGEROUS, DANGEROUS])
        self.assertTrue(answers["docker"]["approved"])

    def test_requirements_need_the_command_line_and_a_clone_per_task(self) -> None:
        provider = self.provider()
        with self.assertLogs(submodule("provider").logger, "ERROR") as logged:
            self.assertFalse(provider.check_requirements({"container_persistent": True}))
        self.assertIn("hermes config set terminal.container_persistent false", logged.output[0])
        self.assertTrue(provider.check_requirements({"container_persistent": False}))
        self.assertTrue(provider.is_available())
        missing = self.provider(command=None)
        self.assertFalse(missing.is_available())
        with self.assertLogs(submodule("provider").logger, "ERROR"):
            self.assertFalse(missing.check_requirements({"container_persistent": False}))
        self.assertEqual(missing.probe()[0], "needs_setup")

    def test_doctor_names_the_machine_and_the_setting(self) -> None:
        settings = submodule("settings").Settings(machine="debian", persistent=False)
        rows = self.provider(settings=settings).doctor_checks()
        self.assertEqual([ok for ok, _, _ in rows], [True, True, True])
        self.assertIn("debian", rows[1][2])
        self.assertEqual(self.provider(settings=settings).probe(), ("ready", ""))

    def test_a_task_gets_an_environment_in_its_own_clone(self) -> None:
        fake = FakeTransport()
        self.addCleanup(HostGuest(machine_answers(fake, home=str(self.home))).close)
        settings = submodule("settings").Settings(machine="debian", snapshot="clean", user="dev", persistent=False)
        environment = self.provider(fake, settings).create_environment(cwd="~", timeout=60, task_id="sess-9")
        self.addCleanup(environment.cleanup)
        clone = fake.arguments("vm_clone")[0]
        self.assertEqual((clone["source"], clone["snapshot"]), ("debian", "clean"))
        self.assertTrue(clone["name"].startswith("hermes-sess-9-"))
        self.assertEqual(environment.cwd, str(self.home))
        self.assertTrue(all(started["user"] == "dev" for started in fake.arguments("vm_exec")))

    def test_a_batch_tasks_image_names_the_machine_it_clones(self) -> None:
        fake = FakeTransport()
        self.addCleanup(HostGuest(machine_answers(fake, home=str(self.home))).close)
        settings = submodule("settings").Settings(machine="debian", snapshot="clean")
        work = self.home / "work"
        work.mkdir()
        environment = self.provider(fake, settings).create_environment(
            cwd=str(work), timeout=60, task_id="t", image="fedora", container_config={"container_cpu": 2}
        )
        self.addCleanup(environment.cleanup)
        clone = fake.arguments("vm_clone")[0]
        self.assertEqual(clone["source"], "fedora")
        self.assertNotIn("snapshot", clone)
        self.assertEqual(environment.cwd, str(work))

    def test_an_environment_that_fails_to_come_up_deletes_its_clone(self) -> None:
        fake = machine_answers(FakeTransport(), home=str(self.home))
        environment = submodule("environment")
        with mock.patch.object(environment.OSMatesEnvironment, "init_session", side_effect=RuntimeError("no bash")):
            with self.assertRaises(RuntimeError):
                self.provider(fake).create_environment(cwd="~", timeout=60, task_id="t")
        self.assertEqual(fake.tools()[-2:], ["vm_stop", "vm_delete"])


if __name__ == "__main__":
    unittest.main()
