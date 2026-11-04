#!/bin/bash
# Probe for SF-05, macOS guest: polls the Mac at the default gateway for a script, runs it and posts its output back.
port=47900
log() { echo "$(date '+%H:%M:%S') $*" >> /var/log/sf05-loop.log; }
t() { perl -e 'alarm shift; exec @ARGV' "$@"; }
fails=0
while :; do
  gw=$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}')
  if [ -z "$gw" ]; then sleep 1; continue; fi
  ip4=$(ipconfig getifaddr en0 2>/dev/null)
  reply=$(t 5 bash -c "exec 3<>/dev/tcp/$gw/$port && printf 'poll %s %s\n' \"\$(hostname)\" '$ip4' >&3 && cat <&3" 2>/dev/null)
  if [ -z "$reply" ]; then
    fails=$((fails + 1)); [ $((fails % 10)) -eq 1 ] && log "no answer from $gw ($ip4), $fails in a row"
    sleep 1; continue
  fi
  [ $fails -gt 0 ] && log "answer from $gw ($ip4) after $fails failures"
  fails=0
  id=$(printf '%s\n' "$reply" | head -n1)
  if [ "$id" = none ]; then sleep 1; continue; fi
  printf '%s\n' "$reply" | tail -n +2 > /tmp/sf05-$id.sh
  log "running $id"
  out=$(t 900 bash /tmp/sf05-$id.sh 2>&1; echo "exit=$?")
  for try in 1 2 3 4 5 6 7 8 9 10; do
    gw=$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}')
    if printf '%s\n' "$out" | t 30 bash -c "exec 3<>/dev/tcp/$gw/$port && { printf 'result %s\n' '$id'; cat; } >&3" 2>/dev/null; then
      log "posted $id to $gw"; break
    fi
    sleep 2
  done
done
