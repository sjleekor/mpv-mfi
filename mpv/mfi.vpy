# mpv VapourSynth script: interpolate video to the display refresh rate.
#
# Normally added by the mpv script mfi.lua (presets, menu, status), which
# decides whether to interpolate and passes the settings in the filter's
# user-data, e.g. "fps=120;engine=flow;motion=vt;quality=0;scene=0.03;occ=1.5".
# With user-data the script only checks that the target is above the source
# rate; the rules below (MFI_MAX_SRC_FPS, MFI_MAX_PIXELS) are mfi.lua's job.
#
# Without user-data (filter added by hand) the environment variables apply:
#
#   mpv --vf=vapoursynth=~/.config/mpv/vapoursynth/mfi.vpy:buffered-frames=8:concurrent-frames=4 ...
#
# Knobs (environment variables, all optional):
#   MFI_FPS      target fps, e.g. 60 or 120. Default: mpv's display_fps, else 60.
#   MFI_ENGINE   "flow" (VideoToolbox optical flow + Metal synthesis, default) or
#                "vt" (VideoToolbox frame-rate conversion).
#   MFI_QUALITY  0 = normal (default), 1 = quality.
#   MFI_OCC      "flow" only: occlusion tolerance in pixels. Default 1.5.
#   MFI_MODE     "flow" only: 0 = flow projection (default), 1 = linear approximation.
#   MFI_MOTION   "flow" only: "vt" = VideoToolbox optical flow (default),
#                "bm" = block matching on Metal.
#   MFI_SCENE    scene-cut threshold: how far one pair's mean |dY| (0..1) stands
#                above both neighbouring pairs; 0 disables. Default 0.03.
#   MFI_MAX_SRC_FPS  interpolate only sources at or below this frame rate.
#                Default 40: films and 24/25/30 fps video, not 48/50/60 fps.
#   MFI_MAX_PIXELS  skip interpolation above this many pixels per frame.
#                   Default 2073600 (1920x1080): 4K -> 120 fps is not real time
#                   yet (decoding and frame copies, not the engine, limit it).
#   MFI_PLUGIN   path to libmfi.dylib. Default: next to this script.
# Tuning and debugging ("flow" only; unset = engine default; also as
# user-data keys cell, refine, refine_full, match, lambda, bm_out, bm_temporal, zero, fade, debug):
#   MFI_CELL, MFI_REFINE, MFI_REFINE_FULL, MFI_MATCH, MFI_LAMBDA, MFI_BM_OUT, MFI_BM_TEMPORAL, MFI_ZERO,
#   MFI_FADE
#   MFI_DEBUG    1 = motion as colours, 2 = synthesis decision
#                (green both frames, red frame 0 only, blue frame 1 only)
import os
from fractions import Fraction

import vapoursynth as vs

core = vs.core

_HERE = os.path.dirname(os.path.abspath(globals().get("__file__", "") or "."))


def _load_plugin():
    if hasattr(core, "mfi"):
        return
    candidates = [
        os.environ.get("MFI_PLUGIN", ""),
        os.path.join(_HERE, "libmfi.dylib"),
        os.path.expanduser("~/.config/mpv/vapoursynth/libmfi.dylib"),
    ]
    for path in candidates:
        if path and os.path.exists(path):
            core.std.LoadPlugin(path=path)
            return
    raise vs.Error("mfi: libmfi.dylib not found (set MFI_PLUGIN)")


def _snap(src, target):
    """Target fps as a simple multiple of the source (p/q, q <= 5) when one
    lies within 0.5 %: 23.976 -> 60 becomes 59.94 (x5/2), -> 120 becomes
    119.88 (x5). Source frames then pass through untouched at regular
    intervals and each pair needs fewer synthesized frames; mpv's
    video-sync=display-resample absorbs the 0.1 % against the display."""
    r = target / src
    for q in range(1, 6):
        p = round(r * q)
        if p > q and abs(p / q - r) <= 0.005 * r:
            return src * p / q
    return target


def _rational(fps):
    """Snap common NTSC rates to their exact fractions."""
    for num, den in ((24000, 1001), (30000, 1001), (48000, 1001), (60000, 1001), (120000, 1001)):
        if abs(fps - num / den) < 0.002:
            return num, den
    f = Fraction(fps).limit_denominator(1001)
    return f.numerator, f.denominator


def _env_float(name, default):
    try:
        return float(os.environ.get(name, default))
    except ValueError:
        return float(default)


def _user_data():
    """Settings from mfi.lua ("key=value;key=value"), or None."""
    raw = globals().get("user_data") or ""
    if not raw:
        return None
    out = {}
    for part in raw.split(";"):
        if "=" in part:
            key, value = part.split("=", 1)
            out[key.strip()] = value.strip()
    return out


def _num(d, key, default):
    try:
        return float(d.get(key, default))
    except ValueError:
        return float(default)


_load_plugin()

clip = video_in  # noqa: F821  (provided by mpv)
src_fps = globals().get("container_fps", 0) or 0
if not src_fps and clip.fps_num:
    src_fps = clip.fps_num / clip.fps_den
display = globals().get("display_fps", 0) or 0

ud = _user_data()
if ud is not None:
    target = _num(ud, "fps", 0) or display or 60.0
    allowed = True
    settings = dict(
        engine=ud.get("engine", "flow"),
        quality=int(_num(ud, "quality", 0)),
        scene=_num(ud, "scene", 0.03),
        occ=_num(ud, "occ", 1.5),
        mode=int(_num(ud, "mode", 0)),
        motion=ud.get("motion", "vt"),
    )
else:
    target = _env_float("MFI_FPS", 0) or display or 60.0
    allowed = (
        src_fps <= _env_float("MFI_MAX_SRC_FPS", 40) + 0.01  # container_fps carries float noise (60.0000024)
        and clip.width * clip.height <= _env_float("MFI_MAX_PIXELS", 1920 * 1080)
    )
    settings = dict(
        engine=os.environ.get("MFI_ENGINE", "flow"),
        quality=int(_env_float("MFI_QUALITY", 0)),
        scene=_env_float("MFI_SCENE", 0.03),
        occ=_env_float("MFI_OCC", 1.5),
        mode=int(_env_float("MFI_MODE", 0)),
        motion=os.environ.get("MFI_MOTION", "vt"),
    )

# Optional tuning keys: passed on only when given.
_TUNING = {"cell": int, "refine": int, "refine_full": int, "match": float, "lambda": float, "bm_out": float, "bm_temporal": int, "zero": float,
           "fade": float, "debug": int}
for _key, _type in _TUNING.items():
    _raw = ud.get(_key) if ud is not None else os.environ.get("MFI_" + _key.upper())
    if _raw not in (None, ""):
        settings[_key] = _type(float(_raw))

if src_fps and allowed and target > src_fps * 1.05:
    in_num, in_den = _rational(src_fps)
    target = _snap(src_fps, target)
    out_num, out_den = _rational(target)
    clip = core.std.AssumeFPS(clip, fpsnum=in_num, fpsden=in_den)
    clip = core.mfi.Interpolate(clip, num=out_num, den=out_den, **settings)

clip.set_output()
