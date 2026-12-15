-- Import audio/video files from the current REAPER project folder.
-- Routing:
--   FX/SFX -> FX, Music -> Music, Dialogue/Vocal/Dial* -> Dialogue,
--   "dub"/"dubbing"/"doublage"-named (also Russian дубляж/озвучка) -> Dub,
--   mp4 -> video ("All video..." / "Plan..." = silent editing videos, skipped)
-- Dub and Dialogue imported items are normalized to -20 LUFS-I.
-- Only ONE file per track is imported; if several match, the user picks which one.
--
-- Dub rule:
--   A file is imported to Dub only if its name contains "dub" AND its duration
--   is between 95% and 120% of the Dialogue duration (or the video, if none).
--   Files with "dub" in the name but out of range are ignored (with a warning).
--   An audio file with NO category but a matching duration is offered (Yes/No)
--   for import to Dub.
--   An ElevenLabs-named file of ~ reference duration is likewise offered for Dub.
--   If nothing above fills Dub and no session exists, short ElevenLabs clips can
--   be imported together onto Dub in chronological order (the only multi-file case).
--
-- Dub source, in this order (changed 2026-10-18):
--   1. If another REAPER session (.rpp) exists in the folder OR a sub-folder,
--      ask "Do you want to use the REAPER session to import the dubbing?"
--      (title "Dub Track"). If Yes and several sessions exist, a numbered list
--      lets the user pick one. No / none / cancel -> step 2.
--   2. Otherwise, the Dub audio-file rules above, exactly as before.
--   When a session is chosen, the user picks which tracks to import:
--     * one track  -> its items go straight onto the Dub track (positions kept),
--     * several    -> they are added below the existing tracks.
--   Imported Dub blocks are normalized to -20 LUFS with a single average gain
--   (V4 method, requires SWS).
--
-- No Dialogue audio:
--   If a video is present, offer to use its audio. As before, it is rendered
--   to a WAV on Dialogue (native REAPER "Apply FX", no ffmpeg) and normalized
--   to -20 LUFS. Then the voice/background separation (Separation_voix_fond.lua,
--   model A, frozen engine autosync-separation installed with AutoSync) runs
--   on that WAV in the background, with its own progress window and undo
--   point: the WAV is replaced by the voice on Dialogue (normalized to
--   -20 LUFS) and the rest goes on Music (level unchanged). If the separation
--   cannot run, is cancelled or fails, Dialogue keeps the full audio.

local PROJECT = 0
local LUFS_TARGET = -20.0
-- Tolerance de duree du Dub, ASYMETRIQUE : un doublage francais est
-- generalement PLUS LONG que l'original anglais, jamais plus court.
-- Bornes = [95%, 120%] de la reference (le plus long fichier Dialogue,
-- ou la video s'il n'y en a pas).
local DUB_TOL_UNDER = 0.05  -- -5% en dessous -> plancher a 95%
                            -- (un dub sans le silence de fin de l'original est
                            --  legerement plus court sans etre anormal)
local DUB_TOL_OVER  = 0.20  -- +20% au-dessus -> plafond a 120%

local TRACK_NAMES = {
  fx = "FX",
  music = "Music",
  dialogue = "Dialogue",
  dub = "Dub",
  video = "video",
}

local AUDIO_EXTENSIONS = {
  wav = true,
  wave = true,
  mp3 = true,
}

local VIDEO_EXTENSIONS = {
  mp4 = true,
}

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
local SCRIPT_DIR = ({ reaper.get_action_context() })[2]:match("^(.*[\\/])") or ""
local SEPARATION_SCRIPT = "Separation_voix_fond.lua"
local SEPARATION_MODEL = "A"   -- htdemucs_ft vocals (the user's choice)

-- Mode chaine (autosync_chain.lua, Shift+Ctrl+G, 16/11/2026) : demande dans l'ExtState
-- "AutoSync_chain"/"import_request" ("id|session ou audio|stems ou nostems"). Les messages sont alors
-- gardes pour le compte rendu "AutoSync_chain"/"import_report" ("id|ok ou error|message").
-- 05/12  : dans la chaine Shift+Ctrl+G, pas de fenetre : le texte que ce script affichait part dans la
-- fenetre de la chaine (ExtState AutoSync_chain/progress). gfx remplace par une fenetre invisible (la boucle continue).
local function chain_quiet()
  local txt = {}
  gfx = setmetatable({
    w = 480, h = 170, x = 0, y = 0,
    -- 11/12 : valeurs lues par d'autres fenetres (ex. progression de la separation) : des nombres, pas des fonctions
    mouse_cap = 0, mouse_x = 0, mouse_y = 0, mouse_wheel = 0, mouse_hwheel = 0, texth = 0,
    init = function() end, quit = function() end, getchar = function() return 0 end, showmenu = function() return 0 end,
    measurestr = function() return 0, 0 end,
    drawstr = function(s) s = tostring(s or ""); if s:find("%S") then txt[#txt + 1] = s end end,
    update = function()
      if #txt > 0 then reaper.SetExtState("AutoSync_chain", "progress", "Import: " .. table.concat(txt, " - "), false) end
      txt = {}
    end,
  }, { __index = function() return function() end end })
end
local CHI = nil
local function chain_import_report(status, text)
  if not CHI or CHI.done then return end
  CHI.done = true
  local all = table.concat(CHI.lines, " / ") .. (text and text ~= "" and (" / " .. text) or "")
  -- 14/12 : session a plusieurs pistes = arret de la chaine ; la phrase lue par la chaine est mise en TETE
  -- (le rapport est coupe a 1500 caracteres : en fin de liste, elle pouvait disparaitre)
  if CHI.session_multi then all = CHI.session_multi .. " track(s) imported from session / " .. all end
  reaper.SetExtState("AutoSync_chain", "import_report",
    CHI.id .. "|" .. status .. "|" .. all:gsub("[\r\n|]+", " "):sub(1, 1500), false)
end

local function msg(text, title)
  if CHI then CHI.lines[#CHI.lines + 1] = tostring(text); return end
  reaper.ShowMessageBox(text, title or "Import audio session", 0)
end

-- Yes/No dialog. Returns true if the user clicked Yes.
local function ask_yes_no(text, title)
  -- chaine : video "OCD..." acceptee d'office (comme reaper-mcp) ; audio de la video pour Dialogue
  -- (separation voix / fond) d'office seulement en "No stems" -- en "Stems", la question est posee.
  if CHI and (title == "Video" or (title == "Dialogue missing" and CHI.stems == "nostems")) then
    CHI.lines[#CHI.lines + 1] = (title or "") .. ": yes (chain)"
    return true
  end
  return reaper.ShowMessageBox(text, title or "Import audio session", 4) == 6
end

local function get_project_folder()
  local _, project_file = reaper.EnumProjects(-1, "")
  if project_file and project_file ~= "" then
    local folder = project_file:match("^(.*)[/\\][^/\\]+$")
    if folder and folder ~= "" then
      return folder
    end
  end

  local fallback = reaper.GetProjectPath("")
  if fallback and fallback ~= "" then
    return fallback
  end

  return nil
end

local function join_path(folder, file)
  local sep = PLAT.SEP
  if folder:sub(-1) == "/" or folder:sub(-1) == "\\" then
    return folder .. file
  end
  return folder .. sep .. file
end

local function basename(path)
  return path:match("[^/\\]+$") or path
end

local function get_extension(filename)
  return (filename:match("%.([^%.]+)$") or ""):lower()
end

local function track_name(track)
  local _, name = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
  return name or ""
end

local function find_or_create_track(name)
  local wanted = name:lower()
  local count = reaper.CountTracks(PROJECT)

  for i = 0, count - 1 do
    local track = reaper.GetTrack(PROJECT, i)
    if track_name(track):lower() == wanted then
      return track
    end
  end

  reaper.InsertTrackAtIndex(count, true)
  local track = reaper.GetTrack(PROJECT, count)
  reaper.GetSetMediaTrackInfo_String(track, "P_NAME", name, true)
  return track
end

-- Read-only track lookup by name (case-insensitive).
local function find_track(name)
  local wanted = name:lower()
  for i = 0, reaper.CountTracks(PROJECT) - 1 do
    local track = reaper.GetTrack(PROJECT, i)
    if track_name(track):lower() == wanted then
      return track
    end
  end
  return nil
end

-- True if a track with this name exists and already holds at least one item.
local function track_has_audio(name)
  local track = find_track(name)
  return track ~= nil and reaper.CountTrackMediaItems(track) > 0
end

-- Read the duration (seconds) of a media file on disk, without importing it.
local function media_file_length(path)
  if not reaper.PCM_Source_CreateFromFile then
    return nil
  end
  local source = reaper.PCM_Source_CreateFromFile(path)
  if not source then
    return nil
  end
  local length = reaper.GetMediaSourceLength(source)
  reaper.PCM_Source_Destroy(source)
  if length and length > 0 then
    return length
  end
  return nil
end

-- Nom de doublage (reaper-mcp, sources.DUB_NAME) : dub / dubbing / doublage, et en
-- russe дубляж / дубл... / озвучка. lower() de Lua ne touche pas au cyrillique :
-- formes en minuscules, avec majuscule initiale et tout en majuscules.
local DUB_WORDS = { "dub", "doublage", "дубл", "Дубл", "ДУБЛ", "озвуч", "Озвуч", "ОЗВУЧ" }
local function has_dub_word(name)
  local lower = name:lower()
  for _, w in ipairs(DUB_WORDS) do
    if lower:find(w, 1, true) or name:find(w, 1, true) then return true end
  end
  return false
end

-- Video de montage sans son (reaper-mcp, sources.SILENT_VIDEO) : "All video...",
-- "Plan..." en debut de nom. Jamais importee.
-- Regles communes AutoSync / reaper-mcp (28/11) : "All titles" ignoree partout ; video de
-- montage = "All Video" ou "Plan" n'importe ou dans le nom (debut de mot) ; "All Video" passe avant "Plan".
local function is_titles_video(filename)
  return filename:lower():gsub("[%s_%-%.]+", " "):find("%f[%a]all ?titles?%f[%A]") ~= nil
end
local function is_silent_video(filename)
  local lower = filename:lower()
  lower = lower:gsub("[%s_%-%.]+", " ")   -- "All_video", "All-video" (25/11)
  if lower:find("%f[%a]all ?titles?%f[%A]") then return false end
  return lower:find("%f[%a]all ?videos?%f[%A]") ~= nil or lower:find("%f[%a]plan") ~= nil
end

-- Intervention / voix secondaire (reaper-mcp, sources.parse_voice_file) :
-- "<mot voix dans n'importe quelle langue><n> <moment>", ex. "Voix1 2m10",
-- "Voice2 01:23", "Голос1". Le mot n'est pas verifie : seuls comptent un numero
-- (1 ou 2 chiffres) colle au mot, puis rien ou un separateur. Renvoie le numero.
-- Moment de placement ecrit dans le nom d'un fichier Dub (choix "Audio files" de la chaine 18/11).
-- Mot (separe par espace, _ ou parentheses) : "2m10", "2m10s", "1h02m10", "1h02m10s", "130s",
-- "01-23" / "01.23" (min-s), "00-01-23" / "00.01.23" (h-min-s). Le dernier trouve compte.
-- Une date "2025-03-12" n'est pas un temps (premier nombre de 4 chiffres). Renvoie des secondes ou nil.
-- Format "T" (05/12) : T00:01:23.456 -> heures, minutes, secondes, millisecondes facultatives ; separateurs
-- ":" "-" "." "_" (":" est interdit dans un nom de fichier Windows : T00-01-23.456, T00.01.23.456, T00_01_23_456).
-- "T" en debut de mot (pas apres une lettre). Le dernier trouve compte ; passe avant les autres formats.
local function t_code(stem)
  local found, init = nil, 1
  while true do
    local s, e, h, m, sec = stem:find("[Tt](%d%d?)[:%-%._](%d%d)[:%-%._](%d%d)", init)
    if not s then break end
    local prev = s > 1 and stem:sub(s - 1, s - 1) or ""
    if not prev:match("%a") and tonumber(m) < 60 and tonumber(sec) < 60 then
      local ms = stem:sub(e + 1):match("^[%.,_](%d%d?%d?)%f[%D]")
      found = tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(sec) + (ms and tonumber(ms) / 10 ^ #ms or 0)
    end
    init = e + 1
  end
  return found
end

local function time_in_name(filename)
  local stem = filename:gsub("%.[^.]*$", "")
  local tc = t_code(stem)
  if tc then return tc end
  local found
  for tok in stem:gmatch("[^%s_%(%)%[%]]+") do
    local t = tok:lower()
    local h, m, sec
    h, m, sec = t:match("^(%d+)h(%d%d?)m(%d%d?)s?$")
    if not h then m, sec = t:match("^(%d+)m(%d%d?)s?$") end
    if not m and not h then sec = t:match("^(%d+)s$") end
    if not sec then h, m, sec = t:match("^(%d%d?)[%-%.](%d%d)[%-%.](%d%d)$") end
    if not sec then m, sec = t:match("^(%d%d?)[%-%.](%d%d)$") end
    local only_s = sec and not m and not h
    if sec and (only_s or tonumber(sec) < 60) and (not h or tonumber(m) < 60) then
      found = (tonumber(h) or 0) * 3600 + (tonumber(m) or 0) * 60 + tonumber(sec)
    end
  end
  return found
end

-- Numero d'ordre dans le nom d'un fichier Dub (25/11) : "Dub01", "01dub", "Dub_2", "FR dub 3"...
-- Le DERNIER groupe de 1 a 3 chiffres compte ; un groupe de 4 chiffres ou plus (n° de video OCD-15695,
-- annee) est ignore. Renvoie le numero ou nil.
local function order_in_name(filename)
  local stem = filename:gsub("%.[^.]*$", ""):lower()
  -- 1. numero colle au mot "dub" : "dub01", "dub_3", "dub 12", "01dub", "2-dub"
  local d = stem:match("dub[%s_%-%.]*(%d%d?%d?)%f[%D]") or stem:match("%f[%d](%d%d?%d?)[%s_%-%.]*dub")
  if d then return tonumber(d) end
  -- 2. sinon le dernier groupe de 1 a 3 chiffres, sans les dates (2025-03-12) ni les versions (v2)
  stem = stem:gsub("%d%d%d%d[%-%._]%d%d[%-%._]%d%d", " "):gsub("%f[%w]v%d+%f[%W]", " ")
  local found
  for g in stem:gmatch("%d+") do
    if #g <= 3 then found = tonumber(g) end
  end
  return found
end

local DUB_ORDER_GAP = 1.0   -- s entre deux fichiers Dub poses dans l'ordre (la synchro les replace ensuite)

local function voice_file_number(filename)
  local stem = filename:gsub("%.[^.]*$", ""):match("^%s*(.-)%s*$")
  local label, n, rest = stem:match("^([^%d%s_%-%.%(%)]+)%s*[_ %-]?(%d%d?)(.*)$")
  if not label then return nil end
  if rest ~= "" and not rest:match("^[%s_%-]") then return nil end   -- 3e chiffre ou suffixe colle
  local l = label:lower()
  for _, w in ipairs({ "dialog", "music", "musique", "fx", "effect", "dub", "mix" }) do
    if l:find(w, 1, true) then return nil end
  end
  n = tonumber(n)
  return n >= 1 and n or nil
end

local function classify_audio(filename)
  local lower = filename:lower()

  if lower:find("sfx", 1, true) or lower:find("fx", 1, true) then
    return "fx"
  end
  if lower:find("music", 1, true) then
    return "music"
  end
  -- Piste Dialogue : on accepte "vocal" et toute abreviation de "dialogue"
  -- d'au moins 4 lettres (dial, dialo, dialog, dialogu, dialogue). Comme
  -- toutes ces formes CONTIENNENT "dial", un seul test suffit.
  -- %f[%a] est une frontiere de mot : "dial" doit commencer un mot, sinon
  -- "radial" ou "medial" seraient pris pour du dialogue.
  -- "Voice" (mot entier) aussi, comme reaper-mcp ; "Voix1 2m10" est une
  -- intervention, ecartee avant (voice_file_number).
  if lower:find("%f[%a]dial") or lower:find("%f[%a]vocal") or lower:find("%f[%a]voice%f[^%a]") then
    return "dialogue"
  end
  if has_dub_word(filename) then
    return "dub"
  end

  -- Audio that matches none of the categories is returned as "unknown".
  return nil
end

-- An ElevenLabs export is recognized by "elevenlabs" in its file name.
local function is_elevenlabs(filename)
  return filename:lower():find("elevenlabs", 1, true) ~= nil
end

-- Returns buckets (categorized audio + video), a list of uncategorized audio
-- files, a list of ElevenLabs-named audio files, and the silent editing videos
-- that were left out, the interventions ("Voix1 2m10") and the renders of
-- this project (name starting with the project's name), both left out too.
-- Media are searched in the session folder AND its sub-folders (user 2026-11-07:
-- "All Dialogue / All Music / video" in a sub-folder were missed). Folders that
-- hold a .rpp are skipped (their media belong to that session, imported via the
-- session question), as are technical folders. Entries are paths RELATIVE to
-- the session folder; the category is decided on the file name alone.
local MEDIA_SKIP_DIRS = { backups = true, peaks = true, autosync = true, media = true, ["audio files"] = true }
local MEDIA_MAX_DEPTH = 4             -- 15/12 : 4 niveaux de sous-dossiers (avant 2)

local function list_media_files(folder)
  local out = {}
  local SEP = PLAT.SEP
  local function walk(dir, rel, depth)
    local files, has_rpp = {}, false
    local i = 0
    while true do
      local f = reaper.EnumerateFiles(dir, i)
      if not f then break end
      if get_extension(f) == "rpp" then has_rpp = true end
      files[#files + 1] = f
      i = i + 1
    end
    if depth > 0 and has_rpp then return end
    for _, f in ipairs(files) do
      out[#out + 1] = { rel = (rel ~= "" and (rel .. SEP) or "") .. f, name = f }
    end
    if depth >= MEDIA_MAX_DEPTH then return end
    local j = 0
    while true do
      local d = reaper.EnumerateSubdirectories(dir, j)
      if not d then break end
      if not MEDIA_SKIP_DIRS[d:lower()] and d:sub(1, 1) ~= "." then
        walk(join_path(dir, d), (rel ~= "" and (rel .. SEP) or "") .. d, depth + 1)
      end
      j = j + 1
    end
  end
  walk(folder, "", 0)
  return out
end

-- 15/12 : une video de montage se reconnait a son SON, pas a son nom : pas de piste audio, ou une piste
-- audio vide (pic a -inf). Regle les cas ou toutes les videos portent "OCD" / "VP", et les noms trompeurs
-- ("Planet..."). Mesure du pic sur la premiere minute, gardee en memoire (chemin + taille du fichier).
-- Renvoie true (son), false (muette) ou nil (mesure impossible : on garde alors la regle des noms).
local function video_has_sound(path)
  if not (reaper.CalculateNormalization and reaper.PCM_Source_CreateFromFile) then return nil end
  local f = io.open(path, "rb"); if not f then return nil end
  local size = f:seek("end"); f:close()
  local key = path:gsub("[=%[%]\r\n]", "_") .. "|" .. tostring(size)
  local c = reaper.GetExtState("Samahita_video_sound", key)
  if c == "1" then return true elseif c == "0" then return false end
  local src = reaper.PCM_Source_CreateFromFile(path); if not src then return nil end
  local res
  if (reaper.GetMediaSourceNumChannels(src) or 0) < 1 then
    res = false                                         -- aucune piste audio
  else
    local len = reaper.GetMediaSourceLength(src) or 0
    -- gain pour amener le pic a 0 dBFS : silence -> 0, infini, NaN ou tres grand selon le cas
    local g = reaper.CalculateNormalization(src, 2, 0, 0, math.min(len, 60))
    res = (g ~= nil and g == g and g > 0 and g < 1e5)   -- pic au-dessus de -100 dBFS = du son
  end
  reaper.PCM_Source_Destroy(src)
  reaper.SetExtState("Samahita_video_sound", key, res and "1" or "0", true)
  return res
end

local function collect_files(folder)
  local buckets = {
    fx = {},
    music = {},
    dialogue = {},
    dub = {},
    video = {},
  }
  local unknown = {}
  local eleven = {}
  local silent = {}
  local voices = {}
  local own = {}
  -- Rendus du projet lui-meme ("<code>==<titre>....wav") : jamais importes.
  local _, projfn = reaper.EnumProjects(-1, "")
  local proj_stem = ((projfn or ""):match("([^/\\]+)$") or ""):gsub("%.[^.]*$", ""):lower()

  for _, entry in ipairs(list_media_files(folder)) do
    local file, name = entry.rel, entry.name
    local ext = get_extension(name)
    if AUDIO_EXTENSIONS[ext] and #proj_stem >= 6 and name:lower():find(proj_stem, 1, true) == 1 then
      table.insert(own, file)
    elseif AUDIO_EXTENSIONS[ext] and voice_file_number(name) then
      table.insert(voices, file)
    elseif AUDIO_EXTENSIONS[ext] then
      local key = classify_audio(name)
      if key then
        table.insert(buckets[key], file)
      elseif is_elevenlabs(name) then
        table.insert(eleven, file)
      else
        table.insert(unknown, file)
      end
    elseif VIDEO_EXTENSIONS[ext] and is_titles_video(name) then
      -- "All titles" : ignoree partout (28/11)
    elseif VIDEO_EXTENSIONS[ext] then
      local snd = video_has_sound(join_path(folder, file))   -- 15/12 : le son d'abord, le nom en secours
      if snd == nil then snd = not is_silent_video(name) end
      if not snd then
        table.insert(silent, file)
      else
        table.insert(buckets.video, file)
      end
    end
  end

  for _, list in pairs(buckets) do
    table.sort(list, function(a, b) return a:lower() < b:lower() end)
  end
  table.sort(unknown, function(a, b) return a:lower() < b:lower() end)
  table.sort(eleven, function(a, b) return a:lower() < b:lower() end)

  return buckets, unknown, eleven, silent, voices, own
end

-- Reference duration for the Dub 95-120% test: longest Dialogue file, else longest video.
local function reference_length(folder, buckets)
  local function max_len(list)
    local best = nil
    for _, f in ipairs(list) do
      local l = media_file_length(join_path(folder, f))
      if l and (not best or l > best) then
        best = l
      end
    end
    return best
  end

  local ref = max_len(buckets.dialogue)
  if ref then
    return ref, "Dialogue"
  end

  ref = max_len(buckets.video)
  if ref then
    return ref, "video"
  end

  return nil, nil
end

local function within_tolerance(length, ref_len)
  return length >= ref_len * (1 - DUB_TOL_UNDER)
     and length <= ref_len * (1 + DUB_TOL_OVER)
end

-- Keep only "dub"-named files whose duration is within 95-120% of the reference.
-- Mutates buckets.dub to the kept files. Returns a list of warning strings.
local function apply_dub_selection(folder, buckets, ref_len, ref_src)
  local warnings = {}
  local dub_files = buckets.dub

  if #dub_files == 0 then
    return warnings
  end

  if not ref_len then
    table.insert(warnings,
      "No reference duration (no Dialogue, no video): the Dub file(s) are " ..
      "imported without the duration check.")
    return warnings
  end

  local within = {}
  local outside = {}
  for _, f in ipairs(dub_files) do
    local l = media_file_length(join_path(folder, f))
    if l and within_tolerance(l, ref_len) then
      within[#within + 1] = f
    elseif l then
      outside[#outside + 1] = string.format(
        "  - %s (%.1fs vs %s reference %.1fs, diff %+.0f%%)",
        f, l, ref_src, ref_len, (l / ref_len - 1) * 100)
    else
      outside[#outside + 1] = "  - " .. f .. " (unreadable duration)"
    end
  end

  buckets.dub = within

  if #outside > 0 then
    table.insert(warnings,
      "Dub file(s) ignored (outside +/-15% of the " .. ref_src .. " duration):\n" ..
      table.concat(outside, "\n"))
  end

  return warnings
end

-- Uncategorized audio whose duration matches the reference (+/-15%): ask the user
-- whether to import it to Dub. Accepted files are appended to buckets.dub.
local function offer_unknown_as_dub(folder, buckets, unknown, ref_len, ref_src)
  if not ref_len then
    return
  end

  for _, f in ipairs(unknown) do
    local l = media_file_length(join_path(folder, f))
    if l and within_tolerance(l, ref_len) then
      local prompt = string.format(
        "The file:\n  %s\n\nhas no category (no fx/sfx, music, dialogue, dub) " ..
        "but its duration (%.1fs) matches the %s reference (%.1fs, diff %+.0f%%).\n\n" ..
        "Import it onto the Dub track?",
        f, l, ref_src, ref_len, (l / ref_len - 1) * 100)
      if ask_yes_no(prompt, "Uncategorized file") then
        buckets.dub[#buckets.dub + 1] = f
        return  -- one file per track: stop after the first accepted file
      end
    end
  end
end

-- Full-length ElevenLabs file (~ reference duration): offer it as the Dub.
local function offer_elevenlabs_full(folder, buckets, eleven, ref_len, ref_src)
  if not ref_len then
    return
  end

  for _, f in ipairs(eleven) do
    local l = media_file_length(join_path(folder, f))
    if l and within_tolerance(l, ref_len) then
      local prompt = string.format(
        "The ElevenLabs file:\n  %s\n\nhas about the same duration (%.1fs) as the %s " ..
        "reference (%.1fs, diff %+.0f%%).\n\nImport it onto the Dub track?",
        f, l, ref_src, ref_len, (l / ref_len - 1) * 100)
      if ask_yes_no(prompt, "ElevenLabs file") then
        buckets.dub[#buckets.dub + 1] = f
        return
      end
    end
  end
end

-- ElevenLabs "segments" = short ElevenLabs files (below the reference tolerance,
-- or all of them if no reference). Sorted chronologically by name (ElevenLabs
-- timestamped names sort by time).
local function elevenlabs_segments(folder, eleven, ref_len)
  local segs = {}
  for _, f in ipairs(eleven) do
    if not ref_len then
      segs[#segs + 1] = f
    else
      local l = media_file_length(join_path(folder, f))
      if l and l < ref_len * (1 - DUB_TOL_UNDER) then   -- (DUB_TOLERANCE n'existait plus : plantage)
        segs[#segs + 1] = f
      end
    end
  end
  table.sort(segs, function(a, b) return a:lower() < b:lower() end)
  return segs
end

-- ─── Import tracks from another REAPER session (.rpp) ───────────────────────

-- Other .rpp sessions in the project folder AND its sub-folders, excluding the
-- open session. Depth is limited and folders that never hold a useful session
-- are skipped: an editing folder can contain thousands of media files.
-- (.rpp-bak backups are excluded by their extension.)
local RPP_SKIP_DIRS = { backups = true, peaks = true, autosync = true }
local RPP_MAX_DEPTH = 4

local function norm_path(p)
  return ((p or ""):gsub("\\", "/"):lower())
end

local function list_rpp_files_recursive(root, current_path)
  local found = {}
  local current = norm_path(current_path)
  local function walk(dir, rel, depth)
    local i = 0
    while true do
      local f = reaper.EnumerateFiles(dir, i)
      if not f then break end
      if get_extension(f) == "rpp" then
        local full = join_path(dir, f)
        if norm_path(full) ~= current then
          found[#found + 1] = { full = full, rel = (rel ~= "" and (rel .. "/") or "") .. f }
        end
      end
      i = i + 1
    end
    if depth >= RPP_MAX_DEPTH then return end
    local j = 0
    while true do
      local d = reaper.EnumerateSubdirectories(dir, j)
      if not d then break end
      if not RPP_SKIP_DIRS[d:lower()] and d:sub(1, 1) ~= "." then
        walk(join_path(dir, d), (rel ~= "" and (rel .. "/") or "") .. d, depth + 1)
      end
      j = j + 1
    end
  end
  walk(root, "", 0)
  table.sort(found, function(a, b) return a.rel:lower() < b.rel:lower() end)
  return found
end

local function find_project_by_path(path)
  local i = 0
  while true do
    local p, fn = reaper.EnumProjects(i, "")
    if not p then return nil end
    if fn and fn ~= "" and fn:lower() == path:lower() then
      return p
    end
    i = i + 1
  end
end

local function project_is_open(proj)
  local i = 0
  while true do
    local p = reaper.EnumProjects(i, "")
    if not p then return false end
    if p == proj then return true end
    i = i + 1
  end
end

local function project_track_names(proj)
  local names = {}
  local count = reaper.CountTracks(proj)
  for i = 0, count - 1 do
    local track = reaper.GetTrack(proj, i)
    local _, nm = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
    names[#names + 1] = nm or ""
  end
  return names
end

-- Show the track list, then ask which indices to import. Returns a list of
-- 1-based indices, or nil to cancel.
local function choose_tracks_dialog(names, session_label)
  if #names == 0 then
    msg("The selected session contains no tracks.", "Empty session")
    return nil
  end

  local lines = {}
  for i, nm in ipairs(names) do
    lines[#lines + 1] = string.format("%d) %s", i, (nm ~= "" and nm or "(no name)"))
  end
  msg(
    "Tracks in: " .. session_label .. "\n\n" ..
    table.concat(lines, "\n") ..
    "\n\nOn the next screen, enter the numbers to import\n(e.g. 1 3 4) or 'all'.",
    "Available tracks")

  local ok, csv = reaper.GetUserInputs("Import tracks", 1,
    "Numbers (e.g. 1 3) or all", "all")
  if not ok then return nil end

  csv = csv:gsub("%s", "")
  local chosen = {}

  if csv == "" or csv:lower() == "all" then
    for i = 1, #names do chosen[#chosen + 1] = i end
    return chosen
  end

  local seen = {}
  for num in csv:gmatch("%d+") do
    local idx = tonumber(num)
    if idx and idx >= 1 and idx <= #names and not seen[idx] then
      seen[idx] = true
      chosen[#chosen + 1] = idx
    end
  end

  if #chosen == 0 then
    msg("No valid number. Import cancelled.", "Import cancelled")
    return nil
  end

  table.sort(chosen)
  return chosen
end

-- Session tracks: which hold a video (.mp4/.mov) and which hold only audio.
-- Empty tracks (folders, unused) are ignored. Rules (user 2026-11-07):
--   one track                      -> imported directly (onto Dub);
--   video track(s) + ONE audio     -> the audio track directly onto Dub;
--   otherwise (incl. video + several audio tracks) -> the track list + choice, as before.
-- Returns (indices, note) or nil when the user must choose.
local SESSION_VIDEO_EXT = { mp4 = true, mov = true }

local function auto_session_tracks(proj, names)
  local audio, video = {}, {}
  for i = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, i)
    local n = reaper.CountTrackMediaItems(tr)
    local is_video = false
    for k = 0, n - 1 do
      local take = reaper.GetActiveTake(reaper.GetTrackMediaItem(tr, k))
      local src = take and reaper.GetMediaItemTake_Source(take)
      while src and reaper.GetMediaSourceType(src, "") == "SECTION" do
        local parent = reaper.GetMediaSourceParent(src); if not parent then break end; src = parent
      end
      local fn = src and reaper.GetMediaSourceFileName(src, "") or ""
      local ext = get_extension(fn)
      if SESSION_VIDEO_EXT[ext] or (src and reaper.GetMediaSourceType(src, "") == "VIDEO") then
        is_video = true; break
      end
    end
    if n > 0 then
      if is_video then video[#video + 1] = i + 1 else audio[#audio + 1] = i + 1 end
    end
  end
  local function label(idx) local nm = names[idx]; return (nm and nm ~= "") and nm or ("track " .. idx) end
  if #video == 0 and #audio == 1 then
    return audio, nil
  end
  if #video > 0 and #audio == 1 then
    local v, a = {}, {}
    for _, i in ipairs(video) do v[#v + 1] = label(i) end
    for _, i in ipairs(audio) do a[#a + 1] = label(i) end
    return audio, string.format("Session: video track skipped (%s); audio track imported onto Dub: %s.",
                                table.concat(v, ", "), table.concat(a, ", "))
  end
  return nil
end

-- Open the .rpp in a temporary tab, read the chosen tracks' state chunks,
-- close the tab, and restore the original project. Returns a list of chunks.
local function grab_tracks_from_rpp(path)
  local orig_proj = reaper.EnumProjects(-1, "")

  reaper.Main_OnCommand(40859, 0)  -- New project tab (empty, becomes active)
  local empty_tab = reaper.EnumProjects(-1, "")
  reaper.Main_openProject("noprompt:" .. path)

  local other_proj = find_project_by_path(path)
  if not other_proj then
    if empty_tab and empty_tab ~= orig_proj and project_is_open(empty_tab) then
      reaper.SelectProjectInstance(empty_tab)
      reaper.Main_OnCommand(40860, 0)  -- Close current project tab
    end
    reaper.SelectProjectInstance(orig_proj)
    msg("Cannot open the session:\n" .. path, "Error")
    return {}
  end

  local names = project_track_names(other_proj)
  local chosen, note = auto_session_tracks(other_proj, names)
  if not chosen then chosen = choose_tracks_dialog(names, basename(path)) end

  local chunks = {}
  if chosen then
    for _, idx in ipairs(chosen) do
      local track = reaper.GetTrack(other_proj, idx - 1)
      if track then
        local ok, chunk = reaper.GetTrackStateChunk(track, "", false)
        if ok and chunk and chunk ~= "" then
          chunks[#chunks + 1] = chunk
        end
      end
    end
  end

  -- Close the tab we opened (and any leftover empty tab), then restore original.
  if other_proj ~= orig_proj and project_is_open(other_proj) then
    reaper.SelectProjectInstance(other_proj)
    reaper.Main_OnCommand(40860, 0)
  end
  if empty_tab and empty_tab ~= orig_proj and empty_tab ~= other_proj
     and project_is_open(empty_tab) then
    reaper.SelectProjectInstance(empty_tab)
    reaper.Main_OnCommand(40860, 0)
  end
  reaper.SelectProjectInstance(orig_proj)

  return chunks, note
end

-- Dub, step 1: offer to import the Dub from another REAPER session found in the
-- folder or a sub-folder. Returns (chunks, session_label); empty chunks = no
-- session import (none found, declined, or cancelled) -> the caller falls back
-- to the Dub audio-file rules.
local function offer_session_for_dub(folder)
  local _, project_file = reaper.EnumProjects(-1, "")
  local rpps = list_rpp_files_recursive(folder, project_file)
  if #rpps == 0 then
    return {}, nil
  end
  if CHI and (CHI.dub == "audio" or CHI.dub == "files" or CHI.dub == "manual") then return {}, nil end   -- chaine : pas de session

  -- Une seule question, volontairement simple (demande utilisateur 2026-10-19).
  if not (CHI and (CHI.dub == "session" or CHI.dub == "session_files" or CHI.dub == "session_manual")) and not ask_yes_no("Do you want to use the REAPER session to import the dubbing?",
                    "Dub Track") then
    return {}, nil
  end

  local chosen = rpps[1]
  -- chaine : session deja choisie dans la fenetre AutoSync (21/11)
  local pre
  if CHI and CHI.session_rel then
    for _, x in ipairs(rpps) do if x.rel == CHI.session_rel then pre = x end end
  end
  if pre then
    chosen = pre
  elseif #rpps > 1 then
    -- Plusieurs sessions : une seule liste sous la souris, on clique sur la bonne (21/11 ;
    -- avant : liste dans un message puis numero a taper). Clic a cote = aucune session.
    -- pas de titre grise ni de separateur dans le menu : le numero renvoye = la ligne cliquee
    local items = {}
    for _, r in ipairs(rpps) do
      items[#items + 1] = (r.rel:gsub("|", "/"):gsub("^[#!<>]", " %0"))
    end
    items[#items + 1] = "Cancel (no session)"
    local mx, my = reaper.GetMousePosition()
    gfx.init("Samahita - Dub session", 0, 0, 0, mx, my)
    if reaper.JS_Window_Find then
      local hw = reaper.JS_Window_Find("Samahita - Dub session", true)
      if hw then reaper.JS_Window_SetOpacity(hw, "ALPHA", 0) end
    end
    gfx.x, gfx.y = 0, 0
    local pick = gfx.showmenu(table.concat(items, "|"))
    gfx.quit()
    if pick < 1 or pick > #rpps then
      return {}, nil
    end
    chosen = rpps[pick]
  end

  local chunks, note = grab_tracks_from_rpp(chosen.full)
  return chunks, chosen.rel, note
end

-- Insert imported track chunks at the bottom of the current project.
-- Returns the list of inserted MediaTrack pointers.
local function insert_track_chunks(chunks)
  local inserted = {}
  for _, chunk in ipairs(chunks) do
    local idx = reaper.CountTracks(PROJECT)
    reaper.InsertTrackAtIndex(idx, false)
    local track = reaper.GetTrack(PROJECT, idx)
    if track and reaper.SetTrackStateChunk(track, chunk, false) then
      inserted[#inserted + 1] = track
    end
  end
  return inserted
end

-- Single imported track: drop its items straight onto `target` (positions kept),
-- via a temporary track that is then removed. Returns the moved items.
local function move_chunk_items_to_track(chunk, target)
  local idx = reaper.CountTracks(PROJECT)
  reaper.InsertTrackAtIndex(idx, false)
  local temp = reaper.GetTrack(PROJECT, idx)
  if not temp then return {} end
  if not reaper.SetTrackStateChunk(temp, chunk, false) then
    reaper.DeleteTrack(temp)
    return {}
  end

  local temp_items = {}
  for i = 0, reaper.CountTrackMediaItems(temp) - 1 do
    temp_items[#temp_items + 1] = reaper.GetTrackMediaItem(temp, i)
  end

  local moved = {}
  for _, it in ipairs(temp_items) do
    if reaper.MoveMediaItemToTrack(it, target) then
      moved[#moved + 1] = it
    end
  end

  reaper.DeleteTrack(temp)
  return moved
end

-- ─── Build Dialogue audio from a video (native REAPER render, no ffmpeg) ─────

-- Copy the video items onto the Dialogue track, then render their audio with
-- "Apply track/take FX to items" + "Crop to active take" (V4 method). The
-- rendered take is a WAV (format = Preferences > Media > Apply FX/glue).
-- Returns (items, nil) on success, or (nil, error_message).
local function build_dialogue_from_video(dialogue_track, video_items)
  if not video_items or #video_items == 0 then
    return nil, "no video item available."
  end

  -- 1) Copy each video item (faithful chunk copy) onto the Dialogue track.
  local copies = {}
  for _, item in ipairs(video_items) do
    local ni = reaper.AddMediaItemToTrack(dialogue_track)
    local _, chunk = reaper.GetItemStateChunk(item, "", false)
    if chunk and chunk ~= "" then
      -- 12/12 : sans les identifiants (IGUID / GUID) de l'original, REAPER en donne de nouveaux.
      -- Avant, la copie gardait le GUID de la video : a la fin de la separation, l'item cherche par
      -- ce GUID etait la VIDEO (piste Video, avant Dialogue), qui etait supprimee.
      chunk = chunk:gsub("\n%s*IGUID [^\n]*", ""):gsub("\n%s*GUID [^\n]*", "")
      reaper.SetItemStateChunk(ni, chunk, false)
      copies[#copies + 1] = ni
    end
  end
  if #copies == 0 then
    return nil, "no video item could be copied to Dialogue."
  end

  -- 2) Select only these copies.
  reaper.SelectAllMediaItems(PROJECT, false)
  for _, it in ipairs(copies) do reaper.SetMediaItemSelected(it, true) end

  -- 3) Native render: decode the video audio -> WAV (pure audio take).
  reaper.Main_OnCommand(40209, 0)   -- Item: Apply track/take FX to items
  reaper.Main_OnCommand(40131, 0)   -- Item: Crop to active take in items (drops the video)

  -- 4) Verify the render produced audio (safety if the action failed).
  local audio_items = {}
  for _, it in ipairs(copies) do
    local tk  = reaper.GetActiveTake(it)
    local src = tk and reaper.GetMediaItemTake_Source(tk)
    local fn  = src and reaper.GetMediaSourceFileName(src, "") or ""
    local ext = (fn:match("%.([%w]+)$") or ""):lower()
    if ext == "wav" or ext == "aif" or ext == "aiff" or ext == "flac" then
      audio_items[#audio_items + 1] = it
    end
  end
  if #audio_items == 0 then
    return nil, "native render produced no audio (check 'Apply track/take FX to items' and Preferences > Media > Apply FX/glue format)."
  end
  return audio_items, nil
end

-- ─── File import / normalization ────────────────────────────────────────────

local function count_all_files(buckets)
  local total = 0
  for _, list in pairs(buckets) do
    total = total + #list
  end
  return total
end

-- One file per track: if several files match a track, ask which one to keep.
-- Returns { kept_file } (0 or 1 element) and an optional warning string.
local function pick_one_file(track_label, files)
  if #files <= 1 then
    return files, nil
  end

  local lines = {}
  for i, f in ipairs(files) do
    lines[#lines + 1] = string.format("%d) %s", i, f)
  end
  msg(
    "Several files for the " .. track_label .. " track:\n\n" ..
    table.concat(lines, "\n") ..
    "\n\nOn the next screen, choose the number of the file to import.",
    "Choose a file - " .. track_label)

  local ok, input = reaper.GetUserInputs(track_label .. " track", 1,
    "File number", "1")
  local idx = 1
  if ok then
    local n = tonumber((input or ""):match("%d+"))
    if n and n >= 1 and n <= #files then
      idx = n
    end
  end

  local kept = files[idx]
  local ignored = {}
  for i, f in ipairs(files) do
    if i ~= idx then
      ignored[#ignored + 1] = "  - " .. f
    end
  end

  local warn =
    track_label .. " track: '" .. kept .. "' imported.\n" ..
    "Ignored file(s):\n" .. table.concat(ignored, "\n")

  return { kept }, warn
end

local function deselect_all_items()
  reaper.Main_OnCommand(40289, 0) -- Item: Unselect all items
end

local function get_selected_items()
  local items = {}
  local count = reaper.CountSelectedMediaItems(PROJECT)
  for i = 0, count - 1 do
    items[#items + 1] = reaper.GetSelectedMediaItem(PROJECT, i)
  end
  return items
end

local function item_end_position(item)
  local position = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  return position + length
end

local function import_file_to_track(path, track, position)
  deselect_all_items()
  reaper.SetOnlyTrackSelected(track)
  reaper.SetEditCurPos(position, false, false)

  local ok = reaper.InsertMedia(path, 0)
  if not ok then
    return {}, position
  end

  local imported = get_selected_items()
  local next_position = position
  for _, item in ipairs(imported) do
    local item_end = item_end_position(item)
    if item_end > next_position then
      next_position = item_end
    end
  end

  return imported, next_position
end

local function normalize_item_lufs(item, target_lufs)
  if not reaper.CalculateNormalization then
    return false, "The REAPER CalculateNormalization function is unavailable."
  end

  local take_count = reaper.CountTakes(item)
  local normalized_any = false

  for take_index = 0, take_count - 1 do
    local take = reaper.GetTake(item, take_index)
    if take and not reaper.TakeIsMIDI(take) then
      local source = reaper.GetMediaItemTake_Source(take)
      if source then
        local gain = reaper.CalculateNormalization(source, 0, target_lufs, 0, 0)
        if gain and gain > 0 and gain < 1000000 then
          local current_volume = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL")
          reaper.SetMediaItemTakeInfo_Value(take, "D_VOL", current_volume * gain)
          normalized_any = true
        end
      end
    end
  end

  return normalized_any, nil
end

local function select_items(items)
  deselect_all_items()
  for _, item in ipairs(items) do
    reaper.SetMediaItemSelected(item, true)
  end
end

local function normalize_items(items, label)
  local failed = {}

  for _, item in ipairs(items) do
    local ok, err = normalize_item_lufs(item, LUFS_TARGET)
    if not ok then
      failed[#failed + 1] = err or "Item not normalized"
    end
  end

  select_items(items)

  if #failed > 0 then
    return label .. ": some items could not be normalized."
  end
  return nil
end

-- Integrated LUFS of a take via SWS. Returns nil if SWS/analysis unavailable.
local function take_lufs_sws(take)
  if not reaper.NF_AnalyzeTakeLoudness_IntegratedOnly then
    return nil
  end
  local a, b = reaper.NF_AnalyzeTakeLoudness_IntegratedOnly(take, 0.0)
  if type(a) == "number" and a < 100 then return a end
  if type(b) == "number" and b < 100 then return b end
  return nil
end

-- Normalize several items to -20 LUFS with ONE common gain, computed from the
-- duration-weighted combined loudness of all items (like V4 normalize_items_as_one).
-- Used for Dub blocks imported from another REAPER session. Requires SWS.
local function normalize_items_as_one(items, label)
  if #items == 0 then return nil end
  if not reaper.NF_AnalyzeTakeLoudness_IntegratedOnly then
    return label .. ": SWS required (NF_AnalyzeTakeLoudness) - not normalized."
  end

  local sum_pow_dur, sum_dur = 0.0, 0.0
  local takes = {}
  for _, item in ipairs(items) do
    local take = reaper.GetActiveTake(item)
    if take and not reaper.TakeIsMIDI(take) then
      local lufs = take_lufs_sws(take)
      local dur = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
      if lufs and lufs > -150 and dur > 0 then
        sum_pow_dur = sum_pow_dur + (10 ^ (lufs / 10)) * dur
        sum_dur = sum_dur + dur
        takes[#takes + 1] = take
      end
    end
  end

  if sum_dur <= 0 or #takes == 0 then
    return label .. ": no analyzable item (unreadable LUFS)."
  end

  local combined_lufs = 10.0 * (math.log(sum_pow_dur / sum_dur) / math.log(10))
  local gain = 10 ^ ((LUFS_TARGET - combined_lufs) / 20)
  for _, take in ipairs(takes) do
    local cur = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL")
    reaper.SetMediaItemTakeInfo_Value(take, "D_VOL", cur * gain)
  end
  return nil
end

-- Each item to -20 LUFS on its own (28/11 : Dub pose a la main, relance de Shift+Ctrl+G).
-- The loudness is measured on the item (SWS), not on the whole source file.
local function normalize_items_each(items, label)
  if #items == 0 then return nil end
  if not reaper.NF_AnalyzeTakeLoudness_IntegratedOnly then
    return label .. ": SWS required (NF_AnalyzeTakeLoudness) - not normalized."
  end
  local bad = 0
  for _, item in ipairs(items) do
    local take = reaper.GetActiveTake(item)
    local lufs = take and not reaper.TakeIsMIDI(take) and take_lufs_sws(take) or nil
    if lufs and lufs > -150 then
      local cur = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL")
      reaper.SetMediaItemTakeInfo_Value(take, "D_VOL", cur * 10 ^ ((LUFS_TARGET - lufs) / 20))
    else
      bad = bad + 1
    end
  end
  if bad > 0 then return string.format("%s: %d block(s) not normalized (unreadable LUFS).", label, bad) end
  return nil
end

-- ─── Voice / background separation of the video's audio ─────────────────────

-- Load the separation script as a library and check its engine (the frozen
-- autosync-separation installed with AutoSync, else the AutoSync Python).
-- Returns the library and the engine command, or nil and the reason.
local function load_separation()
  local path = SCRIPT_DIR .. SEPARATION_SCRIPT
  if not reaper.file_exists(path) then
    return nil, nil, SEPARATION_SCRIPT .. " is not installed next to this script."
  end
  SAMAHITA_SEP_LIB = true
  local ok, lib = pcall(dofile, path)
  SAMAHITA_SEP_LIB = nil
  if not ok or type(lib) ~= "table" then
    return nil, nil, SEPARATION_SCRIPT .. " could not be loaded: " .. tostring(lib)
  end
  local run, tried, r = lib.find_engine()
  if not run then
    return nil, nil, "its engine cannot start (" .. tried .. ": " ..
      (r and ("missing " .. r:sub(9)) or "not found or no answer") .. ")."
  end
  return lib, run, nil
end

-- Separation finished: the full-audio WAV on Dialogue is replaced by the voice
-- (normalized), the rest goes on Music (level unchanged). If Music already
-- holds audio, the rest goes on "Music (video)".
local function place_separation(lib, jobs, model)
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  local dialogue_track = find_or_create_track(TRACK_NAMES.dialogue)
  local music_name = TRACK_NAMES.music
  if track_has_audio(music_name) then music_name = music_name .. " (video)" end
  local music_track = find_or_create_track(music_name)

  local voice_items = {}
  for _, job in ipairs(jobs) do
    -- 12/12 : item cherche sur la piste Dialogue seulement (jamais la video, meme si un GUID etait en double)
    local full
    for k = 0, reaper.CountTrackMediaItems(dialogue_track) - 1 do
      local it = reaper.GetTrackMediaItem(dialogue_track, k)
      if select(2, reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)) == job.item_guid then full = it; break end
    end
    if full then reaper.DeleteTrackMediaItem(dialogue_track, full) end
    voice_items[#voice_items + 1] = lib.add_item(dialogue_track, job, job.out_voice, "voice")
    lib.add_item(music_track, job, job.out_bg, "music")
  end
  local warning = normalize_items(voice_items, "Dialogue")
  select_items(voice_items)

  reaper.PreventUIRefresh(-1)
  reaper.Main_OnCommand(40047, 0)   -- Peaks: Build any missing peaks
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Separate video audio: voice -> Dialogue, rest -> " .. music_name, -1)

  -- No message when all went well: the progress window was enough.
  if warning then msg(warning, "Dialogue from video") end
end

-- ─── Split silence leger avant de poser les blocs sur Dub (28/11) ─────
-- Brique SplitSilencesansSMS (pic + hysteresis, comme auto_sync_pipeline_V2) avec un seuil BAS :
-- seul le quasi-silence (bruit tres faible) est retire, pour que les fichiers trouvent leur place
-- entre les phrases de la session au lieu d'etre pousses apres un long bloc.
local QUIET_SPLIT = {
  threshold_db  = -45.0,   -- au-dessus (pic, apres normalisation) = son
  hysteresis_db = -10.0,   -- se referme a -55 dB
  min_slice     = 0.122,   -- segment de son plus court = ignore
  min_silence   = 0.300,   -- silence plus court = garde (pas de coupe)
  leading_pad   = 0.100,
  trailing_pad  = 0.200,
  fade          = 0.100,
  win           = 0.005,
}

local function quiet_regions(item, p)
  local take = reaper.GetActiveTake(item)
  if not take or reaper.TakeIsMIDI(take) then return nil end
  local source = reaper.GetMediaItemTake_Source(take)
  local sr = reaper.GetMediaSourceSampleRate(source)
  if sr == 0 then return nil end
  local numch = reaper.GetMediaSourceNumChannels(source)
  if numch == 0 then numch = 1 end
  local playrate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  if playrate == 0 then playrate = 1 end
  local take_vol = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL") or 1.0
  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local item_end = item_pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  local aa = reaper.CreateTakeAudioAccessor(take)
  local aa_start, aa_end = reaper.GetAudioAccessorStartTime(aa), reaper.GetAudioAccessorEndTime(aa)
  local dur = aa_end - aa_start
  if dur <= 0 then reaper.DestroyAudioAccessor(aa); return nil end
  local block_len = math.max(1, math.floor(p.win * sr))
  local total_samps = math.floor(dur * sr)
  local total_blocks = math.floor(total_samps / block_len)
  local function bpos(b) return item_pos + (b * block_len) / sr / playrate end
  local open_th, close_th = p.threshold_db, p.threshold_db + p.hysteresis_db
  local chunk = block_len * 2048
  local buf = reaper.new_array(chunk * numch)
  local regions, in_sound, cur = {}, false, 0
  local b, off = 0, 0
  while b < total_blocks do
    local n = math.min(chunk, total_samps - off)
    if n <= 0 then break end
    buf.clear()
    reaper.GetAudioAccessorSamples(aa, sr, numch, aa_start + off / sr, n, buf)
    local nb = math.floor(n / block_len)
    for cb = 0, nb - 1 do
      local peak, base = 0.0, cb * block_len * numch
      for k = 0, block_len - 1 do
        local idx = base + k * numch
        for c = 1, numch do
          local v = buf[idx + c]; if v < 0 then v = -v end
          if v > peak then peak = v end
        end
      end
      local x = peak * take_vol
      local db = x <= 1e-9 and -150.0 or 20.0 * math.log(x, 10)
      if not in_sound then
        if db > open_th then in_sound = true; cur = bpos(b) end
      elseif db < close_th then
        in_sound = false; regions[#regions + 1] = { s = cur, e = bpos(b) }
      end
      b = b + 1
    end
    off = off + nb * block_len
  end
  if in_sound then regions[#regions + 1] = { s = cur, e = item_end } end
  reaper.DestroyAudioAccessor(aa)
  local merged = {}
  for _, r in ipairs(regions) do
    local last = merged[#merged]
    if last and (r.s - last.e) < p.min_silence then last.e = r.e else merged[#merged + 1] = { s = r.s, e = r.e } end
  end
  local padded = {}
  for _, r in ipairs(merged) do
    if (r.e - r.s) >= p.min_slice then
      local s0, e0 = math.max(item_pos, r.s - p.leading_pad), math.min(item_end, r.e + p.trailing_pad)
      local last = padded[#padded]
      if last and s0 <= last.e then if e0 > last.e then last.e = e0 end
      else padded[#padded + 1] = { s = s0, e = e0 } end
    end
  end
  return padded, item_pos, item_end
end

-- Coupe l'item aux bords du son, supprime les morceaux silencieux, fades 100 ms sur ce qui reste.
-- Renvoie les items gardes (l'item entier si l'analyse est impossible ; aucun si tout est silence).
local function quiet_split_item(item, p)
  local track = reaper.GetMediaItem_Track(item)
  local keep, ipos, iend = quiet_regions(item, p)
  if keep == nil then return { item } end
  if #keep == 0 then reaper.DeleteTrackMediaItem(track, item); return {} end
  local eps, cuts = 1e-6, {}
  for _, r in ipairs(keep) do
    if r.s > ipos + eps and r.s < iend - eps then cuts[#cuts + 1] = r.s end
    if r.e > ipos + eps and r.e < iend - eps then cuts[#cuts + 1] = r.e end
  end
  table.sort(cuts)
  local pieces, cur = { item }, item
  for _, cp in ipairs(cuts) do
    local right = reaper.SplitMediaItem(cur, cp)
    if right then pieces[#pieces + 1] = right; cur = right end
  end
  local kept = {}
  for _, pc in ipairs(pieces) do
    local pos = reaper.GetMediaItemInfo_Value(pc, "D_POSITION")
    local len = reaper.GetMediaItemInfo_Value(pc, "D_LENGTH")
    local mid, inside = pos + len / 2, false
    for _, r in ipairs(keep) do if mid >= r.s and mid <= r.e then inside = true end end
    if inside then
      local f = math.min(p.fade, len / 2)
      reaper.SetMediaItemInfo_Value(pc, "D_FADEINLEN", f)
      reaper.SetMediaItemInfo_Value(pc, "D_FADEOUTLEN", f)
      kept[#kept + 1] = pc
    else
      reaper.DeleteTrackMediaItem(track, pc)
    end
  end
  return kept
end

local function main()
  local folder = get_project_folder()
  if not folder then
    msg("The REAPER session must be open and saved in the audio folder.", "Session not saved")
    return
  end

  local buckets, unknown, eleven, silent, voices, own = collect_files(folder)
  -- chaine "No stems" : pas de stems anglais, l'audio de la video est separe (voix -> Dialogue, fond -> Music)
  if CHI and CHI.stems == "nostems" then
    local n = #buckets.dialogue + #buckets.music + #buckets.fx
    if n > 0 then CHI.lines[#CHI.lines + 1] = n .. " stem file(s) ignored (No stems chosen)" end
    buckets.dialogue, buckets.music, buckets.fx = {}, {}, {}
  end
  local ref_len, ref_src = reference_length(folder, buckets)
  -- Voix nommees "Voix1..." : courtes (<= 30 s, ou < 80 % de la reference) =
  -- interventions, non importees ; longues = audio sans categorie (Dub possible).
  local interventions = {}
  for _, f in ipairs(voices) do
    local len = media_file_length(join_path(folder, f))
    if len and len > 30 and ref_len and len >= 0.8 * ref_len then
      unknown[#unknown + 1] = f
    else
      interventions[#interventions + 1] = f
    end
  end

  -- Skip any category whose track already holds audio: don't re-import or re-ask
  -- (so the script can be re-run without duplicating existing content).
  local warnings = {}
  local skip = {}
  if #interventions > 0 and not (CHI and (CHI.dub == "files" or CHI.dub == "session_files")) then
    warnings[#warnings + 1] = string.format(
      "%d intervention(s) / second voice(s) not imported, place them by hand on Dub: %s",
      #interventions, table.concat(interventions, ", "))
  end
  if #own > 0 then
    warnings[#warnings + 1] = string.format(
      "%d render(s) of this project not imported: %s", #own, table.concat(own, ", "))
  end
  if #buckets.dialogue > 0 and #buckets.music == 0 and not track_has_audio(TRACK_NAMES.music) then
    warnings[#warnings + 1] =
      "English Dialogue found but no Music file: the music level cannot be set automatically."
  end
  if #silent > 0 then
    warnings[#warnings + 1] = string.format(
      "%d silent editing video(s) not imported (\"All video\" / \"Plan\"): %s",
      #silent, table.concat(silent, ", "))
  end
  for _, key in ipairs({ "fx", "music", "dialogue", "dub", "video" }) do
    if track_has_audio(TRACK_NAMES[key]) then
      skip[key] = true
      if #buckets[key] > 0 then
        warnings[#warnings + 1] = string.format(
          "%s: track already has audio -> %d folder file(s) not imported.",
          TRACK_NAMES[key], #buckets[key])
      end
      buckets[key] = {}
    end
  end

  -- Dub block, in this order: (1) another REAPER session in the folder or a
  -- sub-folder; (2) if none, declined or cancelled, the audio-file rules as
  -- before -- named-"dub" files within 95-120%, then ElevenLabs / uncategorized
  -- files with a matching duration offered for import to Dub.
  local rpp_chunks, rpp_label = {}, nil
  -- Chaine, choix "Audio files" (18/11) : plusieurs fichiers Dub, chacun place au moment ecrit
  -- dans son nom. Si un seul n'a pas de moment lisible, aucun n'est place : le reste est importe et la
  -- personne place elle-meme les fichiers sur Dub, puis relance Shift+Ctrl+G.
  -- Chaine "Manual" (23/11) : le Dub n'est pas importe du tout (ni session, ni fichier, ni segments) ;
  -- la personne le pose elle-meme sur la piste Dub, puis relance Shift+Ctrl+G.
  if CHI and CHI.dub == "manual" then
    skip.dub = true
    interventions = {}
    CHI.manual_dub = true
    warnings[#warnings + 1] = "Dub: manual (nothing imported on Dub): place the Dub yourself, then run Shift+Ctrl+G again."
  end
  -- Plusieurs fichiers Dub (chaine, 25/11) : (1) tous ont un moment dans le nom -> poses a ce moment ;
  -- (2) aucun moment mais tous un numero d'ordre different (Dub01, 01dub...) -> poses bout a bout dans
  -- cet ordre (DUB_ORDER_GAP entre deux), la synchro les replace ; sinon nil + la raison.
  local function plan_dub_files(folder_, cands)
    local timed, untimed = {}, {}
    for _, f in ipairs(cands) do
      local t = time_in_name(basename(f))
      if t then timed[#timed + 1] = { file = f, t = t } else untimed[#untimed + 1] = basename(f) end
    end
    if #untimed == 0 then
      table.sort(timed, function(x, y) return x.t < y.t end)
      return timed
    end
    if #timed > 0 then
      return nil, string.format("some file(s) have a time in the name and %d not (%s).", #untimed, table.concat(untimed, ", "))
    end
    local ord, seen, noord = {}, {}, {}
    for _, f in ipairs(cands) do
      local n = order_in_name(basename(f))
      if n and not seen[n] then seen[n] = true; ord[#ord + 1] = { file = f, n = n }
      else noord[#noord + 1] = basename(f) end
    end
    if #noord > 0 then
      return nil, string.format("%d file(s) without a time or an order number in the name, or with the same number (%s).",
        #noord, table.concat(noord, ", "))
    end
    table.sort(ord, function(x, y) return x.n < y.n end)
    local t = 0.0
    for _, x in ipairs(ord) do
      x.t = t
      local l = media_file_length(join_path(folder_, x.file)) or 0
      t = t + l + DUB_ORDER_GAP
    end
    ord.by_order = true
    return ord
  end

  local timed_dub = nil
  -- Chaine "REAPER session + audio files" (28/11) : la session est importee comme d'habitude
  -- (normalisee, sur Dub) ET les fichiers audio (moment ou numero d'ordre dans le nom) sont poses a
  -- leur moment, normalises un par un, puis deplaces sur Dub sans superposition.
  if CHI and CHI.dub == "session_files" and not skip.dub then
    local cands, seen = {}, {}
    for _, list in ipairs({ buckets.dub, eleven, unknown, voices }) do
      for _, f in ipairs(list) do if not seen[f] then seen[f] = true; cands[#cands + 1] = f end end
    end
    table.sort(cands, function(x, y) return x:lower() < y:lower() end)
    if #cands == 0 then
      warnings[#warnings + 1] = "Session + audio files: no audio file found in the folder (only the session is imported)."
    else
      local plan, why = plan_dub_files(folder, cands)
      if plan then timed_dub = plan
      else
        warnings[#warnings + 1] = "Audio files: " .. why .. " Nothing placed on Dub for the audio files:" ..
          " place them on the Dub track yourself, then run Shift+Ctrl+G again."
      end
    end
    interventions = {}
    buckets.dub = {}
  end
  if CHI and CHI.dub == "files" then
    if not skip.dub then
      local cands, seen = {}, {}
      for _, list in ipairs({ buckets.dub, eleven, unknown, voices }) do
        for _, f in ipairs(list) do if not seen[f] then seen[f] = true; cands[#cands + 1] = f end end
      end
      table.sort(cands, function(x, y) return x:lower() < y:lower() end)
      if #cands == 0 then
        warnings[#warnings + 1] = "Audio files: no Dub audio file found in the folder."
      else
        local plan, why = plan_dub_files(folder, cands)
        if plan then timed_dub = plan
        else
          CHI.manual_dub = true
          warnings[#warnings + 1] = "Audio files: " .. why .. " Nothing placed on Dub:" ..
            " place the Dub files on the Dub track yourself, then run Shift+Ctrl+G again."
        end
      end
      interventions = {}
    end
    buckets.dub = {}
  elseif not skip.dub then
    local note
    rpp_chunks, rpp_label, note = offer_session_for_dub(folder)
    if note then warnings[#warnings + 1] = note end
    if #rpp_chunks > 0 then
      if #buckets.dub > 0 then
        warnings[#warnings + 1] = string.format(
          "Dub taken from the session %s: %d Dub audio file(s) in the folder were not imported.",
          rpp_label or "?", #buckets.dub)
      end
      buckets.dub = {}
    elseif CHI and CHI.dub == "audio" then
      -- Chaine "Audio file" (25/11) : pas de controle de duree. Fichier(s) "dub", sinon ElevenLabs /
      -- sans categorie ; un seul -> importe tel quel ; plusieurs -> moment ou numero d'ordre (comme "Audio files").
      local cands, seen = {}, {}
      for _, list in ipairs({ buckets.dub }) do for _, f in ipairs(list) do if not seen[f] then seen[f] = true; cands[#cands + 1] = f end end end
      if #cands == 0 then
        for _, list in ipairs({ eleven, unknown }) do for _, f in ipairs(list) do if not seen[f] then seen[f] = true; cands[#cands + 1] = f end end end
      end
      table.sort(cands, function(x, y) return x:lower() < y:lower() end)
      if #cands == 0 then
        warnings[#warnings + 1] = "Audio file: no Dub audio file found in the folder."
        buckets.dub = {}
      elseif #cands == 1 then
        buckets.dub = { cands[1] }
        warnings[#warnings + 1] = "Audio file: " .. basename(cands[1]) .. " imported on Dub (no duration check in the chain)."
      else
        local plan, why = plan_dub_files(folder, cands)
        buckets.dub = {}
        if plan then timed_dub = plan
        else
          CHI.manual_dub = true
          warnings[#warnings + 1] = "Audio file: several Dub files, " .. why .. " Nothing placed on Dub:" ..
            " place the Dub files on the Dub track yourself, then run Shift+Ctrl+G again."
        end
      end
      interventions = {}
    elseif not (CHI and (CHI.dub == "session_files" or CHI.dub == "session_manual")) then
      for _, w in ipairs(apply_dub_selection(folder, buckets, ref_len, ref_src)) do
        warnings[#warnings + 1] = w
      end
      if #buckets.dub == 0 then
        offer_elevenlabs_full(folder, buckets, eleven, ref_len, ref_src)
      end
      if #buckets.dub == 0 then
        offer_unknown_as_dub(folder, buckets, unknown, ref_len, ref_src)
      end
    end
  end

  -- Video : la video "OCD-..." est proposee d'abord (meme priorite que le mix Shift+Ctrl+M,
  -- 14/11). Oui -> elle seule ; Non -> liste de toutes les videos du dossier
  -- (y compris "All video" / "Plan", ecartees d'office sinon).
  -- Chaine (26/11) : video anglaise choisie dans la fenetre (celle qui a le son), prise telle quelle ;
  -- "No stems" avec une seule video avec son : elle aussi, sans question.
  if CHI and (CHI.video_rel or (CHI.stems == "nostems" and #buckets.video == 1)) then
    local v = CHI.video_rel or buckets.video[1]
    buckets.video = { v }
    for i = #silent, 1, -1 do if silent[i] == v then table.remove(silent, i) end end
    CHI.lines[#CHI.lines + 1] = "English video: " .. basename(v) .. (CHI.video_rel and " (chosen)" or "")
  end
  if #buckets.video > 0 and not (CHI and CHI.video_rel) then
    local ocd
    for _, f in ipairs(buckets.video) do
      local b = basename(f):lower()
      if b:find("%f[%a]ocd") or b:find("%f[%a]vp%f[%A]") then ocd = f; break end   -- "OCD-..." ou "VP-..." (25/11)
    end
    if ocd then
      if ask_yes_no("Import the video \"" .. basename(ocd) .. "\"?", "Video") then
        buckets.video = { ocd }
      else
        local all = {}
        for _, f in ipairs(buckets.video) do all[#all + 1] = f end
        for _, f in ipairs(silent) do all[#all + 1] = f end
        table.sort(all, function(x, y) return x:lower() < y:lower() end)
        if #all <= 1 then
          buckets.video = {}
          warnings[#warnings + 1] = "Video: \"" .. basename(ocd) .. "\" not imported (no other video in the folder)."
        else
          buckets.video = all                       -- la liste est proposee juste en dessous
        end
      end
    end
  end

  -- Pas de video anglaise ("OCD...") mais une video de montage ("All video" d'abord, puis "Plan") :
  -- elle va sur la piste Video (21/11). Son audio est muet : il ne sert jamais de Dialogue.
  local plan_only = false
  if #buckets.video == 0 and #silent > 0 and not skip.video then
    local pick
    for _, pre in ipairs({ "%f[%a]all ?videos?%f[%A]", "%f[%a]plan" }) do
      for _, f in ipairs(silent) do
        if not pick and basename(f):lower():gsub("[%s_%-%.]+", " "):find(pre) then pick = f end
      end
    end
    pick = pick or silent[1]
    buckets.video = { pick }
    plan_only = true
    for i = #warnings, 1, -1 do
      if warnings[i]:find("silent editing video", 1, true) then table.remove(warnings, i) end
    end
    warnings[#warnings + 1] = "No English video: editing video \"" .. basename(pick) .. "\" imported on the Video track."
  end

  -- One file per track: if several files match a track, ask which one to keep.
  for _, key in ipairs({ "fx", "music", "dialogue", "dub", "video" }) do
    local kept, warn = pick_one_file(TRACK_NAMES[key], buckets[key])
    buckets[key] = kept
    if warn then warnings[#warnings + 1] = warn end
  end

  -- ElevenLabs segments: no full-length Dub and no session, but short ElevenLabs
  -- clips exist -> offer to import them all onto Dub, in chronological order.
  -- This is the ONLY case where several files are imported onto the Dub track.
  local eleven_segments = false
  if not skip.dub and #buckets.dub == 0 and #rpp_chunks == 0 and not timed_dub and not (CHI and (CHI.manual_dub or CHI.dub == "session_files" or CHI.dub == "session_manual")) then
    local segs = elevenlabs_segments(folder, eleven, ref_len)
    if #segs > 0 then
      if ask_yes_no(string.format(
          "No full-length Dub file and no REAPER session.\n\n" ..
          "%d ElevenLabs segment(s) were found.\n\n" ..
          "Import them all onto the Dub track, in chronological order?", #segs),
          "ElevenLabs segments") then
        buckets.dub = segs
        eleven_segments = true
      end
    end
  end

  -- Dialogue absent: signal it and offer to use the video's audio, separated
  -- into voice (Dialogue) and rest (Music).
  local dialogue_from_video = nil
  local sep_lib, sep_run
  if not skip.dialogue and #buckets.dialogue == 0 then
    if #buckets.video > 0 and plan_only then
      warnings[#warnings + 1] = "No Dialogue: the only video is the silent editing video, it cannot give the English voice."
    elseif #buckets.video > 0 then
      if ask_yes_no(
          "No Dialogue audio in the folder.\n\n" ..
          "Use the video's audio:\n  " .. buckets.video[1] .. "\n\n" ..
          "Voice -> Dialogue track, rest -> Music track?",
          "Dialogue missing") then
        dialogue_from_video = buckets.video[1]
        local why
        sep_lib, sep_run, why = load_separation()
        if not sep_lib then
          warnings[#warnings + 1] = "Voice separation unavailable: " .. why ..
            "\nDialogue = the video's full audio, as before (no Music track)."
        end
      end
    else
      warnings[#warnings + 1] =
        "Dialogue track missing: no dialogue audio and no video in the folder."
    end
  end

  if count_all_files(buckets) == 0 and #rpp_chunks == 0 then
    if #warnings > 0 then
      msg(table.concat(warnings, "\n\n"), "Import audio session")
    end
    return
  end

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local tracks = {}
  for key, name in pairs(TRACK_NAMES) do
    if #buckets[key] > 0 then
      tracks[key] = find_or_create_track(name)
    end
  end

  local imported_by_bucket = {
    fx = {},
    music = {},
    dialogue = {},
    dub = {},
    video = {},
  }

  local import_order = { "fx", "music", "dialogue", "dub", "video" }
  for _, key in ipairs(import_order) do
    local position = 0
    local track = tracks[key]
    if track then
      for _, file in ipairs(buckets[key]) do
        local full_path = join_path(folder, file)
        local imported, next_position = import_file_to_track(full_path, track, position)
        position = next_position
        for _, item in ipairs(imported) do
          imported_by_bucket[key][#imported_by_bucket[key] + 1] = item
        end
      end
    end
  end

  -- Tracks imported from another session. A SINGLE track goes straight onto the
  -- Dub track (items kept at their positions); SEVERAL tracks stay below the
  -- existing tracks. Imported Dub blocks are normalized with one average gain
  -- (V4 method, SWS) -- one block stays simple, several blocks share a gain.
  if #rpp_chunks == 1 then
    local dub_track = find_or_create_track(TRACK_NAMES.dub)
    local moved = move_chunk_items_to_track(rpp_chunks[1], dub_track)
    if #moved > 0 then
      local w = normalize_items_as_one(moved, "Dub (imported session)")
      if w then
        warnings[#warnings + 1] = w
      else
        warnings[#warnings + 1] = string.format(
          "Dub imported onto the Dub track: %d block(s), normalized with one common average gain (-20 LUFS).",
          #moved)
      end
    else
      warnings[#warnings + 1] = "Session import: no item could be placed on the Dub track."
    end

  elseif #rpp_chunks > 1 then
    local inserted_tracks = insert_track_chunks(rpp_chunks)
    if CHI then CHI.session_multi = #inserted_tracks end
    warnings[#warnings + 1] = string.format(
      "%d track(s) imported from session %s (below the existing tracks).",
      #inserted_tracks, rpp_label or "?")

    local session_dub_items = {}
    for _, tr in ipairs(inserted_tracks) do
      if has_dub_word(track_name(tr)) then
        for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
          session_dub_items[#session_dub_items + 1] = reaper.GetTrackMediaItem(tr, i)
        end
      end
    end
    if #session_dub_items > 0 then
      local w = normalize_items_as_one(session_dub_items, "Dub (imported session)")
      if w then
        warnings[#warnings + 1] = w
      else
        warnings[#warnings + 1] = string.format(
          "Dub imported: %d block(s) normalized with one common average gain (-20 LUFS).",
          #session_dub_items)
      end
    end
  end

  -- Fichiers Dub poses a leur moment (28/11) : chacun importe sur une piste a part, normalise
  -- seul a -20 LUFS, puis deplace sur Dub. Aucun chevauchement : un bloc qui commencerait avant la fin
  -- du precedent (fichier ou bloc de la session) est pousse juste apres lui.
  if timed_dub and #timed_dub > 0 then
    local dub_track = find_or_create_track(TRACK_NAMES.dub)
    local tidx = reaper.CountTracks(PROJECT)
    reaper.InsertTrackAtIndex(tidx, false)
    local tmp = reaper.GetTrack(PROJECT, tidx)
    reaper.GetSetMediaTrackInfo_String(tmp, "P_NAME", "Dub audio files", true)
    local placed, not_norm = {}, {}
    for _, x in ipairs(timed_dub) do
      local items = import_file_to_track(join_path(folder, x.file), tmp, x.t)
      for _, it in ipairs(items) do
        if not normalize_item_lufs(it, LUFS_TARGET) then not_norm[#not_norm + 1] = basename(x.file) end
        placed[#placed + 1] = it
        x.item = x.item or it
      end
    end
    -- split silence leger sur chaque bloc (fichiers ET blocs deja sur Dub, ex. la session) avant
    -- de rassembler : un long bloc de session laisse ainsi la place aux fichiers dans ses silences
    local n_before, n_after = 0, 0
    local function qsplit(list)
      local out = {}
      for _, it in ipairs(list) do
        n_before = n_before + 1
        for _, k in ipairs(quiet_split_item(it, QUIET_SPLIT)) do out[#out + 1] = k end
      end
      n_after = n_after + #out
      return out
    end
    local first_of = {}
    for _, x in ipairs(timed_dub) do if x.item then first_of[x.item] = x end end
    local split_placed = {}
    for _, it in ipairs(placed) do
      local x = first_of[it]
      local kept = quiet_split_item(it, QUIET_SPLIT)
      n_before, n_after = n_before + 1, n_after + #kept
      if x then x.item = kept[1] end
      for _, k in ipairs(kept) do split_placed[#split_placed + 1] = k end
    end
    placed = split_placed
    local on_dub = {}
    for i = 0, reaper.CountTrackMediaItems(dub_track) - 1 do on_dub[#on_dub + 1] = reaper.GetTrackMediaItem(dub_track, i) end
    qsplit(on_dub)
    for _, it in ipairs(placed) do reaper.MoveMediaItemToTrack(it, dub_track) end
    reaper.DeleteTrack(tmp)
    local function ipos(it) return reaper.GetMediaItemInfo_Value(it, "D_POSITION") end
    local function ilabel(it)
      local tk = reaper.GetActiveTake(it)
      local nm = tk and reaper.GetTakeName(tk) or ""
      return nm ~= "" and nm or string.format("block at %.2f s", ipos(it))
    end
    local all = {}
    for i = 0, reaper.CountTrackMediaItems(dub_track) - 1 do all[#all + 1] = reaper.GetTrackMediaItem(dub_track, i) end
    table.sort(all, function(x, y) return ipos(x) < ipos(y) end)
    local overlaps, last_end = {}, nil
    for _, it in ipairs(all) do
      local p = ipos(it)
      if last_end and p < last_end - 0.001 then
        overlaps[#overlaps + 1] = string.format("%s (+%.2f s)", ilabel(it), last_end - p)
        reaper.SetMediaItemInfo_Value(it, "D_POSITION", last_end)
        p = last_end
      end
      last_end = math.max(last_end or 0, p + reaper.GetMediaItemInfo_Value(it, "D_LENGTH"))
    end
    local where = {}
    for _, x in ipairs(timed_dub) do
      local t = x.item and ipos(x.item) or x.t
      where[#where + 1] = string.format("%s at %d:%05.2f", basename(x.file), math.floor(t / 60), t % 60)
    end
    warnings[#warnings + 1] = string.format("Audio files: %d file(s) placed on Dub %s, each normalized to %d LUFS (%s).",
      #placed, timed_dub.by_order and "end to end, in the order of their number" or "at the time in their name",
      LUFS_TARGET, table.concat(where, ", "))
    warnings[#warnings + 1] = string.format("Dub: light silence split (%.0f dB) before merging: %d block(s) -> %d.",
      QUIET_SPLIT.threshold_db, n_before, n_after)
    if #not_norm > 0 then
      warnings[#warnings + 1] = "Audio files: not normalized: " .. table.concat(not_norm, ", ") .. "."
    end
    if #overlaps > 0 then
      warnings[#warnings + 1] = "Dub: pushed after the previous block (no overlap): " .. table.concat(overlaps, ", ") .. "."
    end
  end

  -- Dialogue from the video's audio: native REAPER render (Apply FX + crop) to
  -- a WAV take, then normalize like Dialogue. With the separation, this WAV is
  -- what gets separated (so no ffmpeg is needed) once the import is done.
  local sep_jobs, sep_outdir, sep_stamp = {}, nil, nil
  if dialogue_from_video then
    local dialogue_track = find_or_create_track(TRACK_NAMES.dialogue)
    local items, err = build_dialogue_from_video(dialogue_track, imported_by_bucket.video)
    if items then
      if sep_lib then
        -- Jobs read BEFORE the -20 LUFS normalization below, so that the rest
        -- (Music) keeps the video's original level.
        sep_outdir = PLAT.join(reaper.GetProjectPathEx(PROJECT, ""), "Separation")
        reaper.RecursiveCreateDirectory(sep_outdir, 0)
        sep_stamp = os.date("%Y%m%d-%H%M%S")
        for _, item in ipairs(items) do
          local job, why = sep_lib.job_from_item(item, sep_outdir, SEPARATION_MODEL, sep_stamp, #sep_jobs + 1)
          if job then sep_jobs[#sep_jobs + 1] = job
          else warnings[#warnings + 1] = "Voice separation, item skipped: " .. why end
        end
      end
      for _, item in ipairs(items) do
        imported_by_bucket.dialogue[#imported_by_bucket.dialogue + 1] = item
      end
    else
      warnings[#warnings + 1] = "Dialogue from video: " .. (err or "unknown error")
    end
  end

  local dub_warning
  if eleven_segments then
    dub_warning = normalize_items_as_one(imported_by_bucket.dub, "Dub (ElevenLabs)")
  else
    dub_warning = normalize_items(imported_by_bucket.dub, "Dub")
  end
  if dub_warning then warnings[#warnings + 1] = dub_warning end

  local dialogue_warning = normalize_items(imported_by_bucket.dialogue, "Dialogue")
  if dialogue_warning then warnings[#warnings + 1] = dialogue_warning end

  -- Video anglaise : reference de niveau du mix (Shift+Ctrl+M), normalisee a -15 LUFS-I
  -- a l'import (reaper-mcp 14/11 : les niveaux des videos anglaises fluctuent trop).
  -- Fait APRES le Dialogue construit depuis la video, qui garde ainsi son niveau d'origine.
  local VIDEO_LUFS = -15.0
  local video_done = 0
  for _, item in ipairs(imported_by_bucket.video) do
    if normalize_item_lufs(item, VIDEO_LUFS) then video_done = video_done + 1 end
  end
  if video_done > 0 then
    warnings[#warnings + 1] = string.format("Video: %d item(s) normalized to %.0f LUFS-I (level reference for the mix).",
      video_done, VIDEO_LUFS)
  end

  local final_selection = {}
  for _, item in ipairs(imported_by_bucket.dub) do final_selection[#final_selection + 1] = item end
  for _, item in ipairs(imported_by_bucket.dialogue) do final_selection[#final_selection + 1] = item end
  select_items(final_selection)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Import session media and normalize Dub/Dialogue to -20 LUFS", -1)

  -- Separation of the rendered WAV: started after the import (own undo point),
  -- in the background with a progress window; the tracks are filled when done.
  if #sep_jobs > 0 then
    if CHI then CHI.async = true end
    sep_lib.start(sep_jobs, SEPARATION_MODEL, sep_run, sep_outdir, sep_stamp, function(done_jobs, model)
      place_separation(sep_lib, done_jobs, model)
      chain_import_report("ok", "voice / background separation done")
    end, function(state, why)
      chain_import_report("ok", "voice / background separation " .. tostring(state) .. " (" .. tostring(why or "") ..
        "): Dialogue keeps the video's full audio")
    end, CHI ~= nil)   -- 15/12 : chaine -> le bouton Stop annule la separation
  end

  if #warnings > 0 then
    msg(table.concat(warnings, "\n\n"), "Import audio session")
  end
end

-- Chaine complete (autosync_chain.lua, Shift+Ctrl+G) : charge ce script SANS lancer l'import,
-- pour lire l'inventaire du dossier avec les memes regles que l'import.
if AUTOSYNC_IMPORT_AS_LIBRARY then
  return {
    get_project_folder = get_project_folder, join_path = join_path, basename = basename,
    collect_files = collect_files, reference_length = reference_length,
    media_file_length = media_file_length, within_tolerance = within_tolerance,
    list_rpp_files_recursive = list_rpp_files_recursive, is_elevenlabs = is_elevenlabs, time_in_name = time_in_name,
    normalize_items_as_one = normalize_items_as_one, normalize_items_each = normalize_items_each, LUFS_TARGET = LUFS_TARGET,
    TRACK_NAMES = TRACK_NAMES,
  }
end

do
  local req = reaper.GetExtState("AutoSync_chain", "import_request")
  if req ~= "" then
    reaper.DeleteExtState("AutoSync_chain", "import_request", false)
    local id, dub, stems, rel, vrel = req:match("^([^|]*)|([^|]*)|?([^|]*)|?([^|]*)|?(.*)$")
    if id then CHI = { id = id, dub = dub, stems = stems, lines = {}, session_rel = (rel ~= "" and rel or nil),
                       video_rel = (vrel ~= "" and vrel or nil) } end
    if CHI then chain_quiet() end
  end
end
if CHI then
  local ok, err = pcall(main)
  if not ok then chain_import_report("error", "exception: " .. tostring(err))
  elseif not CHI.async then chain_import_report("ok") end
else
  main()
end
