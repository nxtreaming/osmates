#!/bin/sh
# SF-12 probes P1, P2 and P3 on one throwaway Debian 13 library machine, one guest:
#   CLI=<osmates> OUT=<folder> [CONNECT=<connect binary>] sh probe.sh
# P1: open, so direct, on NAT then on host-only:sf12-probe. P2: the same machine filtered (an allowlist of [::/0] and
# 0.0.0.0/0 from its start), then blocked, then Open set live. P3 runs ./connect during P1 on NAT, while the bridge is
# up. Each round binds listen.py's services, sends raw-frames.py's frames from the guest as root and records what
# arrived, the guest's IPv6 addresses and routes, `vm info` and the egress log. The machine is deleted at the end.
set -u
HERE=${HERE:-$(cd "$(dirname "$0")" && pwd)}
FRAMES=$HERE/../../../../Packages/OSMatesKit/Tests/OSMatesIntegrationTests/Fixtures/raw-frames.py
# NAME=<machine> FROM=<round> continue on a machine this script made, from that round.
NAME=${NAME:-sf12-probe-$(date +%s | tail -c 6)}
FROM=${FROM:-p1-nat}
mkdir -p "$OUT"
echo "$NAME" >> "$OUT/machine.txt"

# The Mac's address on the network: the subnet's first address on every vmnet network (a host-only network's DHCP names
# the guest itself as its router).
gateway() {
  "$CLI" vm exec "$NAME" -- python3 -c "import ipaddress, subprocess; a = subprocess.run(['ip', '-4', '-o', 'addr', 'show', 'scope', 'global'], capture_output=True, text=True).stdout.split(); print(ipaddress.ip_interface(a[3]).network.network_address + 1)"
}

# vm stop returns once the guest was asked; a change waits for the machine to be stopped.
stopped() {
  "$CLI" vm stop "$NAME"
  waited=0
  until "$CLI" vm list | grep " $NAME " | grep -q stopped || [ $waited -ge 120 ]; do sleep 1; waited=$((waited + 1)); done
  "$CLI" vm list | grep " $NAME " | grep -q stopped || "$CLI" vm stop --force "$NAME"
}

round() {
  dir=$OUT/$1
  mkdir -p "$dir"
  # The guest's lease can come after its agent answers.
  waited=0
  until gw=$(gateway 2> /dev/null) && [ -n "$gw" ] || [ $waited -ge 60 ]; do sleep 1; waited=$((waited + 1)); done
  echo "$gw" > "$dir/gateway.txt"
  python3 -I "$HERE/listen.py" "$gw" "$dir" 40 > "$dir/listen.out" 2>&1 &
  listening=$!
  waited=0
  until [ -f "$dir/plan.json" ] || [ $waited -ge 100 ]; do sleep 0.1; waited=$((waited + 1)); done
  "$CLI" vm copy "$FRAMES" "$NAME:/tmp/raw-frames.py"
  "$CLI" vm copy "$dir/plan.json" "$NAME:/tmp/plan.json"
  "$CLI" vm exec "$NAME" -- python3 /tmp/raw-frames.py /tmp/plan.json > "$dir/send.out" 2>&1
  if [ -n "${CONNECT:-}" ] && [ "$1" = p1-nat ]; then
    lan=$(sed -n 's/.*"lan": "\([^"]*\)".*/\1/p' "$dir/listen.out" | head -1)
    "$CONNECT" "$gw" $lan > "$dir/connect.out" 2>&1
  fi
  "$CLI" vm exec "$NAME" -- sh -c 'ip -6 addr; ip -6 route; ip -4 addr' > "$dir/guest-ip.txt" 2>&1
  wait $listening
  "$CLI" vm info "$NAME" > "$dir/info.txt" 2>&1
  "$CLI" vm logs "$NAME" --source egress > "$dir/egress.log" 2>&1
  ifconfig > "$dir/ifconfig.txt"
}

# Each step runs from FROM on, through UNTIL when it is set.
go=no
UNTIL=${UNTIL:-}
step() {
  [ "$go" = done ] && return 1
  [ "$go" = yes ] || [ "$1" = "$FROM" ] && go=yes
  [ "$go" = yes ] || return 1
  [ "$1" = "$UNTIL" ] && go=last
  [ "$go" = last ] && go=done
  return 0
}
if step p1-nat; then
  if ! "$CLI" vm list | grep -q " $NAME "; then
    "$CLI" vm create "$NAME" --memory 2G --disk 8G --user osmates
    "$CLI" vm start "$NAME" --wait agent
  fi
  round p1-nat
fi
if step p1-host-only; then
  stopped
  "$CLI" vm set "$NAME" --network host-only:sf12-probe
  "$CLI" vm start "$NAME" --wait agent
  round p1-host-only
fi
if step p2-allowlist; then
  stopped
  "$CLI" vm set "$NAME" --network nat
  "$CLI" vm egress "$NAME" --mode allowlist --allow '[::/0]' --allow 0.0.0.0/0
  "$CLI" vm start "$NAME" --wait agent
  round p2-allowlist
  "$CLI" vm egress "$NAME" --mode blocked
  round p2-blocked
  "$CLI" vm egress "$NAME" --mode open
  round p2-open-live
fi
"$CLI" vm stop --force "$NAME"
"$CLI" vm delete "$NAME"
echo PROBE-END
