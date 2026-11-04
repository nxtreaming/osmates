#!/bin/bash
# SF-05 probe, macOS part: P1 (e) on a clone of the macOS base BASE, which this script makes and deletes, booted by
# the harness on the relay at MTU 1500: DHCP, ifconfig -v en0, 4 GiB each way, save and restore with the link cycle.
# Run inside a VM lane hold:
#   EV=<evidence folder> APP=<OSMates.app> BASE=<macOS base> bash mac.sh
. "$(dirname "$0")/lib.sh"
: "${BASE:?BASE names the macOS base to clone}"
log "== macOS part from $BASE"
t 120 $CLI vm list > $EV/vm-list-start-mac.txt 2>&1 || { log "vm list failed"; exit 2; }
grep -q "$BASE" $EV/vm-list-start-mac.txt || { log "no $BASE in the library"; exit 2; }
serve_up
M=sf05-mac-$(date +%H%M)
echo "$M $(date '+%F %T')" >> $EV/created-machines.txt
HPID=
cleanup() {
  [ -n "$HPID" ] && kill -0 $HPID 2>/dev/null && hquit
  t 180 $CLI vm stop $M > /dev/null 2>&1
  t 300 $CLI vm delete $M >> $EV/delete-$M.log 2>&1 && log "deleted $M" || log "delete $M failed: $(tail -1 $EV/delete-$M.log)"
  t 120 $CLI vm list > $EV/vm-list-end-mac.txt 2>&1
}
trap cleanup EXIT

log "cloning $BASE as $M"
t 300 $CLI vm clone $BASE $M > $EV/clone-$M.log 2>&1 || { log "clone failed: $(tail -3 $EV/clone-$M.log)"; exit 3; }
t 600 $CLI vm start $M --no-window --wait agent > $EV/start-$M.log 2>&1 || { log "start failed: $(tail -3 $EV/start-$M.log)"; exit 3; }
t 60 $CLI vm exec $M -- mkdir -p /usr/local/bin >> $EV/setup-$M.log 2>&1
t 120 $CLI vm copy $SRC/sf05-loop-mac.sh $M:/usr/local/bin/sf05-loop.sh >> $EV/setup-$M.log 2>&1 || log "copy loop failed"
t 120 $CLI vm copy $SRC/com.osmates.sf05-loop.plist $M:/Library/LaunchDaemons/com.osmates.sf05-loop.plist >> $EV/setup-$M.log 2>&1 || log "copy plist failed"
t 180 $CLI vm exec $M -- sh -c 'chmod 755 /usr/local/bin/sf05-loop.sh; chown root:wheel /Library/LaunchDaemons/com.osmates.sf05-loop.plist; chmod 644 /Library/LaunchDaemons/com.osmates.sf05-loop.plist; launchctl bootstrap system /Library/LaunchDaemons/com.osmates.sf05-loop.plist; sleep 5; sw_vers; ifconfig -v en0; tail -3 /var/log/sf05-loop.log' > $EV/guest/setup-$M.txt 2>&1
log "setup: $(tail -1 $EV/guest/setup-$M.txt)"
polled 60
t 300 $CLI vm stop $M > $EV/stop-$M.log 2>&1 || log "stop failed: $(tail -2 $EV/stop-$M.log)"
B=$(bundle_of $M) || { log "no bundle for $M"; exit 3; }
log "bundle $B"
released "$B" || exit 3

macinfo() { # <id>
  gq $1 120 <<'G'
gw=$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}')
echo "gw=$gw"
ipconfig getifaddr en0; ipconfig getpacket en0
ifconfig -v en0
ping -c 2 -t 2 $gw > /dev/null; arp -an | grep "($gw)"
netstat -rn -f inet | head -8
G
  GW=$(grep -o 'gw=[0-9.]*' $EV/guest/$1.out | head -1 | cut -d= -f2)
  log "$1: gateway $GW; $(grep "($GW)" $EV/guest/$1.out | head -1)"
}

throughput() { # <id> <MiB>
  gq $1 900 <<G
exec 3<>/dev/tcp/$GW/47902; dd if=/dev/zero bs=1m count=$2 >&3 2>/tmp/sf05-up; exec 3>&-; cat /tmp/sf05-up
exec 4<>/dev/tcp/$GW/47903; dd bs=1m of=/dev/null <&4 2>/tmp/sf05-down; exec 4<&-; cat /tmp/sf05-down
G
  grep -E 'SINK|SOURCE' $EV/serve.log | tail -2 | tee -a $EV/lane.log
}

SF05_MEMORY_GIB=4 hstart e-mac "$B" relay 1500 || exit 4
polled 240
macinfo e-mac-info
hc gwmac $GW
hc validate
echo 4294967296 > $SV/source-bytes
hc report
throughput e-mac-4g 4096
hc report
hc save $W/e-mac.vzstate
echo 1073741824 > $SV/source-bytes
T=300 hc restore $W/e-mac.vzstate relay newnet cycle=0
polled 120
macinfo e-mac-after
throughput e-mac-after-1g 1024
hc report
gq e-mac-log 60 <<'G'
log show --last 10m --style compact --predicate 'process == "configd" AND (eventMessage CONTAINS "en0" OR eventMessage CONTAINS "DHCP")' 2>/dev/null | tail -60
tail -20 /var/log/sf05-loop.log
G
hquit
log "== macOS part done"
