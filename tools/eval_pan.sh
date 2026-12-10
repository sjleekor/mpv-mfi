#!/bin/zsh
# Quality check against ground truth.
#
# A still image is panned at a known speed and rendered twice: at 23.976 fps
# (the input) and at 60 fps (the ground truth). Each method converts the input
# to 60 fps and is scored by mean per-frame PSNR against the ground truth over
# frames 10-470 (the first frames of mpv's encode mode are not reliable).
#
#   tools/eval_pan.sh <work-dir>        # work-dir gets ~150 MB of test media
#
# Needs: ffmpeg, mpv with VapourSynth, build/libmfi.dylib. Uses the mvtools
# VapourSynth plugin as the MVTools baseline if it is installed.
set -eu

W=${1:?usage: eval_pan.sh <work-dir>}
ROOT=${0:A:h:h}
mkdir -p "$W"
cd "$W"
export MFI_PLUGIN="$ROOT/build/libmfi.dylib" MFI_FPS=60

if [[ ! -f still.png ]]; then
  ffmpeg -v error -y -f lavfi -i "mandelbrot=s=5120x2880:end_scale=0.3:start_scale=0.3:maxiter=300" -frames:v 1 still.png
fi
CROP="crop=1920:1080:x='200+t*300':y='300+t*60'"
ffmpeg -v error -y -loop 1 -framerate 24000/1001 -i still.png -vf "$CROP,format=yuv420p" -t 8 \
  -c:v libx264 -qp 0 -preset ultrafast -colorspace bt709 src24.mkv
ffmpeg -v error -y -loop 1 -framerate 60 -i still.png -vf "$CROP,format=yuv420p" -t 8 \
  -c:v libx264 -qp 0 -preset ultrafast -colorspace bt709 gt60.mkv

cat > mv.vpy <<'EOF'
import vapoursynth as vs
core = vs.core
c = core.std.AssumeFPS(video_in, fpsnum=24000, fpsden=1001)
sup = core.mv.Super(c, pel=2, hpad=16, vpad=16)
bv = core.mv.Analyse(sup, isb=True, blksize=16, overlap=8)
fv = core.mv.Analyse(sup, isb=False, blksize=16, overlap=8)
core.mv.FlowFPS(c, sup, bv, fv, num=60, den=1).set_output()
EOF

enc=(-c:v libx264 -qp 0 -preset ultrafast)
mpv_run() {  # $1 script, $2 output
  rm -f "$2"
  mpv --no-config --really-quiet --no-audio src24.mkv --vf=vapoursynth="$1" --o="$W/$2" \
      --ovc=libx264 --ovcopts=qp=0,preset=ultrafast >/dev/null 2>&1
}
ffmpeg -v error -y -i src24.mkv -vf fps=60 $enc repeat.mkv
ffmpeg -v error -y -i src24.mkv -vf framerate=60 $enc blend.mkv
ffmpeg -v error -y -i src24.mkv -vf minterpolate=fps=60:mi_mode=mci $enc ffmpeg_mci.mkv
methods=(repeat blend ffmpeg_mci)
if python3 -c "import vapoursynth as vs; vs.core.mv" 2>/dev/null; then
  mpv_run "$W/mv.vpy" mvtools.mkv && methods+=(mvtools)
fi
mpv_run "$ROOT/mpv/mfi.vpy" mfi_vt.mkv && methods+=(mfi_vt)
MFI_QUALITY=1 mpv_run "$ROOT/mpv/mfi.vpy" mfi_vt_q.mkv && methods+=(mfi_vt_q)

for m in $methods; do
  ffmpeg -v quiet -i $m.mkv -i gt60.mkv -lavfi "[0][1]psnr=stats_file=$m.psnr.txt" -f null -
  awk -v name=$m '{
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^n:/) { split($i, a, ":"); n = a[2] }
        if ($i ~ /^psnr_avg:/) { split($i, b, ":"); v = (b[2] == "inf") ? 60 : b[2] }
      }
      if (n >= 10 && n <= 470) { s += v; c++; if (mn == "" || v < mn) mn = v }
    } END { printf "%-11s mean PSNR %.2f dB   worst frame %.2f dB\n", name, s / c, mn }' $m.psnr.txt
done
