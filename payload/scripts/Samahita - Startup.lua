-- @description Samahita - Startup (run by Scripts/__startup.lua; installs and updates Samahita through ReaPack)
-- @about
--   Placed by the Samahita installers in Scripts/AutoSync and run at each REAPER start.
--   First start : adds the "Samahita" repository to ReaPack (automatic install), then
--   waits for ReaPack to download it and runs "Samahita - Update".
--   Next starts : runs "Samahita - Update" (installs a downloaded version; once a day
--   asks ReaPack to check the Samahita repository).
--   Does nothing on a development machine where Scripts/AutoSync is a git clone.

local r = reaper
local RES = r.GetResourcePath()
local UPDATE = RES .. "/Scripts/Samahita/Samahita/Samahita - Update.lua"
local INDEX_URL = "https://raw.githubusercontent.com/samahita-Reaper/samahita-releases/main/index.xml"

local function exists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end
if exists(RES .. "/Scripts/AutoSync/../.git/HEAD") then return end      -- clone git : machine de developpement

local function run_update()
  SAMAHITA_UPDATE_STARTUP = true
  local ok, err = pcall(dofile, UPDATE)
  SAMAHITA_UPDATE_STARTUP = nil
  if not ok then r.ShowConsoleMsg("Samahita update: " .. tostring(err) .. "\n") end
end

if exists(UPDATE) then run_update(); return end

-- premiere fois : depot Samahita ajoute a ReaPack, installation automatique
if not (r.ReaPack_AddSetRepository and r.ReaPack_ProcessQueue) then
  -- 16/12 : fichier present mais extension non chargee = bibliotheque systeme manquante (Linux : libxml2.so.2,
  -- absente d'Ubuntu 25.10+ / 26.04, qui n'ont plus que libxml2.so.16)
  local present, i = false, 0
  while true do
    local f = r.EnumerateFiles(RES .. "/UserPlugins", i); if not f then break end
    if f:lower():find("^reaper_reapack") then present = true; break end
    i = i + 1
  end
  if present then
    local os_ = (r.GetOS() or ""):lower()           -- REAPER Linux repond "Other"
    local linux = not os_:find("^win") and not os_:find("osx") and not os_:find("macos")
    r.ShowConsoleMsg("Samahita: ReaPack is installed but did not load, automatic updates are off.\n" ..
      (linux and "  Missing system library (libxml2.so.2). Close REAPER and run Install_Samahita_Linux.sh again.\n"
             or "  Reinstall ReaPack (reapack.com), then restart REAPER.\n"))
  else
    r.ShowConsoleMsg("Samahita: ReaPack is not installed, automatic updates are off.\n")
  end
  return
end
r.SetExtState("Samahita", "last_sync", os.date("%Y%m%d"), true)   -- la synchro du jour est celle-ci
-- 16/12 : ReaPack ne synchronise un depot ajoute par l'API que s'il est nouveau, desactive ou change d'URL. Si le
-- premier essai a echoue (reseau coupe, checksums refuses par ReaPack Linux + OpenSSL 3...), le depot reste
-- enregistre sans Samahita installe et rien ne se relancait plus jamais : on demande alors une synchronisation.
local known, url, enabled = false, nil, false
if r.ReaPack_GetRepositoryInfo then known, url, enabled = r.ReaPack_GetRepositoryInfo("Samahita") end
r.ReaPack_AddSetRepository("Samahita", INDEX_URL, true, 1, "")
r.ReaPack_ProcessQueue(false)
if known and enabled and url == INDEX_URL then
  local sync = r.NamedCommandLookup("_REAPACK_SYNC")
  if sync and sync ~= 0 then r.Main_OnCommand(sync, 0) end
end
local t0 = r.time_precise()
local function wait()
  if exists(UPDATE) then run_update()
  elseif r.time_precise() - t0 < 900 then r.defer(wait) end      -- 15 min max (premier telechargement ~500 Mo)
end
r.defer(wait)
