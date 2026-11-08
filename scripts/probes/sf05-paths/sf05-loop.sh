#!/bin/bash
# Network path probe: polls the Mac at the default gateway for a script, runs it and posts its output back. Only connections the
# guest opens, so the Mac needs no Local Network access. Logs to /var/log/sf05-loop.log.
port=47900
log() { echo "$(date '+%H:%M:%S.%3N') $*" >> /var/log/sf05-loop.log; }
fails=0
while :; do
  gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
  if [ -z "$gw" ]; then sleep 1; continue; fi
  ip4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4; exit}')
  reply=$(timeout 5 bash -c "exec 3<>/dev/tcp/$gw/$port && printf 'poll %s %s\n' \"\$(hostname)\" '$ip4' >&3 && cat <&3" 2>/dev/null)
  if [ -z "$reply" ]; then
    fails=$((fails + 1))
    [ $((fails % 10)) -eq 1 ] && log "no answer from $gw ($ip4), $fails in a row"
    if [ -f /run/sf05-autorenew ] && [ $((fails % 10)) -eq 0 ]; then
      link=$(ip -o -4 route show default | awk '{print $5; exit}')
      log "renewing $link"; networkctl renew "$link" >/dev/null 2>&1
    fi
    sleep 1; continue
  fi
  [ $fails -gt 0 ] && log "answer from $gw ($ip4) after $fails failures"
  fails=0
  id=$(printf '%s\n' "$reply" | head -n1)
  if [ "$id" = none ]; then sleep 1; continue; fi
  printf '%s\n' "$reply" | tail -n +2 > /run/sf05-$id.sh
  log "running $id"
  out=$(timeout 900 bash /run/sf05-$id.sh 2>&1; echo "exit=$?")
  for try in 1 2 3 4 5 6 7 8 9 10; do
    gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
    if printf '%s\n' "$out" | timeout 30 bash -c "exec 3<>/dev/tcp/$gw/$port && { printf 'result %s\n' '$id'; cat; } >&3" 2>/dev/null; then
      log "posted $id to $gw"; break
    fi
    sleep 2
  done
done
