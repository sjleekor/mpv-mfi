#!/bin/zsh
# Cuts a ground-truth clip pair for real-video evaluation out of a native
# 59.94 fps source.
#
#   tools/mkclip.sh <name> <start-seconds> [4k]
#
# Writes 240 frames (4 s) starting at <start-seconds>:
#   <name>.gt60.mkv   59.94 fps ground truth
#   <name>.src30.mkv  every other frame of it at 29.97 fps (the input)
# so input frame k is ground-truth frame 2k, and a 29.97 -> 59.94 conversion
# passes even output frames through and interpolates the odd ones (t = 0.5).
# Without "4k" the frames are reduced to 1920x1080 (2x2 average of a 4K
# source); with it they keep the source size and the name gets a "4k" suffix.
# Lossless x264, yuv420p, BT.709, like tools/eval.sh.
#
# The start must leave all 240 frames inside one shot, and the source must be
# real 60 fps (no repeated frames).
#
# Environment:
#   SRC  source video. Default: test_data/costa_rica_4k60.webm
#        (https://www.youtube.com/watch?v=LXb3EKWsInQ, format 315)
#   OUT  output directory. Default: test_data/clips
#
# The clips in test_data/clips were cut from the default source at:
#   beach 48.0   snake 93.5   palms 184.3   sloth 193.0   stairs 163.0   waterfall 283.0
set -eu

name=${1:?usage: mkclip.sh <name> <start-seconds> [4k]}
t=${2:?usage: mkclip.sh <name> <start-seconds> [4k]}
big=${3:-}
ROOT=${0:A:h:h}
src=${SRC:-$ROOT/test_data/costa_rica_4k60.webm}
out=${OUT:-$ROOT/test_data/clips}
mkdir -p "$out"

if [[ -n $big ]]; then
  name=${name}4k
  sc="null"
else
  sc="scale=1920:1080:flags=area"
fi
enc=(-c:v libx264 -qp 0 -preset ultrafast -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv)
# Timestamps are rebuilt from the frame count: the WebM source rounds them to
# milliseconds, and a rate filter could drop or repeat a frame on that jitter.
ffmpeg -v error -y -ss $t -i "$src" -an -filter_complex \
  "[0:v]trim=end_frame=240,$sc,format=yuv420p,split[a][b];[a]settb=1/60000,setpts=N*1001[gt];[b]select='not(mod(n\,2))',settb=1/30000,setpts=N*1001[in]" \
  -map "[gt]" -r 60000/1001 $enc "$out/$name.gt60.mkv" \
  -map "[in]" -r 30000/1001 $enc "$out/$name.src30.mkv"
