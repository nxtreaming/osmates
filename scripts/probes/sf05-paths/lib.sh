# shellcheck shell=bash
# Shared by the network path probe scripts; source it. Needs EV, a folder for the evidence, and APP, the OSMates.app
# whose osmatesd runs. BIN holds what build.sh made ($EV/bin by default) and SV serve's folder ($EV/serve).
: "${EV:?EV names the evidence folder}"
: "${APP:?APP names OSMates.app}"
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BIN=${BIN:-$EV/bin}
SV=${SV:-$EV/serve}
CLI=$APP/Contents/Helpers/osmates
MACHINES="$HOME/Library/Application Support/OSMates/Machines"
mkdir -p "$EV/boots" "$EV/guest" "$SV/queue" "$SV/sent" "$SV/results"

log() { echo "$(date '+%H:%M:%S') $*" | tee -a "$EV/probe.log"; }
t() { perl -e 'alarm shift; exec @ARGV' "$@"; }

# waitfor <file> <extended regex> <seconds> [pid]: 0 once the regex shows, 1 when the pid ends first, 2 at the limit.
waitfor() {
  local end=$(( $(date +%s) + $3 ))
  while [ "$(date +%s)" -lt $end ]; do
    grep -qE "$2" "$1" 2>/dev/null && return 0
    if [ -n "$4" ] && ! kill -0 "$4" 2>/dev/null; then grep -qE "$2" "$1" 2>/dev/null && return 0; return 1; fi
    sleep 1
  done
  return 2
}

bundle_of() {
  for d in "$MACHINES"/*.osmate; do
    [ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$d/config.json" 2>/dev/null)" = "$1" ] && { echo "$d"; return 0; }
  done
  return 1
}

serve_up() {
  if ! pgrep -f "$BIN/serve $SV" > /dev/null; then
    nohup "$BIN/serve" "$SV" >> "$EV/serve.log" 2>&1 &
    waitfor "$EV/serve.log" 'serving ' 10
    log "serve started (pid $!)"
  fi
}

serve_down() { pkill -f "$BIN/serve $SV"; }

# hstart <label> <bundle> <kind> [mtu]: a harness for one boot, its commands in its own folder.
hstart() {
  W=$EV/boots/$1
  mkdir -p "$W"
  : > "$W/cmd"
  N=0
  nohup env ${SF05_MEMORY_GIB:+SF05_MEMORY_GIB=$SF05_MEMORY_GIB} "$BIN/sf05" vm "$2" "$W" "$3" "${4:-1500}" > "$W/harness.log" 2>&1 &
  HPID=$!
  log "harness $1 ($3) pid $HPID"
  waitfor "$W/harness.log" 'started with|failed:' 120 $HPID
  tail -2 "$W/harness.log" | tee -a "$EV/probe.log"
  grep -q 'started with' "$W/harness.log"
}

# hc <command...>: one harness command, waits for its DONE or FAIL (T seconds, 180 by default).
hc() {
  N=$((N + 1))
  echo "$N $*" >> "$W/cmd"
  waitfor "$W/harness.log" "(DONE|FAIL) $N " "${T:-180}" $HPID
  local r
  r=$(grep -E "(DONE|FAIL) $N " "$W/harness.log" | tail -1)
  log "hc $N $*: ${r:-no answer}"
  case "$r" in *DONE*) return 0 ;; *) return 1 ;; esac
}

hquit() {
  N=$((N + 1))
  echo "$N quit" >> "$W/cmd"
  for i in $(seq 1 60); do kill -0 $HPID 2>/dev/null || break; sleep 1; done
  kill -0 $HPID 2>/dev/null && { log "harness did not quit; killing $HPID"; kill $HPID; sleep 2; }
  log "harness $(basename "$W") ended"
  HPID=
}

# gq <id> [seconds]: a guest script from standard input, run by the guest's control loop; its output in guest/<id>.out.
gq() {
  rm -f "$SV/results/$1.out"
  cat > "$SV/queue/$1.tmp" && mv "$SV/queue/$1.tmp" "$SV/queue/$1.sh"
  waitfor "$SV/results/$1.out" 'exit=[0-9]+' "${2:-180}"
  if [ -f "$SV/results/$1.out" ]; then
    cp "$SV/results/$1.out" "$EV/guest/$1.out"
    log "guest $1: $(tail -1 "$SV/results/$1.out")"
    return 0
  fi
  rm -f "$SV/queue/$1.sh"
  log "guest $1: no result in ${2:-180} s"
  return 1
}

# polled <seconds>: waits until a guest polls serve after now.
polled() {
  local mark end
  mark=$(wc -l < "$EV/serve.log")
  end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt $end ]; do
    tail -n +$((mark + 1)) "$EV/serve.log" | grep -q 'POLL ' && { log "guest polls: $(tail -n +$((mark + 1)) "$EV/serve.log" | grep 'POLL ' | tail -1)"; return 0; }
    sleep 1
  done
  log "no poll in $1 s"
  return 1
}

# released <bundle>: waits until no process holds the machine's files (the worker that ran it has gone).
released() {
  for i in $(seq 1 90); do
    lsof -t "$1"/disk.img "$1"/nvram.bin "$1"/auxiliary-storage.bin 2>/dev/null | grep -q . || { log "bundle free after ${i} s"; return 0; }
    sleep 1
  done
  log "bundle still held after 90 s: $(lsof "$1"/disk.img 2>/dev/null | tail -1)"
  return 1
}

# cpu <pid...>: the processes' processor time in seconds, user and system, from ps's [[dd-]hh:]mm:ss.cc.
cpu() {
  ps -o time= -p "$(echo "$@" | tr ' ' ',')" 2>/dev/null | awk '{
    n = split($1, d, "-"); days = (n == 2) ? d[1] : 0; rest = d[n]
    m = split(rest, p, ":"); s = 0
    for (i = 1; i <= m; i++) s = s * 60 + p[i]
    total += s + days * 86400
  } END { printf "%.2f\n", total }'
}

# vmservice <bundle>: the Virtualization service process that holds the machine's disk.
vmservice() {
  for pid in $(lsof -t "$1"/disk.img 2>/dev/null); do
    ps -o comm= -p "$pid" | grep -q 'Virtualization' && echo "$pid"
  done | head -1
}
