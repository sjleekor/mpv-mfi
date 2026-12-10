-- mfi.lua: presets, menu and status for the mfi frame interpolation filter.
--
-- Install as ~~/scripts/mfi.lua next to ~~/vapoursynth/mfi.vpy and
-- libmfi.dylib (scripts/install.sh does this). Do not also put the filter in
-- mpv.conf: this script adds and replaces it (label @mfi).
--
-- Keys (rebind in input.conf with "script-binding mfi/<name>"):
--   alt+i  menu      presets, target fps, preset for large videos (above
--                    max_pixels, 1080p by default), status
--   alt+p  cycle     next preset (off -> fast -> balanced -> quality)
--   alt+o  toggle    off <-> last preset
--   alt+s  status    show status for 4 s; again while shown to keep it on; again to hide
--   alt+d  debug     debug view: off -> motion colours -> synthesis decision
-- State for other programs: property user-data/mfi (preset, active, reason, ...).
-- Messages (for input.conf or other programs over IPC):
--   script-message mfi-preset <off|fast|balanced|quality>
--   script-message mfi-fps <0|60|120|...>      0 = display refresh rate
--   script-message mfi-debug <0|1|2>
--
-- Options: ~~/script-opts/mfi.conf (see mpv/mfi.conf), or
-- --script-opts=mfi-preset=fast,...

local mp = require "mp"
local options = require "mp.options"
local utils = require "mp.utils"
local has_input, input = pcall(require, "mp.input")

local opts = {
    preset = "balanced",        -- preset at startup: off, fast, balanced, quality
    remember = true,            -- start with the preset, fps and large rule chosen last time
    fps = 0,                    -- target fps; 0 = display refresh rate (60 if unknown)
    max_src_fps = 40,           -- no interpolation above this source rate (48/50/60 fps video)
    max_pixels = 1920 * 1080,   -- videos above this size use large_preset
    large_preset = "off",       -- preset for videos above max_pixels
    scene = 0.03,               -- scene-cut threshold; 0 disables
    occ = 1.5,                  -- occlusion tolerance in pixels
    vpy = "~~/vapoursynth/mfi.vpy",
    buffered_frames = 8,
    concurrent_frames = 4,
    -- Tuning (empty = engine default), see mpv/mfi.conf
    cell = "",
    refine = "",
    refine_full = "",
    match = "",
    lambda = "",
    bm_out = "",
    bm_temporal = "",
    fade = "",
    zero = "",
}
local TUNING = {"cell", "refine", "refine_full", "match", "lambda", "bm_out", "bm_temporal", "zero", "fade"}
local DEBUG_LABELS = {[0] = "끔", [1] = "움직임 색", [2] = "합성 판단 (초록 양쪽, 빨강 앞 프레임, 파랑 뒤 프레임)"}

local PRESETS = {
    {name = "off", label = "끄기"},
    {name = "fast", label = "빠름", desc = "블록 매칭", engine = "flow", motion = "bm", quality = 0},
    {name = "balanced", label = "균형", desc = "VTOpticalFlow", engine = "flow", motion = "vt", quality = 0},
    {name = "quality", label = "화질", desc = "VTOpticalFlow 품질 우선", engine = "flow", motion = "vt", quality = 1},
}
local FPS_CHOICES = {0, 60, 120}

local function preset_by_name(name)
    for i, p in ipairs(PRESETS) do
        if p.name == name then return p, i end
    end
    return nil
end

local function preset_title(p)
    return p.desc and (p.label .. " (" .. p.desc .. ")") or p.label
end

local state = {
    preset = "balanced",
    last_on = "balanced",       -- for toggle
    fps = 0,
    large = "off",
    applied = nil,              -- filter string currently set by us
    decision = nil,             -- {preset, src, target, w, h} when interpolating
    why = "",                   -- reason when not interpolating
    status_on = false,
    debug = 0,                  -- 0 picture, 1 motion colours, 2 synthesis decision; not remembered
}

-- Remembered choices -------------------------------------------------------

-- mpv's state dir (on macOS the config dir, ~/.config/mpv). Without a
-- config dir (--no-config) the path comes back relative: then do not save.
local state_file = mp.command_native({"expand-path", "~~state/mfi.json"})
local can_save = state_file:sub(1, 1) == "/"

local function save_state()
    if not opts.remember or not can_save then return end
    local dir = utils.split_path(state_file)
    mp.command_native({name = "subprocess", args = {"mkdir", "-p", dir}, playback_only = false})
    local f = io.open(state_file, "w")
    if not f then return end
    f:write(utils.format_json({preset = state.preset, last_on = state.last_on, fps = state.fps, large = state.large}))
    f:close()
end

local function load_state()
    state.preset = preset_by_name(opts.preset) and opts.preset or "balanced"
    state.last_on = state.preset ~= "off" and state.preset or "balanced"
    state.fps = tonumber(opts.fps) or 0
    state.large = preset_by_name(opts.large_preset) and opts.large_preset or "off"
    if not opts.remember or not can_save then return end
    local f = io.open(state_file, "r")
    if not f then return end
    local saved = utils.parse_json(f:read("*a") or "")
    f:close()
    if type(saved) ~= "table" then return end
    if preset_by_name(saved.preset) then state.preset = saved.preset end
    if preset_by_name(saved.last_on) and saved.last_on ~= "off" then state.last_on = saved.last_on end
    if tonumber(saved.fps) then state.fps = tonumber(saved.fps) end
    if preset_by_name(saved.large) then state.large = saved.large end
end

-- Decision and filter -----------------------------------------------------

-- Target as a simple multiple of the source (p/q, q <= 5) when one lies
-- within 0.5 %: 23.976 -> 60 becomes 59.94 (x5/2), -> 120 becomes 119.88 (x5).
-- Source frames then pass through untouched and each pair needs fewer
-- synthesized frames; video-sync=display-resample absorbs the 0.1 %.
-- Same rule as _snap() in mfi.vpy.
local function snap(src, target)
    local r = target / src
    for q = 1, 5 do
        local p = math.floor(r * q + 0.5)
        if p > q and math.abs(p / q - r) <= 0.005 * r then return src * p / q end
    end
    return target
end

local function decide()
    local p = preset_by_name(state.preset)
    if p.name == "off" then return nil, "프리셋이 끄기입니다" end
    local w = mp.get_property_number("video-dec-params/w")
    local h = mp.get_property_number("video-dec-params/h")
    local src = mp.get_property_number("container-fps")
    if not w or not h then return nil, "영상 정보를 기다리는 중" end
    if not src or src <= 0 then return nil, "원본 fps를 모릅니다" end
    if src > opts.max_src_fps + 0.01 then  -- container-fps carries float noise (60.0000024)
        return nil, string.format("원본 %.3f fps가 상한 %g fps보다 높습니다", src, opts.max_src_fps)
    end
    local target = state.fps
    local auto = target <= 0
    if auto then target = mp.get_property_number("display-fps") or 0 end
    if target <= 0 then target = 60 end
    local asked = target
    target = snap(src, target)
    if target <= src * 1.05 then
        return nil, string.format("목표 %.3f fps가 원본 %.3f fps보다 충분히 높지 않습니다", target, src)
    end
    if w * h > opts.max_pixels then
        local lp = preset_by_name(state.large)
        if lp.name == "off" then
            return nil, string.format("%dx%d 영상은 큰 영상 규칙(끄기)에 걸립니다", w, h)
        end
        p = lp
    end
    return {preset = p, src = src, target = target, asked = asked, auto = auto, w = w, h = h}
end

local function len_escape(s)  -- mpv option value escape: %<bytes>%<text>
    return "%" .. #s .. "%" .. s
end

local function filter_string(d)
    local data = table.concat({
        "fps=" .. string.format("%.6f", d.target),
        "engine=" .. d.preset.engine,
        "motion=" .. d.preset.motion,
        "quality=" .. d.preset.quality,
        "scene=" .. opts.scene,
        "occ=" .. opts.occ,
        "debug=" .. state.debug,
    }, ";")
    for _, k in ipairs(TUNING) do
        if tostring(opts[k]) ~= "" then data = data .. ";" .. k .. "=" .. tostring(opts[k]) end
    end
    local path = mp.command_native({"expand-path", opts.vpy})
    return string.format("@mfi:vapoursynth=file=%s:buffered-frames=%d:concurrent-frames=%d:user-data=%s",
        len_escape(path), opts.buffered_frames, opts.concurrent_frames, len_escape(data))
end

local function has_filter()
    for _, f in ipairs(mp.get_property_native("vf") or {}) do
        if f.label == "mfi" then return true end
    end
    return false
end

-- Readable from input.conf, other scripts and IPC: get_property user-data/mfi
local function publish()
    local d = state.decision
    mp.set_property_native("user-data/mfi", {
        preset = state.preset,
        fps = state.fps,
        large = state.large,
        active = d ~= nil,
        used_preset = d and d.preset.name or "",
        source_fps = d and d.src or 0,
        target_fps = d and d.target or 0,
        reason = state.why,
    })
end

local function apply()
    local d, why = decide()
    state.decision, state.why = d, why or ""
    local want = d and filter_string(d) or nil
    local present = has_filter()
    if want ~= state.applied or present ~= (want ~= nil) then
        if present then mp.command_native({name = "vf", operation = "remove", value = "@mfi"}) end
        if want then
            -- command_native returns nil on success too; only err tells failure.
            local _, err = mp.command_native({name = "vf", operation = "add", value = want})
            if err then
                state.decision, state.why = nil, "필터를 넣지 못했습니다: " .. tostring(err)
                want = nil
            end
        end
        state.applied = want
    end
    publish()
end

-- Several properties change together at file start; apply once.
local pending = nil
local function schedule_apply()
    if pending then return end
    pending = mp.add_timeout(0.05, function()
        pending = nil
        apply()
    end)
end

-- Status --------------------------------------------------------------------

local function status_text()
    local p = preset_by_name(state.preset)
    local lines = {"mfi 프리셋: " .. preset_title(p)}
    local d = state.decision
    if d then
        local used = d.preset ~= p and ("  큰 영상 규칙으로 " .. preset_title(d.preset)) or ""
        local why = d.auto and "화면 주사율" or "지정"
        if math.abs(d.asked - d.target) > 0.001 then
            why = string.format("%s %.3f을 원본의 %g배로 맞춤", why, d.asked, d.target / d.src)
        end
        lines[#lines + 1] = string.format("보간 중: %.3f → %.3f fps (%s)  %dx%d%s", d.src, d.target, why, d.w, d.h, used)
    else
        lines[#lines + 1] = "보간 안 함: " .. state.why
    end
    if state.debug ~= 0 then lines[#lines + 1] = "디버그 보기: " .. DEBUG_LABELS[state.debug] end
    local out = mp.get_property_number("estimated-vf-fps")
    lines[#lines + 1] = string.format("출력 %s fps · 프레임 누락 %d · 늦은 프레임 %d",
        out and string.format("%.2f", out) or "-",
        mp.get_property_number("frame-drop-count") or 0,
        mp.get_property_number("vo-delayed-frame-count") or 0)
    return table.concat(lines, "\n")
end

-- show_status() shows it for 4 s (or refreshes it when kept on);
-- show_status(true / false) keeps it on / turns it off.
local status_timer = nil
local status_shown = -100
local function show_status(keep)
    if keep ~= nil then
        state.status_on = keep
        if status_timer then status_timer:kill(); status_timer = nil end
        if keep then
            status_timer = mp.add_periodic_timer(0.5, function() mp.osd_message(status_text(), 1) end)
        else
            mp.osd_message("", 0)
            return
        end
    end
    mp.osd_message(status_text(), state.status_on and 1 or 4)
    status_shown = mp.get_time()
end

-- Actions -------------------------------------------------------------------

local function set_preset(name)
    if not preset_by_name(name) then
        mp.msg.warn("unknown preset " .. tostring(name))
        return
    end
    state.preset = name
    if name ~= "off" then state.last_on = name end
    save_state()
    apply()
    show_status()
end

local function cycle()
    local _, i = preset_by_name(state.preset)
    set_preset(PRESETS[i % #PRESETS + 1].name)
end

local function toggle()
    set_preset(state.preset == "off" and state.last_on or "off")
end

local function set_fps(v)
    state.fps = tonumber(v) or 0
    save_state()
    apply()
    show_status()
end

local function set_debug(v)
    state.debug = (tonumber(v) or 0) % 3
    apply()
    show_status()
end

local function fps_label(v)
    return v <= 0 and "자동 (화면 주사율)" or (tostring(v) .. " fps")
end

local function menu()
    if not has_input or not input.select then
        show_status()
        mp.msg.warn("mp.input.select needs mpv 0.39 or later")
        return
    end
    local items, actions = {}, {}
    local function add(text, fn)
        items[#items + 1] = text
        actions[#actions + 1] = fn
    end
    for _, p in ipairs(PRESETS) do
        add((p.name == state.preset and "● " or "○ ") .. "프리셋: " .. preset_title(p),
            function() set_preset(p.name) end)
    end
    for _, v in ipairs(FPS_CHOICES) do
        add((v == state.fps and "● " or "○ ") .. "목표 fps: " .. fps_label(v), function() set_fps(v) end)
    end
    -- Large videos (above max_pixels, 1080p by default): off or one of the presets.
    for _, p in ipairs(PRESETS) do
        add((p.name == state.large and "● " or "○ ") .. "큰 영상: " .. p.label, function()
            state.large = p.name
            save_state()
            apply()
            show_status()
        end)
    end
    add("   상태 계속 보기: " .. (state.status_on and "켜짐" or "꺼짐"), function() show_status(not state.status_on) end)
    local _, cur = preset_by_name(state.preset)
    input.select({
        prompt = "mfi 프레임 보간",
        items = items,
        default_item = cur,
        submit = function(i) actions[i]() end,
    })
end

-- Wiring --------------------------------------------------------------------

options.read_options(opts, "mfi", function(changed)
    -- Options changed at run time (script-opts): they win over remembered choices.
    if changed.preset and preset_by_name(opts.preset) then
        state.preset = opts.preset
        if opts.preset ~= "off" then state.last_on = opts.preset end
    end
    if changed.fps then state.fps = tonumber(opts.fps) or 0 end
    if changed.large_preset and preset_by_name(opts.large_preset) then state.large = opts.large_preset end
    state.applied = nil  -- rebuild the filter
    schedule_apply()
end)
load_state()

mp.add_key_binding("alt+i", "menu", menu)
mp.add_key_binding("alt+p", "cycle", cycle)
mp.add_key_binding("alt+o", "toggle", toggle)
mp.add_key_binding("alt+s", "status", function()
    -- once: 4 s; again while shown: keep on; again: off
    if state.status_on then
        show_status(false)
    elseif mp.get_time() - status_shown < 4 then
        show_status(true)
    else
        show_status()
    end
end)
mp.register_script_message("mfi-preset", set_preset)
mp.register_script_message("mfi-fps", set_fps)
mp.register_script_message("mfi-debug", set_debug)
mp.add_key_binding("alt+d", "debug", function() set_debug(state.debug + 1) end)

-- A filter can fail after it was added (bad script path, plugin error);
-- mpv then disables it and logs this line.
mp.enable_messages("warn")
mp.register_event("log-message", function(e)
    if e.text:find("Disabling filter mfi", 1, true) then
        state.decision, state.why = nil, "필터가 실패했습니다. mpv 로그(--msg-level=vapoursynth=v)를 보십시오"
        publish()
    end
end)

for _, prop in ipairs({"video-dec-params", "container-fps", "display-fps"}) do
    mp.observe_property(prop, "native", schedule_apply)
end
