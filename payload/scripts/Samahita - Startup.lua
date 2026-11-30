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
  r.ShowConsoleMsg("Samahita: ReaPack is not installed, automatic updates are off.\n")
  return
end
r.SetExtState("Samahita", "last_sync", os.date("%Y%m%d"), true)   -- la synchro du jour est celle-ci
r.ReaPack_AddSetRepository("Samahita", INDEX_URL, true, 1, "")
r.ReaPack_ProcessQueue(false)
local t0 = r.time_precise()
local function wait()
  if exists(UPDATE) then run_update()
  elseif r.time_precise() - t0 < 900 then r.defer(wait) end      -- 15 min max (premier telechargement ~500 Mo)
end
r.defer(wait)
