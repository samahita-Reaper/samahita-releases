-- @description Samahita — Update subtitles (track "Sous-titres" -> style + subtitles.srt)
-- @about
--   A lancer apres des corrections a la main sur la piste "Sous-titres" (texte
--   des notes, debuts, fins) : remet a jour l'incrustation (Video processor de
--   style) et reecrit AutoSync/subtitles/subtitles.srt depuis la piste (1 ms
--   entre deux sous-titres), plus une copie a cote de la session :
--   <dossier du .rpp>/<nom de la session>.srt (remplacee a chaque fois).
--   Si des sous-titres generes par Shift+Ctrl+T attendent encore d'etre poses
--   (projet ferme ou change pendant la generation), ils sont poses a la place.

local r = reaper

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

local function file_exists(p)
  local f = io.open(p, "r"); if f then f:close(); return true end
  return false
end

-- Meme dossier que autosync_srt_V4.lua : <projet>/AutoSync/subtitles/.
local function subs_dir()
  local _p, projfn = r.EnumProjects(-1, "")
  local base
  if projfn and projfn ~= "" then
    local d = projfn:match("(.+)[/\\]")
    base = d and (d .. sep() .. "AutoSync") or nil
  end
  base = base or (r.GetResourcePath() .. sep() .. "AutoSync")
  return base .. sep() .. "subtitles", base
end

local function msg(s) r.ShowMessageBox(s, "Samahita — Update subtitles", 0) end

local ok, lib = pcall(dofile, script_dir() .. sep() .. "autosync_subtitles_lib.lua")
if not ok then msg("autosync_subtitles_lib.lua could not be loaded:\n" .. tostring(lib)); return end

local proj = r.EnumProjects(-1, "")
local dir, base = subs_dir()
local done = dir .. sep() .. "subtitles_done.txt"
local res, err
if file_exists(done) and file_exists(dir .. sep() .. "subtitles.srt") then
  local _, chars = r.GetProjExtState(proj, "AutoSync", "subtitle_chars")
  res, err = lib.place({ proj = proj, subs_dir = dir, autosync_dir = base, script_dir = script_dir(),
                         max_chars = tonumber(chars) or 29, ffmpeg = lib.find_ffmpeg() })
  if res then os.remove(done) end
else
  res, err = lib.refresh({ proj = proj, subs_dir = dir, script_dir = script_dir() })
end
if not res then
  msg("Nothing updated: " .. tostring(err) .. "\n\nRun Shift+Ctrl+T first to generate the subtitles.")
  return
end
local warn = {}
if res.style_error then warn[#warn + 1] = res.style_error end

-- Copie a cote de la session : <dossier du .rpp>/<nom de la session>.srt
-- (remplacee a chaque lancement). Projet jamais enregistre -> pas de copie.
local _p, projfn = r.EnumProjects(-1, "")
local proj_dir, proj_file = (projfn or ""):match("(.+)[/\\]([^/\\]+)$")
local tr = lib.find_track(proj)
local exported
if proj_dir and tr then
  local name = proj_file:gsub("%.[Rr][Pp][Pp]$", "")
  local _n, e = lib.write_srt(tr, proj_dir .. sep() .. name .. ".srt")
  if e then warn[#warn + 1] = e else exported = name .. ".srt" end
elseif not proj_dir then
  warn[#warn + 1] = "Project not saved yet: no SRT written next to the session."
end
if res.write_error then warn[#warn + 1] = res.write_error end
-- Petite fenetre qui se ferme seule (clic ou touche : fermeture immediate).
local function flash(text, secs)
  if r.set_action_options then r.set_action_options(1 | 2) end   -- relance pendant l'affichage : remplace
  local W, H = 340, 64
  local l, t, rr, b = r.my_getViewport(0, 0, 0, 0, 0, 0, 0, 0, true)
  gfx.ext_retina = 1
  gfx.init("Samahita", W, H, 0, math.floor((l + rr - W) / 2), math.floor((t + b - H) / 2))
  local t0 = r.time_precise()
  local function loop()
    local c = gfx.getchar()
    if c < 0 or c > 0 or gfx.mouse_cap & 1 == 1 or r.time_precise() - t0 > secs then gfx.quit(); return end
    local k = gfx.ext_retina or 1
    gfx.set(0.16, 0.16, 0.16); gfx.rect(0, 0, gfx.w, gfx.h, 1)
    gfx.setfont(1, "Arial", math.floor(17 * k))
    gfx.set(0.9, 0.9, 0.9)
    local tw, th = gfx.measurestr(text)
    gfx.x, gfx.y = math.floor((gfx.w - tw) / 2), math.floor((gfx.h - th) / 2)
    gfx.drawstr(text)
    gfx.update()
    r.defer(loop)
  end
  loop()
end

if #warn > 0 then
  if exported then table.insert(warn, 1, "SRT exported: " .. exported) end
  msg(table.concat(warn, "\n"))
elseif exported then
  flash("SRT exported: " .. exported, 3)
end
