# Usage: python3 -I scripts/test/benchmark.py run --app <OSMates.app> --machine <stopped machine> [options]
#        python3 -I scripts/test/benchmark.py summary [--output <file>] <samples.csv>...
# `run` measures one guest at a time on clones of a stopped machine and writes <output>/samples.csv, a row a sample
# with the command that made it, the Mac, its macOS build and the OSMates build, then <output>/summary.csv with p50 and
# p95 a metric. `summary` writes that table for samples of several runs, such as one run per system.

import argparse
import base64
import csv
import json
import os
import plistlib
import re
import shlex
import socket
import statistics
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

COLUMNS = [
    "run", "machine", "system", "guest", "metric", "unit", "sample", "value", "command", "mac", "macos", "osmates",
    "note",
]
SUMMARY_COLUMNS = [
    "machine", "system", "guest", "metric", "unit", "samples", "p50", "p95", "min", "max", "command", "mac", "macos",
    "osmates", "run", "note",
]
GROUPS = ["boot", "fio", "iperf3", "screenshot", "snapshot", "run"]
BUSY = {"starting", "running", "paused", "stopping"}
SYSTEMS = {"linux", "macOS", "windows"}
NOOP = {"linux": ["/usr/bin/true"], "macOS": ["/usr/bin/true"], "windows": ["cmd.exe", "/c", "exit 0"]}

# fio's options for each disk metric; random I/O runs 4 jobs of queue depth 8, 32 requests in flight.
FIO_JOBS = [
    ("fio-sequential-read", "MB/s", "read", ["--rw=read", "--bs=1m", "--iodepth=8", "--numjobs=1"]),
    ("fio-sequential-write", "MB/s", "write", ["--rw=write", "--bs=1m", "--iodepth=8", "--numjobs=1"]),
    ("fio-random-read", "IOPS", "read",
     ["--rw=randread", "--bs=4k", "--iodepth=8", "--numjobs=4", "--group_reporting"]),
    ("fio-random-write", "IOPS", "write",
     ["--rw=randwrite", "--bs=4k", "--iodepth=8", "--numjobs=4", "--group_reporting"]),
]
WINDOWS_FIO = "C:\\Program Files\\fio\\fio.exe"
WINDOWS_TOOLS = "C:\\Users\\Public\\osmates-bench"
MACOS_TOOLS = "/private/var/tmp/osmates-bench"
WINDOWS_GATEWAY = (
    "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Sort-Object RouteMetric | Select-Object -First 1).NextHop"
)
LINUX_INSTALL = (
    "if command -v apt-get >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get update -q"
    " && DEBIAN_FRONTEND=noninteractive apt-get install -y -q fio iperf3;"
    " elif command -v dnf >/dev/null; then dnf install -y -q fio iperf3;"
    " elif command -v apk >/dev/null; then apk add -q fio iperf3; else exit 3; fi"
)


class Failure(Exception):
    pass


def percentiles(values):
    # Python before 3.13 refuses a single sample.
    if len(values) == 1:
        return values[0], values[0]
    cuts = statistics.quantiles(values, n=100, method="inclusive")
    return cuts[49], cuts[94]


def mac_has_address(address):
    # A socket binds only to an address of one of this Mac's interfaces.
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.bind((address, 0))
        return True
    except OSError:
        return False


def formatted(value):
    return f"{value:.3f}"


def fio_value(text, direction, unit):
    # fio can print notes before its JSON.
    start = text.find("{")
    if start < 0:
        raise Failure(f"fio printed no JSON: {text[:200]!r}")
    jobs = json.loads(text[start:]).get("jobs") or []
    if not jobs:
        raise Failure("fio reported no job")
    side = jobs[0][direction]
    return side["bw_bytes"] / 1e6 if unit == "MB/s" else side["iops"]


def iperf3_value(text):
    report = json.loads(text)
    if "error" in report:
        raise Failure(f"iperf3: {report['error']}")
    return report["end"]["sum_received"]["bits_per_second"] / 1e9


def gateway(system, text):
    if system == "linux":
        words = text.split()
        if "via" in words and words.index("via") + 1 < len(words):
            return words[words.index("via") + 1]
    elif system == "macOS":
        for line in text.splitlines():
            key, _, value = line.strip().partition(":")
            if key == "gateway" and value.strip():
                return value.strip()
    elif text.strip():
        return text.strip().splitlines()[0].strip()
    raise Failure(f"no default gateway in {text!r}")


def summarize(rows):
    groups = {}
    for row in rows:
        key = (row["run"], row["machine"], row["metric"])
        groups.setdefault(key, []).append(row)
    table = []
    for members in groups.values():
        first = members[0]
        values = [float(row["value"]) for row in members if row["value"] != ""]
        notes = sorted({row["note"] for row in members if row["note"]})
        line = {column: first[column] for column in SUMMARY_COLUMNS if column in first}
        line["samples"] = str(len(values))
        line["note"] = "; ".join(notes)
        if values:
            p50, p95 = percentiles(values)
            line.update(p50=formatted(p50), p95=formatted(p95), min=formatted(min(values)), max=formatted(max(values)))
        else:
            line.update(p50="", p95="", min="", max="")
        table.append(line)
    return table


def write_summary(rows, output):
    writer = csv.DictWriter(output, fieldnames=SUMMARY_COLUMNS, lineterminator="\n")
    writer.writeheader()
    writer.writerows(summarize(rows))


def read_samples(paths):
    rows = []
    for path in paths:
        with open(path, newline="") as file:
            reader = csv.DictReader(file)
            if reader.fieldnames != COLUMNS:
                raise Failure(f"{path} has columns {reader.fieldnames}, not {COLUMNS}")
            rows.extend(reader)
    return rows


def host_text(arguments):
    return subprocess.run(arguments, check=True, capture_output=True, text=True).stdout.strip()


def mac_description():
    model = host_text(["/usr/sbin/sysctl", "-n", "hw.model"])
    chip = host_text(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"])
    memory = int(host_text(["/usr/sbin/sysctl", "-n", "hw.memsize"])) // 2**30
    return f"{model}, {chip}, {memory} GiB"


def macos_build():
    return f"{host_text(['/usr/bin/sw_vers', '-productVersion'])} ({host_text(['/usr/bin/sw_vers', '-buildVersion'])})"


def osmates_build(app, configuration):
    with open(Path(app) / "Contents/Info.plist", "rb") as file:
        info = plistlib.load(file)
    git = ["git", "-C", str(Path(__file__).resolve().parents[2])]
    try:
        commit = host_text(git + ["rev-parse", "--short", "HEAD"])
        if host_text(git + ["status", "--porcelain", "--untracked-files=no"]):
            commit += "+changes"
    except (OSError, subprocess.CalledProcessError):
        commit = "outside a checkout"
    return f"{info['CFBundleShortVersionString']} ({info['CFBundleVersion']}) {configuration} {commit}"


class Bench:
    def __init__(self, options):
        self.options = options
        self.cli = str(Path(options.app) / "Contents/Helpers/osmates")
        self.output = Path(options.output)
        self.output.mkdir(parents=True, exist_ok=True)
        self.samples = self.output / "samples.csv"
        self.commands = self.output / "commands.txt"
        self.run_id = options.run
        self.machine = options.machine
        self.clone = "bench-" + re.sub(r"[^a-z0-9]+", "-", self.run_id.lower()).strip("-")
        self.system = None
        self.guest = ""
        self.facts = {
            "mac": mac_description(), "macos": macos_build(),
            "osmates": osmates_build(options.app, options.configuration),
        }
        self.server = None
        self.server_log = None
        self.made_clone = False
        with open(self.samples, "w", newline="") as file:
            csv.writer(file, lineterminator="\n").writerow(COLUMNS)
        self.commands.write_text("")

    def say(self, text):
        print(text, flush=True)

    def osmates(self, arguments, timeout=900, check=True):
        command = shlex.join(["osmates"] + arguments)
        with open(self.commands, "a") as file:
            file.write(f"{datetime.now(timezone.utc).strftime('%H:%M:%S')} {command}\n")
        try:
            done = subprocess.run([self.cli] + arguments, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise Failure(f"{command} did not end within {timeout} seconds")
        if check and done.returncode != 0:
            raise Failure(f"{command} exited {done.returncode}: {done.stderr.strip()}")
        return done

    def timed(self, arguments, timeout=900):
        started = time.monotonic()
        self.osmates(arguments, timeout=timeout)
        return time.monotonic() - started

    def info(self, machine):
        return json.loads(self.osmates(["vm", "info", machine, "--json"]).stdout)

    def guest_command(self, argv, timeout=900, check=True):
        arguments = ["vm", "exec", self.clone, "--json", "--"] + argv
        # The command exits with the program's status, and prints its JSON whenever the program ran.
        done = self.osmates(arguments, timeout=timeout, check=False)
        try:
            result = json.loads(done.stdout)
        except json.JSONDecodeError:
            raise Failure(f"{shlex.join(argv)} did not run in the guest: {done.stderr.strip()}")
        output = base64.b64decode(result.get("standardOutput", "")).decode("utf-8", "replace")
        errors = base64.b64decode(result.get("standardError", "")).decode("utf-8", "replace")
        if result.get("standardOutputTruncated"):
            raise Failure(f"the output of {shlex.join(argv)} was cut")
        if check and result.get("exitCode") != 0:
            raise Failure(f"{shlex.join(argv)} exited {result.get('exitCode')} in the guest: {errors.strip()}")
        return arguments, output

    def record(self, metric, unit, sample, value, arguments, note=""):
        command = shlex.join(["osmates"] + arguments) if arguments else ""
        row = [
            self.run_id, self.machine, self.system, self.guest, metric, unit, str(sample),
            "" if value is None else formatted(value), command, self.facts["mac"], self.facts["macos"],
            self.facts["osmates"], note,
        ]
        with open(self.samples, "a", newline="") as file:
            csv.writer(file, lineterminator="\n").writerow(row)
        if value is not None:
            self.say(f"{metric} {sample}: {formatted(value)} {unit}")

    def wait_for_state(self, machine, state, limit):
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            if self.info(machine)["status"]["state"] == state:
                return
            time.sleep(self.options.poll)
        raise Failure(f"{machine} is not {state} after {limit} seconds")

    def check_alone(self):
        listed = json.loads(self.osmates(["vm", "list", "--json"]).stdout)
        busy = [m["status"]["name"] for m in listed.get("machines", []) if m["status"]["state"] in BUSY]
        if busy:
            raise Failure(f"one guest at a time: stop {', '.join(busy)} first")

    def run(self):
        groups = self.options.only
        self.check_alone()
        source = self.info(self.machine)
        self.system = source.get("configuration", {}).get("operatingSystem")
        if self.system not in SYSTEMS:
            raise Failure(f"{self.machine} names no system OSMates knows: {self.system}")
        if source["status"]["state"] != "stopped":
            raise Failure(f"{self.machine} is {source['status']['state']}: the benchmark clones a stopped machine")
        try:
            if set(groups) - {"run"}:
                self.in_clone(groups)
        finally:
            self.clean_up()
        if "run" in groups:
            self.first_commands()
        with open(self.output / "summary.csv", "w", newline="") as file:
            write_summary(read_samples([self.samples]), file)
        self.say(f"Wrote {self.samples} and {self.output / 'summary.csv'}.")

    def in_clone(self, groups):
        self.osmates(["vm", "clone", self.machine, self.clone, "--egress", "open", "--owner-pid", str(os.getpid())])
        self.made_clone = True
        boots = self.options.boots if "boot" in groups else 1
        for sample in range(1, boots + 1):
            arguments = ["vm", "start", self.clone, "--wait", "agent", "--no-window"]
            seconds = self.timed(arguments)
            if sample == 1:
                agent = self.info(self.clone).get("agent", {})
                self.guest = agent.get("guest", {}).get("operatingSystem", "")
            if "boot" in groups:
                self.record("boot-to-agent", "s", sample, seconds, arguments)
            if sample < boots:
                self.osmates(["vm", "stop", self.clone])
                self.wait_for_state(self.clone, "stopped", self.options.stop_limit)
        if "fio" in groups:
            self.measure_disk()
        if "iperf3" in groups:
            self.measure_network()
        if "screenshot" in groups:
            self.measure_screenshots()
        if "snapshot" in groups:
            self.measure_snapshots()

    def stop_server(self):
        if self.server:
            self.server.terminate()
            try:
                self.server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.server.kill()
            self.server = None
        if self.server_log:
            self.server_log.close()
            self.server_log = None

    def clean_up(self):
        self.stop_server()
        if not self.made_clone:
            return
        self.made_clone = False
        self.osmates(["vm", "stop", self.clone, "--force"], check=False)
        # A clean-up that fails says so, and leaves the run's own failure as the one reported.
        try:
            self.wait_for_state(self.clone, "stopped", 120)
        except Failure as failure:
            print(f"benchmark: {failure}", file=sys.stderr)
        if self.osmates(["vm", "delete", self.clone], check=False).returncode != 0:
            print(f"benchmark: delete {self.clone} with osmates vm delete {self.clone}", file=sys.stderr)

    def tools(self):
        return Path(self.options.guest_tools)

    def fio_program(self):
        if self.system == "windows":
            _, present = self.guest_command(
                ["powershell.exe", "-NoProfile", "-Command", f"Test-Path '{WINDOWS_FIO}'"])
            if present.strip() != "True":
                installer = Path(self.options.fio_msi)
                if not installer.is_file():
                    raise Failure(f"no fio installer at {installer}: make fetches it")
                self.osmates(["vm", "copy", str(installer), f"{self.clone}:C:\\Users\\Public\\"])
                self.guest_command(["msiexec.exe", "/i", f"C:\\Users\\Public\\{installer.name}", "/qn"])
            return WINDOWS_FIO
        if self.system == "macOS":
            return self.macos_tool("fio")
        self.linux_tools()
        return "fio"

    def macos_tool(self, name):
        local = self.tools() / "macos" / name
        if not local.is_file():
            raise Failure(f"no {name} for macOS at {local}: make builds it")
        target = f"{MACOS_TOOLS}-{name}"
        self.osmates(["vm", "copy", str(local), f"{self.clone}:{target}"])
        self.guest_command(["/bin/chmod", "755", target])
        return target

    def linux_tools(self):
        _, found = self.guest_command(["/bin/sh", "-c", "command -v fio; command -v iperf3"], check=False)
        if len(found.split()) < 2:
            self.guest_command(["/bin/sh", "-c", LINUX_INSTALL], timeout=1800)

    def measure_disk(self):
        program = self.fio_program()
        if self.system == "windows":
            target, engine, extra = "C\\:\\osmates-bench.fio", "windowsaio", ["--thread"]
        elif self.system == "macOS":
            target, engine, extra = "/private/var/tmp/osmates-bench.fio", "posixaio", []
        else:
            target, engine, extra = "/var/tmp/osmates-bench.fio", "libaio", []
        layout = [f"--filename={target}", f"--size={self.options.fio_size}", "--direct=1", f"--ioengine={engine}",
                  "--output-format=json"] + extra
        common = layout + ["--time_based", f"--runtime={self.options.fio_seconds}", "--ramp_time=3"]
        # The disk image goes through the Mac's page cache: fio lays the file out and reads it once first.
        self.guest_command([program, "--name=warm-up", "--rw=read", "--bs=1m", "--iodepth=8", "--numjobs=1"]
                           + layout)
        try:
            for metric, unit, direction, job in FIO_JOBS:
                for sample in range(1, self.options.fio_runs + 1):
                    arguments, output = self.guest_command([program, f"--name={metric}"] + job + common)
                    self.record(metric, unit, sample, fio_value(output, direction, unit), arguments)
        finally:
            if self.system == "windows":
                self.guest_command(["cmd.exe", "/c", "del C:\\osmates-bench.fio"], check=False)
            else:
                self.guest_command(["/bin/rm", "-f", target], check=False)

    def iperf3_program(self):
        if self.system == "macOS":
            return self.macos_tool("iperf3")
        if self.system == "linux":
            self.linux_tools()
            return "iperf3"
        folder = self.tools() / "windows-iperf3"
        if not (folder / "iperf3.exe").is_file():
            return None
        self.guest_command(["cmd.exe", "/c", f"mkdir {WINDOWS_TOOLS}"], check=False)
        for item in sorted(folder.iterdir()):
            if item.is_file():
                self.osmates(["vm", "copy", str(item), f"{self.clone}:{WINDOWS_TOOLS}\\"])
        return f"{WINDOWS_TOOLS}\\iperf3.exe"

    def gateway_command(self):
        if self.system == "linux":
            return ["/bin/sh", "-c", "ip -4 route show default"]
        if self.system == "macOS":
            return ["/sbin/route", "-n", "get", "default"]
        return ["powershell.exe", "-NoProfile", "-Command", WINDOWS_GATEWAY]

    def measure_network(self):
        program = self.iperf3_program()
        if program is None:
            folder = self.tools() / "windows-iperf3"
            self.record("iperf3-guest-to-host", "Gbit/s", 0, None, [],
                        f"not measured: no iperf3.exe in {folder}; ESnet ships no Windows build")
            return
        host = Path(self.options.iperf3)
        if not host.is_file():
            raise Failure(f"no iperf3 for the Mac at {host}: make builds it")
        _, route = self.guest_command(self.gateway_command())
        address = gateway(self.system, route)
        # Only the guest's side of the Mac listens, not its other networks.
        if not mac_has_address(address):
            self.record("iperf3-guest-to-host", "Gbit/s", 0, None, [],
                        f"not measured: the guest's gateway {address} is no address of this Mac")
            return
        port = str(self.options.iperf3_port)
        server = [str(host), "--server", "--bind", address, "--port", port, "--forceflush"]
        log = self.output / "iperf3-server.log"
        self.server_log = open(log, "w")
        self.server = subprocess.Popen(server, stdout=self.server_log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 10
        while "Server listening" not in log.read_text():
            if self.server.poll() is not None or time.monotonic() > deadline:
                raise Failure(f"iperf3 did not listen on {address} port {port} of the Mac: see {log}")
            time.sleep(0.2)
        note = f"Mac: iperf3 --server --bind {address} --port {port}"
        for sample in range(1, self.options.iperf3_runs + 1):
            arguments, output = self.guest_command(
                [program, "--client", address, "--port", port, "--time", str(self.options.iperf3_seconds),
                 "--omit", "2", "--json"])
            self.record("iperf3-guest-to-host", "Gbit/s", sample, iperf3_value(output), arguments, note)
        self.stop_server()

    def measure_screenshots(self):
        image = self.output / "screenshot.png"
        for sample in range(1, self.options.screenshots + 1):
            arguments = ["vm", "screenshot", self.clone, "-o", str(image)]
            seconds = self.timed(arguments, timeout=120)
            if not image.is_file() or image.stat().st_size == 0:
                raise Failure(f"vm screenshot wrote no image at {image}")
            image.unlink()
            arguments[-1] = "screenshot.png"
            self.record("screenshot", "s", sample, seconds, arguments)

    def measure_snapshots(self):
        for sample in range(1, self.options.snapshots + 1):
            disk, memory = f"bench-disk-{sample}", f"bench-memory-{sample}"
            arguments = ["snapshot", "create", self.clone, "--name", disk]
            self.record("snapshot", "s", sample, self.timed(arguments), arguments)
            arguments = ["snapshot", "create", self.clone, "--name", memory, "--memory"]
            self.record("snapshot-with-memory", "s", sample, self.timed(arguments), arguments)
            arguments = ["snapshot", "revert", self.clone, memory]
            self.record("revert-to-memory", "s", sample, self.timed(arguments), arguments)
            self.guest_command(NOOP[self.system])
            for name in (disk, memory):
                self.osmates(["snapshot", "delete", self.clone, name])

    def first_commands(self):
        for sample in range(1, self.options.runs + 1):
            arguments = ["run", self.machine, "--"] + NOOP[self.system]
            self.record("run-first-command", "s", sample, self.timed(arguments, timeout=1800), arguments)


def groups_of(text):
    names = [name for name in text.split(",") if name]
    unknown = [name for name in names if name not in GROUPS]
    if unknown or not names:
        raise argparse.ArgumentTypeError(f"choose from {','.join(GROUPS)}")
    return names


def main(arguments):
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(prog="benchmark.py")
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--app", required=True)
    run.add_argument("--machine", required=True)
    run.add_argument("--configuration", default="Release")
    started = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    run.add_argument("--run", default=started)
    run.add_argument("--output")
    run.add_argument("--only", type=groups_of, default=GROUPS)
    run.add_argument("--runs", type=int, default=20)
    run.add_argument("--boots", type=int, default=5)
    run.add_argument("--fio-runs", type=int, default=3)
    run.add_argument("--fio-seconds", type=int, default=10)
    run.add_argument("--fio-size", default="4g")
    run.add_argument("--iperf3-runs", type=int, default=3)
    run.add_argument("--iperf3-seconds", type=int, default=10)
    run.add_argument("--iperf3-port", type=int, default=5201)
    run.add_argument("--screenshots", type=int, default=20)
    run.add_argument("--snapshots", type=int, default=5)
    run.add_argument("--guest-tools", default=str(root / ".cache/test-tools/bench"))
    run.add_argument("--iperf3")
    run.add_argument("--fio-msi", default=str(root / ".cache/test-tools/fio-3.43-x64.msi"))
    run.add_argument("--stop-limit", type=int, default=600)
    run.add_argument("--poll", type=float, default=2)
    summary = commands.add_parser("summary")
    summary.add_argument("--output")
    summary.add_argument("samples", nargs="+")
    options = parser.parse_args(arguments)
    try:
        if options.command == "summary":
            rows = read_samples(options.samples)
            if options.output:
                with open(options.output, "w", newline="") as file:
                    write_summary(rows, file)
            else:
                write_summary(rows, sys.stdout)
            return 0
        options.output = options.output or str(root / ".build/benchmark" / options.run)
        options.iperf3 = options.iperf3 or str(Path(options.guest_tools) / "macos/iperf3")
        Bench(options).run()
        return 0
    except Failure as failure:
        print(f"benchmark: {failure}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
