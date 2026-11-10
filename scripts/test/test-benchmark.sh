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

# bench <name> [options]: a run into $WORK/<name>, its calls in $WORK/<name>/fake.
bench() {
    local name="$1"
    shift
    mkdir -p "$WORK/$name/fake"
    FAKE_OSMATES_FOLDER="$WORK/$name/fake" python3 -I "$SCRIPTS/benchmark.py" run --app "$WORK/OSMates.app" \
        --machine debian --run 20261110T120000Z --output "$WORK/$name" --guest-tools "$WORK/tools" --poll 0 \
        --runs 3 --boots 2 --fio-runs 2 --iperf3-runs 2 --screenshots 2 --snapshots 2 "$@"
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

bench linux >"$WORK/linux.out" 2>&1 || fail "the Linux run failed: $(cat "$WORK/linux.out")"
samples="$WORK/linux/samples.csv"
expected="run,machine,system,guest,metric,unit,sample,value,command,mac,macos,osmates,note"
[[ "$(head -1 "$samples")" == "$expected" ]] || fail "the columns are $(head -1 "$samples")"
for metric in boot-to-agent:2 fio-sequential-read:2 fio-sequential-write:2 fio-random-read:2 fio-random-write:2 \
    iperf3-guest-to-host:2 screenshot:2 snapshot:2 snapshot-with-memory:2 revert-to-memory:2 run-first-command:3; do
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
mac="$(sysctl -n hw.model), $(sysctl -n machdep.cpu.brand_string), $(($(sysctl -n hw.memsize) / 1073741824)) GiB"
[[ "$(column "$samples" screenshot mac | sort -u)" == "$mac" ]] || fail "the Mac is $(column "$samples" screenshot mac)"
macos="$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
[[ "$(column "$samples" screenshot macos | sort -u)" == "$macos" ]] || fail "macOS is $(column "$samples" screenshot macos)"
build="$(column "$samples" screenshot osmates | sort -u)"
[[ "$build" == "0.1.0 (7) Release $(git -C "$SCRIPTS" rev-parse --short HEAD)"* ]] || fail "the build is $build"
[[ "$(column "$samples" run-first-command command | sort -u)" == "osmates run debian -- /usr/bin/true" ]] ||
    fail "the run's command is $(column "$samples" run-first-command command | sort -u)"
fio="$(column "$samples" fio-random-read command | head -1)"
[[ "$fio" == "osmates vm exec bench-20261110t120000z --json -- fio --name=fio-random-read --rw=randread --bs=4k "* &&
    "$fio" == *" --direct=1 --ioengine=libaio "* ]] || fail "fio ran $fio"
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
! grep -q "apt-get" "$calls" || fail "it installed tools the guest has"
[[ ! -e "$WORK/linux/screenshot.png" ]] || fail "a screenshot stayed in the run's folder"
grep -q "^[0-9:]* osmates vm exec bench-20261110t120000z --json -- fio --name=warm-up " "$WORK/linux/commands.txt" ||
    fail "commands.txt does not list the warm-up"
[[ "$(grep -c . "$WORK/linux/commands.txt")" == "$(grep -c . "$calls")" ]] || fail "commands.txt misses commands"
summary="$WORK/linux/summary.csv"
[[ "$(head -1 "$summary")" == "machine,system,guest,metric,unit,samples,p50,p95,min,max,command,mac,macos,osmates,run,note" ]] ||
    fail "the summary's columns are $(head -1 "$summary")"
[[ "$(grep -c . "$summary")" == 12 ]] || fail "the summary has $(grep -c . "$summary") lines"
grep -q '^debian,linux,Debian GNU/Linux 13 (trixie),fio-random-read,IOPS,2,83199.500,83199.500,83199.500,83199.500,' \
    "$summary" || fail "the summary's random reads are wrong"
[[ "$(grep -c "Server listening" "$WORK/linux/iperf3-server.log")" == 1 ]] || fail "the Mac's iperf3 did not serve"
! kill -0 "$(cat "$WORK/linux/fake/iperf3.pid")" 2>/dev/null || fail "the Mac's iperf3 still runs"

# A guest without the tools installs them from its distribution.
FAKE_NO_TOOLS=1 bench install --only fio >"$WORK/install.out" 2>&1 || fail "the install run failed: $(cat "$WORK/install.out")"
grep -q "apt-get install -y -q fio iperf3" "$WORK/install/fake/calls" || fail "the tools were not installed"
[[ "$(column "$WORK/install/samples.csv" boot-to-agent value | grep -c .)" == 0 ]] || fail "--only fio timed boots"

# One guest at a time: a running machine stops the run before any clone.
if FAKE_RUNNING=windows-dev bench busy >"$WORK/busy.out" 2>&1; then
    fail "it ran beside a running machine"
fi
grep -q "one guest at a time: stop windows-dev first" "$WORK/busy.out" || fail "the refusal is $(cat "$WORK/busy.out")"
! grep -q "vm clone" "$WORK/busy/fake/calls" || fail "it cloned beside a running machine"

# A failure deletes the clone and stops the Mac's iperf3, and the samples so far stay.
if FAKE_FAIL=screenshot bench failed >"$WORK/failed.out" 2>&1; then
    fail "a failed screenshot passed"
fi
grep -q "vm screenshot bench-20261110t120000z -o .* exited 1: fake osmates: screenshot fails" "$WORK/failed.out" ||
    fail "the failure is $(cat "$WORK/failed.out")"
[[ "$(cat "$WORK/failed/fake/deleted" 2>/dev/null)" == bench-20261110t120000z ]] || fail "a failed run kept its clone"
[[ "$(column "$WORK/failed/samples.csv" fio-random-read value | grep -c .)" == 2 ]] ||
    fail "a failed run lost the samples it had"
! grep -q "^run debian" "$WORK/failed/fake/calls" || fail "a failed run went on to its runs"
if FAKE_FAIL=iperf3 bench network --only iperf3 >"$WORK/network.out" 2>&1; then
    fail "a failed iperf3 passed"
fi
! kill -0 "$(cat "$WORK/network/fake/iperf3.pid")" 2>/dev/null || fail "a failed run left the Mac's iperf3"
[[ "$(cat "$WORK/network/fake/deleted" 2>/dev/null)" == bench-20261110t120000z ]] || fail "the iperf3 failure kept its clone"

# A gateway that is no address of the Mac starts no server, and its row says why.
FAKE_GATEWAY=192.0.2.1 bench elsewhere --only iperf3 >"$WORK/elsewhere.out" 2>&1 ||
    fail "the run with another gateway failed: $(cat "$WORK/elsewhere.out")"
[[ ! -e "$WORK/elsewhere/fake/iperf3.pid" ]] || fail "the Mac's iperf3 served for a gateway that is not the Mac"
[[ "$(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host value)" == "" ]] || fail "another gateway has a value"
[[ "$(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host note)" == "not measured: the guest's gateway 192.0.2.1 is no address of this Mac" ]] ||
    fail "the note for another gateway is $(column "$WORK/elsewhere/samples.csv" iperf3-guest-to-host note)"

# Windows: fio's own engine and threads, and a row that says why iperf3 is not measured without a build.
FAKE_SYSTEM=windows FAKE_GUEST="Windows 11 Pro 26H2" bench windows --only fio,iperf3,run >"$WORK/windows.out" 2>&1 ||
    fail "the Windows run failed: $(cat "$WORK/windows.out")"
samples="$WORK/windows/samples.csv"
[[ "$(column "$samples" fio-sequential-read command | head -1)" == *" -- 'C:\Program Files\fio\fio.exe' "*"--filename=C\:\osmates-bench.fio"*"--ioengine=windowsaio --output-format=json --thread "* ]] ||
    fail "Windows fio ran $(column "$samples" fio-sequential-read command | head -1)"
[[ "$(column "$samples" iperf3-guest-to-host value)" == "" ]] || fail "Windows iperf3 has a value"
[[ "$(column "$samples" iperf3-guest-to-host note)" == "not measured: no iperf3.exe in $WORK/tools/windows-iperf3; ESnet ships no Windows build" ]] ||
    fail "the Windows iperf3 note is $(column "$samples" iperf3-guest-to-host note)"
[[ "$(column "$samples" run-first-command command | sort -u)" == "osmates run debian -- cmd.exe /c 'exit 0'" ]] ||
    fail "the Windows run's command is $(column "$samples" run-first-command command | sort -u)"
grep -q '^debian,windows,Windows 11 Pro 26H2,iperf3-guest-to-host,Gbit/s,0,,,,,' "$WORK/windows/summary.csv" ||
    fail "the summary hides the unmeasured iperf3"

# macOS: the Mac's builds go into the guest, and the gateway comes from route.
FAKE_SYSTEM=macOS FAKE_GUEST="macOS 27.1" bench mac --only fio,iperf3 >"$WORK/mac.out" 2>&1 ||
    fail "the macOS run failed: $(cat "$WORK/mac.out")"
grep -q "vm copy $WORK/tools/macos/fio bench-20261110t120000z:/private/var/tmp/osmates-bench-fio" "$WORK/mac/fake/calls" ||
    fail "fio was not copied into the macOS guest"
[[ "$(column "$WORK/mac/samples.csv" iperf3-guest-to-host command | head -1)" == *" -- /private/var/tmp/osmates-bench-iperf3 --client 127.0.0.1 "* ]] ||
    fail "macOS iperf3 ran $(column "$WORK/mac/samples.csv" iperf3-guest-to-host command | head -1)"

# summary: p50 and p95 lie between the closest ranks, as statistics.quantiles' inclusive method computed the fixture.
python3 -I "$SCRIPTS/benchmark.py" summary --output "$WORK/summary.csv" "$FIXTURES/samples.csv" ||
    fail "summary failed"
diff -u "$FIXTURES/summary.csv" "$WORK/summary.csv" || fail "the summary differs from the fixture's"
head -1 "$FIXTURES/samples.csv" >"$WORK/linux-only.csv"
grep '^20261110T120000Z,' "$FIXTURES/samples.csv" >>"$WORK/linux-only.csv"
head -1 "$FIXTURES/samples.csv" >"$WORK/windows-only.csv"
grep '^20261110T150000Z,' "$FIXTURES/samples.csv" >>"$WORK/windows-only.csv"
python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/linux-only.csv" "$WORK/windows-only.csv" >"$WORK/both.csv" ||
    fail "summary of two runs' files failed"
diff -u "$FIXTURES/summary.csv" "$WORK/both.csv" || fail "two runs' files differ from one file of both"
printf 'run,machine,value\n' >"$WORK/wrong.csv"
if python3 -I "$SCRIPTS/benchmark.py" summary "$WORK/wrong.csv" >"$WORK/wrong.out" 2>&1; then
    fail "summary took a file of other columns"
fi

[[ $failures -eq 0 ]] || exit 1
echo "benchmark.py: all checks passed"
