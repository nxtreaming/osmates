#!/bin/bash
# The network matrix of ADR-0078, run by a person on their Mac with no other machine running. Each row puts the Mac in
# a state, runs IntegrationTests/NetworkStart with OSMATES_NETWORK_CONDITION set to the row, and records what the
# suite printed, the Mac's routes and, in the vpn row, whether the Mac reached the internet meanwhile in
# .build/network-matrix/<date>.md. The trap puts the Mac back however it ends, except macOS's network sharing
# service: once it stops answering, `sudo pfctl -E` brings it back until a restart, yet pf held on would hide the bug
# in later rows. So after each row the probe asks it for a network, and the matrix stops and asks for a restart when
# it does not answer.
#
# Rows: stealth-on, stealth-off (the firewall's stealth mode), sharing-hung (InternetSharing stopped with SIGSTOP),
# sharing-killed (killed as a start begins; launchd starts it again), vpn (a full-tunnel VPN the person already uses,
# which they turn on and off). stealth-off-after-restart is run alone, right after a restart with stealth mode off. In
# sharing-hung the script asks the person to press Start Without Network in the library, and resumes the service when
# the suite asks. No row sets the Mac's routes or name servers, or tunnels it to a machine on the same Mac: such a row
# left the Mac without name service on 2026-12-09 (ADR-0078).
#
# Root, through sudo, which asks once and is kept alive, is used for socketfilterfw, kill and killall only; make runs
# as the person.
#
# Usage: scripts/test/network-matrix.sh [--probe] [--row <row>] [--windows <machine>]
#   --probe     the day-0 rows with scripts/probes/network-start instead of the suite: stealth-on, stealth-off,
#               sharing-hung, sharing-killed
#   --row       one row only
#   --windows   a Windows machine on the engine, such as a clone of the Windows suite's base, checked beside Linux
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
out="$repo/.build/network-matrix"
mkdir -p "$out"
report="$out/$(date +%Y-%m-%dT%H%M%S).md"
marker="$out/marker"
firewall=/usr/libexec/ApplicationFirewall/socketfilterfw
cli="$repo/.build/xcode/Build/Products/Debug/OSMates.app/Contents/Helpers/osmates"
guest="$repo/.cache/guest-images/test-guest"
probe="$repo/.build/network-start-probe"
tunnel=""
stuck=""

mode=suite
only=""
windows=""
while [ $# -gt 0 ]; do
    case "$1" in
    --probe) mode=probe ;;
    --row) only=$2; shift ;;
    --windows) windows=$2; shift ;;
    *) echo "usage: $0 [--probe] [--row <row>] [--windows <machine>]" >&2; exit 2 ;;
    esac
    shift
done

if [ "$mode" = probe ]; then
    rows="stealth-on stealth-off sharing-hung sharing-killed"
else
    rows="stealth-on stealth-off sharing-hung sharing-killed vpn"
fi
[ -n "$only" ] && rows=$only

say() { printf '%s\n' "$*" | tee -a "$report"; }

# What the firewall was, as socketfilterfw printed it, so that the trap puts it back.
global_was=$("$firewall" --getglobalstate | grep -q "enabled" && echo on || echo off)
stealth_was=$("$firewall" --getstealthmode | grep -qi "is on" && echo on || echo off)

echo "The matrix asks for your password once, for socketfilterfw, kill and killall."
sudo -v
( while sleep 50; do sudo -n -v || exit; done ) &
keeper=$!
holder=""
watcher=""
sampler=""

# Once, at the exit; an interrupt ends the script first, while sudo is still kept alive.
restore() {
    set +e
    local failed=()
    [ -n "$watcher" ] && kill "$watcher" 2>/dev/null
    [ -n "$sampler" ] && kill "$sampler" 2>/dev/null
    for pid in $(pgrep -x InternetSharing); do
        sudo -n kill -CONT "$pid" || failed+=("InternetSharing ($pid) resumed")
    done
    [ -n "$holder" ] && kill "$holder" 2>/dev/null
    sudo -n "$firewall" --setglobalstate "$global_was" > /dev/null || failed+=("the firewall $global_was")
    sudo -n "$firewall" --setstealthmode "$stealth_was" > /dev/null || failed+=("stealth mode $stealth_was")
    rm -f "$marker" "$marker".*
    [ -z "$stuck" ] && ! sharing_answers && stuck=1
    kill "$keeper" 2>/dev/null
    if [ ${#failed[@]} -gt 0 ]; then
        echo "Not put back: ${failed[*]}. Set them by hand in System Settings > Network > Firewall, or restart the Mac."
    else
        echo "The firewall is back as it was: on $global_was, stealth mode $stealth_was; InternetSharing is not stopped."
    fi
    if [ -n "$stuck" ]; then
        echo "macOS's network sharing service does not answer: restart the Mac before any machine starts."
    fi
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Whether macOS's network sharing service makes a shared network within 10 seconds (the probe's --check).
sharing_answers() {
    [ -x "$probe" ] || return 0
    "$probe" --check >> "$report" 2>&1
}

routes() {
    {
        echo '```'
        netstat -rn -f inet
        route -n get default 2>&1
        scutil --nwi
        echo '```'
    } >> "$report"
}

# Whether the Mac itself reaches the internet while a row runs, every 30 s: the interface of its route toward a
# documentation address (RFC 5737), and Apple's captive-portal check over HTTP within 5 s.
watch_mac() {
    : > "$out/$1-mac.log"
    (
        while :; do
            interface=$(route -n get 192.0.2.1 2> /dev/null | awk '/interface:/ { print $2 }' || true)
            code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://captive.apple.com/hotspot-detect.html || true)
            echo "$(date +%T) route ${interface:-none}, http ${code:-000}" >> "$out/$1-mac.log"
            sleep 30
        done
    ) &
    sampler=$!
}

end_watch_mac() {
    [ -n "$sampler" ] && kill "$sampler" 2>/dev/null
    sampler=""
    local total reached
    total=$(wc -l < "$out/$1-mac.log" | tr -d ' ')
    reached=$(grep -c 'http 200$' "$out/$1-mac.log" || true)
    say "The Mac reached the internet in $reached of $total checks during $1 ($out/$1-mac.log)."
}

stealth() {
    if [ "$1" = on ]; then
        sudo -n "$firewall" --setglobalstate on > /dev/null
        sudo -n "$firewall" --setstealthmode on > /dev/null
    else
        sudo -n "$firewall" --setglobalstate "$global_was" > /dev/null
        sudo -n "$firewall" --setstealthmode off > /dev/null
    fi
    "$firewall" --getglobalstate --getstealthmode | tee -a "$report"
}

# A shared network of a process of its own keeps InternetSharing running, so that there is a service to stop.
hold_sharing() {
    "$probe" --hold > "$out/hold.log" 2>&1 &
    holder=$!
    for _ in $(seq 1 20); do
        pgrep -x InternetSharing > /dev/null && return 0
        sleep 0.5
    done
    say "InternetSharing did not start for the hold; the row is not run."
    return 1
}

# Stops (STOP) or kills (KILL) InternetSharing once the suite touches the marker, as its start begins. A stopped one
# goes on once the suite touches <marker>.resume. When the suite touches <marker>.library with a machine's name, the
# person presses Start Without Network for it, and the suite hears <marker>.pressed or <marker>.skipped.
on_marker() {
    rm -f "$marker" "$marker".*
    (
        while [ ! -e "$marker" ]; do sleep 0.1; done
        if [ "$1" = STOP ]; then
            for pid in $(pgrep -x InternetSharing); do sudo -n kill -STOP "$pid"; done
        else
            sudo -n killall -9 InternetSharing
        fi
        echo "InternetSharing: $1 at $(date +%T)" >> "$report"
        [ "$1" = STOP ] || exit 0
        while [ ! -e "$marker.resume" ]; do
            if [ -e "$marker.library" ] && [ ! -e "$marker.pressed" ] && [ ! -e "$marker.skipped" ]; then
                read -r -p "Press Start Without Network beside $(cat "$marker.library") in the library, then Return; or type skip: " \
                    answer < /dev/tty
                if [ "$answer" = skip ]; then touch "$marker.skipped"; else touch "$marker.pressed"; fi
                echo "Start Without Network: ${answer:-pressed} at $(date +%T)" >> "$report"
            fi
            sleep 0.1
        done
        for pid in $(pgrep -x InternetSharing); do sudo -n kill -CONT "$pid"; done
        echo "InternetSharing: CONT at $(date +%T)" >> "$report"
    ) &
    watcher=$!
}

end_marker() {
    [ -n "$watcher" ] && kill "$watcher" 2>/dev/null
    watcher=""
    for pid in $(pgrep -x InternetSharing); do sudo -n kill -CONT "$pid"; done
    [ -n "$holder" ] && kill "$holder" 2>/dev/null
    holder=""
}

build_probe() {
    [ -x "$probe" ] && [ "$probe" -nt "$repo/scripts/probes/network-start/vz-network-start.swift" ] && return 0
    swiftc -O -o "$probe" "$repo/scripts/probes/network-start/vz-network-start.swift"
    codesign --force --sign - --entitlements "$repo/scripts/probes/network-start/ent.plist" "$probe"
}

suite() {
    local row=$1
    say "### $row ($(date +%T))"
    make -C "$repo" integration INTEGRATION_FILTER=IntegrationTests/NetworkStart OSMATES_NETWORK_CONDITION="$row" \
        OSMATES_NETWORK_MARKER="$marker" OSMATES_NETWORK_MATRIX_WINDOWS="$windows" OSMATES_NETWORK_TUNNEL="$tunnel" \
        2>&1 | tee "$out/$row.log" > /dev/null || true
    {
        echo '```'
        grep -E "started in|ended|Network:|Clock:|readiness|through |agent of|connected .* after|timed |run's warning|vm_run's network|Test .*(passed|failed)" \
            "$out/$row.log" || true
        echo '```'
    } >> "$report"
}

probe_row() {
    local row=$1
    say "### $row, probe ($(date +%T))"
    "$probe" "$guest" "$out/probe" "$row" 2>&1 | tee -a "$report"
}

say "# Network matrix, $(date)"
say ""
say "$(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(sysctl -n hw.model)."
say "The firewall before: global $global_was, stealth mode $stealth_was."
[ "$mode" = probe ] || [ -x "$cli" ] || make -C "$repo" build
build_probe
# stealth-off-after-restart is about the first network after the restart, which the check would take.
if [ "$rows" != stealth-off-after-restart ] && ! sharing_answers; then
    stuck=1
    say "macOS's network sharing service does not answer before the first row: restart the Mac, then run the matrix."
    exit 1
fi

for row in $rows; do
    case "$row" in
    stealth-on | stealth-off)
        stealth "${row#stealth-}"
        if [ "$mode" = probe ]; then probe_row "$row"; else suite "$row"; fi
        stealth off > /dev/null
        ;;
    stealth-off-after-restart)
        "$firewall" --getglobalstate --getstealthmode | tee -a "$report"
        suite "$row"
        ;;
    sharing-hung)
        hold_sharing || continue
        if [ "$mode" = probe ]; then
            for pid in $(pgrep -x InternetSharing); do sudo -n kill -STOP "$pid"; done
            probe_row "$row"
        else
            on_marker STOP
            suite "$row"
        fi
        end_marker
        ;;
    sharing-killed)
        if [ "$mode" = probe ]; then
            ( sleep 0.5; sudo -n killall -9 InternetSharing ) &
            probe_row "$row"
        else
            on_marker KILL
            suite "$row"
            end_marker
        fi
        ;;
    vpn)
        read -r -p "Turn on a full-tunnel VPN you already use and press Return, or type skip: " answer
        if [ "$answer" = skip ]; then
            say "### vpn: not run"
            continue
        fi
        tunnel=$(route -n get default 2> /dev/null | awk '/interface:/ { print $2 }')
        say "The Mac reaches the internet through ${tunnel:-no interface}."
        routes
        watch_mac "$row"
        suite "$row"
        end_watch_mac "$row"
        tunnel=""
        read -r -p "Turn the VPN off again and press Return. " _
        ;;
    *)
        say "### $row: not a row"
        ;;
    esac
    if ! sharing_answers; then
        stuck=1
        say "After $row, macOS's network sharing service does not answer; the rows after it are not run. Restart the Mac before any machine starts."
        break
    fi
done

say ""
say "Written to $report."
