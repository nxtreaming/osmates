# Usage: python3 -I scripts/test/benchmark.py run --app <OSMates.app> --machine <stopped machine> [options]
#        python3 -I scripts/test/benchmark.py summary [--output <file>] <run folder>...
#        python3 -I scripts/test/benchmark.py summary --placeholder [--output <file>]
# `run` measures one guest at a time on clones of a stopped machine and writes one folder: samples.csv (a row a
# sample), commands.txt (every command it ran), benchmark.fio (the disk jobs), run.json (the Mac, its macOS build, the
# OSMates build and the measured machine's configuration) and summary.json; a macOS run adds metal-guest.json and
# metal-mac.json, the Metal probe's reports. `summary` joins the folders of one run per system into the JSON the site
# reads.

import argparse
import base64
import csv
import hashlib
import json
import math
import os
import plistlib
import re
import shlex
import shutil
import socket
import statistics
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
JOB_FILE = Path(__file__).resolve().with_name("benchmark.fio")

COLUMNS = [
    "run", "machine", "system", "guest", "metric", "unit", "sample", "value", "time", "command", "mac", "macos",
    "osmates", "note",
]
GROUPS = ["run", "boot", "fio", "iperf3", "screenshot", "snapshot", "metal"]
SYSTEMS = ["windows", "macOS", "linux"]
BUSY = {"starting", "running", "paused", "stopping"}
FILES = ["samples.csv", "commands.txt", "benchmark.fio"]
FACTS = [
    "run", "system", "machine", "machineConfiguration", "guest", "started", "ended", "invocation", "mac", "macos",
    "osmates", "tools",
]

# The site shows each metric with its label and method, in this order; `code` in a method is set as code.
METRICS = [
    ("run-first-command", "run", "s", "Command to first output",
     "From `osmates run <machine> -- <program>` to the program's first output. The program runs in a new clone."),
    ("run-to-exit", "run", "s", "Command to exit", "The same runs, until `osmates run` exits with the clone deleted."),
    ("boot-to-agent", "boot", "s", "Boot to agent",
     "`osmates vm start --wait agent` on a stopped clone, until the guest agent first answers."),
    ("fio-sequential-read", "fio", "MB/s", "Disk sequential read",
     "The job file's `sequential-read` job: 1 MiB reads at queue depth 8 for 10 seconds."),
    ("fio-sequential-write", "fio", "MB/s", "Disk sequential write",
     "The `sequential-write` job: 1 MiB writes at queue depth 8 for 10 seconds."),
    ("fio-random-read", "fio", "IOPS", "Disk random read",
     "The `random-read` job: 4 KiB reads by 4 jobs at queue depth 8 for 10 seconds."),
    ("fio-random-write", "fio", "IOPS", "Disk random write",
     "The `random-write` job: 4 KiB writes by 4 jobs at queue depth 8 for 10 seconds."),
    ("iperf3-guest-to-host", "iperf3", "Gbit/s", "Network to the Mac",
     "iperf3 from the guest to a server on the Mac at the guest's gateway, for 10 seconds after 2 left out. "
     "The rate the Mac received."),
    ("screenshot", "screenshot", "s", "Screenshot",
     "`osmates vm screenshot` of the running clone, from the command to its exit."),
    ("snapshot", "snapshot", "s", "Snapshot", "`osmates snapshot create` of the running clone, disks only."),
    ("snapshot-with-memory", "snapshot", "s", "Snapshot with memory",
     "`osmates snapshot create --memory` of the running clone."),
    ("revert-to-memory", "snapshot", "s", "Revert to memory",
     "`osmates snapshot revert` of the running clone to its snapshot with memory."),
]
UNITS = {metric: unit for metric, _, unit, _, _ in METRICS}
GROUP_OF = {metric: group for metric, group, _, _, _ in METRICS}

# scripts/test/metal-probe's benchmarks, in a macOS guest and on the Mac; the rate is the work over the p50 time.
METAL_BENCHMARKS = [
    ("compute", "Metal compute", "GFLOP/s",
     "A compute kernel of fused multiply-adds on float4 values, from commit to completion, after 2 runs left out. "
     "The rate is its float operations over the p50 time."),
    ("render", "Metal render", "Gpixel/s",
     "Triangles that cover an RGBA8 texture, blended in layers, each pixel running a short shading loop, from commit "
     "to completion, after 2 runs left out. The rate is the pixels drawn over the p50 time."),
]
METAL_FILES = {"guest": "metal-guest.json", "mac": "metal-mac.json"}
# The names osmates-metal-probe gives MTLGPUFamily's Apple, Mac, Common and Metal cases.
FAMILY = re.compile(r"(apple|mac|common|metal)[0-9]{1,2}")
METAL_LIMIT = 1 << 20
METAL_SAMPLES = 1000

MARKER = "osmates-bench"
FIRST = {"linux": ["/bin/echo", MARKER], "macOS": ["/bin/echo", MARKER], "windows": ["cmd.exe", "/c", f"echo {MARKER}"]}
NOOP = {"linux": ["/usr/bin/true"], "macOS": ["/usr/bin/true"], "windows": ["cmd.exe", "/c", "exit 0"]}
FIO_JOBS = [
    ("fio-sequential-read", "sequential-read", "read"),
    ("fio-sequential-write", "sequential-write", "write"),
    ("fio-random-read", "random-read", "read"),
    ("fio-random-write", "random-write", "write"),
]
# Where the job file and its data file go, and fio's engine, a system each.
FIO_PLACES = {
    "linux": ("/var/tmp/benchmark.fio", "/var/tmp/osmates-bench.dat", "libaio", "0"),
    "macOS": ("/private/var/tmp/benchmark.fio", "/private/var/tmp/osmates-bench.dat", "posixaio", "0"),
    "windows": ("C:\\Users\\Public\\benchmark.fio", "C\\:\\osmates-bench.dat", "windowsaio", "1"),
}
WINDOWS_FIO = "C:\\Program Files\\fio\\fio.exe"
WINDOWS_TOOLS = "C:\\Users\\Public\\osmates-bench"
MACOS_TOOLS = "/private/var/tmp/osmates-bench"
METAL_PROBE_GUEST = f"{MACOS_TOOLS}-metal-probe"
METAL_WORK = {"compute": ["threads", "floatOperations"], "render": ["width", "height", "layers"]}
DEVICE_KEYS = [
    "name", "families", "argumentBuffersTier", "raytracing", "maxBufferLength", "maxThreadgroupMemoryLength",
    "hasUnifiedMemory", "recommendedMaxWorkingSetSize",
]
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


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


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


def shown(argument):
    text = str(argument)
    prefix = f"{ROOT}/"
    return text[len(prefix):] if text.startswith(prefix) else text


def fio_result(text, direction, unit):
    # fio can print notes before its JSON.
    start = text.find("{")
    if start < 0:
        raise Failure(f"fio printed no JSON: {text[:200]!r}")
    report = json.loads(text[start:])
    jobs = report.get("jobs") or []
    if not jobs:
        raise Failure("fio reported no job")
    side = jobs[0][direction]
    return (side["bw_bytes"] / 1e6 if unit == "MB/s" else side["iops"]), report.get("fio version", "")


def iperf3_result(text):
    report = json.loads(text)
    if "error" in report:
        raise Failure(f"iperf3: {report['error']}")
    return report["end"]["sum_received"]["bits_per_second"] / 1e9, report.get("start", {}).get("version", "")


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


def unique_keys(pairs):
    keys = [key for key, _ in pairs]
    if len(set(keys)) != len(keys):
        raise Failure(f"a key appears twice among {keys}")
    return dict(pairs)


def no_constant(name):
    raise Failure(f"{name} is no JSON number")


def is_count(value, low):
    return type(value) is int and low <= value <= 2**53


def is_milliseconds(value):
    return type(value) in (int, float) and math.isfinite(value) and 0 < value <= 600000


def keys_of(value, where, keys):
    if not isinstance(value, dict) or sorted(value) != sorted(keys):
        found = sorted(value) if isinstance(value, dict) else type(value).__name__
        raise Failure(f"{where} has {found}, not {sorted(keys)}")
    return value


def check(condition, where, value):
    if not condition:
        raise Failure(f"{where} is {json.dumps(value)[:80]}")


# The guest prints this report, so each field is checked before the run keeps or shows it.
def metal_report(text, where):
    if len(text) > METAL_LIMIT:
        raise Failure(f"{where} printed more than {METAL_LIMIT} characters")
    try:
        report = json.loads(text, object_pairs_hook=unique_keys, parse_constant=no_constant)
    except (ValueError, RecursionError, Failure) as error:
        raise Failure(f"{where} printed no report: {error}")
    keys_of(report, where, ["operatingSystem", "device", "compute", "render"])
    system = keys_of(report["operatingSystem"], f"{where}: operatingSystem", ["version", "build"])
    for key, pattern in (("version", r"[0-9]{1,3}(\.[0-9]{1,3}){2}"), ("build", r"[0-9A-Za-z]{1,16}")):
        check(isinstance(system[key], str) and re.fullmatch(pattern, system[key]), f"{where}: operatingSystem.{key}",
              system[key])
    device = keys_of(report["device"], f"{where}: device", DEVICE_KEYS)
    name = device["name"]
    check(isinstance(name, str) and 0 < len(name) <= 128 and name.isprintable(), f"{where}: device.name", name)
    families = device["families"]
    check(isinstance(families, list) and len(families) <= 32
          and all(isinstance(family, str) and FAMILY.fullmatch(family) for family in families)
          and len(set(families)) == len(families), f"{where}: device.families", families)
    tier = device["argumentBuffersTier"]
    check(type(tier) is int and tier in (1, 2), f"{where}: device.argumentBuffersTier", tier)
    for key in ("raytracing", "hasUnifiedMemory"):
        check(type(device[key]) is bool, f"{where}: device.{key}", device[key])
    for key, low in (("maxBufferLength", 1), ("maxThreadgroupMemoryLength", 1), ("recommendedMaxWorkingSetSize", 0)):
        check(is_count(device[key], low), f"{where}: device.{key}", device[key])
    for benchmark, sizes in METAL_WORK.items():
        part = keys_of(report[benchmark], f"{where}: {benchmark}", sizes + ["samples"])
        for size in sizes:
            check(is_count(part[size], 1), f"{where}: {benchmark}.{size}", part[size])
        samples = part["samples"]
        check(isinstance(samples, list) and 0 < len(samples) <= METAL_SAMPLES, f"{where}: {benchmark}.samples",
              len(samples) if isinstance(samples, list) else samples)
        for index, sample in enumerate(samples):
            at = f"{where}: {benchmark}.samples[{index}]"
            keys_of(sample, at, ["wallMilliseconds", "gpuMilliseconds"])
            check(is_milliseconds(sample["wallMilliseconds"]), f"{at}.wallMilliseconds", sample["wallMilliseconds"])
            gpu = sample["gpuMilliseconds"]
            check(gpu is None or is_milliseconds(gpu), f"{at}.gpuMilliseconds", gpu)
    return report


def metal_work(benchmark, part):
    if benchmark == "compute":
        return part["floatOperations"]
    return part["width"] * part["height"] * part["layers"]


def read_samples(path):
    with open(path, newline="") as file:
        reader = csv.DictReader(file)
        if reader.fieldnames != COLUMNS:
            raise Failure(f"{path} has columns {reader.fieldnames}, not {COLUMNS}")
        return list(reader)


def rounded(value):
    return round(value, 3)


def metric_summary(metric, rows, groups):
    members = [row for row in rows if row["metric"] == metric]
    values = [float(row["value"]) for row in members if row["value"] != ""]
    notes = sorted({row["note"] for row in members if row["note"]})
    if not members and GROUP_OF[metric] not in groups:
        notes = ["not measured: left out of this run with --only"]
    line = {
        "metric": metric, "samples": len(values), "p50": None, "p95": None, "min": None, "max": None,
        "command": members[0]["command"] or None if members else None, "note": "; ".join(notes),
    }
    if values:
        p50, p95 = percentiles(values)
        line.update(p50=rounded(p50), p95=rounded(p95), min=rounded(min(values)), max=rounded(max(values)))
    return line


def file_hash(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def metal_side(report):
    lines = []
    for benchmark, _, _, _ in METAL_BENCHMARKS:
        part = report[benchmark]
        wall = [sample["wallMilliseconds"] for sample in part["samples"]]
        gpu = [sample["gpuMilliseconds"] for sample in part["samples"]]
        p50, p95 = percentiles(wall)
        work = metal_work(benchmark, part)
        lines.append({
            "benchmark": benchmark, "samples": len(wall), "work": work, "p50": rounded(p50), "p95": rounded(p95),
            "min": rounded(min(wall)), "max": rounded(max(wall)),
            "gpuP50": None if None in gpu else rounded(percentiles(gpu)[0]),
            # Work a millisecond, in billions a second.
            "rate": rounded(work / p50 / 1e6),
        })
    return {"operatingSystem": report["operatingSystem"], "device": report["device"], "benchmarks": lines}


def metal_unmeasured(note):
    return {"note": note, "files": [], "guest": None, "mac": None}


# Metal exists on macOS only: the other systems' runs have none.
def metal_summary(folder, facts, groups):
    if facts.get("system") != "macOS":
        return None
    if "metal" not in groups:
        return metal_unmeasured("not measured: left out of this run with --only")
    reports = {}
    for side, name in METAL_FILES.items():
        path = folder / name
        if not path.is_file():
            raise Failure(f"{folder} has no {name}, which its run measured")
        reports[side] = metal_report(path.read_text(), f"{folder}/{name}")
    for benchmark, sizes in METAL_WORK.items():
        if any(reports["guest"][benchmark][size] != reports["mac"][benchmark][size] for size in sizes):
            raise Failure(f"{folder}: the guest's and the Mac's {benchmark} benchmarks did different work")
    return {
        "note": "", "files": [{"name": name, "sha256": file_hash(folder / name)} for name in METAL_FILES.values()],
        "guest": metal_side(reports["guest"]), "mac": metal_side(reports["mac"]),
    }


def run_summary(folder):
    folder = Path(folder)
    try:
        facts = json.loads((folder / "run.json").read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise Failure(f"{folder} has no run.json to read: {error}")
    if facts.get("failure") or not facts.get("ended"):
        raise Failure(f"the run in {folder} did not finish: {facts.get('failure') or 'no end time'}")
    rows = read_samples(folder / "samples.csv")
    for row in rows:
        if (row["run"], row["machine"], row["system"]) != (facts["run"], facts["machine"], facts["system"]):
            raise Failure(f"{folder}/samples.csv has a row of {row['run']} on {row['machine']}, not of its run.json")
        if UNITS.get(row["metric"]) != row["unit"]:
            raise Failure(f"{folder}/samples.csv has {row['metric']} in {row['unit']!r}")
    groups = facts.get("groups", GROUPS)
    measured = {row["metric"] for row in rows}
    for metric, group, _, _, _ in METRICS:
        if group in groups and metric not in measured:
            raise Failure(f"{folder}/samples.csv has no row of {metric}, which its run measured")
    summary = {key: facts.get(key) for key in FACTS}
    summary["files"] = [
        {"name": name, "sha256": file_hash(folder / name)} for name in FILES if (folder / name).is_file()
    ]
    summary["metrics"] = [metric_summary(metric, rows, groups) for metric, _, _, _, _ in METRICS]
    summary["metal"] = metal_summary(folder, facts, groups)
    return summary


def definitions():
    return [
        {"metric": metric, "label": label, "unit": unit, "method": method}
        for metric, _, unit, label, method in METRICS
    ]


def metal_definitions():
    return [
        {"benchmark": benchmark, "label": label, "unit": "ms", "rateUnit": rate, "method": method}
        for benchmark, label, rate, method in METAL_BENCHMARKS
    ]


def unmeasured(system):
    run = {key: None for key in FACTS}
    run.update(system=system, files=[], metrics=[
        {"metric": metric, "samples": 0, "p50": None, "p95": None, "min": None, "max": None, "command": None,
         "note": "not measured yet"}
        for metric, _, _, _, _ in METRICS
    ], metal=metal_unmeasured("not measured yet") if system == "macOS" else None)
    return run


# A system without a run of its own reads as not measured yet.
def joined(folders):
    runs = {}
    for folder in folders:
        run = run_summary(folder)
        if run["system"] not in SYSTEMS:
            raise Failure(f"run {run['run']} is of {run['system']}, not one of {', '.join(SYSTEMS)}")
        if run["system"] in runs:
            other = runs[run["system"]]["run"]
            raise Failure(f"runs {other} and {run['run']} are both of {run['system']}: join one run a system")
        runs[run["system"]] = run
    return {"placeholder": False, "metrics": definitions(), "metalBenchmarks": metal_definitions(),
            "runs": [runs.get(system) or unmeasured(system) for system in SYSTEMS]}


def placeholder():
    return {"placeholder": True, "metrics": definitions(), "metalBenchmarks": metal_definitions(),
            "runs": [unmeasured(system) for system in SYSTEMS]}


def write_json(document, output):
    output.write(json.dumps(document, indent=2, ensure_ascii=False) + "\n")


def host_text(arguments):
    return subprocess.run(arguments, check=True, capture_output=True, text=True).stdout.strip()


def sysctl(name):
    return host_text(["/usr/sbin/sysctl", "-n", name])


# What the measured clones were made with, without the MAC address, the machine's identifier or the image's location.
def machine_configuration(configuration):
    network = configuration.get("network")
    if not network:
        kind = None
    elif "vmnet" in network:
        kind = f"vmnet {network['vmnet']['network']['mode']}"
    else:
        kind = next(iter(network))
    origin, source = configuration.get("origin"), configuration.get("source")
    return {
        "cpuCount": configuration["cpuCount"], "memorySize": configuration["memorySize"],
        "diskSize": configuration["diskSize"], "diskBus": configuration.get("diskBus"), "network": kind,
        "acceleratedGraphics": configuration.get("acceleratedGraphics", False),
        "origin": origin["name"] if origin else None,
        "source": {key: source[key] for key in ("image", "version", "build", "digest") if source.get(key)}
        if source else None,
    }


def mac_facts():
    # Only the model's name: the rest of system_profiler's answer has the serial number.
    hardware = json.loads(host_text(["/usr/sbin/system_profiler", "-json", "SPHardwareDataType"]))
    return {
        "name": hardware["SPHardwareDataType"][0].get("machine_name", ""), "model": sysctl("hw.model"),
        "chip": sysctl("machdep.cpu.brand_string"), "cores": int(sysctl("hw.physicalcpu")),
        "memoryGiB": int(sysctl("hw.memsize")) // 2**30,
    }


def macos_facts():
    return {"version": host_text(["/usr/bin/sw_vers", "-productVersion"]),
            "build": host_text(["/usr/bin/sw_vers", "-buildVersion"])}


def osmates_facts(app, configuration):
    with open(Path(app) / "Contents/Info.plist", "rb") as file:
        info = plistlib.load(file)
    git = ["git", "-C", str(ROOT)]
    try:
        commit = host_text(git + ["rev-parse", "--short", "HEAD"])
        if host_text(git + ["status", "--porcelain", "--untracked-files=no"]):
            commit += "+changes"
    except (OSError, subprocess.CalledProcessError):
        commit = "outside a checkout"
    return {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
            "configuration": configuration, "commit": commit}


class Bench:
    def __init__(self, options):
        self.options = options
        self.cli = str(Path(options.app) / "Contents/Helpers/osmates")
        self.output = Path(options.output)
        self.output.mkdir(parents=True, exist_ok=True)
        self.samples = self.output / "samples.csv"
        self.commands = self.output / "commands.txt"
        self.machine = options.machine
        self.clone = "bench-" + re.sub(r"[^a-z0-9]+", "-", options.run.lower()).strip("-")
        self.system = None
        self.guest = ""
        mac, macos, build = mac_facts(), macos_facts(), osmates_facts(options.app, options.configuration)
        name = f"{mac['name']} ({mac['model']})" if mac["name"] else mac["model"]
        self.text = {
            "mac": f"{name}, {mac['chip']}, {mac['memoryGiB']} GiB",
            "macos": f"{macos['version']} ({macos['build']})",
            "osmates": f"{build['version']} ({build['build']}) {build['configuration']} {build['commit']}",
        }
        self.facts = {
            "run": options.run, "machine": self.machine, "system": None, "machineConfiguration": None, "guest": "",
            "started": now(),
            "ended": None, "invocation": options.invocation, "mac": mac, "macos": macos, "osmates": build,
            "tools": {}, "groups": options.only,
            "counts": {
                "runs": options.runs, "boots": options.boots, "fio": options.fio_runs,
                "iperf3": options.iperf3_runs, "screenshots": options.screenshots, "snapshots": options.snapshots,
                "settleSeconds": options.settle,
            },
        }
        self.server = None
        self.server_log = None
        self.made_clone = False
        self.failures = []
        with open(self.samples, "w", newline="") as file:
            csv.writer(file, lineterminator="\n").writerow(COLUMNS)
        self.commands.write_text("")
        self.save()

    def say(self, text):
        print(text, flush=True)

    def save(self):
        (self.output / "run.json").write_text(json.dumps(self.facts, indent=2, ensure_ascii=False) + "\n")

    def log(self, words):
        command = shlex.join(shown(word) for word in words)
        with open(self.commands, "a") as file:
            file.write(f"{now()} {command}\n")
        return command

    def osmates(self, arguments, timeout=900, check=True):
        command = self.log(["osmates"] + arguments)
        try:
            done = subprocess.run([self.cli] + arguments, capture_output=True, text=True, timeout=timeout,
                                  cwd=self.output)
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

    def guest_command(self, argv, timeout=900, check=True, environment=()):
        options = [word for pair in environment for word in ("--env", pair)]
        arguments = ["vm", "exec", self.clone, "--json"] + options + ["--"] + argv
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

    def record(self, metric, sample, value, arguments, note=""):
        command = shlex.join(shown(word) for word in ["osmates"] + arguments) if arguments else ""
        row = [
            self.options.run, self.machine, self.system, self.guest, metric, UNITS[metric], str(sample),
            "" if value is None else formatted(value), now(), command, self.text["mac"], self.text["macos"],
            self.text["osmates"], note,
        ]
        with open(self.samples, "a", newline="") as file:
            csv.writer(file, lineterminator="\n").writerow(row)
        if value is not None:
            self.say(f"{metric} {sample}: {formatted(value)} {UNITS[metric]}")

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
        try:
            self.measure()
            if self.failures:
                raise Failure("; ".join(self.failures))
        except (Failure, OSError, subprocess.SubprocessError, ValueError, KeyError) as failure:
            self.facts["failure"] = str(failure)
            self.save()
            raise
        self.facts["ended"] = now()
        self.save()
        with open(self.output / "summary.json", "w") as file:
            write_json(joined([self.output]), file)
        self.say(f"Wrote {self.samples}, {self.commands} and {self.output / 'summary.json'}.")

    def measure(self):
        self.check_alone()
        source = self.info(self.machine)
        self.system = source.get("configuration", {}).get("operatingSystem")
        if self.system not in SYSTEMS:
            raise Failure(f"{self.machine} names no system OSMates knows: {self.system}")
        if source["status"]["state"] != "stopped":
            raise Failure(f"{self.machine} is {source['status']['state']}: the benchmark clones a stopped machine")
        groups = [group for group in self.options.only if group != "metal" or self.system == "macOS"]
        if not groups:
            raise Failure(f"{self.machine} is a {self.system} machine: Metal is measured in macOS guests only")
        self.facts["system"] = self.system
        self.facts["groups"] = groups
        self.facts["machineConfiguration"] = machine_configuration(source["configuration"])
        self.save()
        # The Mac's own numbers first, with no machine running.
        if "metal" in groups:
            self.attempt("metal", self.measure_mac_metal)
        try:
            if set(groups) - {"run"}:
                self.attempt("clone", lambda: self.in_clone(groups))
        finally:
            self.clean_up()
        if "run" in groups:
            self.attempt("run", self.first_commands)

    # A group that fails keeps its samples so far and the run goes on to the next group; the run then ends failed,
    # naming each one.
    def attempt(self, group, measure):
        try:
            measure()
        except (Failure, OSError, subprocess.SubprocessError, ValueError, KeyError) as failure:
            self.stop_server()
            self.failures.append(f"{group}: {failure}")
            self.facts["failures"] = self.failures
            self.save()
            print(f"benchmark: {group}: {failure}", file=sys.stderr)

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
                self.facts["guest"] = self.guest
                self.save()
            if "boot" in groups:
                self.record("boot-to-agent", sample, seconds, arguments)
            if sample < boots:
                self.osmates(["vm", "stop", self.clone])
                self.wait_for_state(self.clone, "stopped", self.options.stop_limit)
        if set(groups) & {"metal", "fio", "iperf3", "screenshot", "snapshot"} and self.options.settle:
            self.say(f"Waiting {self.options.settle} seconds for the guest to settle after its boot.")
            time.sleep(self.options.settle)
        for group, measure in (
            ("metal", self.measure_guest_metal),
            ("fio", self.measure_disk),
            ("iperf3", self.measure_network),
            ("screenshot", self.measure_screenshots),
            ("snapshot", self.measure_snapshots),
        ):
            if group in groups:
                self.attempt(group, measure)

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

    def macos_tool(self, name, local=None):
        local = local or self.tools() / "macos" / name
        if not local.is_file():
            raise Failure(f"no {name} for macOS at {local}: make builds it")
        target = f"{MACOS_TOOLS}-{name}"
        self.osmates(["vm", "copy", str(local), f"{self.clone}:{target}"])
        self.guest_command(["/bin/chmod", "755", target])
        return target

    def keep_metal(self, side, text, where):
        report = metal_report(text, where)
        (self.output / METAL_FILES[side]).write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
        self.say(f"{where}: {report['device']['name']}, {', '.join(report['device']['families'])}")

    def measure_mac_metal(self):
        probe = Path(self.options.metal_probe)
        if not probe.is_file():
            raise Failure(f"no Metal probe at {probe}: make builds it")
        self.log([str(probe)])
        try:
            done = subprocess.run([str(probe)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            raise Failure("the Metal probe did not end on the Mac within 600 seconds")
        if done.returncode != 0:
            raise Failure(f"the Metal probe exited {done.returncode} on the Mac: {done.stderr.strip()}")
        self.keep_metal("mac", done.stdout, "the Mac's Metal probe")

    def measure_guest_metal(self):
        program = self.macos_tool("metal-probe", Path(self.options.metal_probe))
        _, output = self.guest_command([program], timeout=600)
        self.keep_metal("guest", output, "the guest's Metal probe")

    def linux_tools(self):
        _, found = self.guest_command(["/bin/sh", "-c", "command -v fio; command -v iperf3"], check=False)
        if len(found.split()) < 2:
            self.guest_command(["/bin/sh", "-c", LINUX_INSTALL], timeout=1800)

    def measure_disk(self):
        program = self.fio_program()
        jobs, data, engine, thread = FIO_PLACES[self.system]
        shutil.copyfile(JOB_FILE, self.output / "benchmark.fio")
        destination = "C:\\Users\\Public\\" if self.system == "windows" else jobs
        self.osmates(["vm", "copy", str(JOB_FILE), f"{self.clone}:{destination}"])
        environment = [f"BENCH_FILE={data}", f"BENCH_ENGINE={engine}", f"BENCH_THREAD={thread}"]

        def fio(section):
            return self.guest_command([program, f"--section={section}", "--output-format=json", jobs],
                                      environment=environment)

        try:
            fio("warm-up")
            for metric, section, direction in FIO_JOBS:
                for sample in range(1, self.options.fio_runs + 1):
                    arguments, output = fio(section)
                    value, version = fio_result(output, direction, UNITS[metric])
                    self.facts["tools"]["fio"] = version
                    self.record(metric, sample, value, arguments)
        finally:
            self.save()
            if self.system == "windows":
                remove = ["cmd.exe", "/c", "del C:\\osmates-bench.dat"]
            else:
                remove = ["/bin/rm", "-f", data]
            try:
                self.guest_command(remove, check=False)
            except Failure as failure:
                print(f"benchmark: {failure}", file=sys.stderr)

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

    def host_version(self, program):
        self.log([program, "--version"])
        lines = host_text([program, "--version"]).splitlines()
        # The first line is the version; the next one names this Mac.
        return lines[0].split(" (")[0] if lines else ""

    def measure_network(self):
        program = self.iperf3_program()
        if program is None:
            folder = self.tools() / "windows-iperf3"
            self.record("iperf3-guest-to-host", 0, None, [],
                        f"not measured: no iperf3.exe in {shown(folder)}; ESnet ships no Windows build")
            return
        host = Path(self.options.iperf3)
        if not host.is_file():
            raise Failure(f"no iperf3 for the Mac at {host}: make builds it")
        _, route = self.guest_command(self.gateway_command())
        address = gateway(self.system, route)
        # Only the guest's side of the Mac listens, not its other networks.
        if not mac_has_address(address):
            self.record("iperf3-guest-to-host", 0, None, [],
                        f"not measured: the guest's gateway {address} is no address of this Mac")
            return
        self.facts["tools"]["macIperf3"] = self.host_version(str(host))
        port = str(self.options.iperf3_port)
        server = [str(host), "--server", "--bind", address, "--port", port, "--forceflush"]
        self.log(server)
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
            value, version = iperf3_result(output)
            self.facts["tools"]["iperf3"] = version
            self.record("iperf3-guest-to-host", sample, value, arguments, note)
        self.save()
        self.stop_server()

    def measure_screenshots(self):
        if not self.info(self.clone).get("configuration", {}).get("display"):
            self.record("screenshot", 0, None, [], f"not measured: {self.machine} has no display")
            return
        image = self.output / "screenshot.png"
        for sample in range(1, self.options.screenshots + 1):
            arguments = ["vm", "screenshot", self.clone, "-o", image.name]
            seconds = self.timed(arguments, timeout=120)
            if not image.is_file() or image.stat().st_size == 0:
                raise Failure(f"vm screenshot wrote no image at {image}")
            image.unlink()
            self.record("screenshot", sample, seconds, arguments)

    def measure_snapshots(self):
        for sample in range(1, self.options.snapshots + 1):
            disk, memory = f"bench-disk-{sample}", f"bench-memory-{sample}"
            arguments = ["snapshot", "create", self.clone, "--name", disk]
            self.record("snapshot", sample, self.timed(arguments), arguments)
            arguments = ["snapshot", "create", self.clone, "--name", memory, "--memory"]
            self.record("snapshot-with-memory", sample, self.timed(arguments), arguments)
            arguments = ["snapshot", "revert", self.clone, memory]
            self.record("revert-to-memory", sample, self.timed(arguments), arguments)
            self.guest_command(NOOP[self.system])
            for name in (disk, memory):
                self.osmates(["snapshot", "delete", self.clone, name])

    def first_output(self, arguments, timeout):
        command = self.log(["osmates"] + arguments)
        started = time.monotonic()
        process = subprocess.Popen([self.cli] + arguments, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   cwd=self.output)
        seen = []
        printed = bytearray()
        errors = []

        def read_output():
            while True:
                chunk = process.stdout.read1(65536)
                if not chunk:
                    return
                printed.extend(chunk)
                if not seen and MARKER.encode() in printed:
                    seen.append(time.monotonic())

        readers = [threading.Thread(target=read_output),
                   threading.Thread(target=lambda: errors.append(process.stderr.read()))]
        for reader in readers:
            reader.start()
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise Failure(f"{command} did not end within {timeout} seconds")
        finally:
            for reader in readers:
                reader.join()
        ended = time.monotonic()
        stderr = b"".join(errors).decode("utf-8", "replace").strip()
        if process.returncode != 0:
            raise Failure(f"{command} exited {process.returncode}: {stderr}")
        if not seen:
            raise Failure(f"{command} never printed {MARKER}: {bytes(printed[:200])!r}")
        return seen[0] - started, ended - started

    def first_commands(self):
        for sample in range(1, self.options.runs + 1):
            arguments = ["run", self.machine, "--"] + FIRST[self.system]
            first, exit = self.first_output(arguments, timeout=1800)
            self.record("run-first-command", sample, first, arguments)
            self.record("run-to-exit", sample, exit, arguments)


def groups_of(text):
    names = [name for name in text.split(",") if name]
    unknown = [name for name in names if name not in GROUPS]
    if unknown or not names:
        raise argparse.ArgumentTypeError(f"choose from {','.join(GROUPS)}")
    return names


def main(arguments):
    parser = argparse.ArgumentParser(prog="benchmark.py")
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--app", required=True)
    run.add_argument("--machine", required=True)
    run.add_argument("--configuration", default="Release")
    run.add_argument("--invocation")
    run.add_argument("--run", default=datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
    run.add_argument("--output")
    run.add_argument("--only", type=groups_of, default=GROUPS)
    run.add_argument("--runs", type=int, default=20)
    run.add_argument("--boots", type=int, default=5)
    run.add_argument("--settle", type=int, default=60)
    run.add_argument("--fio-runs", type=int, default=3)
    run.add_argument("--iperf3-runs", type=int, default=3)
    run.add_argument("--iperf3-seconds", type=int, default=10)
    run.add_argument("--iperf3-port", type=int, default=5201)
    run.add_argument("--screenshots", type=int, default=20)
    run.add_argument("--snapshots", type=int, default=5)
    run.add_argument("--guest-tools", default=str(ROOT / ".cache/test-tools/bench"))
    run.add_argument("--iperf3")
    run.add_argument("--fio-msi", default=str(ROOT / ".cache/test-tools/fio-3.43-x64.msi"))
    run.add_argument("--metal-probe", default=str(ROOT / ".build/metal-probe/osmates-metal-probe"))
    run.add_argument("--stop-limit", type=int, default=600)
    run.add_argument("--poll", type=float, default=2)
    summary = commands.add_parser("summary")
    summary.add_argument("--output")
    summary.add_argument("--placeholder", action="store_true")
    summary.add_argument("folders", nargs="*")
    options = parser.parse_args(arguments)
    try:
        if options.command == "summary":
            if options.placeholder == bool(options.folders):
                raise Failure("name the run folders to join, or --placeholder alone")
            document = placeholder() if options.placeholder else joined(options.folders)
            if options.output:
                with open(options.output, "w") as file:
                    write_json(document, file)
            else:
                write_json(document, sys.stdout)
            return 0
        options.output = options.output or str(ROOT / ".build/benchmark" / options.run)
        options.iperf3 = options.iperf3 or str(Path(options.guest_tools) / "macos/iperf3")
        # The osmates calls run in the output folder, so a relative path would name a file there.
        for name in ("app", "guest_tools", "fio_msi", "output", "iperf3", "metal_probe"):
            setattr(options, name, os.path.abspath(getattr(options, name)))
        options.invocation = options.invocation or shlex.join(
            ["python3", "-I", "scripts/test/benchmark.py"] + [shown(word) for word in arguments])
        Bench(options).run()
        return 0
    except Failure as failure:
        print(f"benchmark: {failure}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
