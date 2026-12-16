-- autosync_platform.lua — tout ce qui dépend du système, en un seul endroit.
-- Mac ARM (macOS-arm64), Mac Intel (OSX64), Windows (Win64/Win32) et Linux (GetOS = "Other", 14/12 puis 16/12).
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
  -- 16/12 : REAPER Linux repond "Other" a GetOS (mesure sur REAPER 7.86 / Ubuntu 26.04), jamais "linux..." :
  -- l'ancien test lo:find("linux") etait toujours faux, et Linux prenait les branches Mac (cles d'API via
  -- "security" introuvable = perdues, terminal via osascript, polices de /System/Library). REAPER ne tourne
  -- que sous Windows, macOS et Linux : ni Windows ni Mac = Linux.
  local is_linux = not is_win and not is_mac
  local arch = "x64"
  if is_linux then
    -- architecture lue dans GetAppVersion (ex. "7.86/linux-x86_64") ; pas de test "32" (version 7.32...)
    local av = ((reaper.GetAppVersion and reaper.GetAppVersion()) or ""):lower()
    if av:find("aarch64") or av:find("arm64") then arch = "arm64"
    elseif av:find("i686") or av:find("i386") then arch = "x86" end
  elseif lo:find("arm64") or lo:find("aarch64") then arch = "arm64"
  elseif lo:find("32") then arch = "x86" end
  return {
    os = os_name, is_win = is_win, is_mac = is_mac, is_linux = is_linux, arch = arch,
    sep = is_win and "\\" or "/",
    exe = is_win and ".exe" or "",
  }
end

local I = P.detect()
P.OS, P.ARCH = I.os, I.arch
P.IS_WIN, P.IS_MAC, P.IS_LINUX = I.is_win, I.is_mac, I.is_linux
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
-- guillemets simples du shell (Mac / Linux)
local function shq(str) return "'" .. tostring(str or ""):gsub("'", "'\\''") .. "'" end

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

-- ---------- Windows : commande passée par un fichier .cmd ----------
-- (08/12) Une ligne donnée à os.execute est lue par cmd.exe, puis relue par le cmd que
-- lance start. Avec des guillemets imbriqués, un & ^ | < > ( ) dans un chemin
-- (ex. « Nom & Nom ») coupait la commande : le moteur ne démarrait pas, sans
-- log ni fichier done, et Samahita attendait sans fin.
-- Ici la commande est écrite dans un .cmd : chaque ligne n'y est lue qu'une fois, et
-- entre guillemets & ' ( ) ^ restent du texte. Seul % doit être doublé.
-- Le .cmd s'efface lui-même à la fin ; ceux de plus d'un jour (jamais lancés) aussi.
local function bat_escape(s) return (tostring(s or ""):gsub("%%", "%%%%")) end

-- Dossier des .cmd : chemin sans caractère spécial ni accent (il est passé à start).
local function wrapper_dir()
  for _, d in ipairs({ P.join(P.autosync_dir(), "run"), os.getenv("TEMP") or "" }) do
    if d ~= "" and not d:find('[%c&^|<>()%%!"]') and not d:find("[\128-\255]") then
      reaper.RecursiveCreateDirectory(d, 0)
      return d
    end
  end
end

local function purge_old_wrappers(dir)
  local now, i, old = os.time(), 0, {}
  while true do
    local n = reaper.EnumerateFiles(dir, i); if not n then break end
    local t = tonumber(n:match("^bg_(%d+)_.*%.cmd$"))
    if t and now - t > 86400 then old[#old + 1] = n end
    i = i + 1
  end
  for _, n in ipairs(old) do os.remove(P.join(dir, n)) end
end

local _wrapper_n = 0
-- Écrit lines dans un .cmd ; retourne son chemin, ou nil (on garde alors l'ancienne ligne).
-- keep_prompt : terminal interactif (cmd /k), l'invite reste visible.
local function write_wrapper(lines, keep_prompt)
  local dir = wrapper_dir(); if not dir then return nil end
  purge_old_wrappers(dir)
  _wrapper_n = _wrapper_n + 1
  local path = P.join(dir, string.format("bg_%d_%d_%d.cmd", os.time(),
    math.floor((reaper.time_precise() % 1) * 1e6), _wrapper_n))
  local body = { "@echo off", "chcp 65001 >nul" }       -- UTF-8 : chemins avec accents
  for _, l in ipairs(lines) do body[#body + 1] = l end
  if keep_prompt then body[#body + 1] = "@echo on" end
  body[#body + 1] = '(goto) 2>nul & del "%~f0"'          -- s'efface, après la dernière commande
  local f = io.open(path, "wb"); if not f then return nil end
  f:write(table.concat(body, "\r\n") .. "\r\n"); f:close()
  return path
end
P._write_wrapper, P._bat_escape = write_wrapper, bat_escape   -- pour les tests

-- Arrière-plan, sans fenêtre ; rend la main aussitôt.
function P.run_bg(cmd)
  if P.IS_WIN then
    local w = write_wrapper({ bat_escape(cmd) })
    if w then os.execute('start "" /b cmd /c "' .. w .. '"')
    else os.execute('start "" /b cmd /c "' .. cmd .. '"') end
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
    -- (08/12) Fichier .cmd (voir write_wrapper) : un & dans un chemin ne coupe plus rien.
    -- Les clés d'API n'apparaissent plus non plus dans la ligne de commande du processus.
    -- PYTHONUTF8 / PYTHONIOENCODING : la sortie redirigee (> log 2>&1) est en cp1252 sous Windows et plante
    -- sur les caracteres non latins (coche, tirets, accents) -> UTF-8 force pour le moteur et les scripts Python.
    local lines = { 'set "PYTHONUNBUFFERED=1"', 'set "PYTHONUTF8=1"', 'set "PYTHONIOENCODING=utf-8"' }
    for _, k in ipairs(names) do lines[#lines + 1] = string.format('set "%s=%s"', k, bat_escape(env[k])) end
    lines[#lines + 1] = string.format('%s > "%s" 2>&1', bat_escape(cmd), bat_escape(log))
    lines[#lines + 1] = string.format('echo %%ERRORLEVEL%% > "%s"', bat_escape(done))
    local w = write_wrapper(lines)
    if w then return string.format('start "" /b cmd /c "%s"', w) end
    -- Repli (dossier .cmd introuvable) : ancienne ligne, sûre seulement sans & dans les chemins.
    -- cmd.exe : set "VAR=val"& ; & comme séparateur ; %ERRORLEVEL% ; start "" /b = sans fenêtre
    local sets = 'set "PYTHONUNBUFFERED=1"&set "PYTHONUTF8=1"&set "PYTHONIOENCODING=utf-8"&'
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

-- 15/12 : bouton Stop de la chaine Shift+Ctrl+G : ferme le moteur en cours (synchro, R8, sous-titres,
-- titres). Seul le processus du moteur est vise, pas le shell qui l'a lance : celui-ci ecrit alors
-- son fichier "done" (code d'erreur) et la boucle d'attente du script s'arrete d'elle-meme.
-- La separation n'est pas tuee : elle s'arrete proprement par son fichier d'annulation.
-- Retourne vrai si un moteur a ete ferme.
function P.kill_engines()
  if P.IS_WIN then
    local out = reaper.ExecProcess('taskkill /F /T /IM autosync-engine.exe', 10000)
    return out ~= nil and tonumber(out:match("^(%-?%d+)")) == 0
  end
  -- ^/ : le moteur lui-meme (chemin absolu) ; le shell parent ("sh -c ...") n'est pas touche
  return os.execute("a=1; pkill -f '^/.*/AutoSync/autosync-engine( |$)' && a=0; " ..
    "pkill -f '^/.*/engine-py/sync_matcher_V2[.]py' && a=0; exit $a") == true
end

-- Terminal visible qui exécute cmd (installation de modules, etc.).
function P.open_terminal(cmd, title)
  if P.IS_WIN then
    local w = write_wrapper({ bat_escape(cmd) }, true)
    if w then os.execute('start "' .. (title or "Samahita") .. '" cmd /k "' .. w .. '"')
    else os.execute('start "' .. (title or "Samahita") .. '" cmd /k "' .. cmd .. '"') end
  elseif P.IS_LINUX then
    -- 14/12 : terminal du bureau (x-terminal-emulator sous Debian), sinon gnome-terminal / xterm ;
    -- la fenetre reste ouverte a la fin (exec bash)
    local inner = "printf '\\033]0;%s\\007' " .. shq(title or "Samahita") .. "; " .. cmd .. "; exec bash"
    os.execute("( x-terminal-emulator -e bash -c " .. shq(inner) .. " || gnome-terminal -- bash -c " .. shq(inner) ..
               " || xterm -e bash -c " .. shq(inner) .. " ) >/dev/null 2>&1 &")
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
  elseif P.IS_LINUX then os.execute("xdg-open " .. shq(p) .. " >/dev/null 2>&1 &")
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

-- Linux (14/12) : pas de Trousseau commun a tous les bureaux ni sur un serveur -> un fichier par cle,
-- <REAPER>/AutoSync/secrets/<compte>.key, lisible par le seul utilisateur (chmod 600). La valeur est
-- ecrite par Lua, jamais passee en argument d'une commande.
local function linux_key_path(account) return P.join(secrets_dir(), account .. ".key") end

function P.secret_get(account)
  if P.IS_LINUX then
    local f = io.open(linux_key_path(account), "rb"); if not f then return "" end
    local v = f:read("*a") or ""; f:close()
    return (v:gsub("%s+$", ""))
  end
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
  if P.IS_LINUX then
    local path = linux_key_path(account)
    os.execute("umask 077 && : > " .. shq(path) .. " && chmod 600 " .. shq(path))
    if not write_all(path, value) then return false end
    os.execute("chmod 600 " .. shq(path))
    return true
  end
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
P.SECRET_STORE = P.IS_WIN and "encrypted store (Windows DPAPI)" or P.IS_LINUX and "private files (AutoSync/secrets, chmod 600)" or "Keychain"

-- ---------- polices du système ----------
function P.font_dirs()
  if P.IS_WIN then
    local dirs = { P.join(os.getenv("WINDIR") or "C:\\Windows", "Fonts") }
    local la = os.getenv("LOCALAPPDATA"); if la then dirs[#dirs + 1] = P.join(la, "Microsoft", "Windows", "Fonts") end
    return dirs
  end
  if P.IS_LINUX then
    -- polices rangees en sous-dossiers (ex. /usr/share/fonts/truetype/dejavu) : 3 niveaux parcourus
    local dirs, h = {}, os.getenv("HOME")
    local roots = { "/usr/share/fonts", "/usr/local/share/fonts" }
    if h then roots[#roots + 1] = h .. "/.local/share/fonts"; roots[#roots + 1] = h .. "/.fonts" end
    local function walk(d, depth)
      dirs[#dirs + 1] = d
      if depth >= 3 then return end
      local i = 0
      while true do
        local sd = reaper.EnumerateSubdirectories(d, i); if not sd then break end
        walk(d .. "/" .. sd, depth + 1); i = i + 1
      end
    end
    for _, rt in ipairs(roots) do walk(rt, 0) end
    return dirs
  end
  local dirs = { "/System/Library/Fonts", "/System/Library/Fonts/Supplemental", "/Library/Fonts" }
  local h = os.getenv("HOME"); if h then dirs[#dirs + 1] = h .. "/Library/Fonts" end
  return dirs
end

-- Police d'interface par défaut, touche Alt/Option.
P.UI_FONT = P.IS_MAC and "Helvetica" or P.IS_LINUX and "DejaVu Sans" or "Arial"
P.ALT_NAME = P.IS_MAC and "Option" or "Alt"

return P
