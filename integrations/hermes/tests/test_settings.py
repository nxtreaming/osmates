from __future__ import annotations

import unittest

from support import submodule

settings = submodule("settings")


class SettingsTests(unittest.TestCase):
    def test_settings_come_from_the_plugins_entry_and_the_terminal_section(self) -> None:
        config = {
            "terminal": {"backend": "osmates", "container_persistent": False},
            "plugins": {
                "entries": {
                    "osmates": {
                        "settings": {"machine": " debian ", "snapshot": "clean", "user": "dev", "sandbox": True}
                    }
                }
            },
        }
        read = settings.Settings.from_config(config)
        self.assertEqual(
            (read.machine, read.snapshot, read.user, read.sandbox, read.persistent),
            ("debian", "clean", "dev", True, False),
        )
        self.assertEqual(read.source, "debian")

    def test_an_empty_config_clones_the_template_for_agents_and_reads_as_persistent(self) -> None:
        read = settings.Settings.from_config({})
        self.assertEqual((read.machine, read.sandbox, read.persistent), ("", False, True))
        self.assertEqual(read.source, "the template for agents")

    def test_values_of_the_wrong_shape_are_ignored(self) -> None:
        config = {"plugins": {"entries": {"osmates": {"settings": {"machine": 3, "sandbox": "yes"}}}}, "terminal": []}
        read = settings.Settings.from_config(config)
        self.assertEqual((read.machine, read.sandbox, read.persistent), ("", True, True))
        self.assertEqual(settings.Settings.from_config({"plugins": {"entries": {"osmates": None}}}).machine, "")

    def test_flags_read_as_hermes_reads_its_own(self) -> None:
        for text, expected in (("false", False), ("0", False), ("off", False), ("true", True), ("", True)):
            self.assertEqual(settings.flag(text, True), expected, text)
        self.assertFalse(settings.flag(None, False))


if __name__ == "__main__":
    unittest.main()
