#!/bin/sh
# av1-streams.sh <video-decode> <streams folder>: the AV1 clips, from the probe's own frames. VideoToolbox has no AV1
# encoder, so SVT-AV1's encoder and ffmpeg (to put the stream in an MP4) must be on the PATH.
set -eu
probe=${1:?usage: av1-streams.sh <video-decode> <streams folder>}
streams=${2:?usage: av1-streams.sh <video-decode> <streams folder>}
mkdir -p "$streams"
for row in "1920 1080 4000" "3840 2160 16000"; do
    # shellcheck disable=SC2086
    set -- $row
    "$probe" y4m "$1" "$2" 600 |
        SvtAv1EncApp -i stdin --preset 8 --rc 1 --tbr "$3" --keyint 120 --passes 1 -b "$streams/av1-${2}p.ivf" \
            > "$streams/av1-${2}p.log" 2>&1
    ffmpeg -v error -y -i "$streams/av1-${2}p.ivf" -c copy "$streams/av1-${2}p.mp4"
    rm -f "$streams/av1-${2}p.ivf" "$streams/av1-${2}p.log"
    echo "made av1-${2}p.mp4"
done
