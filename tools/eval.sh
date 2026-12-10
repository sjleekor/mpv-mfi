#!/bin/zsh
# Quality check against ground truth.
#
# Each scene is rendered twice from the same timeline: at 24 fps (the input)
# and at 60 fps (the ground truth). Every method converts the input to 60 fps
# and is scored by mean per-frame PSNR against the ground truth over output
# frames 10-470 (the first frames of mpv's encode mode are not reliable).
# Every fifth output frame coincides with an input frame and is left out of
# the score, so the numbers describe interpolated frames only.
#
# Speeds are multiples of 240 px/s. Objects then move by an even number of
# pixels between any input frame and any output frame, so they sit on whole
# pixels (ffmpeg's crop/overlay round positions; other speeds make the ground
# truth itself jitter by up to half a pixel) and on the same 4:2:0 chroma grid
# (odd shifts cost every method about 4 dB of chroma error).
#
# The image is a deep zoom into the Mandelbrot set: fine texture along a band
# across the middle, smooth gradients elsewhere.
#
#   scene pan   still image panned diagonally at (240, -240) px/s
#   scene occl  the image panned at (240, 0) px/s through the textured band,
#               plus a 480x360 negated patch of it moving at (-240, 0) px/s,
#               which covers and uncovers 20 px of background per input frame
#   scene fast  2 s horizontal pan at 1440 px/s (60 px per input frame)
#   scene zoom  4 s zoom into the image centre, 10 %/s (up to about 5 px per
#               input frame at the edges)
#   scene rot   4 s rotation about the centre, 0.15 rad/s (about 6 px per
#               input frame at the corners)
#               Both resample the image, so they use a blurred copy and
#               render at twice the size: the raw fractal has detail finer
#               than a pixel, and resampling it aliases differently at every
#               angle or scale, which no motion can predict.
#   scene pan4k, occl4k  the same idea at 3840x2160 for 2 s (lossless 4K is
#               large), cut from the same image: pan at (480, 240) px/s; the
#               background moves at (480, 0) px/s and a 960x720 patch at
#               (-480, 0) px/s
#   Cases the scenes above lack, 4 s each:
#   scene letterbox  the pan inside a 1920x800 picture with black bars
#   scene logo  the occl background under a static subtitle-like strip and a
#               half-transparent logo, which must stay still while the
#               background moves
#   scene fade  the pan fading to black from 0.5 s to 3.5 s
#   scene cut   the pan, cut at 2.0208 s (mid-pair, between input frames 48
#               and 49) to another part of the image moving the other way.
#               The ground truth switches between output frames 50 and 51,
#               exactly where repeating the nearer input frame switches, so
#               the scene-cut detector scores best; morphing across the cut
#               scores worst.
#   scene real  real footage: REAL=<file> (REAL_START, default 10 s), 4 s,
#               scaled to 1920x1080. A 120 fps file gives 24 fps input
#               (every 5th frame) and 60 fps ground truth (every 2nd); other
#               files of 24 fps or more give half their rate as input and
#               themselves as ground truth (24 -> 12 -> 24 doubles the motion
#               per input frame, so it is harder than real use).
#               It warns when many consecutive frames are identical (30 fps
#               doubled or 24 fps pulldown, common in 60 fps uploads).
#   Clips: any scene name with <name>.src30.mkv and <name>.gt60.mkv in CLIPS
#               (default test_data/clips, not in git). Real footage cut ahead
#               of time: 29.97 fps input whose k-th frame is the 2k-th frame
#               of the 59.94 fps ground truth. Output 59.94 fps; every second
#               output frame is an input frame and is left out of the score.
#               4K clips need MFI_MAX_PIXELS (set here) and take longer.
#
# Regression check: each mfi result is compared with tools/eval_baseline.txt
# ("scene method mean-dB"); one more than EVAL_TOL dB (default 0.3) below its
# baseline prints FAIL, and the script exits 1 at the end. EVAL_BASELINE=update
# writes the results into the file instead. Scenes "real" and anything not in
# the file are reported without a check.
#
#   tools/eval.sh <work-dir>
#   SCENES="occl" METHODS="mfi_vt mfi_flow" tools/eval.sh <work-dir>
#
# Methods: repeat blend ffmpeg_mci mvtools mfi_vt mfi_vt_q mfi_flow mfi_flow_q mfi_bm
# (all by default)
# Extra environment (e.g. MFI_OCC=2) is passed through to the mfi methods.
#
# Needs: ffmpeg, mpv with VapourSynth, build/libmfi.dylib. mvtools needs the
# mvtools VapourSynth plugin.
set -eu

W=${1:?usage: eval.sh <work-dir>}
ROOT=${0:A:h:h}
SCENES=(${=SCENES:-pan occl})
METHODS=(${=METHODS:-repeat blend ffmpeg_mci mvtools mfi_vt mfi_vt_q mfi_flow mfi_flow_q mfi_bm})
BASELINE="$ROOT/tools/eval_baseline.txt"
CLIPS=${CLIPS:-$ROOT/test_data/clips}
is_clip() { [[ -f $CLIPS/$1.src30.mkv && -f $CLIPS/$1.gt60.mkv ]]; }
TOL=${EVAL_TOL:-0.3}
FAILED=()
mkdir -p "$W"
cd "$W"
export MFI_PLUGIN="$ROOT/build/libmfi.dylib" MFI_FPS=60 MFI_MAX_PIXELS=1e12

# Real footage: input and ground truth are every K-th and every G-th frame.
if [[ " $SCENES " == *" real "* ]]; then
  : ${REAL:?scene real needs REAL=<video file>}
  RATE=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of csv=p=0 "$REAL")
  RFPS=$(( ${RATE%/*}.0 / ${RATE#*/} ))
  if (( RFPS > 100 )); then RK=5 RG=2; elif (( RFPS >= 23 )); then RK=2 RG=1; else
    echo "scene real needs footage of 24 fps or more, got $RATE" >&2; exit 1
  fi
  RGT="${RATE}/$RG"                          # ground-truth and output rate, for ffmpeg
  RGTF=$(( ${RATE%/*}.0 / ${RATE#*/} / RG ))  # the same as a number
fi

if [[ ! -f deep.png ]]; then
  ffmpeg -v error -y -f lavfi -i "mandelbrot=s=5120x2880:maxiter=2000:outer=normalized_iteration_count:start_x=-0.743643887037158704752191506114774:start_y=0.131825904205311970493132056385139:start_scale=0.0008:end_scale=0.0008" \
    -frames:v 1 deep.png
fi

# The +0.25 keeps positions off whole-pixel boundaries: t is a float, and
# 1199.9999 vs 1200.0 once made one ground-truth frame differ from its input.
PAN="crop=1920:1080:x='200.25+t*240':y='1950.25-t*240'"
BG="crop=1920:1080:x='200.25+t*240':y=900"
PAN4K="crop=3840:2160:x='100.25+t*480':y='100.25+t*240'"
BG4K="crop=3840:2160:x='100.25+t*480':y=360"
duration() {
  is_clip $1 && { echo 4; return; }
  case $1 in
    *4k|fast) echo 2 ;;
    zoom|rot|letterbox|logo|fade|cut|real) echo 4 ;;
    *) echo 8 ;;
  esac
}
# Output frames per input frame, as the period of output frames that land on
# an input frame (they are left out of the score).
# 24 -> 60 and 120 fps footage: every 5th; other footage (rate halved): every 2nd.
period() { is_clip $1 && { echo 2; return; }; [[ $1 == real ]] && echo $RK || echo 5; }
[[ -f sub.png ]] || ffmpeg -v error -y -f lavfi -i "testsrc=s=900x64:r=1" -frames:v 1 -vf "hue=s=0,eq=contrast=4" sub.png
[[ -f logo.png ]] || ffmpeg -v error -y -f lavfi -i "testsrc2=s=240x120:r=1" -frames:v 1 logo.png
render() {  # $1 scene, $2 fps, $3 output
  [[ -f $3 ]] && return
  local enc=(-c:v libx264 -qp 0 -preset ultrafast -colorspace bt709 -t $(duration $1))
  case $1 in
    fast) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -vf "crop=1920:1080:x='100.25+t*1440':y=900,format=yuv420p" $enc $3 ;;
    zoom) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png \
            -vf "gblur=sigma=1.2,scale=w='trunc(3840*exp(0.1*t)/2)*2':h=-2:eval=frame:flags=bicubic,crop=3840:2160,scale=1920:1080:flags=area,format=yuv420p" $enc $3 ;;
    rot)  ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png \
            -vf "gblur=sigma=1.2,rotate=a='0.15*t':ow=3840:oh=2160,scale=1920:1080:flags=area,format=yuv420p" $enc $3 ;;
    pan4k)  ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -vf "$PAN4K,format=yuv420p" $enc $3 ;;
    occl4k) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -filter_complex \
              "[0]split[a][b];[a]${BG4K}[bg];[b]crop=960:720:2400:1000,negate[fg];[bg][fg]overlay=x='2900.25-t*480':y=720,format=yuv420p" \
              $enc $3 ;;
    pan)  ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -vf "$PAN,format=yuv420p" $enc $3 ;;
    letterbox) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png \
            -vf "crop=1920:800:x='200.25+t*240':y='1950.25-t*240',pad=1920:1080:0:140,format=yuv420p" $enc $3 ;;
    logo) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -loop 1 -framerate $2 -i sub.png \
            -loop 1 -framerate $2 -i logo.png -filter_complex \
            "[0]${BG}[bg];[2]format=rgba,colorchannelmixer=aa=0.5[lg];[bg][1]overlay=510:960[s];[s][lg]overlay=1620:40,format=yuv420p" \
            $enc $3 ;;
    fade) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -vf "$PAN,fade=t=out:st=0.5:d=3,format=yuv420p" $enc $3 ;;
    cut)  ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -filter_complex \
            "[0]split[a][b];[a]${PAN}[p];[b]crop=1920:1080:x='2800.25-t*240':y=1300[q];[p][q]overlay=enable='gte(t,2.0208)',format=yuv420p" \
            $enc $3 ;;
    real) local k=$(( $2 == 24 ? RK : RG ))
          ffmpeg -v error -y -ss ${REAL_START:-10} -t $(duration real) -i "$REAL" -an \
            -vf "select='not(mod(n,$k))',setpts=N*$k/(${RATE})/TB,scale=1920:1080:flags=area,format=yuv420p" \
            -r "${RATE}/$k" -c:v libx264 -qp 0 -preset ultrafast -colorspace bt709 $3 ;;
    occl) ffmpeg -v error -y -loop 1 -framerate $2 -i deep.png -filter_complex \
            "[0]split[a][b];[a]${BG}[bg];[b]crop=480:360:3000:1300,negate[fg];[bg][fg]overlay=x='1900.25-t*240':y=360,format=yuv420p" \
            $enc $3 ;;
    *) echo "unknown scene $1" >&2; exit 1 ;;
  esac
}

cat > mv.vpy <<'EOF'
import vapoursynth as vs
core = vs.core
c = core.std.AssumeFPS(video_in, fpsnum=24, fpsden=1)
sup = core.mv.Super(c, pel=2, hpad=16, vpad=16)
bv = core.mv.Analyse(sup, isb=True, blksize=16, overlap=8)
fv = core.mv.Analyse(sup, isb=False, blksize=16, overlap=8)
core.mv.FlowFPS(c, sup, bv, fv, num=60, den=1).set_output()
EOF

mpv_run() {  # $1 input, $2 script, $3 output
  rm -f "$3"
  mpv --no-config --really-quiet --no-audio "$1" --vf=vapoursynth="$2" --o="$W/$3" \
      --ovc=libx264 --ovcopts=qp=0,preset=ultrafast >"$W/$3.log" 2>&1
}

check() {  # $1 scene, $2 method, $3 mean dB
  [[ $2 == mfi_* && $1 != real ]] || return 0
  if [[ ${EVAL_BASELINE:-} == update ]]; then
    { [[ -f $BASELINE ]] && grep -v "^$1 $2 " "$BASELINE"; echo "$1 $2 $3"; } | sort >| "$BASELINE.tmp"
    mv "$BASELINE.tmp" "$BASELINE"
    return 0
  fi
  local base=$(awk -v s=$1 -v m=$2 '$1 == s && $2 == m { print $3 }' "$BASELINE" 2>/dev/null)
  [[ -n $base ]] || { echo "  (no baseline for $1 $2)"; return 0; }
  if (( $3 < base - TOL )); then
    echo "  FAIL $1/$2: $3 dB, baseline $base dB"
    FAILED+=("$1/$2")
  fi
}

score() {  # $1 output, $2 ground truth, $3 label, $4 last frame, $5 period. psnr numbers frames from 1.
  ffmpeg -v quiet -i $1 -i $2 -lavfi "[0][1]psnr=stats_file=${1:r}.psnr.txt" -f null -
  awk -v name=$3 -v last=$4 '{
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^n:/) { split($i, a, ":"); n = a[2] }
        if ($i ~ /^psnr_avg:/) { split($i, b, ":"); v = (b[2] == "inf") ? 60 : b[2] }
      }
      if (n > 10 && n <= last && (n - 1) % per != 0) { s += v; c++; if (mn == "" || v < mn) mn = v }
    } END { printf "%-18s mean PSNR %.2f dB   worst frame %.2f dB\n", name, s / c, mn }' per=$5 ${1:r}.psnr.txt |
    tee ${1:r}.score.txt
}

enc=(-c:v libx264 -qp 0 -preset ultrafast)
for s in $SCENES; do
  OUT=60 MFI_FPS=60 SRC=$s.src24.mkv GT=$s.gt60.mkv
  if is_clip $s; then
    OUT=60000/1001 MFI_FPS=59.94006 SRC=$CLIPS/$s.src30.mkv GT=$CLIPS/$s.gt60.mkv
  else
    [[ $s == real ]] && OUT=$RGT MFI_FPS=$RGTF
    render $s 24 $SRC
    render $s 60 $GT
  fi
  if [[ $s == real ]]; then
    # Footage uploaded at 60 fps is often 30 fps with doubled frames or 24 fps
    # with 3:2 pulldown; half its ground truth is then a copy of the frame
    # before, and repeating frames wins.
    dup=$(ffmpeg -v error -i real.gt60.mkv -i real.gt60.mkv -lavfi \
            "[1]trim=start_frame=1,setpts=PTS-STARTPTS[b];[0][b]psnr=stats_file=real.consec.txt" -f null - &&
          awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^psnr_avg:/) { split($i, b, ":"); if (b[2] == "inf" || b[2] > 55) d++ } c++ }
               END { printf "%d", 100 * d / c }' real.consec.txt)
    (( dup < 10 )) || echo "WARNING: $dup % of consecutive ground-truth frames are identical: $REAL is still, or is not true ${RFPS%.*} fps footage here; repeating frames then scores well"
  fi
  for m in $METHODS; do
    o=$s.$m.mkv
    case $m in
      repeat)     ffmpeg -v error -y -i $SRC -vf fps=$OUT $enc $o ;;
      blend)      ffmpeg -v error -y -i $SRC -vf framerate=$OUT $enc $o ;;
      ffmpeg_mci) ffmpeg -v error -y -i $SRC -vf minterpolate=fps=$OUT:mi_mode=mci $enc $o ;;
      mvtools)    [[ $OUT == 60 ]] || continue  # mv.vpy is fixed at 24 -> 60
                  python3 -c "import vapoursynth as vs; vs.core.mv" 2>/dev/null || continue
                  mpv_run $SRC "$W/mv.vpy" $o ;;
      mfi_vt)     MFI_ENGINE=vt mpv_run $SRC "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_vt_q)   MFI_ENGINE=vt MFI_QUALITY=1 mpv_run $SRC "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_flow)   MFI_ENGINE=flow mpv_run $SRC "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_flow_q) MFI_ENGINE=flow MFI_QUALITY=1 mpv_run $SRC "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_bm)     MFI_ENGINE=flow MFI_MOTION=bm mpv_run $SRC "$ROOT/mpv/mfi.vpy" $o ;;
      *) echo "unknown method $m" >&2; exit 1 ;;
    esac
    last=$(( $(duration $s) * MFI_FPS - 9 ))
    score $o $GT "$s/$m" ${last%.*} $(period $s)
    check $s $m $(awk '{ print $4 }' ${o:r}.score.txt)
  done
done
if (( ${#FAILED} )); then
  echo "FAILED (more than $TOL dB below tools/eval_baseline.txt): ${FAILED[*]}"
  exit 1
fi
