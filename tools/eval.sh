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
#
#   tools/eval.sh <work-dir>
#   SCENES="occl" METHODS="mfi_vt mfi_flow" tools/eval.sh <work-dir>
#
# Methods: repeat blend ffmpeg_mci mvtools mfi_vt mfi_vt_q mfi_flow mfi_flow_q mfi_bm
# Extra environment (e.g. MFI_OCC=2) is passed through to the mfi methods.
#
# Needs: ffmpeg, mpv with VapourSynth, build/libmfi.dylib. mvtools needs the
# mvtools VapourSynth plugin.
set -eu

W=${1:?usage: eval.sh <work-dir>}
ROOT=${0:A:h:h}
SCENES=(${=SCENES:-pan occl})
METHODS=(${=METHODS:-repeat blend ffmpeg_mci mvtools mfi_vt mfi_vt_q mfi_flow mfi_flow_q})
mkdir -p "$W"
cd "$W"
export MFI_PLUGIN="$ROOT/build/libmfi.dylib" MFI_FPS=60 MFI_MAX_PIXELS=1e12
# The scenes have no cuts, and the detector mistakes the fast pan for one.
export MFI_SCENE=${MFI_SCENE:-0}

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
  case $1 in
    *4k|fast) echo 2 ;;
    zoom|rot) echo 4 ;;
    *) echo 8 ;;
  esac
}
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

score() {  # $1 output, $2 ground truth, $3 label, $4 last frame. psnr numbers frames from 1.
  ffmpeg -v quiet -i $1 -i $2 -lavfi "[0][1]psnr=stats_file=${1:r}.psnr.txt" -f null -
  awk -v name=$3 -v last=$4 '{
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^n:/) { split($i, a, ":"); n = a[2] }
        if ($i ~ /^psnr_avg:/) { split($i, b, ":"); v = (b[2] == "inf") ? 60 : b[2] }
      }
      if (n > 10 && n <= last && (n - 1) % 5 != 0) { s += v; c++; if (mn == "" || v < mn) mn = v }
    } END { printf "%-18s mean PSNR %.2f dB   worst frame %.2f dB\n", name, s / c, mn }' ${1:r}.psnr.txt
}

enc=(-c:v libx264 -qp 0 -preset ultrafast)
for s in $SCENES; do
  render $s 24 $s.src24.mkv
  render $s 60 $s.gt60.mkv
  for m in $METHODS; do
    o=$s.$m.mkv
    case $m in
      repeat)     ffmpeg -v error -y -i $s.src24.mkv -vf fps=60 $enc $o ;;
      blend)      ffmpeg -v error -y -i $s.src24.mkv -vf framerate=60 $enc $o ;;
      ffmpeg_mci) ffmpeg -v error -y -i $s.src24.mkv -vf minterpolate=fps=60:mi_mode=mci $enc $o ;;
      mvtools)    python3 -c "import vapoursynth as vs; vs.core.mv" 2>/dev/null || continue
                  mpv_run $s.src24.mkv "$W/mv.vpy" $o ;;
      mfi_vt)     MFI_ENGINE=vt mpv_run $s.src24.mkv "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_vt_q)   MFI_ENGINE=vt MFI_QUALITY=1 mpv_run $s.src24.mkv "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_flow)   MFI_ENGINE=flow mpv_run $s.src24.mkv "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_flow_q) MFI_ENGINE=flow MFI_QUALITY=1 mpv_run $s.src24.mkv "$ROOT/mpv/mfi.vpy" $o ;;
      mfi_bm)     MFI_ENGINE=flow MFI_MOTION=bm mpv_run $s.src24.mkv "$ROOT/mpv/mfi.vpy" $o ;;
      *) echo "unknown method $m" >&2; exit 1 ;;
    esac
    score $o $s.gt60.mkv "$s/$m" $(( $(duration $s) * 60 - 9 ))
  done
done
