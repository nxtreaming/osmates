#!/usr/bin/env bash
set -euo pipefail

# benchmark.py against scripts/test/fakes/osmates and fake iperf3: no machine starts.

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES="$SCRIPTS/benchmark-fixtures"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

fail() {
    echo "FAIL: $*"
    failures=$((failures + 1))
}

mkdir -p "$WORK/OSMates.app/Contents/Helpers" "$WORK/tools/macos"
ln -s "$SCRIPTS/fakes/osmates" "$WORK/OSMates.app/Contents/Helpers/osmates"
ln -s "$SCRIPTS/fakes/iperf3" "$WORK/tools/macos/iperf3"
ln -s "$SCRIPTS/fakes/iperf3" "$WORK/tools/macos/fio"
plutil -create xml1 "$WORK/OSMates.app/Contents/Info.plist"
plutil -insert CFBundleShortVersionString -string 0.1.0 "$WORK/OSMates.app/Contents/Info.plist"
plutil -insert CFBundleVersion -string 7 "$WORK/OSMates.app/Contents/Info.plist"

# bench <name> [FAKE_*=value ...] [options]: a run into $WORK/<name>, its calls in $WORK/<name>/fake.
# The fake's settings go through env: sh keeps a VAR=value set before a function after the call.
bench() {
    local name="$1"
    shift
    local settings=("FAKE_OSMATES_FOLDER=$WORK/$name/fake")
    while [[ $# -gt 0 && "$1" == FAKE_*=* ]]; do
        settings+=("$1")
        shift
    done
    mkdir -p "$WORK/$name/fake"
    env "${settings[@]}" python3 -I "$SCRIPTS/benchmark.py" run --app "$WORK/OSMates.app" \
        --machine debian --run 20261110T120000Z --output "$WORK/$name" --guest-tools "$WORK/tools" --poll 0 \
        --settle 0 --runs 3 --boots 2 --fio-runs 2 --iperf3-runs 2 --screenshots 2 --snapshots 2 "$@"
}

# column <csv> <metric> <column>: that column of each of the metric's rows.
column() {
    python3 -I -c '
import csv, sys
for row in csv.DictReader(open(sys.argv[1], newline="")):
    if row["metric"] == sys.argv[2]:
        print(row[sys.argv[3]])
' "$@"
}

# field <json> <python expression of d>: the value, as JSON.
field() {
    python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2])))' "$@"
}

bench linux --invocation "make benchmark BENCH_MACHINE=debian" >"$WORK/linux.out" 2>&1 ||
    fail "the Linux run failed: $(cat "$WORK/linux.out")"
samples="$WORK/linux/samples.csv"
expected="run,machine,system,guest,metric,unit,sample,value,time,command,mac,macos,osmates,note"
[[ "$(head -1 "$samples")" == "$expected" ]] || fail "the columns are $(head -1 "$samples")"
for metric in boot-to-agent:2 fio-sequential-read:2 fio-sequential-write:2 fio-random-read:2 fio-random-write:2 \
    iperf3-guest-to-host:2 screenshot:2 snapshot:2 snapshot-with-memory:2 revert-to-memory:2 run-first-command:3 \
    run-to-exit:3; do
    count="$(column "$samples" "${metric%%:*}" value | grep -c .)" || true
    [[ "$count" == "${metric##*:}" ]] || fail "${metric%%:*} has $count samples"
done
[[ "$(column "$samples" fio-sequential-read value | sort -u)" == 4123.457 ]] ||
    fail "sequential reads are $(column "$samples" fio-sequential-read value | sort -u), not bw_bytes in MB/s"
[[ "$(column "$samples" fio-sequential-write value | sort -u)" == 2198.765 ]] || fail "sequential writes are wrong"
[[ "$(column "$samples" fio-random-read value | sort -u)" == 83199.500 ]] || fail "random reads are not iops"
[[ "$(column "$samples" fio-random-write value | sort -u)" == 40960.250 ]] || fail "random writes are not iops"
[[ "$(column "$samples" iperf3-guest-to-host value | sort -u)" == 21.231 ]] ||
    fail "iperf3 is $(column "$samples" iperf3-guest-to-host value | sort -u), not the receiver's Gbit/s"
[[ "$(column "$samples" boot-to-agent guest | sort -u)" == "Debian GNU/Linux 13 (trixie)" ]] || fail "no guest name"
[[ "$(column "$samples" run-first-command system | sort -u)" == linux ]] || fail "no system"
name="$(system_profiler -json SPHardwareDataType | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["SPHardwareDataType"][0]["machine_name"])')"
memory=$(($(sysctl -n hw.memsize) / 1073741824))
mac="$name ($(sysctl -n hw.model)), $(sysctl -n machdep.cpu.brand_string), $memory GiB"
[[ "$(column "$samples" screenshot mac | sort -u)" == "$mac" ]] || fail "the Mac is $(column "$samples" screenshot mac)"
macos="$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
[[ "$(column "$samples" screenshot macos | sort -u)" == "$macos" ]] || fail "macOS is $(column "$samples" screenshot macos)"
build="$(column "$samples" screenshot osmates | sort -u)"
commit="$(git -C "$SCRIPTS" rev-parse --short HEAD)"
[[ "$build" == "0.1.0 (7) Release $commit"* ]] || fail "the build is $build"
! column "$samples" boot-to-agent time | grep -vqE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' ||
    fail "a sample's time is not UTC: $(column "$samples" boot-to-agent time | head -1)"
[[ "$(column "$samples" run-first-command command | sort -u)" == "osmates run debian -- /bin/echo osmates-bench" ]] ||
    fail "the run's command is $(column "$samples" run-first-command command | sort -u)"
[[ "$(column "$samples" run-to-exit command | sort -u)" == "osmates run debian -- /bin/echo osmates-bench" ]] ||
    fail "the exit's command is $(column "$samples" run-to-exit command | sort -u)"
# The fake prints at once and exits 0.2 seconds later.
python3 -I -c '
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
first = [float(r["value"]) for r in rows if r["metric"] == "run-first-command"]
exit = [float(r["value"]) for r in rows if r["metric"] == "run-to-exit"]
sys.exit(0 if all(0 < f and f + 0.15 < e for f, e in zip(first, exit)) else 1)
' "$samples" || fail "the first output is not before the exit: $(column "$samples" run-first-command value)"
fio="$(column "$samples" fio-random-read command | head -1)"
fio_expected="osmates vm exec bench-20261110t120000z --json --env BENCH_FILE=/var/tmp/osmates-bench.dat"
fio_expected+=" --env BENCH_ENGINE=libaio --env BENCH_THREAD=0 -- fio --section=random-read --output-format=json"
fio_expected+=" /var/tmp/benchmark.fio"
[[ "$fio" == "$fio_expected" ]] || fail "fio ran $fio"
[[ "$(column "$samples" iperf3-guest-to-host command | head -1)" == *" -- iperf3 --client 127.0.0.1 --port 5201 "* ]] ||
    fail "iperf3 did not send to the guest's gateway: $(column "$samples" iperf3-guest-to-host command | head -1)"
[[ "$(column "$samples" iperf3-guest-to-host note | head -1)" == "Mac: iperf3 --server --bind 127.0.0.1 --port 5201" ]] ||
    fail "the Mac's iperf3 is not named with its bind"
[[ "$(column "$samples" screenshot command | head -1)" == "osmates vm screenshot bench-20261110t120000z -o screenshot.png" ]] ||
    fail "the screenshot's command names a path of this Mac"
calls="$WORK/linux/fake/calls"
grep -qx "vm clone debian bench-20261110t120000z --egress open --owner-pid [0-9]*" "$calls" || fail "the clone is not open"
grep -qx "vm stop bench-20261110t120000z --force" "$calls" || fail "the clone was not stopped"
[[ "$(cat "$WORK/linux/fake/deleted")" == bench-20261110t120000z ]] || fail "the clone was not deleted"
grep -q "vm start bench-20261110t120000z --wait agent --no-window" "$calls" || fail "no start waited for the agent"
grep -qx "vm copy $SCRIPTS/benchmark.fio bench-20261110t120000z:/var/tmp/benchmark.fio" "$calls" ||
    fail "the job file was not copied into the guest"
cmp -s "$SCRIPTS/benchmark.fio" "$WORK/linux/benchmark.fio" || fail "the run's folder lacks the job file it ran"
! grep -q "apt-get" "$calls" || fail "it installed tools the guest has"
[[ ! -e "$WORK/linux/screenshot.png" ]] || fail "a screenshot stayed in the run's folder"
commands="$WORK/linux/commands.txt"
time='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
grep -qE "^$time osmates vm exec bench-20261110t120000z --json .* -- fio --section=warm-up " "$commands" ||
    fail "commands.txt does not list the warm-up"
[[ "$(grep -cE "^$time osmates " "$commands")" == "$(grep -c . "$calls")" ]] || fail "commands.txt misses commands"
grep -qE "^$time $WORK/tools/macos/iperf3 --server --bind 127.0.0.1 --port 5201 --forceflush$" "$commands" ||
    fail "commands.txt does not list the Mac's iperf3"
grep -qE "^$time $WORK/tools/macos/iperf3 --version$" "$commands" || fail "commands.txt does not list the version check"
[[ "$(grep -c "Server listening" "$WORK/linux/iperf3-server.log")" == 1 ]] || fail "the Mac's iperf3 did not serve"
! kill -0 "$(cat "$WORK/linux/fake/iperf3.pid")" 2>/dev/null || fail "the Mac's iperf3 still runs"

# run.json: the Mac, its macOS build and the OSMates build as fields, and the run's span.
run="$WORK/linux/run.json"
[[ "$(field "$run" 'd["mac"]["model"], d["mac"]["chip"], d["mac"]["memoryGiB"], d["mac"]["cores"]')" == \
    "$(python3 -I -c 'import json, sys; print(json.dumps([sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])]))' \
        "$(sysctl -n hw.model)" "$(sysctl -n machdep.cpu.brand_string)" "$memory" "$(sysctl -n hw.physicalcpu)")" ]] ||
    fail "run.json's Mac is $(field "$run" 'd["mac"]')"
[[ "$(field "$run" 'd["mac"]["name"]')" == "\"$name\"" ]] || fail "run.json's Mac has no name"
[[ "$(field "$run" 'd["macos"]')" == "{\"version\": \"$(sw_vers -productVersion)\", \"build\": \"$(sw_vers -buildVersion)\"}" ]] ||
    fail "run.json's macOS is $(field "$run" 'd["macos"]')"
[[ "$(field "$run" '[d["osmates"][k] for k in ("version", "build", "configuration")]')" == '["0.1.0", "7", "Release"]' ]] ||
    fail "run.json's build is $(field "$run" 'd["osmates"]')"
[[ "$(field "$run" 'd["osmates"]["commit"]')" == "\"$commit"* ]] || fail "run.json's commit is $(field "$run" 'd["osmates"]')"
[[ "$(field "$run" 'd["invocation"]')" == '"make benchmark BENCH_MACHINE=debian"' ]] || fail "run.json lost the invocation"
[[ "$(field "$run" 'd["tools"]')" == '{"fio": "fio-3.43", "macIperf3": "iperf 3.22", "iperf3": "iperf 3.18"}' ]] ||
    fail "run.json's tools are $(field "$run" 'd["tools"]')"
[[ "$(field "$run" '[d["system"], d["guest"], "failure" in d]')" == '["linux", "Debian GNU/Linux 13 (trixie)", false]' ]] ||
    fail "run.json is $(cat "$run")"
[[ "$(field "$run" 'd["counts"]')" == '{"runs": 3, "boots": 2, "fio": 2, "iperf3": 2, "screenshots": 2, "snapshots": 2, "settleSeconds": 0}' ]] ||
    fail "run.json's counts are $(field "$run" 'd["counts"]')"
field "$run" 'd["started"] <= d["ended"]' | grep -qx true || fail "the run ends before it starts: $(cat "$run")"
# The source machine's configuration, without its MAC address, identifier or image location.
[[ "$(field "$run" 'd["machineConfiguration"]')" == '{"cpuCount": 4, "memorySize": 8589934592, "diskSize": 68719476736, "diskBus": "nvme", "network": "nat", "acceleratedGraphics": false, "origin": "debian-base", "source": {"image": "debian-13", "version": "13.2", "digest": "sha512:4f1c"}}' ]] ||
    fail "run.json's machine is $(field "$run" 'd["machineConfiguration"]')"
! grep -qE "5a:94:ef|9F5A0C1E|cloud.debian.org" "$run" || fail "run.json has the machine's address, identifier or image location"

# summary.json beside it: the site's format, this run as Linux and the other systems not measured yet.
summary="$WORK/linux/summary.json"
[[ "$(field "$summary" '[d["placeholder"], [r["system"] for r in d["runs"]], [r["run"] for r in d["runs"]]]')" == \
    '[false, ["windows", "macOS", "linux"], [null, null, "20261110T120000Z"]]' ]] ||
    fail "the run's summary is $(field "$summary" '[r["system"] for r in d["runs"]]')"
[[ "$(field "$summary" '[m for m in d["runs"][2]["metrics"] if m["metric"] == "fio-random-read"][0]')" == \
    '{"metric": "fio-random-read", "samples": 2, "p50": 83199.5, "p95": 83199.5, "min": 83199.5, "max": 83199.5, "command": "'"$fio_expected"'", "note": ""}' ]] ||
    fail "the summary's random reads are $(field "$summary" '[m for m in d["runs"][2]["metrics"] if m["metric"] == "fio-random-read"]')"
for file in samples.csv commands.txt benchmark.fio; do
    [[ "$(field "$summary" "[f['sha256'] for f in d['runs'][2]['files'] if f['name'] == '$file']")" == \
        "[\"$(shasum -a 256 "$WORK/linux/$file" | cut -d' ' -f1)\"]" ]] || fail "the summary's hash of $file is wrong"
done
for key in mac machineConfiguration; do
    [[ "$(field "$summary" "d['runs'][2]['$key'] == json.load(open(sys.argv[1].replace('summary', 'run')))['$key']")" == true ]] ||
        fail "the summary's $key is not run.json's"
done

# Relative paths name files where the command was typed, though the osmates calls run in the run's folder.
mkdir -p "$WORK/relative/fake"
(cd "$WORK" && FAKE_OSMATES_FOLDER="$WORK/relative/fake" FAKE_SYSTEM=macOS python3 -I "$SCRIPTS/benchmark.py" run \
    --app OSMates.app --machine debian --run 20261110T120000Z --output relative --guest-tools tools --poll 0 \
    --settle 0 --runs 1 --fio-runs 1 --only fio,run) >"$WORK/relative.out" 2>&1 ||
    fail "the run with relative paths failed: $(cat "$WORK/relative.out")"
grep -qx "vm copy $(cd "$WORK" && pwd -P)/tools/macos/fio bench-20261110t120000z:/private/var/tmp/osmates-bench-fio" \
    "$WORK/relative/fake/calls" || fail "fio's relative path reached the guest as $(grep -m1 "vm copy" "$WORK/relative/fake/calls")"
[[ -f "$WORK/relative/summary.json" ]] || fail "the run with relative paths wrote no summary"

# A guest without the tools installs them from its distribution.
bench install FAKE_NO_TOOLS=1 --only fio >"$WORK/install.out" 2>&1 || fail "the install run failed: $(cat "$WORK/install.out")"
grep -q "apt-get install -y -q fio iperf3" "$WORK/install/fake/calls" || fail "the tools were not installed"
[[ "$(column "$WORK/install/samples.csv" boot-to-agent value | grep -c .)" == 0 ]] || fail "--only fio timed boots"
[[ "$(field "$WORK/install/summary.json" '[m["note"] for m in d["runs"][2]["metrics"] if m["metric"] == "screenshot"]')" == \
    '["not measured: left out of this run with --only"]' ]] || fail "a metric left out with --only does not say so"

# One guest at a time: a running machine stops the run before any clone.
if bench busy FAKE_RUNNING=windows-dev >"$WORK/busy.out" 2>&1; then
    fail "it ran beside a running machine"
fi
grep -q "one guest at a time: stop windows-dev first" "$WORK/busy.out" || fail "the refusal is $(cat "$WORK/busy.out")"
! grep -q "vm clone" "$WORK/busy/fake/calls" || fail "it cloned beside a running machine"

# A failure deletes the clone and stops the Mac's iperf3, the samples so far stay, and run.json says why.
if bench failed FAKE_FAIL=screenshot >"$WORK/failed.out" 2>&1; then
    fail "a failed screenshot passed"
fi
grep -q "vm screenshot bench-20261110t120000z -o .* exited 1: fake osmates: screenshot fails" "$WORK/failed.out" ||
    fail "the failure is $(cat "$WORK/failed.out")"
[[ "$(cat "$WORK/failed/fake/deleted" 2>/dev/null)" == bench-20261110t120000z ]] || fail "a failed run kept its clone"
[[ "$(column "$WORK/failed/samples.csv" fio-random-read value | grep -c .)" == 2 ]] ||
    fail "a failed run lost the samples it had"
! grep -q "^run debian" "$WORK/failed/fake/calls" || fail "a failed run went on to its runs"
[[ "$(field "$WORK/failed/run.json" '[d["ended"], "screenshot fails" in d["failure"]]')" == '[null, true]' ]] ||
    fail "the failed run's run.json is $(cat "$WORK/failed/run.json")"
[[ ! -e "$WORK/failed/summary.json" ]] || fail "a failed run wrote a summary"
if python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/failed" >"$WORK/failed-summary.out" 2>&1; then
    fail "summary joined a run that did not finish"
fi
grep -q "did not finish" "$WORK/failed-summary.out" || fail "the unfinished refusal is $(cat "$WORK/failed-summary.out")"
if bench network FAKE_FAIL=iperf3 --only iperf3 >"$WORK/network.out" 2>&1; then
    fail "a failed iperf3 passed"
fi
! kill -0 "$(cat "$WORK/network/fake/iperf3.pid")" 2>/dev/null || fail "a failed run left the Mac's iperf3"
[[ "$(cat "$WORK/network/fake/deleted" 2>/dev/null)" == bench-20261110t120000z ]] || fail "the iperf3 failure kept its clone"

# A run whose program prints nothing has no first output to time.
if bench silent FAKE_SILENT_RUN=1 --only run >"$WORK/silent.out" 2>&1; then
    fail "a run without output passed"
fi
grep -q "osmates run debian -- /bin/echo osmates-bench never printed osmates-bench" "$WORK/silent.out" ||
    fail "the silent run's failure is $(cat "$WORK/silent.out")"

# A gateway that is no address of the Mac starts no server, and its row says why.
bench elsewhere FAKE_GATEWAY=192.0.2.1 --only iperf3 >"$WORK/elsewhere.out" 2>&1 ||
    fail "the run with another gateway failed: $(cat "$WORK/elsewhere.out")"
[[ ! -e "$WORK/elsewhere/fake/iperf3.pid" ]] || fail "the Mac's iperf3 served for a gateway that is not the Mac"
[[ "$(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host value)" == "" ]] || fail "another gateway has a value"
[[ "$(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host note)" == "not measured: the guest's gateway 192.0.2.1 is no address of this Mac" ]] ||
    fail "the note for another gateway is $(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host note)"

# Windows: the job file with fio's own engine and threads, and a row that says why iperf3 is not measured.
bench windows FAKE_SYSTEM=windows FAKE_GUEST="Windows 11 Pro 26H2" --only fio,iperf3,run >"$WORK/windows.out" 2>&1 ||
    fail "the Windows run failed: $(cat "$WORK/windows.out")"
samples="$WORK/windows/samples.csv"
[[ "$(column "$samples" fio-sequential-read command | head -1)" == *" --env 'BENCH_FILE=C\:\osmates-bench.dat' --env BENCH_ENGINE=windowsaio --env BENCH_THREAD=1 -- 'C:\Program Files\fio\fio.exe' --section=sequential-read --output-format=json 'C:\Users\Public\benchmark.fio'" ]] ||
    fail "Windows fio ran $(column "$samples" fio-sequential-read command | head -1)"
grep -qx "vm copy $SCRIPTS/benchmark.fio bench-20261110t120000z:C:\\\\Users\\\\Public\\\\" "$WORK/windows/fake/calls" ||
    fail "the job file did not go to C:\\Users\\Public"
[[ "$(column "$samples" iperf3-guest-to-host value)" == "" ]] || fail "Windows iperf3 has a value"
[[ "$(column "$samples" iperf3-guest-to-host note)" == "not measured: no iperf3.exe in $WORK/tools/windows-iperf3; ESnet ships no Windows build" ]] ||
    fail "the Windows iperf3 note is $(column "$samples" iperf3-guest-to-host note)"
[[ "$(column "$samples" run-first-command command | sort -u)" == "osmates run debian -- cmd.exe /c 'echo osmates-bench'" ]] ||
    fail "the Windows run's command is $(column "$samples" run-first-command command | sort -u)"
[[ "$(field "$WORK/windows/summary.json" '[[m["samples"], m["p50"], m["note"]] for m in d["runs"][0]["metrics"] if m["metric"] == "iperf3-guest-to-host"]')" == \
    "[[0, null, \"not measured: no iperf3.exe in $WORK/tools/windows-iperf3; ESnet ships no Windows build\"]]" ]] ||
    fail "the summary hides the unmeasured iperf3"

# macOS: the Mac's builds and the job file go into the guest, and the gateway comes from route.
bench mac FAKE_SYSTEM=macOS FAKE_GUEST="macOS 27.1" --only fio,iperf3 >"$WORK/mac.out" 2>&1 ||
    fail "the macOS run failed: $(cat "$WORK/mac.out")"
grep -q "vm copy $WORK/tools/macos/fio bench-20261110t120000z:/private/var/tmp/osmates-bench-fio" "$WORK/mac/fake/calls" ||
    fail "fio was not copied into the macOS guest"
grep -qx "vm copy $SCRIPTS/benchmark.fio bench-20261110t120000z:/private/var/tmp/benchmark.fio" "$WORK/mac/fake/calls" ||
    fail "the job file was not copied into the macOS guest"
[[ "$(column "$WORK/mac/samples.csv" fio-random-write command | head -1)" == *" --env BENCH_FILE=/private/var/tmp/osmates-bench.dat --env BENCH_ENGINE=posixaio --env BENCH_THREAD=0 -- /private/var/tmp/osmates-bench-fio --section=random-write "* ]] ||
    fail "macOS fio ran $(column "$WORK/mac/samples.csv" fio-random-write command | head -1)"
[[ "$(column "$WORK/mac/samples.csv" iperf3-guest-to-host command | head -1)" == *" -- /private/var/tmp/osmates-bench-iperf3 --client 127.0.0.1 "* ]] ||
    fail "macOS iperf3 ran $(column "$WORK/mac/samples.csv" iperf3-guest-to-host command | head -1)"

# summary: the fixture runs give the fixture's JSON in either order, with systems in the site's order.
runs="$FIXTURES/runs"
python3 -I "$SCRIPTS/benchmark.py" summary --output "$WORK/summary.json" "$runs/windows" "$runs/linux" ||
    fail "summary failed"
diff -u "$FIXTURES/summary.json" "$WORK/summary.json" || fail "the summary differs from the fixture's"
python3 -I "$SCRIPTS/benchmark.py" summary "$runs/linux" "$runs/windows" >"$WORK/reversed.json" || fail "summary failed"
diff -u "$FIXTURES/summary.json" "$WORK/reversed.json" || fail "the order of the folders changed the summary"

# p50 and p95 lie between the closest ranks, computed here without statistics.
python3 -I - "$WORK/summary.json" "$runs" <<'EOF' || fail "a percentile differs from the closest ranks'"
import csv, json, math, sys

def rank(values, share):
    values = sorted(values)
    position = (len(values) - 1) * share
    low, high = math.floor(position), math.ceil(position)
    return values[low] + (values[high] - values[low]) * (position - low)

summary = json.load(open(sys.argv[1]))
wrong = []
for run in summary["runs"]:
    if run["run"] is None:
        continue
    rows = list(csv.DictReader(open(f"{sys.argv[2]}/{run['system']}/samples.csv", newline="")))
    for metric in run["metrics"]:
        values = [float(r["value"]) for r in rows if r["metric"] == metric["metric"] and r["value"]]
        if len(values) != metric["samples"]:
            wrong.append(f"{run['system']} {metric['metric']} has {metric['samples']} samples, not {len(values)}")
        if not values:
            continue
        for key, share in (("p50", 0.5), ("p95", 0.95)):
            if abs(rank(values, share) - metric[key]) > 0.0005:
                wrong.append(f"{run['system']} {metric['metric']} {key} {metric[key]}, not {rank(values, share)}")
        if (metric["min"], metric["max"]) != (min(values), max(values)):
            wrong.append(f"{run['system']} {metric['metric']} extremes")
print("\n".join(wrong))
sys.exit(1 if wrong else 0)
EOF
[[ "$(field "$FIXTURES/summary.json" '[m["p50"] == m["p95"] == 2.468 for m in d["runs"][0]["metrics"] if m["metric"] == "snapshot"]')" == '[true]' ]] ||
    fail "a single sample is not its own p50 and p95"
[[ "$(field "$FIXTURES/summary.json" '[m["metric"] for m in d["metrics"]] == [m["metric"] for m in d["runs"][2]["metrics"]]')" == true ]] ||
    fail "a run's metrics are not in the definitions' order"

# The placeholder: the same shape, every value empty and every metric not measured yet.
python3 -I "$SCRIPTS/benchmark.py" summary --placeholder --output "$WORK/placeholder.json" || fail "the placeholder failed"
python3 -I - "$WORK/placeholder.json" "$FIXTURES/summary.json" <<'EOF' || fail "the placeholder is not the summary's shape"
import json, sys
placeholder, summary = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert placeholder["placeholder"] is True and summary["placeholder"] is False
assert placeholder["metrics"] == summary["metrics"]
assert [r["system"] for r in placeholder["runs"]] == ["windows", "macOS", "linux"]
for run, measured in zip(placeholder["runs"], summary["runs"]):
    assert list(run) == list(measured), list(run)
    assert run["files"] == [] and all(run[k] is None for k in run if k not in ("system", "files", "metrics"))
    for metric in run["metrics"]:
        assert list(metric) == list(measured["metrics"][0])
        assert metric["samples"] == 0 and metric["note"] == "not measured yet"
        assert all(metric[k] is None for k in ("p50", "p95", "min", "max", "command"))
EOF
if python3 -I "$SCRIPTS/benchmark.py" summary --placeholder "$runs/linux" >/dev/null 2>&1; then
    fail "the placeholder took run folders"
fi

# What summary refuses: two runs of one system, other columns, a metric its run measured missing, a wrong unit.
if python3 -I "$SCRIPTS/benchmark.py" summary "$runs/linux" "$runs/linux" >"$WORK/twice.out" 2>&1; then
    fail "summary joined two runs of one system"
fi
grep -q "both of linux" "$WORK/twice.out" || fail "the refusal of two runs is $(cat "$WORK/twice.out")"
cp -R "$runs/linux" "$WORK/columns"
printf 'run,machine,value\n' >"$WORK/columns/samples.csv"
if python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/columns" >/dev/null 2>&1; then
    fail "summary took a file of other columns"
fi
cp -R "$runs/linux" "$WORK/missing"
grep -v ",fio-random-write," "$runs/linux/samples.csv" >"$WORK/missing/samples.csv"
if python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/missing" >"$WORK/missing.out" 2>&1; then
    fail "summary took a run without a metric it measured"
fi
grep -q "no row of fio-random-write" "$WORK/missing.out" || fail "the missing metric's refusal is $(cat "$WORK/missing.out")"
cp -R "$runs/linux" "$WORK/unit"
sed 's/,fio-random-read,IOPS,/,fio-random-read,MB\/s,/' "$runs/linux/samples.csv" >"$WORK/unit/samples.csv"
if python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/unit" >/dev/null 2>&1; then
    fail "summary took a metric in another unit"
fi

[[ $failures -eq 0 ]] || exit 1
echo "benchmark.py: all checks passed"
