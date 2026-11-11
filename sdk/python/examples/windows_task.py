from __future__ import annotations

import argparse
import uuid
from collections.abc import Iterator
from contextlib import contextmanager

from osmates import CommandLine, Machine, OSMates, OSMatesError

FILE = r"C:\Users\Public\osmates-example.txt"
LINE = "Hello from OSMates"
TASK = (
    f"On this Windows desktop, open Notepad, type the line '{LINE}' and save the file as {FILE}. "
    "Close Notepad when the file is saved."
)


def arguments(description: str, model: str | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("source", help="A Windows machine or template to clone, such as a clone of your Windows base.")
    parser.add_argument("--model", default=model, required=model is None, help="The model that drives the desktop.")
    parser.add_argument("--keep", action="store_true", help="Keep the clone afterwards.")
    parser.add_argument("--osmates", help="The osmates command to use, such as a build's Contents/Helpers/osmates.")
    return parser.parse_args()


def connect(options: argparse.Namespace) -> OSMates:
    return OSMates(CommandLine(options.osmates) if options.osmates else None)


@contextmanager
def windows_clone(osmates: OSMates, source: str, keep: bool) -> Iterator[Machine]:
    # bind_to_session stops the clone if this program dies; it is deleted below when the task ends, also on error.
    machine = osmates.clone(source, f"cu-example-{uuid.uuid4().hex[:8]}", bind_to_session=True)
    try:
        machine.start(wait_for="agent")
        session = (machine.info().get("agent") or {}).get("session") or {}
        if session.get("showsLoginScreen") or not session.get("isGraphical", True):
            osmates.call("vm_sign_in", {"vm": machine.name})
        yield machine
    finally:
        if not keep:
            try:
                machine.stop(force=True)
            except OSMatesError:
                pass
            machine.delete()


def check(machine: Machine) -> bool:
    result = machine.exec(["powershell.exe", "-NoProfile", "-Command", f"Get-Content -Raw '{FILE}'"], timeout=120)
    saved = result.stdout_text.strip()
    print(f"{FILE}: {saved!r}")
    return result.ok and saved == LINE
