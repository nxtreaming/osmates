from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import support  # noqa: F401

from osmates import errors
from osmates.transport import CommandLine, parse_output


def error_line(code: str, kind: str = "failed", **fields: object) -> str:
    return json.dumps({"error": {"code": code, "kind": kind, "message": f"{code} happened", "actions": []}, **fields})


class ParseOutputTests(unittest.TestCase):
    def test_a_success_is_the_structured_content(self) -> None:
        result = parse_output("vm_list", 0, '{"machines": [], "templates": [], "creations": []}\n', "")
        self.assertEqual(result.content, {"machines": [], "templates": [], "creations": []})
        self.assertEqual(result.images, ())

    def test_images_named_on_standard_error_are_read_and_removed(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "123-1.png"
            path.write_bytes(b"PNG")
            result = parse_output("screen_capture", 0, '{"width": 1}', f"image: {path}\n")
            self.assertEqual(result.images[0].data, b"PNG")
            self.assertEqual(result.images[0].media_type, "image/png")
            self.assertFalse(path.exists())

    def test_kept_images_stay(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "123-1.jpg"
            path.write_bytes(b"JPG")
            result = parse_output("screen_capture", 0, "{}", f"image: {path}\n", keep_images=True)
            self.assertEqual(result.images[0].media_type, "image/jpeg")
            self.assertTrue(path.exists())

    def test_a_failure_raises_the_class_of_its_code(self) -> None:
        stderr = "osmates: something\n" + error_line("approvalRefused") + "\n"
        with self.assertRaises(errors.ApprovalRefusedError) as raised:
            parse_output("input_actions", 1, "", stderr)
        self.assertEqual(raised.exception.code, "approvalRefused")
        self.assertEqual(raised.exception.exit_status, 1)
        self.assertEqual(raised.exception.tool, "input_actions")

    def test_a_temporary_failure_keeps_its_kind(self) -> None:
        with self.assertRaises(errors.ApprovalPendingError) as raised:
            parse_output("vm_start", 75, "", error_line("approvalPending", "temporary"))
        self.assertTrue(raised.exception.temporary)

    def test_an_unknown_code_is_an_osmates_error_with_its_kind(self) -> None:
        with self.assertRaises(errors.OSMatesError) as raised:
            parse_output("vm_create", 65, "", error_line("unknownImage", "wrongInput"))
        self.assertIs(type(raised.exception), errors.OSMatesError)
        self.assertTrue(raised.exception.wrong_input)

    def test_a_failed_job_names_the_job(self) -> None:
        line = error_line("installationFailed", job="job-1a2b3c4d5e6f", state="failed")
        with self.assertRaises(errors.OSMatesError) as raised:
            parse_output("job_status", 1, "", line)
        self.assertEqual(raised.exception.job, "job-1a2b3c4d5e6f")
        self.assertEqual(raised.exception.state, "failed")

    def test_a_failed_check_keeps_the_result(self) -> None:
        with self.assertRaises(errors.CheckFailedError) as raised:
            parse_output("vm_resize", 1, '{"width": 1024}', error_line("settingOutOfRange"))
        self.assertEqual(raised.exception.result, {"width": 1024})

    def test_actions_carry_their_calls(self) -> None:
        line = json.dumps(
            {
                "error": {
                    "code": "machineNotRunning",
                    "kind": "failed",
                    "message": "dev is not running.",
                    "actions": [
                        {
                            "purpose": "Start it",
                            "destructive": False,
                            "needs": [],
                            "calls": [{"tool": "vm_start", "arguments": {"name": "dev"}}],
                        }
                    ],
                }
            }
        )
        with self.assertRaises(errors.MachineNotRunningError) as raised:
            parse_output("vm_exec", 1, "", line)
        action = raised.exception.actions[0]
        self.assertEqual(action.calls, ({"tool": "vm_start", "arguments": {"name": "dev"}},))
        self.assertFalse(action.destructive)

    def test_a_wrong_command_line_is_a_command_line_error(self) -> None:
        with self.assertRaises(errors.CommandLineError) as raised:
            parse_output("vm_list", 64, "", "Error: Unknown option '--frob'\n")
        self.assertIn("--frob", raised.exception.message)

    def test_a_signal_is_an_interrupted_call(self) -> None:
        with self.assertRaises(errors.InterruptedCallError):
            parse_output("input_actions", 130, "", "")

    def test_a_failure_without_an_error_object_is_a_protocol_error(self) -> None:
        with self.assertRaises(errors.ProtocolError):
            parse_output("vm_list", 1, "", "Segmentation fault\n")

    def test_a_success_without_json_is_a_protocol_error(self) -> None:
        with self.assertRaises(errors.ProtocolError):
            parse_output("vm_list", 0, "Listed.\n", "")


FAKE_OSMATES = """\
#!{python}
import json, os, sys
record = os.environ["FAKE_RECORD"]
arguments = sys.stdin.read()
with open(record, "w") as file:
    json.dump({{"argv": sys.argv[1:], "stdin": arguments}}, file)
if sys.argv[1:3] != ["agent", "call"]:
    sys.exit(64)
print(json.dumps({{"echo": json.loads(arguments)}}))
"""


class CommandLineTests(unittest.TestCase):
    def test_it_runs_agent_call_with_the_arguments_on_standard_input(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            program = Path(folder) / "osmates"
            program.write_text(textwrap.dedent(FAKE_OSMATES.format(python=sys.executable)))
            program.chmod(program.stat().st_mode | stat.S_IXUSR)
            record = Path(folder) / "record.json"
            os.environ["FAKE_RECORD"] = str(record)
            try:
                result = CommandLine(program).call("vm_info", {"vm": "dev", "text": "a b"})
            finally:
                del os.environ["FAKE_RECORD"]
            seen = json.loads(record.read_text())
        self.assertEqual(seen["argv"], ["agent", "call", "vm_info", "-", "--json"])
        self.assertEqual(json.loads(seen["stdin"]), {"vm": "dev", "text": "a b"})
        self.assertEqual(result.content, {"echo": {"vm": "dev", "text": "a b"}})

    def test_a_call_past_its_time_is_cancelled_with_sigint(self) -> None:
        script = (
            f"#!{sys.executable}\n"
            "import os, signal, sys, time\n"
            "def stop(number, frame):\n"
            "    open(os.environ['FAKE_RECORD'], 'w').write('interrupted')\n"
            "    sys.exit(130)\n"
            "signal.signal(signal.SIGINT, stop)\n"
            "sys.stdin.read()\n"
            "time.sleep(30)\n"
        )
        with tempfile.TemporaryDirectory() as folder:
            program = Path(folder) / "osmates"
            program.write_text(script)
            program.chmod(program.stat().st_mode | stat.S_IXUSR)
            record = Path(folder) / "record.txt"
            os.environ["FAKE_RECORD"] = str(record)
            try:
                with self.assertRaises(errors.InterruptedCallError):
                    CommandLine(program, timeout=1).call("input_actions", {"vm": "dev", "actions": []})
            finally:
                del os.environ["FAKE_RECORD"]
            self.assertEqual(record.read_text(), "interrupted")

    def test_a_missing_program_says_so(self) -> None:
        with self.assertRaises(errors.OSMatesNotFoundError):
            CommandLine("/nonexistent/osmates").call("vm_list", {})


if __name__ == "__main__":
    unittest.main()
