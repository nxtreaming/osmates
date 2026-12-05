#!/bin/sh
# Shared-folder probe: Virtualization.framework's shares as a guest sees them (ADR-0082 point 1).
# Usage: probe.sh <machine> <work folder>
set -u
machine=$1
work=$2
osmates=${OSMATES:-osmates}
mkdir -p "$work/probe-a" "$work/probe-b"
system=$($osmates vm info "$machine" --json \
  | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["configuration"]["operatingSystem"])')
case "$($osmates vm exec "$machine" -- uname -s 2>/dev/null)" in
  Darwin) root=/Volumes/osmates ;;
  *) root=/mnt/osmates ;;
esac
say() { printf '%s\n' "$*"; }
guest() { $osmates vm exec "$machine" -- sh -c "$1"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
since() { echo "$(now) - $1" | bc; }
# A save by rename, as NSDocument apps and editors that write safely do: the name gets a new file on the Mac, which a
# guest may read as the old one until its entry times out. How long until the guest reads the new content.
save_by_rename() {
  printf '%s\n' "$1" > "$work/probe-a/.file.txt.tmp"
  mv "$work/probe-a/.file.txt.tmp" "$work/probe-a/file.txt"
  start=$(now)
  until guest "grep -q '$1' $root/probe-a/file.txt" >/dev/null 2>&1 || [ "$(echo "$(now) - $start > 60" | bc)" = 1 ]; do
    sleep 0.2
  done
  say "a save by rename, $2: the guest reads it after $(since "$start") s (60 at most)"
}

say "machine $machine ($system), shares at $root"
if [ "$root" = /mnt/osmates ]; then
  say "virtiofs module: $(guest 'modinfo -n virtiofs 2>/dev/null || grep -c virtiofs /proc/filesystems')"
fi

# Set while the machine runs, without events, so that only the share device shows the change.
printf 'one\n' > "$work/probe-a/file.txt"
$osmates vm set "$machine" --share "probe-a=$work/probe-a" --no-events >/dev/null
start=$(now)
until guest "ls $root/probe-a/file.txt" >/dev/null 2>&1; do sleep 0.2; done
say "a share set at runtime shows after $(echo "$(now) - $start" | bc) s"

# A shell whose folder is on this mount lists the root again once another share is set: the old mount sees the new
# set without a remount when it lists probe-b, and the agent then counts probe-b mounted (0 below).
$osmates vm exec --detach "$machine" -- sh -c "cd $root && for i in \$(seq 1 60); do ls > /tmp/probe-ls; sleep 0.5; done" >/dev/null
sleep 2
$osmates vm set "$machine" --share "probe-b=$work/probe-b" --no-events >/dev/null
sleep 5
say "a mount made before the change lists the new share: $(guest 'grep -c probe-b /tmp/probe-ls')"
say "vm info names probe-b not mounted: $($osmates vm info "$machine" | grep -c 'has not mounted[^(]*probe-b')"

# Stale content after the Mac rewrites a file: same size, bigger, cut, read at 0, 1, 5 and 30 s.
for content in 'two' 'three, and longer' 'x'; do
  printf '%s\n' "$content" > "$work/probe-a/file.txt"
  for delay in 0 1 5 30; do
    sleep "$delay"
    say "after '$content', at +$delay s the guest reads: $(guest "cat $root/probe-a/file.txt")"
  done
done

# The Mac's time read afresh in the guest at once.
printf 'time\n' > "$work/probe-a/file.txt"
mac=$(stat -f %m "$work/probe-a/file.txt")
if [ "$root" = /mnt/osmates ]; then
  read_time=$(guest "python3 -c \"import os; print(int(os.stat('$root/probe-a/file.txt').st_mtime))\"")
else
  read_time=$(guest "stat -f %m $root/probe-a/file.txt")
fi
say "the Mac's time $mac, the guest's at once $read_time"
save_by_rename 'renamed, no events' 'without events'

# The same edits with the replay on: the agent's mount again and its replay.
$osmates vm set "$machine" --share "probe-a=$work/probe-a" >/dev/null
sleep 3
printf 'replayed\n' > "$work/probe-a/file.txt"
sleep 1
say "with replay, at +1 s the guest reads: $(guest "cat $root/probe-a/file.txt")"
save_by_rename 'renamed, with events' 'with the replay'

# A remount while a shell's folder is on the mount: Linux would give a new mount the old one's superblock, so the agent
# refuses it while the mount is in use, as macOS does.
$osmates vm exec --detach "$machine" -- sh -c "cd $root/probe-a && sleep 20" >/dev/null
sleep 2
if $osmates vm remount-shares "$machine" >/dev/null 2>"$work/probe-remount.txt"; then
  say "a remount while a shell's folder is on the mount: done"
else
  say "a remount while a shell's folder is on the mount: refused, $(tr '\n' ' ' < "$work/probe-remount.txt")"
fi
sleep 20
$osmates vm remount-shares "$machine"

# A memory snapshot while a file on the share is open for writing, restored with another share set before the
# resume; the program writes on through the file it held.
$osmates vm exec --detach "$machine" -- sh -c "exec 3>>$root/probe-a/held.txt; while :; do echo tick >&3; sleep 1; done" >/dev/null
sleep 3
if $osmates snapshot create "$machine" --memory --name probe-held; then
  say "a memory snapshot with shares in use: saved"
  $osmates vm set "$machine" --unshare probe-b >/dev/null
  before=$(wc -c < "$work/probe-a/held.txt")
  if $osmates snapshot revert "$machine" probe-held; then
    sleep 10
    after=$(wc -c < "$work/probe-a/held.txt")
    say "restored with another set of shares: the held file grew from $before to $after bytes"
    say "the guest lists: $(guest "ls $root")"
  else
    say "the restore with shares in use failed"
  fi
  $osmates snapshot delete "$machine" probe-held >/dev/null 2>&1
else
  say "a memory snapshot with shares in use: refused"
fi

# The save of a machine whose device serves nothing.
$osmates vm set "$machine" --unshare probe-a --unshare probe-b >/dev/null 2>&1
if $osmates snapshot create "$machine" --memory --name probe-empty >/dev/null; then
  say "a memory snapshot with the empty share device: saved"
  $osmates snapshot delete "$machine" probe-empty >/dev/null 2>&1
else
  say "a memory snapshot with the empty share device: refused"
fi

# A share set while the machine is stopped, there when the guest boots and the agent mounts it.
mkdir -p "$work/probe-boot"
printf 'boot\n' > "$work/probe-boot/file.txt"
$osmates vm stop "$machine" >/dev/null
until $osmates vm info "$machine" | head -1 | grep -q ' is stopped'; do sleep 1; done
$osmates vm set "$machine" --share "probe-boot=$work/probe-boot" >/dev/null
start=$(now)
$osmates vm start "$machine" --wait agent >/dev/null
agent=$(now)
until guest "cat $root/probe-boot/file.txt" >/dev/null 2>&1 || [ "$(echo "$(now) - $agent > 120" | bc)" = 1 ]; do
  sleep 0.5
done
if guest "cat $root/probe-boot/file.txt" >/dev/null 2>&1; then
  say "a share set before the start shows $(since "$agent") s after the agent answered, $(since "$start") s after the start"
else
  say "a share set before the start did not show within 120 s of the agent"
fi
$osmates vm set "$machine" --unshare probe-boot >/dev/null
rm -rf "$work/probe-a" "$work/probe-b" "$work/probe-boot" "$work/probe-remount.txt"
