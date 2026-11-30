-- autosync_platform.lua — tout ce qui dépend du système, en un seul endroit.
-- Mac ARM (macOS-arm64), Mac Intel (OSX64) et Windows (Win64/Win32), une seule branche.
--
-- Chargement depuis un script placé dans le même dossier :
--   local SCRIPT_DIR = ({reaper.get_action_context()})[2]:match("^(.*[\\/])") or ""
--   local P = dofile(SCRIPT_DIR .. "autosync_platform.lua")
--
-- Les installateurs (Mac et Windows) doivent copier ce fichier à côté des scripts.

local P = {}

-- Seule fonction qui interroge le système. Tout le reste en découle.
-- arch = architecture de REAPER (REAPER Intel sous Rosetta sur un Mac ARM répond "x64").
function P.detect()
  local os_name = (reaper.GetOS and reaper.GetOS()) or ""
  local lo = os_name:lower()
  local is_win = lo:find("^win") ~= nil
  local is_mac = lo:find("osx") ~= nil or lo:find("macos") ~= nil
  local arch = "x64"
  if lo:find("arm64") or lo:find("aarch64") then arch = "arm64"
  elseif lo:find("32") then arch = "x86" end
  return {
    os = os_name, is_win = is_win, is_mac = is_mac, arch = arch,
    sep = is_win and "\\" or "/",
    exe = is_win and ".exe" or "",
  }
end

local I = P.detect()
P.OS, P.ARCH = I.os, I.arch
P.IS_WIN, P.IS_MAC = I.is_win, I.is_mac
P.SEP, P.EXE = I.sep, I.exe

-- ---------- chemins ----------
function P.join(...)
  local parts = {}
  for i, s in ipairs({ ... }) do
    if s and s ~= "" then
      if i > 1 then s = s:gsub("^[\\/]+", "") end
      parts[#parts + 1] = s:gsub("[\\/]+$", "")
    end
  end
  return table.concat(parts, P.SEP)
end

function P.file_exists(p)
  local f = p and io.open(p, "rb"); if f then f:close(); return true end
  return false
end

function P.quote(s) return '"' .. s .. '"' end

-- <REAPER>/AutoSync : réglages, moteurs et ffmpeg livrés par l'installateur
function P.autosync_dir()
  return P.join(reaper.GetResourcePath(), "AutoSync")
end

-- Premier exécutable "name" (+ .exe sous Windows) trouvé dans les dossiers donnés.
function P.find_binary(name, dirs)
  for _, d in ipairs(dirs) do
    local p = P.join(d, name .. P.EXE)
    if P.file_exists(p) then return p end
  end
end

-- Python de développement par défaut (venv ~/venvs/autosync).
function P.python_default()
  if P.IS_WIN then
    return P.join(os.getenv("USERPROFILE") or "C:", "venvs", "autosync", "Scripts", "python.exe")
  end
  return P.join(os.getenv("HOME") or "", "venvs", "autosync", "bin", "python3")
end

-- ---------- commandes ----------
-- Synchrone ; retourne la sortie, ou nil si la commande n'a pas pu tourner.
-- quiet = true : sur Mac, stderr est jeté (sinon mêlé à la sortie).
function P.run(cmd, timeout_ms, quiet)
  if P.IS_WIN then
    local r = reaper.ExecProcess(cmd, timeout_ms or 60000)
    if not r then return nil end
    return r:match("^[^\n]*\n(.*)$") or ""   -- 1re ligne = code de retour
  end
  local h = io.popen(cmd .. (quiet and " 2>/dev/null" or " 2>&1")); if not h then return nil end
  local out = h:read("*a"); h:close(); return out
end

-- Synchrone, sortie ignorée ; vrai si la commande a tourné
-- (Mac : code de retour 0 ; Windows : ExecProcess a pu la lancer).
function P.exec(cmd, timeout_ms)
  if P.IS_WIN then return reaper.ExecProcess(cmd, timeout_ms or 60000) ~= nil end
  return os.execute(cmd .. " >/dev/null 2>&1") == true
end

-- Synchrone, sortie (stdout+stderr) écrite dans le fichier log.
function P.run_to_log(cmd, log)
  if P.IS_WIN then
    -- guillemets englobants : cmd /c retire la 1re et la dernière paire
    return os.execute('"' .. cmd .. ' > "' .. log .. '" 2>&1"')
  end
  return os.execute("( " .. cmd .. ' ) > "' .. log .. '" 2>&1')
end

-- Arrière-plan, sans fenêtre ; rend la main aussitôt.
function P.run_bg(cmd)
  if P.IS_WIN then os.execute('start "" /b cmd /c "' .. cmd .. '"')
  else os.execute(cmd .. " >/dev/null 2>&1 &") end
end

-- Commande d'arrière-plan pour un moteur : variables d'environnement (table nom -> valeur,
-- les vides sont ignorées ; PYTHONUNBUFFERED=1 toujours, pour un log en direct), sortie
-- dans log, code de retour écrit dans done à la fin. Retourne la chaîne à passer à os.execute.
function P.bg_command(cmd, env, log, done)
  local names = {}
  for k, v in pairs(env or {}) do if v and v ~= "" then names[#names + 1] = k end end
  table.sort(names)
  if P.IS_WIN then
    -- cmd.exe : set "VAR=val"& ; & comme séparateur ; %ERRORLEVEL% ; start "" /b = sans fenêtre
    local sets = 'set "PYTHONUNBUFFERED=1"&'
    for _, k in ipairs(names) do sets = sets .. string.format('set "%s=%s"&', k, env[k]) end
    return string.format('start "" /b cmd /c "%s%s > "%s" 2>&1 & echo %%ERRORLEVEL%% > "%s""', sets, cmd, log, done)
  end
  local pre = "PYTHONUNBUFFERED=1 "
  for _, k in ipairs(names) do pre = pre .. k .. "='" .. tostring(env[k]):gsub("'", "'\\''") .. "' " end
  return string.format('( %s%s > "%s" 2>&1 ; echo $? > "%s" ) &', pre, cmd, log, done)
end

function P.run_engine_bg(cmd, env, log, done)
  os.execute(P.bg_command(cmd, env, log, done))
end

-- Terminal visible qui exécute cmd (installation de modules, etc.).
function P.open_terminal(cmd, title)
  if P.IS_WIN then
    os.execute('start "' .. (title or "Samahita") .. '" cmd /k "' .. cmd .. '"')
  else
    local esc = cmd:gsub("\\", "\\\\"):gsub('"', '\\"')
    os.execute("osascript -e 'tell application \"Terminal\" to do script \"" .. esc ..
               "\"' -e 'tell application \"Terminal\" to activate' >/dev/null 2>&1 &")
  end
end

-- Ouvre un dossier dans le Finder / l'Explorateur.
function P.open_folder(p)
  if reaper.CF_ShellExecute then reaper.CF_ShellExecute(p)
  elseif P.IS_WIN then os.execute('explorer "' .. p .. '"')
  else os.execute('open "' .. p .. '"') end
end

-- ---------- ffmpeg ----------
-- Ordre : chemin mémorisé, emplacements connus du système, puis celui livré par
-- l'installateur dans <REAPER>/AutoSync/ffmpeg.
function P.ffmpeg_candidates(remembered)
  local list = {}
  if remembered and remembered ~= "" then list[#list + 1] = remembered end
  if P.IS_WIN then
    list[#list + 1] = "ffmpeg"
    list[#list + 1] = "C:\\ffmpeg\\bin\\ffmpeg.exe"
    local up = os.getenv("USERPROFILE"); if up then list[#list + 1] = P.join(up, "scoop", "shims", "ffmpeg.exe") end
    local pd = os.getenv("ProgramData"); if pd then list[#list + 1] = P.join(pd, "chocolatey", "bin", "ffmpeg.exe") end
  else
    -- /opt/homebrew = Homebrew ARM, /usr/local = Homebrew Intel, /opt/local = MacPorts
    for _, p in ipairs({ "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg" }) do
      list[#list + 1] = p
    end
  end
  list[#list + 1] = P.join(P.autosync_dir(), "ffmpeg", "ffmpeg" .. P.EXE)
  return list
end

-- Premier ffmpeg qui répond à -version ; mémorisé dans l'ExtState (section, "ffmpeg_path").
-- nil = aucun trouvé (le moteur Python cherche alors lui-même).
function P.find_ffmpeg(section)
  section = section or "prep_normalize_split"
  for _, p in ipairs(P.ffmpeg_candidates(reaper.GetExtState(section, "ffmpeg_path"))) do
    if p ~= "" and (not p:find("[\\/]") or P.file_exists(p)) then
      local out = P.run(P.quote(p) .. " -version", 5000)
      if out and out:find("ffmpeg version") then
        reaper.SetExtState(section, "ffmpeg_path", p, true)
        return p
      end
    end
  end
end

-- Premier ffmpeg présent sur le disque, sans le lancer ; "" si aucun.
-- (Sert à passer un chemin explicite au moteur, qui sait aussi s'en passer.)
function P.ffmpeg_path(section)
  section = section or "prep_normalize_split"
  for _, p in ipairs(P.ffmpeg_candidates(reaper.GetExtState(section, "ffmpeg_path"))) do
    if p:find("[\\/]") and P.file_exists(p) then return p end
  end
  return ""
end

-- ffprobe posé à côté de ffmpeg.
function P.ffprobe_for(ffmpeg)
  return (ffmpeg:match("^(.*[/\\])") or "") .. "ffprobe" .. P.EXE
end

-- ---------- moteur AutoSync figé ----------
-- <REAPER>/AutoSync/autosync-engine(.exe), puis les dossiers en plus (ex. dossier du script).
function P.find_engine(extra_dirs)
  local dirs = { P.autosync_dir() }
  for _, d in ipairs(extra_dirs or {}) do dirs[#dirs + 1] = d end
  return P.find_binary("autosync-engine", dirs)
end

-- ---------- clés d'API ----------
-- Mac : Trousseau (service "AutoSync Reaper"). Windows : DPAPI, fichiers chiffrés
-- <REAPER>\AutoSync\secrets\<compte>.txt (écrits par autosync_settings.lua).
-- Les valeurs passent à PowerShell par fichiers temporaires, jamais en argument.
local function shq(str) return "'" .. tostring(str or ""):gsub("'", "'\\''") .. "'" end
local function ps_lit(str) return "'" .. tostring(str or ""):gsub("'", "''") .. "'" end
local function write_all(path, data)
  local f = io.open(path, "wb"); if not f then return false end
  f:write(data or ""); f:close(); return true
end
local function secrets_dir()
  local dir = P.join(P.autosync_dir(), "secrets")
  reaper.RecursiveCreateDirectory(dir, 0)
  return dir
end
local function run_ps_file(ps1)
  local fh = io.popen('powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' .. ps1 .. '"')
  if not fh then return "" end
  local out = fh:read("*a") or ""; fh:close()
  return out
end

function P.secret_get(account)
  if not P.IS_WIN then
    local fh = io.popen("security find-generic-password -s 'AutoSync Reaper' -a " .. shq(account) .. " -w 2>/dev/null")
    if not fh then return "" end
    local out = fh:read("*a") or ""; fh:close()
    return (out:gsub("%s+$", ""))
  end
  local dir = secrets_dir()
  local enc_path = P.join(dir, account .. ".txt")
  if not P.file_exists(enc_path) then return "" end
  local tmp = P.join(dir, account .. ".get.ps1")
  if not write_all(tmp, table.concat({
    "$ErrorActionPreference='Stop'",
    "$enc=[IO.File]::ReadAllText(" .. ps_lit(enc_path) .. ")",
    "$sec=ConvertTo-SecureString $enc",
    "$c=New-Object System.Management.Automation.PSCredential('x',$sec)",
    "[Console]::Out.Write($c.GetNetworkCredential().Password)",
  }, "\r\n")) then return "" end
  local out = run_ps_file(tmp)
  os.remove(tmp)
  return (out:gsub("%s+$", ""))
end

function P.secret_set(account, value)
  if not P.IS_WIN then
    os.execute("security add-generic-password -s 'AutoSync Reaper' -a " .. shq(account) ..
               " -w " .. shq(value) .. " -U 2>/dev/null")
    return true
  end
  local dir = secrets_dir()
  local out_path = P.join(dir, account .. ".txt")
  local tmp_in   = P.join(dir, account .. ".in.tmp")
  local tmp_ps1  = P.join(dir, account .. ".set.ps1")
  if not write_all(tmp_in, value) then return false end
  write_all(tmp_ps1, table.concat({
    "$ErrorActionPreference='Stop'",
    "$plain=[IO.File]::ReadAllText(" .. ps_lit(tmp_in) .. ",[Text.Encoding]::UTF8)",
    "$sec=ConvertTo-SecureString -String $plain -AsPlainText -Force",
    "$enc=ConvertFrom-SecureString -SecureString $sec",
    "[IO.File]::WriteAllText(" .. ps_lit(out_path) .. ",$enc)",
  }, "\r\n"))
  run_ps_file(tmp_ps1)
  os.remove(tmp_in); os.remove(tmp_ps1)
  return P.file_exists(out_path)
end

-- Nom du coffre affiché à l'utilisateur.
P.SECRET_STORE = P.IS_WIN and "encrypted store (Windows DPAPI)" or "Keychain"

-- ---------- polices du système ----------
function P.font_dirs()
  if P.IS_WIN then
    local dirs = { P.join(os.getenv("WINDIR") or "C:\\Windows", "Fonts") }
    local la = os.getenv("LOCALAPPDATA"); if la then dirs[#dirs + 1] = P.join(la, "Microsoft", "Windows", "Fonts") end
    return dirs
  end
  local dirs = { "/System/Library/Fonts", "/System/Library/Fonts/Supplemental", "/Library/Fonts" }
  local h = os.getenv("HOME"); if h then dirs[#dirs + 1] = h .. "/Library/Fonts" end
  return dirs
end

-- Police d'interface par défaut, touche Alt/Option.
P.UI_FONT = P.IS_MAC and "Helvetica" or "Arial"
P.ALT_NAME = P.IS_MAC and "Option" or "Alt"

return P
