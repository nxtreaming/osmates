#!/bin/bash
# Network path probe, the filter's cost on the file-handle relay. One Ubuntu 26.04 machine, made and deleted here,
# alternates ROUNDS times (3 by default) between the harness's relay without the filter, OSMates' filtered path (an
# allowlist of 512 rules, the probe's ports among them) and VZNAT in the harness. Each boot sends 4 GiB each way to and
# from serve, SHA-256 checked, with the processor time of the process that relays (the harness or the worker) and of
# the Virtualization service. Then connection storms of 10,000 short TCP connections to serve's 47904: one on each
# harness path; on the filtered path one, a second at once, which passes the flow table's 16,384 flows so that closed
# flows make room, and a third once those have expired (30 s after their FIN). After the second storm and after the
# third, the filtered worker's footprint and lifetime peak from vm info, which the worker reads every 30 s (ADR-0149).
# Run with no other guest or build:
#   EV=<evidence folder> APP=<OSMates.app> bash p1f.sh
# It ends with THROUGHPUT-PASS or THROUGHPUT-FAIL and the bounds keepsItsThroughput takes.
. "$(dirname "$0")/lib.sh"
ROUNDS=${ROUNDS:-3}
SIZE=$((4 << 30))
RESULTS=$EV/p1f-results.txt
: > "$RESULTS"
log "== Filter throughput: $ROUNDS rounds"
t 120 "$CLI" vm list > "$EV/vm-list-start-p1f.txt" 2>&1 || { log "vm list failed: $(tail -2 "$EV/vm-list-start-p1f.txt")"; exit 2; }
serve_up
echo $SIZE > "$SV/source-bytes"

M=sf05-p1f-$(date +%H%M)
echo "$M $(date '+%F %T')" >> "$EV/created-machines.txt"
HPID=
cleanup() {
  [ -n "$HPID" ] && kill -0 $HPID 2>/dev/null && hquit
  t 300 "$CLI" vm stop $M > /dev/null 2>&1
  t 300 "$CLI" vm delete $M >> "$EV/delete-$M.log" 2>&1 && log "deleted $M" || log "delete $M failed: $(tail -1 "$EV/delete-$M.log")"
  t 120 "$CLI" vm list > "$EV/vm-list-end-p1f.txt" 2>&1
}
trap cleanup EXIT

log "creating $M"
t 900 "$CLI" vm create $M --image ubuntu-26.04 --memory 4G --disk 16G > "$EV/create-$M.log" 2>&1 || { log "create failed: $(tail -3 "$EV/create-$M.log")"; exit 3; }
t 300 "$CLI" vm start $M --no-window --wait agent > "$EV/start-$M.log" 2>&1 || { log "start failed: $(tail -3 "$EV/start-$M.log")"; exit 3; }
for f in sf05-loop.sh:/usr/local/bin/ sf05-loop.service:/etc/systemd/system/; do
  t 120 "$CLI" vm copy "$SRC/${f%%:*}" $M:${f#*:} >> "$EV/setup-$M.log" 2>&1 || log "copy $f failed"
done
t 180 "$CLI" vm exec $M -- sh -c 'chmod 755 /usr/local/bin/sf05-loop.sh; systemctl daemon-reload; systemctl enable --now sf05-loop.service; uname -a; nproc; free -m; openssl version; systemctl is-active sf05-loop.service' > "$EV/guest/setup-$M.txt" 2>&1
log "setup: $(tail -1 "$EV/guest/setup-$M.txt")"
polled 60 || exit 3
t 300 "$CLI" vm stop $M > "$EV/stop-$M.log" 2>&1 || log "stop failed: $(tail -2 "$EV/stop-$M.log")"
B=$(bundle_of $M) || { log "no bundle for $M"; exit 3; }
ID=$(basename "$B" .osmate)
released "$B" || exit 3

# 511 names that resolve nowhere, and the probe's ports of the Mac: 512 rules, the most a policy takes.
ALLOW=()
for i in $(seq 1 511); do ALLOW+=(--allow "n$i.example.com"); done
ALLOW+=(--allow "tcp host:47900,47902-47904")
t 120 "$CLI" vm egress $M --mode allowlist "${ALLOW[@]}" > "$EV/egress-$M.txt" 2>&1 || { log "egress failed: $(tail -2 "$EV/egress-$M.txt")"; exit 3; }

# transfers <round> <path> <pid...>: 4 GiB up, then 4 GiB down, each with the processes' processor time.
transfers() {
  local r=$1 p=$2
  shift 2
  gq $r-$p-prepare 300 <<'G'
head -c 1073741824 /dev/urandom > /dev/shm/sf05-up
echo "sent $(cat /dev/shm/sf05-up /dev/shm/sf05-up /dev/shm/sf05-up /dev/shm/sf05-up | openssl sha256 -r | cut -c1-64)"
G
  local sent mark c0 c1 c2 up down got
  sent=$(grep -o 'sent [0-9a-f]*' "$EV/guest/$r-$p-prepare.out" | cut -c6-)
  mark=$(wc -l < "$EV/serve.log")
  c0=$(cpu "$@")
  gq $r-$p-up 600 <<'G'
gw=$(ip -4 route show default | awk '{print $3; exit}')
f=/dev/shm/sf05-up
cat $f $f $f $f > /dev/tcp/$gw/47902
G
  c1=$(cpu "$@")
  gq $r-$p-down 600 <<'G'
gw=$(ip -4 route show default | awk '{print $3; exit}')
exec 4<>/dev/tcp/$gw/47903
echo "got $(openssl sha256 -r <&4 | cut -c1-64)"
G
  c2=$(cpu "$@")
  waitfor "$EV/serve.log" 'SOURCE ' 30
  up=$(tail -n +$((mark + 1)) "$EV/serve.log" | grep 'SINK ' | tail -1)
  down=$(tail -n +$((mark + 1)) "$EV/serve.log" | grep 'SOURCE ' | tail -1)
  got=$(grep -o 'got [0-9a-f]*' "$EV/guest/$r-$p-down.out" | cut -c5-)
  # transfer <round> <path> <way> <bytes> <Gbit/s> <processor s per GiB> <SHA-256 matches>
  echo "$up" | awk -v r=$r -v p=$p -v c="$(echo "$c1 - $c0" | bc)" -v want="$sent" \
    '{ printf "transfer %s %s up %s %s %.3f %s\n", r, p, $4, $10, ($4 > 0 ? c / ($4 / 1073741824) : 0), ($13 == want && want != "") ? "yes" : "no" }' >> "$RESULTS"
  echo "$down" | awk -v r=$r -v p=$p -v c="$(echo "$c2 - $c1" | bc)" -v got="$got" \
    '{ printf "transfer %s %s down %s %s %.3f %s\n", r, p, $4, $10, ($4 > 0 ? c / ($4 / 1073741824) : 0), ($13 == got && got != "") ? "yes" : "no" }' >> "$RESULTS"
  log "$p round $r: $(tail -2 "$RESULTS" | tr '\n' '|')"
}

# storm <round> <path> <label> <pid...>: 10,000 connections one after another, each closed by serve as it takes it.
storm() {
  local r=$1 p=$2 l=$3 c0 c1
  shift 3
  c0=$(cpu "$@")
  gq $r-$p-storm-$l 600 <<'G'
gw=$(ip -4 route show default | awk '{print $3; exit}')
python3 - "$gw" 47904 10000 <<'PY'
import socket, sys, time
host, port, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
failed = 0
start = time.monotonic()
for _ in range(count):
    try:
        s = socket.create_connection((host, port), timeout=5)
        s.recv(1)
        s.close()
    except OSError:
        failed += 1
elapsed = time.monotonic() - start
print(f"storm {count} {failed} {elapsed:.3f} {count / elapsed:.1f}")
PY
G
  c1=$(cpu "$@")
  # storm <round> <path> <label> <connections> <failed> <seconds> <per second> <processor s>
  grep '^storm ' "$EV/guest/$r-$p-storm-$l.out" | awk -v r=$r -v p=$p -v l=$l -v c="$(echo "$c1 - $c0" | bc)" \
    '{ printf "storm %s %s %s %s %s %s %s %s\n", r, p, l, $2, $3, $4, $5, c }' >> "$RESULTS"
  log "$p storm $l round $r: $(tail -1 "$RESULTS")"
}

# memory <round> <label>: the worker's last read of its footprint and lifetime peak, in bytes; -1 without one.
memory() {
  local r=$1 l=$2
  t 60 "$CLI" vm info $M --json > "$EV/guest/$r-filtered-info-$l.json" 2>&1
  python3 -I - "$EV/guest/$r-filtered-info-$l.json" $r $l <<'PY' >> "$RESULTS"
import json, sys
try:
    m = json.load(open(sys.argv[1])).get("memory") or {}
except ValueError:
    m = {}
print("memory", sys.argv[2], sys.argv[3], m.get("footprint", -1), m.get("peak", -1))
PY
  log "filtered memory $l round $r: $(tail -1 "$RESULTS")"
}

harness() { # <round> <relay|nat>
  local r=$1 k=$2 service
  hstart $r-$k "$B" $k 1500 || { log "$k boot failed"; return 1; }
  if polled 180; then
    service=$(vmservice "$B")
    transfers $r $k $HPID $service
    storm $r $k a $HPID $service
  fi
  hquit
  released "$B"
}

filtered() { # <round>
  local r=$1 worker service
  t 300 "$CLI" vm start $M --no-window --wait agent > "$EV/start-$M-$r.log" 2>&1 || { log "filtered start failed: $(tail -2 "$EV/start-$M-$r.log")"; return 1; }
  t 60 "$CLI" vm egress $M --json > "$EV/guest/$r-filtered-egress.json" 2>&1
  python3 -I -c 'import json,sys; s = json.load(open(sys.argv[1])); sys.exit(0 if s.get("run") == "filtered" else 1)' "$EV/guest/$r-filtered-egress.json" \
    || log "round $r: not on the filtered path: $(cat "$EV/guest/$r-filtered-egress.json")"
  if polled 180; then
    worker=$(t 60 "$CLI" vm info $M --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["status"]["workerProcessIdentifier"])')
    service=$(vmservice "$B")
    transfers $r filtered $worker $service
    storm $r filtered a $worker $service
    storm $r filtered b $worker $service
    # Closed flows end 30 s after their FIN; the third storm is the one that starts after they have. The worker reads
    # its memory every 30 s, so each wait lets a read follow the storm before vm info asks.
    sleep 35
    memory $r b
    storm $r filtered c $worker $service
    sleep 31
    memory $r c
  fi
  t 300 "$CLI" vm stop $M > "$EV/stop-$M-$r.log" 2>&1 || log "stop failed: $(tail -2 "$EV/stop-$M-$r.log")"
  released "$B"
}

for r in $(seq 1 $ROUNDS); do
  harness $r relay
  filtered $r
  harness $r nat
done
# Refusals for the flow table's or a hold's limits, in every file of the machine's log.
echo "limit $(cat "$HOME/Library/Application Support/OSMates/Egress/$ID".jsonl* 2>/dev/null | grep -c '"reason":"limit"')" >> "$RESULTS"

python3 -I - "$RESULTS" "$ROUNDS" <<'PY' | tee "$EV/p1f-summary.txt" | tee -a "$EV/probe.log"
import statistics, sys

transfers, storms, limits, peaks = [], [], 0, []
rounds = int(sys.argv[2])
for line in open(sys.argv[1]):
    f = line.split()
    if f[0] == "transfer":
        transfers.append({"path": f[2], "way": f[3], "bytes": int(f[4]), "rate": float(f[5]), "cpu": float(f[6]), "hash": f[7]})
    elif f[0] == "storm":
        storms.append({"path": f[2], "label": f[3], "count": int(f[4]), "failed": int(f[5]), "rate": float(f[7]), "cpu": float(f[8])})
    elif f[0] == "limit":
        limits = int(f[1])
    elif f[0] == "memory" and int(f[4]) >= 0:
        peaks.append(int(f[4]))


def median(path, way, key):
    values = [t[key] for t in transfers if t["path"] == path and t["way"] == way]
    return statistics.median(values) if values else 0.0


def storm_rate(path, label):
    values = [s["rate"] for s in storms if s["path"] == path and s["label"] == label]
    return statistics.median(values) if values else 0.0


failures = []
for way in ("up", "down"):
    relay, filtered, nat = (median(p, way, "rate") for p in ("relay", "filtered", "nat"))
    print(f"{way}: relay {relay:.2f}, filtered {filtered:.2f}, VZNAT {nat:.2f} Gbit/s (medians); "
          f"filtered/relay {filtered / relay if relay else 0:.3f}, filtered/VZNAT {filtered / nat if nat else 0:.3f}; "
          f"processor s per GiB: relay {median('relay', way, 'cpu'):.2f}, filtered {median('filtered', way, 'cpu'):.2f}, "
          f"VZNAT {median('nat', way, 'cpu'):.2f}")
    if not relay or filtered / relay < 0.85:
        failures.append(f"{way}: the filter takes more than 15% of the relay's rate")
bad = [t for t in transfers if t["hash"] != "yes" or t["bytes"] != 4 << 30]
if bad or len(transfers) != 6 * rounds:
    failures.append(f"{len(transfers)} transfers of {6 * rounds}, {len(bad)} short or with another SHA-256")
for s in storms:
    print(f"storm {s['path']} {s['label']}: {s['count']} connections, {s['failed']} failed, {s['rate']:.0f} a second, "
          f"{s['cpu']:.2f} processor s")
if any(s["failed"] for s in storms) or len(storms) != 5 * rounds:
    failures.append(f"{len(storms)} storms of {5 * rounds}, {sum(s['failed'] for s in storms)} connections failed")
if limits:
    failures.append(f"{limits} refusals for a limit")
a, b, c = (storm_rate("filtered", label) for label in "abc")
if not a or b < 0.8 * a or c < 0.8 * a:
    failures.append(f"filtered storms {a:.0f}, {b:.0f} past the table's limit and {c:.0f} after expiry a second")
if a < 0.5 * storm_rate("relay", "a"):
    failures.append(f"a filtered storm at {a:.0f} a second, under half the relay's {storm_rate('relay', 'a'):.0f}")
# ADR-0149 point 2: twice the largest footprint, rounded up to a whole 256 MiB, at least 512 MiB.
if peaks:
    peak = max(peaks)
    allowance = max(512, -(-2 * peak // (256 << 20)) * 256)
    print(f"filtered worker: peak footprint {peak / (1 << 20):.0f} MiB in {len(peaks)} reads; "
          f"ADR-0149's rule gives a {allowance} MiB allowance" + (", above today's 512 MiB" if allowance > 512 else ""))
else:
    failures.append("no read of the filtered worker's memory")
ratio = min(median("filtered", w, "rate") / median("nat", w, "rate") for w in ("up", "down")) if median("nat", "up", "rate") and median("nat", "down", "rate") else 0
cpu = max(median("filtered", w, "cpu") for w in ("up", "down"))
# Bounds come only from a calibration that passed.
if failures or not ratio or not cpu:
    print("bounds for keepsItsThroughput: none, the calibration did not pass")
else:
    print(f"bounds for keepsItsThroughput: OSMATES_EGRESS_RATIO={0.8 * ratio:.3f} OSMATES_EGRESS_CPU={1.25 * cpu:.2f}")
print("THROUGHPUT-FAIL: " + "; ".join(failures) if failures else "THROUGHPUT-PASS")
PY
log "== Filter throughput done"
