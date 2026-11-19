#!/bin/sh
# software-decode.sh <streams folder>: ffmpeg's software decoders on each clip, on the Mac or in a Linux guest.
# Each row is ffmpeg's -benchmark line: as fast as it goes with 4 threads and with 1, three runs each, then once at
# the clip's rate (-re) with 4 threads. dav1d decodes AV1.
set -u
streams=${1:?usage: software-decode.sh <streams folder>}
ffmpeg=${FFMPEG:-ffmpeg}
echo "host: $(uname -srm), $(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu) processors"
"$ffmpeg" -hide_banner -version | head -1
if ! "$ffmpeg" -hide_banner -decoders 2>/dev/null | grep -q libdav1d; then
    echo "no libdav1d: the AV1 rows fail"
fi
for clip in h264-1080p hevc-1080p av1-1080p h264-2160p hevc-2160p av1-2160p; do
    file=$streams/$clip.mp4
    [ -f "$file" ] || { echo "$clip: missing"; continue; }
    case $clip in av1*) decoder="-c:v libdav1d" ;; *) decoder="" ;; esac
    for threads in 4 1; do
        for run in 1 2 3; do
            # shellcheck disable=SC2086
            out=$("$ffmpeg" -hide_banner -nostdin -benchmark -threads "$threads" $decoder -i "$file" -an -f null - 2>&1)
            echo "$clip threads=$threads run=$run frames=$(echo "$out" | grep -o 'frame= *[0-9]*' | tail -1 | tr -d ' ' | cut -d= -f2) $(echo "$out" | grep '^bench: utime')"
        done
    done
    # shellcheck disable=SC2086
    out=$("$ffmpeg" -hide_banner -nostdin -benchmark -re -threads 4 $decoder -i "$file" -an -f null - 2>&1)
    echo "$clip threads=4 paced frames=$(echo "$out" | grep -o 'frame= *[0-9]*' | tail -1 | tr -d ' ' | cut -d= -f2) $(echo "$out" | grep '^bench: utime')"
done
echo "software-decode: done"
