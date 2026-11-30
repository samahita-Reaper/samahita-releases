-- @description Subtitles: quick settings (size, position, outline, shadow, case)
-- @about
--   Simple REAPER window, no dependency (no ReaImGui, no SWS). Reads and sets
--   the "Subtitles (style)" Video processor placed by AutoSync (Shift+Ctrl+T)
--   or by "Subtitles - Style settings.lua". Each OK applies the values and
--   reopens the window so the result can be seen in the video window;
--   Cancel closes it. Font, colours and background stay in the full window.

local r = reaper
local TITLE = "Subtitles - Quick settings"
local RESOLVE = 0.001333            -- DaVinci Resolve size -> Video processor size (MoM: 30 -> 0.04)
local FX_NAMES = { ["Subtitles (style)"] = true, ["Sous-titres (style)"] = true }
local P0_NAMES = { ["Text size"] = true, ["Taille texte"] = true }
local TRACK_NAMES = { subtitles = true, ["sous-titres"] = true }
-- Video processor parameters (index from 0, same order as the full style window)
local I_SIZE, I_YPOS, I_XPOS, I_LSP, I_LAYOUT, I_OL, I_SHA = 0, 1, 2, 3, 5, 7, 13
local CASES = { [0] = "normal", [1] = "upper", [2] = "lower", [3] = "title" }

local function find_fx(tr)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local ok, nm = r.TrackFX_GetNamedConfigParm(tr, i, "renamed_name")
    if ok and FX_NAMES[nm] then return i end
    local _, p0 = r.TrackFX_GetParamName(tr, i, 0)
    if P0_NAMES[p0] and r.TrackFX_GetNumParams(tr, i) >= 24 then return i end
  end
  return -1
end

-- Selected track first (if it holds the style), else the subtitle track.
local function find_target()
  local sel = r.GetSelectedTrack(0, 0)
  if sel then local fx = find_fx(sel); if fx >= 0 then return sel, fx end end
  local any_tr, any_fx
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, nm = r.GetTrackName(tr)
    local fx = find_fx(tr)
    if fx >= 0 then
      if TRACK_NAMES[nm:lower()] then return tr, fx end
      if not any_tr then any_tr, any_fx = tr, fx end
    end
  end
  return any_tr, any_fx
end

local function get(tr, fx, i) return (r.TrackFX_GetParam(tr, fx, i)) end
local function fmt(x) local s = string.format("%.1f", x); return (s:gsub("%.0$", "")) end

local function read(tr, fx)
  local layout = math.floor(get(tr, fx, I_LAYOUT) + 0.5)
  local sha = get(tr, fx, I_SHA)
  return {
    size = get(tr, fx, I_SIZE) / RESOLVE,
    ypos = get(tr, fx, I_YPOS) * 100,
    xpos = get(tr, fx, I_XPOS) * 100,
    ol = get(tr, fx, I_OL) * 100,
    shadow = sha > -0.5,
    sh_a = sha > -0.5 and sha or (-1 - sha),
    case = (layout // 4) % 4, align = layout % 4, vanc = layout // 16,   -- + ancre verticale (21/11)
    lsp = get(tr, fx, I_LSP) * 100,
  }
end

local function clamp(x, lo, hi) return math.max(lo, math.min(hi, x)) end

local function parse_case(s, cur)
  s = (s or ""):lower():gsub("%s", "")
  for k, v in pairs(CASES) do if s == v or s == v:sub(1, 1) then return k end end
  if s == "uppercase" then return 1 elseif s == "lowercase" then return 2 end
  return cur
end

local function on_off(s, cur)
  s = (s or ""):lower():gsub("%s", "")
  if s == "on" or s == "yes" or s == "1" or s == "y" then return true end
  if s == "off" or s == "no" or s == "0" or s == "n" then return false end
  return cur
end

local function dialog()
  local tr, fx = find_target()
  if not tr then
    r.MB("No subtitle style found.\n\nRun Shift+Ctrl+T (or install the style with\n\"Subtitles - Style settings\") first.", TITLE, 0)
    return
  end
  local v = read(tr, fx)
  local _, tname = r.GetTrackName(tr)
  local ok, csv = r.GetUserInputs(TITLE .. "  [" .. tname .. "]", 7,
    "Size (Resolve, MoM = 30):,Bottom of text (% of height):,Horizontal center (%):," ..
    "Outline (% of size, 0 = none):,Shadow (on / off):,Case (normal / upper / lower):," ..
    "Line spacing (% of size):,extrawidth=60",
    table.concat({ fmt(v.size), fmt(v.ypos), fmt(v.xpos), fmt(v.ol), v.shadow and "on" or "off",
                   CASES[v.case] or "normal", fmt(v.lsp) }, ","))
  if not ok then return end
  local f = {}
  for x in (csv .. ","):gmatch("([^,]*),") do f[#f + 1] = x end
  local function num(i, cur) local s = (f[i] or ""):gsub("[%%%s]", ""); return tonumber(s) or cur end

  local size = clamp(num(1, v.size) * RESOLVE, 0.005, 0.25)
  local ypos = clamp(num(2, v.ypos) / 100, 0, 1)
  local xpos = clamp(num(3, v.xpos) / 100, 0, 1)
  local ol = clamp(num(4, v.ol) / 100, 0, 0.25)
  local shadow = on_off(f[5], v.shadow)
  local case = parse_case(f[6], v.case)
  local lsp = clamp(num(7, v.lsp) / 100, -0.5, 1)

  r.Undo_BeginBlock()
  r.TrackFX_SetParam(tr, fx, I_SIZE, size)
  r.TrackFX_SetParam(tr, fx, I_YPOS, ypos)
  r.TrackFX_SetParam(tr, fx, I_XPOS, xpos)
  r.TrackFX_SetParam(tr, fx, I_OL, ol)
  r.TrackFX_SetParam(tr, fx, I_SHA, shadow and v.sh_a or (-1 - v.sh_a))
  r.TrackFX_SetParam(tr, fx, I_LAYOUT, v.align + 4 * case + 16 * (v.vanc or 0))
  r.TrackFX_SetParam(tr, fx, I_LSP, lsp)
  r.Undo_EndBlock("Subtitles: quick settings", -1)
  r.UpdateArrange()
  r.defer(dialog)   -- reopen after REAPER has redrawn the video
end

dialog()
