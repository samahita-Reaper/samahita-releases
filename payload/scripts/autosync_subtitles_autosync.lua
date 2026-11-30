-- @description Samahita — Subtitles live update (Windows replacement for the Mac bridge)
-- @about
--   Tourne en arriere-plan (lance au demarrage de REAPER par Scripts/__startup.lua).
--   Quand le texte (notes), le debut ou la fin d'un sous-titre de la piste "Subtitles"
--   change, remet a jour le Video processor de style (table de texte de secours) pour que
--   la video affiche le nouveau texte - comme sur Mac, ou le pont reaper-mcp appelle
--   sync_cues a chaque changement du projet. Equivalent manuel : export .srt (Shift+Ctrl+O).
--   Journal : <REAPER>/AutoSync/subs_live.log (demarrage, changements, erreurs).

local r = reaper
local DELAY = 1.0        -- secondes de calme apres la derniere modification
local POLL  = 0.4        -- frequence de verification

-- Tout ce qui dépend du système (Mac ARM/Intel, Windows) : autosync_platform.lua, même dossier.
local PLAT do
  local d = debug.getinfo(1, "S").source:match("^@(.*[\\/])") or ""
  local ok, m = pcall(dofile, d .. "autosync_platform.lua")
  if not ok then
    reaper.ShowMessageBox("autosync_platform.lua is missing next to this script:\n" .. d ..
      "\n\nReinstall Samahita.", "Samahita", 0)
    return
  end
  PLAT = m
end
local function sep() return PLAT.SEP end
local function script_dir()
  local src = debug.getinfo(1, "S").source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end

local LOG = r.GetResourcePath() .. sep() .. "AutoSync" .. sep() .. "subs_live.log"
local function log(s)
  local f = io.open(LOG, "ab")
  if not f then return end
  f:write(os.date("%Y-%m-%d %H:%M:%S  ") .. s .. "\n"); f:close()
end
do   -- journal borne : on repart de zero s'il depasse ~200 Ko
  local f = io.open(LOG, "rb")
  if f then local n = f:seek("end"); f:close(); if n and n > 200000 then os.remove(LOG) end end
end

-- Une seule instance a la fois (relancer l'action ne cree pas de doublon).
local KEY = "AutoSync_subs_live"
local stamp = tostring(r.time_precise())
local last_beat = tonumber(r.GetExtState(KEY, "beat") or "") or 0
if r.GetExtState(KEY, "running") == "1" and (os.time() - last_beat) < 5 then
  log("already running - second launch ignored")
  return
end
r.SetExtState(KEY, "running", "1", false)
r.SetExtState(KEY, "owner", stamp, false)
log("started (REAPER " .. r.GetAppVersion() .. ")")

local ok, lib = pcall(dofile, script_dir() .. sep() .. "autosync_subtitles_lib.lua")
if not ok then
  log("lib load FAILED: " .. tostring(lib))
  r.ShowConsoleMsg("Samahita subtitles live update: lib load failed:\n" .. tostring(lib) .. "\n")
  r.SetExtState(KEY, "running", "0", false)
  return
end
local style, serr = lib.load_style(script_dir())
if not style then
  log("style load FAILED: " .. tostring(serr))
  r.ShowConsoleMsg("Samahita subtitles live update: " .. tostring(serr) .. "\n")
  r.SetExtState(KEY, "running", "0", false)
  return
end

local function signature(tr)
  local parts = {}
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    local _, n = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
    local _, ov = r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", "", false)   -- reglage d'un seul sous-titre
    parts[#parts + 1] = string.format("%.3f|%.3f|%d|%s|%s", r.GetMediaItemInfo_Value(it, "D_POSITION"),
      r.GetMediaItemInfo_Value(it, "D_LENGTH"), r.GetMediaItemInfo_Value(it, "B_MUTE") > 0.5 and 1 or 0, n or "", ov or "")
  end
  return table.concat(parts, "\n")
end

-- Toutes les pistes qui portent le style (Subtitles, Titles... ; 19/11), chacune avec son etat.
local W = {}          -- [piste] = { sig, changed_at, applied }
local last_proj
local last_poll, last_err, last_status = 0, nil, nil

r.atexit(function()
  if r.GetExtState(KEY, "owner") == stamp then r.SetExtState(KEY, "running", "0", false) end
end)

local function tick()
  local now = r.time_precise()
  if now - last_poll < POLL then return end
  last_poll = now
  r.SetExtState(KEY, "beat", tostring(os.time()), false)
  local proj, projfn = r.EnumProjects(-1, "")
  if proj ~= last_proj then W = {}; last_proj = proj end
  local tracks, names = {}, {}
  for i = 0, r.CountTracks(proj) - 1 do
    local t = r.GetTrack(proj, i)
    if style.find_fx(t) >= 0 then
      tracks[#tracks + 1] = t
      local _, nm = r.GetTrackName(t)
      names[#names + 1] = string.format("%s (%d)", nm, r.CountTrackMediaItems(t))
    end
  end
  -- journal de l'etat (seulement quand il change) : projet, pistes surveillees
  local status = (projfn ~= "" and projfn or "(unsaved project)") ..
    (#tracks == 0 and " : no track with the subtitle style" or (" : watching " .. table.concat(names, ", ")))
  if status ~= last_status then last_status = status; log(status) end
  for _, tr in ipairs(tracks) do
    local sig = signature(tr)
    local w = W[tr]
    if not w then
      W[tr] = { sig = sig, applied = sig }          -- etat de depart : deja a jour
    else
      if sig ~= w.sig then
        if not w.changed_at then log("change seen, waiting " .. DELAY .. " s of calm") end
        w.sig, w.changed_at = sig, now
      end
      if w.changed_at and now - w.changed_at >= DELAY and w.applied ~= w.sig then
        w.changed_at = nil
        w.applied = w.sig
        local okc, res = pcall(style.sync_cues, tr)
        if not okc then
          log("sync_cues ERROR: " .. tostring(res))
        else
          log("change -> video updated: " .. tostring(res))
          r.UpdateArrange()
        end
      end
    end
  end
end

local function loop()
  if r.GetExtState(KEY, "owner") ~= stamp then log("another instance took over - stopping"); return end
  local okt, e = pcall(tick)
  if not okt and e ~= last_err then last_err = e; log("tick ERROR: " .. tostring(e)) end
  r.defer(loop)
end
loop()
