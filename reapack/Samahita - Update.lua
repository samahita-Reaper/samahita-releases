-- @description Samahita - Update (installs the version downloaded by ReaPack)
-- @about
--   ReaPack only DOWNLOADS Samahita into Scripts/Samahita/Samahita/payload/.
--   This action copies each file to the place the installers use, so action IDs,
--   shortcuts, the GLP2026 template and older projects keep working:
--     payload/scripts/*.lua      -> Scripts/AutoSync/
--     payload/effects/<name>/*   -> Effects/<name>/   (never downgrades a plug-in)
--     payload/templates/*.RPP    -> ProjectTemplates/
--     payload/bin/autosync-engine(.exe), ffmpeg/, separation zip -> <REAPER>/AutoSync/
--   Run at REAPER startup by the installers (Scripts/__startup.lua), with
--   SAMAHITA_UPDATE_STARTUP = true : once a day it asks ReaPack to synchronize the
--   Samahita repository only, then installs the new version when it arrives.
--   Run by hand : installs now (or says it is up to date).
--   Does nothing on a development machine where Scripts/AutoSync is a git clone.

local r = reaper
local TITLE = "Samahita - Update"
local STARTUP = SAMAHITA_UPDATE_STARTUP == true
local REPO_NAME = "Samahita"
local INDEX_URL = "https://raw.githubusercontent.com/samahita-Reaper/samahita-releases/main/index.xml"

local HERE = (debug.getinfo(1, "S").source:match("^@(.*[\\/])") or "")
local PAY = HERE .. "payload/"
local okp, PLAT = pcall(dofile, PAY .. "scripts/autosync_platform.lua")
if not okp then
  if not STARTUP then r.ShowMessageBox("Samahita files not found next to this action:\n" .. PAY, TITLE, 0) end
  return
end
local RES = r.GetResourcePath()
local DATA = PLAT.autosync_dir()
local VERSION_FILE = PLAT.join(DATA, "samahita_version.txt")

local function read(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("*a"); f:close(); return s end
local function write(p, s) local f = io.open(p, "wb"); if not f then return false end f:write(s); f:close(); return true end
local function trim(s) return (s or ""):gsub("^%s+", ""):gsub("%s+$", "") end
local function size_of(p) local f = io.open(p, "rb"); if not f then return nil end local n = f:seek("end"); f:close(); return n end

-- copie par blocs (moteurs de ~100 Mo) ; vrai si la copie est complete
local function copy(src, dst)
  local i = io.open(src, "rb"); if not i then return false end
  local o = io.open(dst .. ".part", "wb"); if not o then i:close(); return false end
  while true do
    local b = i:read(1048576); if not b then break end
    o:write(b)
  end
  i:close(); o:close()
  os.remove(dst)
  return os.rename(dst .. ".part", dst) and true or false
end

-- "4.0.12" > "4.0.9"
local function ver_gt(a, b)
  if r.ReaPack_CompareVersions then
    local c = r.ReaPack_CompareVersions(a, b, "")
    if type(c) == "number" then return c > 0 end
  end
  local x, y = {}, {}
  for n in (a or ""):gmatch("%d+") do x[#x + 1] = tonumber(n) end
  for n in (b or ""):gmatch("%d+") do y[#y + 1] = tonumber(n) end
  for k = 1, math.max(#x, #y) do
    local u, v = x[k] or 0, y[k] or 0
    if u ~= v then return u > v end
  end
  return false
end

local function payload_version() return trim(read(PAY .. "VERSION")) end
local function installed_version() return trim(read(VERSION_FILE)) end

-- Machine de developpement : Scripts/AutoSync est le clone git (lien) -> ne rien ecraser.
local function is_dev_clone()
  return PLAT.file_exists(PLAT.join(RES, "Scripts", "AutoSync", "..", ".git", "HEAD"))
end

local function list_dir(dir, want_dirs)
  local out, i = {}, 0
  while true do
    local n = want_dirs and r.EnumerateSubdirectories(dir, i) or r.EnumerateFiles(dir, i)
    if not n then break end
    if n:sub(1, 1) ~= "." then out[#out + 1] = n end
    i = i + 1
  end
  return out
end

-- Version d'un JSFX : nombre apres « v » sur la ligne desc: (meme regle que les installateurs).
local function jsfx_ver(p)
  local s = read(p); if not s then return nil end
  local d = s:match("desc:([^\r\n]*)")
  return d and d:match(" v(%d[%d%.]*)")
end

-- ---------- installation ----------
local function install(report)
  local function log(s) report[#report + 1] = s end
  local stamp = os.date("%Y%m%d-%H%M%S")

  -- 1. scripts
  local sdir = PLAT.join(RES, "Scripts", "AutoSync")
  r.RecursiveCreateDirectory(sdir, 0)
  local n = 0
  for _, f in ipairs(list_dir(PAY .. "scripts")) do
    if f:match("%.lua$") then
      local src, dst = PAY .. "scripts/" .. f, PLAT.join(sdir, f)
      if read(src) ~= read(dst) then
        if copy(src, dst) then n = n + 1 else log("could not write " .. dst) end
      end
    end
  end
  log(n .. " script(s) updated")
  -- actions nouvelles (liste payload/actions.txt) : inscrites dans REAPER, memes IDs que les installateurs
  for line in (read(PAY .. "actions.txt") or ""):gmatch("[^\r\n]+") do
    local f = trim(line)
    if f ~= "" and PLAT.file_exists(PLAT.join(sdir, f)) then r.AddRemoveReaScript(true, 0, PLAT.join(sdir, f), true) end
  end

  -- scripts retires ou renommes : payload/retired.txt = motifs Lua de noms de fichiers ;
  -- action desinscrite puis fichier supprime
  local pats = {}
  for line in (read(PAY .. "retired.txt") or ""):gmatch("[^\r\n]+") do
    local pt = trim(line)
    if pt ~= "" and pt:sub(1, 2) ~= "--" then pats[#pats + 1] = pt end
  end
  for _, f in ipairs(list_dir(sdir)) do
    for _, pt in ipairs(pats) do
      if f:match(pt) then
        local path = PLAT.join(sdir, f)
        r.AddRemoveReaScript(false, 0, path, true)
        os.remove(path)
        log("removed " .. f)
        break
      end
    end
  end

  -- 2. plug-ins JSFX : jamais de retour en arriere ; l'ancienne version est gardee
  local fx = PLAT.join(RES, "Effects")
  for _, name in ipairs(list_dir(PAY .. "effects", true)) do
    if name ~= "presets" then
      for _, f in ipairs(list_dir(PAY .. "effects/" .. name)) do
        local src, ddir = PAY .. "effects/" .. name .. "/" .. f, PLAT.join(fx, name)
        local dst = PLAT.join(ddir, f)
        local same = read(src) == read(dst)
        local vi, vs = jsfx_ver(dst), jsfx_ver(src)
        if not same and not (vi and vs and ver_gt(vi, vs)) then
          r.RecursiveCreateDirectory(ddir, 0)
          if PLAT.file_exists(dst) then
            local old = PLAT.join(RES, "Delta_old_versions", name)
            r.RecursiveCreateDirectory(old, 0)
            copy(dst, PLAT.join(old, f .. "." .. stamp .. ".bak"))
          end
          if copy(src, dst) then log("plug-in " .. name .. (vs and (" v" .. vs) or "")) end
        end
      end
    end
  end

  -- 3. modele de projet
  for _, f in ipairs(list_dir(PAY .. "templates")) do
    local dst = PLAT.join(RES, "ProjectTemplates", f)
    if read(PAY .. "templates/" .. f) ~= read(dst) then
      r.RecursiveCreateDirectory(PLAT.join(RES, "ProjectTemplates"), 0)
      if copy(PAY .. "templates/" .. f, dst) then log("template " .. f) end
    end
  end

  -- 4. moteurs et ffmpeg (seulement ceux livres pour ce systeme par ReaPack)
  r.RecursiveCreateDirectory(DATA, 0)
  local eng = PAY .. "bin/autosync-engine" .. PLAT.EXE
  local dst = PLAT.join(DATA, "autosync-engine" .. PLAT.EXE)
  if PLAT.file_exists(eng) and read(eng) ~= read(dst) then
    if copy(eng, dst) then
      if not PLAT.IS_WIN then os.execute('chmod +x "' .. dst .. '"') end
      log("engine updated")
    else log("could not replace the engine (is a Samahita task running?)") end
  end
  for _, f in ipairs({ "ffmpeg", "ffprobe" }) do
    local src = PAY .. "bin/" .. f .. PLAT.EXE
    local dst = PLAT.join(DATA, "ffmpeg", f .. PLAT.EXE)
    if PLAT.file_exists(src) and size_of(src) ~= size_of(dst) then
      r.RecursiveCreateDirectory(PLAT.join(DATA, "ffmpeg"), 0)
      if copy(src, dst) then
        if not PLAT.IS_WIN then os.execute('chmod +x "' .. dst .. '"') end
        log(f .. " updated")
      end
    end
  end
  -- separation voix / fond : archive decompressee seulement quand elle change (taille)
  local zip = PAY .. "bin/autosync-separation.zip"
  local zsz = size_of(zip)
  local stampf = PLAT.join(DATA, "autosync-separation.stamp")
  if zsz and trim(read(stampf)) ~= tostring(zsz) then
    local dest = PLAT.join(DATA, "autosync-separation")
    local tmp = dest .. ".new"
    if PLAT.IS_WIN then
      PLAT.exec('cmd /c rmdir /s /q "' .. tmp .. '"', 60000)
      r.RecursiveCreateDirectory(tmp, 0)
      PLAT.exec('tar -xf "' .. zip .. '" -C "' .. tmp .. '"', 900000)
    else
      os.execute('rm -rf "' .. tmp .. '"')
      os.execute('/usr/bin/ditto -x -k "' .. zip .. '" "' .. tmp .. '"')
    end
    local exe = PLAT.join(tmp, "autosync-separation", "autosync-separation" .. PLAT.EXE)
    if PLAT.file_exists(exe) then
      if PLAT.IS_WIN then
        PLAT.exec('cmd /c rmdir /s /q "' .. dest .. '"', 120000)
        os.rename(PLAT.join(tmp, "autosync-separation"), dest)
        PLAT.exec('cmd /c rmdir /s /q "' .. tmp .. '"', 60000)
      else
        os.execute('rm -rf "' .. dest .. '" && mv "' .. PLAT.join(tmp, "autosync-separation") .. '" "' .. dest .. '" && rm -rf "' .. tmp .. '"')
      end
      write(stampf, tostring(zsz))
      log("voice / background separation engine updated")
    else
      log("separation engine: archive could not be unpacked")
    end
  end
end

local function apply(manual)
  local pv, iv = payload_version(), installed_version()
  if pv == "" then
    if manual then r.ShowMessageBox("No Samahita version downloaded yet.\nRun Extensions > ReaPack > Synchronize packages.", TITLE, 0) end
    return false
  end
  if is_dev_clone() then
    if manual then r.ShowMessageBox("Scripts/AutoSync is a git clone (development machine): nothing installed.\nDownloaded version: " .. pv, TITLE, 0) end
    return false
  end
  if iv ~= "" and not ver_gt(pv, iv) and not manual then return false end
  local report = {}
  install(report)
  write(VERSION_FILE, pv .. "\n")
  local msg = "Samahita " .. pv .. " installed" .. (iv ~= "" and (" (was " .. iv .. ")") or "") .. ".\n\n" ..
              table.concat(report, "\n") .. "\n\nClose and reopen any Samahita window that is open."
  r.ShowMessageBox(msg, TITLE, 0)
  return true
end

-- Demande a ReaPack de synchroniser le SEUL depot Samahita : l'adresse change chaque jour
-- (parametre ?d=), ce qui declenche sa synchronisation (comportement documente de
-- ReaPack_AddSetRepository : depot nouveau ou adresse modifiee).
local function sync_samahita()
  if not (r.ReaPack_AddSetRepository and r.ReaPack_ProcessQueue) then return false end
  local ok = r.ReaPack_AddSetRepository(REPO_NAME, INDEX_URL .. "?d=" .. os.date("%Y%m%d"), true, 1, "")
  r.ReaPack_ProcessQueue(false)
  return ok
end

if STARTUP then
  apply(false)                                         -- version deja telechargee, pas encore installee
  local today = os.date("%Y%m%d")
  if r.GetExtState("Samahita", "last_sync") ~= today and not is_dev_clone() then
    r.SetExtState("Samahita", "last_sync", today, true)
    if sync_samahita() then
      local before, t0 = payload_version(), r.time_precise()
      local function watch()                         -- attend l'arrivee d'une nouvelle version (10 min max)
        if payload_version() ~= before and payload_version() ~= "" then apply(false); return end
        if r.time_precise() - t0 < 600 then r.defer(watch) end
      end
      r.defer(watch)
    end
  end
else
  apply(true)
end
