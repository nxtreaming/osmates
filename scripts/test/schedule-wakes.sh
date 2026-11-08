#!/bin/sh
# Usage: sudo scripts/test/schedule-wakes.sh HH:MM, or scripts/test/schedule-wakes.sh --dry-run HH:MM
# Schedules the night's wakes that scripts/test/sleep-cycles.swift sleeps the Mac between (ADR-0109): only root can schedule
# a wake, and this is the run's only root step. From the next HH:MM: 3 wakes 90 s apart, one 72 minutes after the third
# (a sleep of at least 70 minutes once the third wake's checks are done) and 65 wakes 90 s apart after it; then one
# 80 minutes after the last of those (the next machine's long sleep, which starts once those wakes have passed) and 65
# wakes 90 s apart after it, 135 in all, about 5 h 50 min. A wake left over does nothing to an awake Mac. --dry-run
# schedules nothing and prints the wakes as `pmset -g sched` lists them, for `sleep-cycles.swift --dry-run`.
set -eu

owner=osmates-sleep-check

fail() {
	echo "schedule-wakes.sh: $1" >&2
	exit 64
}

dry=0
if [ "${1:-}" = "--dry-run" ]; then
	dry=1
	shift
fi
[ $# -eq 1 ] || fail "usage: sudo scripts/test/schedule-wakes.sh HH:MM"
echo "$1" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$' || fail "the time is HH:MM, such as 00:30"
[ "$dry" -eq 1 ] || [ "$(id -u)" -eq 0 ] || fail "run it with sudo: only root schedules wakes"

now=$(date +%s)
start=$(date -j -f "%H:%M:%S" "$1:00" +%s)
if [ "$start" -le "$now" ]; then
	start=$((start + 86400))
fi

offsets="0 90 180"
long=$((180 + 72 * 60))
offsets="$offsets $long"
i=1
while [ $i -le 65 ]; do
	offsets="$offsets $((long + 90 * i))"
	i=$((i + 1))
done
second=$((long + 90 * 65 + 80 * 60))
offsets="$offsets $second"
i=1
while [ $i -le 65 ]; do
	offsets="$offsets $((second + 90 * i))"
	i=$((i + 1))
done

count=0
for offset in $offsets; do
	slot=$((start + offset))
	if [ "$dry" -eq 1 ]; then
		echo " [$count]  wake at $(date -j -r "$slot" "+%m/%d/%Y %H:%M:%S") by '$owner'"
	else
		pmset schedule wake "$(date -j -r "$slot" "+%m/%d/%y %H:%M:%S")" "$owner"
	fi
	count=$((count + 1))
done
[ "$dry" -eq 0 ] || exit 0

echo "Scheduled $count wakes from $(date -j -r "$start" "+%Y-%m-%d %H:%M:%S") to $(date -j -r "$((start + second + 90 * 65))" "+%H:%M:%S"):"
echo "  calibration $(date -j -r "$start" +%H:%M:%S), $(date -j -r "$((start + 90))" +%H:%M:%S), $(date -j -r "$((start + 180))" +%H:%M:%S)"
echo "  first long sleep ends $(date -j -r "$((start + long))" +%H:%M:%S), then 65 wakes 90 s apart"
echo "  second long sleep ends $(date -j -r "$((start + second))" +%H:%M:%S), then 65 wakes 90 s apart"
echo "pmset -g sched lists $(pmset -g sched | grep -c "$owner") wakes of $owner."
