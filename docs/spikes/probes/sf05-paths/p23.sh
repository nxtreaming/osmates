#!/bin/bash
# SF-05 probe P2 and P3, host only, with the owner: the Mac's sockets to a vmnet gateway's port 53 while the owner
# watches for a Local Network alert, the proxy's fidelity, then the divert listener with the firewall and stealth mode
# on, first with the 'allow signed software' switches at their defaults and then off. STEPS picks (default "p2 p3").
# What the owner is asked goes in NEED, and their answers in ANSWER:
#   EV=<evidence folder> APP=<OSMates.app> [NEED=<file>] [ANSWER=<file>] bash p23.sh
. "$(dirname "$0")/lib.sh"
OUT=$EV/p23
mkdir -p $OUT
NEED=${NEED:-$EV/owner-needed.md}
ANSWER=${ANSWER:-$EV/owner-answer.md}
FW=/usr/libexec/ApplicationFirewall/socketfilterfw
STEPS=${STEPS:-p2 p3}

need() { rm -f $NEED; printf '%s\n' "$@" > $NEED; log "owner-needed: $1"; }
fwstate() { $FW --getglobalstate --getstealthmode --getallowsigned 2>&1 | tr '\n' ' '; }
# waitfw <regex> <seconds>: until the firewall's state matches
waitfw() {
  end=$(( $(date +%s) + $2 ))
  while [ $(date +%s) -lt $end ]; do
    fwstate | grep -qE "$1" && { log "firewall now: $(fwstate)"; return 0; }
    sleep 10
  done
  log "firewall not as asked within $2 s: $(fwstate)"
  return 1
}
unified() { # <start> <file>
  /usr/bin/log show --start "$1" --style compact --predicate 'process == "nehelper" OR process == "UserNotificationCenter" OR process == "socketfilterfw" OR subsystem BEGINSWITH "com.apple.ALF" OR subsystem == "com.apple.networkextension" OR process == "sf05"' 2>&1 \
    | grep -i -E "sf05|probe|local ?network|prompt|alert|deny|allow|incoming" > $2
  log "unified log: $(wc -l < $2) lines in $(basename $2)"
}

log "== p23: $STEPS; firewall $(fwstate)"
for step in $STEPS; do
  case $step in
  p2)
    need "SF-05 probe P2, now, about 10 minutes: macOS may ask whether “SF05 Probe” can find devices on your local network. Click Allow." \
      "Then write 'P2 alert: yes' or 'P2 alert: no' in $ANSWER."
    start=$(date '+%Y-%m-%d %H:%M:%S')
    open -n -W --env SF05_ANSWER=$ANSWER --stdout $OUT/dns-check.log --stderr $OUT/dns-check.err "$BIN/SF05 Probe.app" --args dns-check 240
    log "dns-check: $(grep -c 'served' $OUT/dns-check.log) served lines; last round: $(grep 'round' $OUT/dns-check.log | tail -4 | cut -c1-160 | tr '\n' '|')"
    unified "$start" $OUT/unified-p2.txt
    bash -c 'for q in "-t A www.microsoft.com" "-t A www.apple.com" "-t A iana.org +dnssec" "-t DNSKEY iana.org +dnssec" "-t TXT google.com +noedns" "-t TXT google.com +bufsize=512" "-t TXT microsoft.com +bufsize=1232" "-t TXT microsoft.com +tcp" "-t TXT salesforce.com +tcp" "-t TXT spotify.com +tcp" "-t TXT apple.com +tcp"; do echo "== dig $q"; dig $q | grep -E "flags:|MSG SIZE|IN\s+(A|CNAME|RRSIG)"; done' > $OUT/dig-reference.txt 2>&1
    ;;
  p3)
    need "SF-05 probe P3, now, about 15 minutes: turn on System Settings > Network > Firewall, and in Options turn on Enable stealth mode; leave both 'Automatically allow … signed software' on." \
      "If macOS asks whether “SF05 Probe” (or the probe's “serve”) may accept incoming network connections, click Allow, and write 'P3 defaults prompt: yes' or 'no' in $ANSWER."
    if waitfw 'enabled.*stealth mode is on.*built-in signed software ENABLED.*downloaded signed software ENABLED' 3600; then
      start=$(date '+%Y-%m-%d %H:%M:%S')
      $FW --listapps > $OUT/listapps-before.txt 2>&1
      open -n -W --stdout $OUT/divert-defaults.log --stderr $OUT/divert-defaults.err "$BIN/SF05 Probe.app" --args divert-check fw-defaults 30
      log "divert defaults: $(grep 'done:' $OUT/divert-defaults.log)"
      unified "$start" $OUT/unified-p3-defaults.txt
      $FW --listapps > $OUT/listapps-defaults.txt 2>&1
      need "SF-05 probe P3, second part, now: in Firewall > Options turn both 'Automatically allow built-in signed software' and 'Automatically allow downloaded signed software' off." \
        "If macOS asks whether “SF05 Probe B” may accept incoming connections, click Allow, and write 'P3 signed-off prompt: yes' or 'no' in $ANSWER; this file then says when to turn them back on."
      if waitfw 'stealth mode is on.*built-in signed software DISABLED.*downloaded signed software DISABLED' 3600; then
        start=$(date '+%Y-%m-%d %H:%M:%S')
        open -n -W --stdout $OUT/divert-nosigned.log --stderr $OUT/divert-nosigned.err "$BIN/SF05 Probe B.app" --args divert-check fw-signed-off 30
        log "divert signed-off: $(grep 'done:' $OUT/divert-nosigned.log)"
        unified "$start" $OUT/unified-p3-nosigned.txt
        $FW --listapps > $OUT/listapps-nosigned.txt 2>&1
      fi
      need "SF-05 probe P3 is done: turn both 'Automatically allow … signed software' back on. Keep the firewall with stealth mode on (ADR-0078's advice) or turn it off as before; either is fine for the probe." \
        "Nothing else is needed from you for SF-05's probes."
      waitfw 'built-in signed software ENABLED.*downloaded signed software ENABLED' 1800
    fi
    ;;
  esac
done
rm -f $NEED
log "== p23 done; firewall $(fwstate); answers: $(cat $ANSWER 2>/dev/null | tr '\n' ' ')"
