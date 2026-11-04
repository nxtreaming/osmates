#!/bin/bash
# SF-05 probe, Linux part: P1 (a), (c), (d), (g) on an Ubuntu 26.04 machine this script makes and deletes, booted by
# the harness on nat, vmnet and relay. PHASES picks boots (default "nat vmnet relay"). Run inside a VM lane hold:
#   EV=<evidence folder> APP=<OSMates.app> bash linux.sh
. "$(dirname "$0")/lib.sh"
PHASES=${PHASES:-nat vmnet relay}
log "== linux part: $PHASES"
t 120 $CLI vm list > $EV/vm-list-start-linux.txt 2>&1 || { log "vm list failed: $(tail -2 $EV/vm-list-start-linux.txt)"; exit 2; }
serve_up
echo 268435456 > $SV/source-bytes

M=sf05-ub-$(date +%H%M)
echo "$M $(date '+%F %T')" >> $EV/created-machines.txt
HPID=
cleanup() {
  [ -n "$HPID" ] && kill -0 $HPID 2>/dev/null && hquit
  t 120 $CLI vm stop $M > /dev/null 2>&1
  t 300 $CLI vm delete $M >> $EV/delete-$M.log 2>&1 && log "deleted $M" || log "delete $M failed: $(tail -1 $EV/delete-$M.log)"
  t 120 $CLI vm list > $EV/vm-list-end-linux.txt 2>&1
}
trap cleanup EXIT

log "creating $M"
t 900 $CLI vm create $M --image ubuntu-26.04 > $EV/create-$M.log 2>&1 || { log "create failed: $(tail -3 $EV/create-$M.log)"; exit 3; }
t 300 $CLI vm start $M --no-window --wait agent > $EV/start-$M.log 2>&1 || { log "start failed: $(tail -3 $EV/start-$M.log)"; exit 3; }
for f in sf05-loop.sh:/usr/local/bin/ sf05-probe.py:/usr/local/bin/ sf05-loop.service:/etc/systemd/system/; do
  t 120 $CLI vm copy $SRC/${f%%:*} $M:${f#*:} >> $EV/setup-$M.log 2>&1 || log "copy $f failed"
done
t 180 $CLI vm exec $M -- sh -c 'chmod 755 /usr/local/bin/sf05-loop.sh /usr/local/bin/sf05-probe.py; systemctl daemon-reload; systemctl enable --now sf05-loop.service; systemctl disable --now systemd-timesyncd.service chrony.service 2>&1; uname -a; head -3 /etc/os-release; python3 --version; ip -o link; ip -4 route; for i in /sys/class/net/e*; do n=$(basename $i); echo $n; ethtool -k $n 2>/dev/null | grep -E "checksumming|segmentation-offload|scatter"; done; systemctl is-active sf05-loop.service' > $EV/guest/setup-$M.txt 2>&1
log "setup: $(tail -1 $EV/guest/setup-$M.txt)"
polled 60
t 300 $CLI vm stop $M > $EV/stop-$M.log 2>&1 || log "stop failed: $(tail -2 $EV/stop-$M.log)"
B=$(bundle_of $M) || { log "no bundle for $M"; exit 3; }
log "bundle $B"
released "$B" || exit 3

info() { # <label>: the guest's link, gateway and gateway MAC; sets GW and IF
  gq $1-info 90 <<'G'
if=$(ip -o -4 route show default | awk '{print $5; exit}'); gw=$(ip -4 route show default | awk '{print $3; exit}')
echo "if=$if gw=$gw"; ip -o -4 addr show $if; ping -c 2 -W 1 $gw > /dev/null; ip neigh show $gw; echo "own $(cat /sys/class/net/$if/address)"
ethtool -k $if | grep -E "checksumming|segmentation-offload"
networkctl status $if --no-pager 2>/dev/null | grep -E "DHCP|Address|Gateway|DNS" | head
G
  GW=$(grep -o 'gw=[0-9.]*' $EV/guest/$1-info.out | head -1 | cut -d= -f2)
  IF=$(grep -o 'if=[a-z0-9]*' $EV/guest/$1-info.out | head -1 | cut -d= -f2)
  log "$1: guest if $IF gateway $GW, neighbor: $(grep -E "^$GW " $EV/guest/$1-info.out)"
  hc gwmac $GW
}

probe_start() { # <label> <seconds>
  gq $1-start 60 <<G
nohup python3 /usr/local/bin/sf05-probe.py $GW $IF $2 $1 > /dev/null 2>&1 &
echo started $1
G
}

probe_collect() { # <id> <label>: the probe's log so far, after 5 s
  gq $1 120 <<G
sleep 5
cat /var/log/sf05-probe-$2.log
echo ---
journalctl -u systemd-networkd -o short-precise --no-pager --since "-6 min" | tail -60
echo ---
ip -o -4 addr show $IF; ip -4 route; date '+guest now %s.%N'
G
}

download() { # <id>
  gq $1 120 <<G
curl -s -o /dev/null -w 'internet %{http_code} %{size_download} B in %{time_total} s\n' --max-time 30 'https://speed.cloudflare.com/__down?bytes=20000000'
echo "from the Mac: \$(timeout 30 bash -c 'exec 3<>/dev/tcp/$GW/47903; cat <&3 | wc -c') B"
G
}

linkcheck() { # <kind>: (d), (c), (g) on the current boot
  k=$1
  # (d) detach and reattach on a running machine
  probe_start d-$k 50
  hc sleep 5; hc detach; hc sleep 10; hc reattach $k
  polled 60
  probe_collect d-$k-collect d-$k
  # (c) save, restore with nil before the resume, the run's kind attached 10 s after it
  probe_start c-$k 60
  hc sleep 5
  hc save $W/c-$k.vzstate
  T=240 hc restore $W/c-$k.vzstate $k nil reattach=10
  polled 90
  probe_collect c-$k-collect c-$k
  # (g) detached save, restored with nil and attached 2 s after the resume; then without the cycle
  probe_start g-$k 150
  hc sleep 5; hc detach; hc sleep 5
  hc save $W/g-$k.vzstate
  T=240 hc restore $W/g-$k.vzstate $k nil reattach=2
  polled 90
  download g-$k-download
  probe_collect g-$k-collect g-$k
  T=240 hc restore $W/g-$k.vzstate $k
  if polled 45; then
    log "g-$k without the cycle: the guest polls"
    download g-$k-nocycle-download
  else
    log "g-$k without the cycle: no poll in 45 s; cycling to collect"
    hc attach $k
    polled 90
  fi
  probe_collect g-$k-nocycle-collect g-$k
}

for phase in $PHASES; do
  case $phase in
  nat)
    hstart nat "$B" nat || { log "nat boot failed"; continue; }
    polled 120
    info nat
    linkcheck nat
    # (a) the file handle on a machine started on NAT, directly and after nil plus 2 s
    hc swap relay; hc sleep 5; hc report; hc att
    hc swap nat; polled 60
    hc attach relay; hc sleep 5; hc report; hc att
    hc attach nat; polled 60
    gq a-nat-after 60 <<G
ip -o -4 addr show $IF; journalctl -u systemd-networkd -o short-precise --no-pager --since "-4 min" | tail -30
G
    hquit ;;
  vmnet)
    hstart vmnet "$B" vmnet || { log "vmnet boot failed"; continue; }
    polled 120
    info vmnet
    linkcheck vmnet
    hquit ;;
  relay)
    hstart relay "$B" relay || { log "relay boot failed"; continue; }
    polled 120
    info relay
    hc report
    hquit ;;
  esac
done
log "== linux part done"
