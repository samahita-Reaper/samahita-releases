-- ============================================================
-- AUTO SYNC PIPELINE v1.1
-- One-click: Collect → AI Match → Place items on timeline
--
-- Workflow:
--   1. Reads all items from "Dialogue" and "Dub" tracks
--   2. Writes a config JSON with source paths + chunk offsets
--   3. Calls sync_matcher.py (Whisper AI extracts + matches)
--   4. Reads results and moves Dub items to matched positions
--   5. Moves unmatched items to the "Unmatched" track
--
-- Requirements:
--   - Python 3 with faster-whisper (or openai-whisper)
--   - soundfile  →  pip install soundfile
--   - sync_matcher.py in the SAME folder as this script
--
-- How to run:
--   Actions > Show action list > New action > Load ReaScript
--   Select this file, then Run
-- ============================================================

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

-- ── DEFAULT SETTINGS  (dialog lets you change these) ─────
local TRACK_VO_NAME  = "Dialogue"
local TRACK_DUB_NAME = "Dub"
local TRACK_UNSYNC   = "Unmatched"   -- ex-"Un sync" : ambigu (lu comme l'article français)
local PYTHON_CMD     = PLAT.python_default()   -- ~/venvs/autosync (Mac) ou %USERPROFILE%\venvs\autosync (Windows)
-- Langue du doublage. "ne" (nepali) etait un reliquat de test : un nouvel
-- utilisateur qui ne changeait pas ce champ faisait transcrire son doublage
-- comme du nepalais, sans message d'erreur.
local DUB_LANGUAGE   = "fr"
local MATCH_MODE     = "gemini"       -- hybrid | ai | duration | gemini
local ASR_PROVIDER   = "elevenlabs"   -- whisper | bhashini | elevenlabs
local API_KEY        = ""         -- API key for elevenlabs
local ASSEMBLYAI_KEY = ""         -- V2: API key for AssemblyAI (separate service)
local GEMINI_KEY     = ""         -- Gemini API key (used with elevenlabs for translation)
local SCRIPT_PATH    = ""         -- (optional) dubbing script .txt — improves Gemini grouping
-- LiteLLM/OpenAI-compatible endpoint for Gemini (optional)
-- Defaut COHERENT avec LLM_MODEL ci-dessous : gpt-5.6-luna est un modele
-- OpenAI, il lui faut donc un endpoint OpenAI-compatible. Un defaut vide
-- envoyait le run sur le chemin Google NATIF avec un modele et une cle
-- OpenAI -> echec systematique sur toute installation neuve (remonte par un
-- utilisateur PC le 2026-09-23). Taper "gemini" dans les Settings remet
-- cette valeur a vide pour l'appel direct a Google.
local LLM_BASE_URL   = os.getenv("SYNC_LLM_BASE_URL") or os.getenv("LITELLM_BASE_URL")
                       or "https://api.openai.com/v1"
local LLM_API_KEY    = os.getenv("SYNC_LLM_API_KEY") or os.getenv("LITELLM_API_KEY") or ""
-- Modele par defaut : gpt-5.6-luna, retenu apres mesures (voir HANDOFF_V2 §5).
-- gemini-2.5-flash etait le defaut precedent, mais il renvoie 404 sur toute
-- cle Google recente ("no longer available to new users").
local LLM_MODEL      = "gpt-5.6-luna"
-- "none" desactive le raisonnement des modeles qui en font (Luna, o-series).
-- Vide = on n'envoie rien, comportement d'origine.
-- "none" par COHERENCE avec le modele par defaut : sans cela, Luna tourne avec
-- son raisonnement actif, soit 4,5x plus cher, 6x plus lent ET moins precis.
-- Si un endpoint STRICT refuse ce parametre (HTTP 400), vider le champ dans
-- les Settings suffit ; l'erreur exacte apparait dans le log.
local LLM_REASONING  = "none"
-- Optional ASR (ElevenLabs) relay base URL. Empty = call ElevenLabs directly.
-- When set (Server mode), transcription is routed through this server and
-- authenticated with the LLM token (LLM_API_KEY) instead of a direct EL key.
local ASR_BASE_URL   = os.getenv("SYNC_ELEVENLABS_BASE_URL") or ""
-- Pre-flight sanity: warn if Dialogue and Dub total lengths differ by more than
-- this ratio (1.40 = 40%). Likely means the wrong audio is loaded. Tune freely.
local LEN_MISMATCH_RATIO = 1.40
local ALIGN_MODE     = 0            -- 0 = start | 1 = medium (keep Gemini)
-- Decalage global applique APRES le post-alignement, a tous les clips apparies.
-- Defaut -70 ms : valeur retenue en production (le doublage sonne mieux
-- legerement en avance sur la VO).
-- IMPORTANT : cette valeur n'est PAS saisissable dans les fenetres du pipeline.
-- Elle n'est surchargee que par sync_pipeline_settings.json, qui n'existe pas
-- sur une installation NEUVE. Un defaut a 0 privait donc tout nouvel
-- utilisateur de l'offset, sans aucun moyen de le regler (remonte par un
-- testeur Windows le 2026-09-04).
local ALIGN_OFFSET_MS = -70
local GEMINI_WINDOW  = 3        -- defaut : ±3 (meilleur rappel que ±2)
local DUB_SOURCE     = "human"        -- human (défaut, matching fenêtré) | ai (global, sans filtre temps)
local PREP_ENABLED     = true    -- prep avant matching : normalise -20 LUFS + "Dialogue -20" + split silence
local FINALIZE_ENABLED = true    -- finalize après matching : Dialogue continu audible + "Dialogue split" muté
local MATCH_ENGINE     = "semantic"  -- LIGHT : "semantic" (LLM) | "mechanical" (shift+snap, sans IA)
local OV_SCRIPT_PATH   = ""         -- (optional) original (OV) script .txt
local LLM_PROVIDER   = "openai"   -- coherent avec LLM_MODEL/LLM_BASE_URL ci-dessus
-- Split (réglables via la fenêtre "Split Settings", décimales avec un POINT)
local SPLIT_DUB_THRESH = -32.0  -- Dub : threshold_db (seuil d'ouverture)
local SPLIT_DUB_HYST  = -10.0   -- Dub : hysteresis_db (ferme à thr+hyst)
local SPLIT_DUB_LEAD  = 0.100   -- Dub : leading_pad (s)
local SPLIT_DUB_TRAIL = 0.200   -- Dub : trailing_pad (s)
local SPLIT_DLG_THRESH = -28.0  -- Dialogue : threshold_db (seuil d'ouverture)
local SPLIT_DLG_HYST  = -10.0   -- Dialogue : hysteresis_db (ferme à thr+hyst)
local SPLIT_DLG_LEAD  = 0.100   -- Dialogue : leading_pad (s)
local SPLIT_DLG_TRAIL = 0.100   -- Dialogue : trailing_pad (s)
local SPLIT_MIN_SILENCE = 0.149 -- min silence length (s) — partagé Dub & Dialogue
-- Nettoyage de l'anglais avant les coupes (23/11/2026) : souffle, salle, rumeur continue.
-- Filtres 120 Hz / 15 kHz puis Voice De-noise Delta, calcules dans un nouveau fichier (prise active) des
-- items de la piste Dialogue AVANT le split ; la copie intacte "Dialogue -20" (faite avant) redevient la
-- piste Dialogue a la fin : le Dialogue du mix n'est jamais nettoye. Seuls "Dialogue split" et le moteur
-- (transcription / synchro) recoivent le son nettoye.
local DLG_CLEAN = false
local CLEAN_HPF_HZ, CLEAN_LPF_HZ = 120, 15000
local CLEAN_DN_THR_DB, CLEAN_DN_RED_DB = 0.0, 12.0
-- niveaux (24/11, chaine Shift+Ctrl+G) : 1 Yes = Threshold 0 / Reduction 12 ; 2 Strong = Threshold +6 / Reduction 24
local CLEAN_LEVELS = { { 0.0, 12.0 }, { 6.0, 24.0 } }
local function set_clean_level(lvl)
  local p = CLEAN_LEVELS[lvl]
  DLG_CLEAN = p ~= nil
  if p then CLEAN_DN_THR_DB, CLEAN_DN_RED_DB = p[1], p[2] end
end
local CLEAN_FX_FILTER  = "JS: sstillwell/hpflpf"                       -- RBJ Highpass/Lowpass (livre avec REAPER)
local CLEAN_FX_DENOISE = "JS: Voice De-noise Delta/voice_denoise.jsfx"
-- Voix IA (05/11) : choisie juste apres le mode (Fluctuating / Chaotic).
-- Preremplit le decoupage (30/11 : memes reglages pour l'IA et l'humain ; avant, IA = fin du Dub 0,1 s)
-- et declenche l'acceleration calculee dans le prep (prepare_dub_audio).
local AI_VOICE = false
local AI_DUBBING = false   -- 19/12 : chaine, AI -> Dubbing : niveau remis bloc par bloc apres le split
local HUMAN_DUB_TRAIL, AI_DUB_TRAIL, DEFAULT_MIN_SILENCE = 0.200, 0.200, 0.149   -- 30/11 : IA = humain (avant 0,1 s)

-- Chronos : récap regroupé en fin de console (==== TIMINGS ====)
local _TIMERS = {}
local function timers_reset() _TIMERS = {} end
local function timer(label, dt) _TIMERS[#_TIMERS + 1] = string.format("  %-26s : %6.2f s", label, dt) end
local function timers_print()
  if #_TIMERS == 0 then return end
  reaper.ShowConsoleMsg("\n════════ TIMINGS ════════\n")
  for _, l in ipairs(_TIMERS) do reaper.ShowConsoleMsg(l .. "\n") end
end
-- ─────────────────────────────────────────────────────────


-- ═══════════════════════════════════════════════════════════
-- PERSISTENT SETTINGS (saved to sync_pipeline_settings.json in the data dir)
-- ═══════════════════════════════════════════════════════════

local DATA_SEP = PLAT.SEP
local function get_data_dir()
  local dir = PLAT.autosync_dir()
  reaper.RecursiveCreateDirectory(dir, 0)
  return dir, DATA_SEP
end

-- Full path to a working file inside the data directory.
local function data_path(name)
  local dir, sep = get_data_dir()
  return dir .. sep .. name
end

-- Per-project working dir: <project folder>/AutoSync/ when the project is saved,
-- otherwise the global data dir. Keeps generated files (config, cache/transcript,
-- results, log) next to the project so they travel with it.
local function get_run_dir()
  local gdir, sep = get_data_dir()               -- also refreshes DATA_SEP; global fallback
  local _proj, projfn = reaper.EnumProjects(-1, "")
  if projfn and projfn ~= "" then
    local d = projfn:match("^(.*)[/\\]")
    if d and d ~= "" then
      local sub = d .. sep .. "AutoSync"
      reaper.RecursiveCreateDirectory(sub, 0)
      return sub, sep
    end
  end
  return gdir, sep
end
local function run_path(name)
  local dir, sep = get_run_dir()
  return dir .. sep .. name
end

-- One-time migration: if an old working file sits next to the script
-- but not yet in the data dir, copy it so saved settings aren't lost.
local function migrate_legacy_files()
  local info = debug.getinfo(1, "S")
  local src  = info.source:match("@(.+)") or ""
  local sdir = src:match("(.+)[/\\]") or "."
  for _, name in ipairs({ "sync_pipeline_settings.json", "autosync_config.json" }) do
    local dst = data_path(name)
    local df = io.open(dst, "r")
    if df then df:close() else
      local sf = io.open(sdir .. "/" .. name, "r")
      if sf then
        local c = sf:read("*a"); sf:close()
        local of = io.open(dst, "w")
        if of then of:write(c); of:close() end
      end
    end
  end
end

local function get_settings_path()
  return data_path("sync_pipeline_settings.json")
end

local function load_settings()
  local path = get_settings_path()
  local f = io.open(path, "r")
  if not f then return end
  local content = f:read("*a")
  f:close()

  -- Simple JSON parsing for flat key-value pairs
  local function jval(key)
    local val = content:match('"' .. key .. '"%s*:%s*"([^"]*)"')
    return val
  end

  local function clean_key(s)
    s = tostring(s or ""):gsub("\r", "\n")
    for line in (s .. "\n"):gmatch("([^\n]*)\n") do
      line = line:match("^%s*(.-)%s*$")
      if line ~= "" then return line end
    end
    return ""
  end

  local v
  v = jval("track_vo")     if v and v ~= "" then TRACK_VO_NAME  = v end
  v = jval("track_dub")    if v and v ~= "" then TRACK_DUB_NAME = v end
  v = jval("language")     if v and v ~= "" then DUB_LANGUAGE   = v end
  v = jval("match_mode")   if v and v ~= "" then MATCH_MODE     = v end
  v = jval("asr_provider") if v and v ~= "" then ASR_PROVIDER   = v end
  v = jval("api_key")      if v then API_KEY    = clean_key(v) end
  v = jval("gemini_key")   if v then GEMINI_KEY = clean_key(v) end
  v = jval("python_cmd")   if v and v ~= "" then PYTHON_CMD     = v end
  v = jval("script_path")  if v then SCRIPT_PATH = v end
  v = jval("ov_script_path") if v then OV_SCRIPT_PATH = v end
  v = jval("llm_provider")   if v and (v=="gemini" or v=="claude" or v=="openai") then LLM_PROVIDER = v end
  v = jval("split_dub_thresh") if v and tonumber(v) then SPLIT_DUB_THRESH = tonumber(v) end
  v = jval("split_dub_hyst")  if v and tonumber(v) then SPLIT_DUB_HYST  = tonumber(v) end
  v = jval("split_dub_lead")  if v and tonumber(v) then SPLIT_DUB_LEAD  = tonumber(v) end
  v = jval("split_dub_trail") if v and tonumber(v) then SPLIT_DUB_TRAIL = tonumber(v) end
  v = jval("split_dlg_thresh") if v and tonumber(v) then SPLIT_DLG_THRESH = tonumber(v) end
  v = jval("split_dlg_hyst")  if v and tonumber(v) then SPLIT_DLG_HYST  = tonumber(v) end
  v = jval("split_dlg_lead")  if v and tonumber(v) then SPLIT_DLG_LEAD  = tonumber(v) end
  v = jval("split_dlg_trail") if v and tonumber(v) then SPLIT_DLG_TRAIL = tonumber(v) end
  v = jval("split_min_silence") if v and tonumber(v) then SPLIT_MIN_SILENCE = tonumber(v) end
  v = jval("split_dlg_clean") if v == "1" or v == "0" then set_clean_level(tonumber(v)) end
  v = jval("llm_base_url")
  if v and not (os.getenv("SYNC_LLM_BASE_URL") or os.getenv("LITELLM_BASE_URL")) then
    LLM_BASE_URL = v
  end
  v = jval("llm_api_key")
  if v and not (os.getenv("SYNC_LLM_API_KEY") or os.getenv("LITELLM_API_KEY")) then
    LLM_API_KEY = clean_key(v)
  end
  v = jval("llm_model")    if v and v ~= "" then LLM_MODEL = v end
  v = jval("align_mode")
  if v and tonumber(v) then
    ALIGN_MODE = math.max(0, math.min(1, math.floor(tonumber(v))))
  end
  -- MIGRATION vers V3. L'installeur n'ecrase PAS ce fichier : un utilisateur
  -- qui vient d'une ancienne version garde donc ses anciennes valeurs, et les
  -- nouveaux defauts ne s'appliquent jamais. C'est ce qui privait de l'offset
  -- -70 les postes mis a jour (remonte par des utilisateurs PC le 2026-09-23).
  -- Les fichiers anterieurs a V3 n'ont pas de "settings_version" : on y impose
  -- les valeurs devenues standard, une seule fois.
  local ver = tonumber(jval("settings_version") or "0") or 0
  v = jval("align_offset_ms")
  if ver >= 3 and v and tonumber(v) then
    ALIGN_OFFSET_MS = math.floor(tonumber(v))
  end
  -- ver < 3 : on ignore la valeur heritee, ALIGN_OFFSET_MS garde son defaut (-70).
  v = jval("gemini_window")
  if v and tonumber(v) then
    GEMINI_WINDOW = math.max(2, math.min(7, math.floor(tonumber(v))))
  end
  v = jval("dub_source")
  if v and (v == "ai" or v == "human") then DUB_SOURCE = v end
  v = jval("prep_enabled")     if v then PREP_ENABLED     = (v == "1" or v == "true") end
  v = jval("finalize_enabled") if v then FINALIZE_ENABLED = (v == "1" or v == "true") end
  v = jval("match_engine")     if v and (v == "semantic" or v == "mechanical") then MATCH_ENGINE = v end
end

local function save_settings()
  local path = get_settings_path()
  local f = io.open(path, "w")
  if not f then return end

  -- Escape backslashes and quotes for JSON
  local function je(s)
    s = tostring(s or "")
    s = s:gsub('\\', '\\\\')
    s = s:gsub('"', '\\"')
    return s
  end

  f:write('{\n')
  f:write(string.format('  "track_vo": "%s",\n',     je(TRACK_VO_NAME)))
  f:write(string.format('  "track_dub": "%s",\n',    je(TRACK_DUB_NAME)))
  f:write(string.format('  "language": "%s",\n',      je(DUB_LANGUAGE)))
  f:write(string.format('  "match_mode": "%s",\n',    je(MATCH_MODE)))
  f:write(string.format('  "asr_provider": "%s",\n',  je(ASR_PROVIDER)))
  f:write('  "api_key": "",\n')       -- cle dans le trousseau
  f:write('  "gemini_key": "",\n')
  f:write(string.format('  "python_cmd": "%s",\n',    je(PYTHON_CMD)))
  f:write(string.format('  "script_path": "%s",\n',     je(SCRIPT_PATH)))
  f:write(string.format('  "ov_script_path": "%s",\n',  je(OV_SCRIPT_PATH)))
  f:write(string.format('  "llm_provider": "%s",\n',   je(LLM_PROVIDER)))
  f:write(string.format('  "llm_base_url": "%s",\n',   je(LLM_BASE_URL)))
  f:write('  "llm_api_key": "",\n')
  f:write(string.format('  "llm_model": "%s",\n',      je(LLM_MODEL)))
  f:write(string.format('  "align_mode": "%d",\n',     ALIGN_MODE))
  f:write(string.format('  "gemini_window": "%d",\n',   GEMINI_WINDOW))
  f:write(string.format('  "dub_source": "%s",\n',      je(DUB_SOURCE)))
  f:write(string.format('  "align_offset_ms": "%d",\n',  ALIGN_OFFSET_MS))
  f:write('  "settings_version": "3",\n')
  f:write(string.format('  "split_dub_thresh": "%s",\n', tostring(SPLIT_DUB_THRESH)))
  f:write(string.format('  "split_dub_hyst": "%s",\n',   tostring(SPLIT_DUB_HYST)))
  f:write(string.format('  "split_dub_lead": "%s",\n',   tostring(SPLIT_DUB_LEAD)))
  f:write(string.format('  "split_dub_trail": "%s",\n',  tostring(SPLIT_DUB_TRAIL)))
  f:write(string.format('  "split_dlg_thresh": "%s",\n', tostring(SPLIT_DLG_THRESH)))
  f:write(string.format('  "split_dlg_hyst": "%s",\n',   tostring(SPLIT_DLG_HYST)))
  f:write(string.format('  "split_dlg_lead": "%s",\n',   tostring(SPLIT_DLG_LEAD)))
  f:write(string.format('  "split_dlg_trail": "%s",\n',  tostring(SPLIT_DLG_TRAIL)))
  f:write(string.format('  "split_min_silence": "%s",\n', tostring(SPLIT_MIN_SILENCE)))
  f:write(string.format('  "split_dlg_clean": "%d",\n',   DLG_CLEAN and 1 or 0))
  f:write(string.format('  "prep_enabled": "%d",\n',      PREP_ENABLED and 1 or 0))
  f:write(string.format('  "finalize_enabled": "%d",\n',   FINALIZE_ENABLED and 1 or 0))
  f:write(string.format('  "match_engine": "%s"\n',        je(MATCH_ENGINE)))
  f:write('}\n')
  f:close()
end

-- Load saved settings on script start
local function load_llm_config()
  local sp = get_settings_path()
  local dir = sp:match("^(.*[/\\])") or "./"
  local fh = io.open(dir .. "autosync_config.json", "r")
  if not fh then return end
  local c = fh:read("*a"); fh:close()
  local function jv(k)
    local x = c:match('"' .. k .. '"%s*:%s*"([^"]*)"')
    if not x then return nil end
    return (x:gsub("[\r\n]", ""))
  end
  local v
  v = jv("llm_provider"); if v and (v=="gemini" or v=="claude" or v=="openai") then LLM_PROVIDER = v end
  -- V2 : le moteur de transcription est choisi dans l'action Settings, qui
  -- ecrit dans autosync_config.json. load_settings() lit un AUTRE fichier
  -- (sync_pipeline_settings.json) : sans cette ligne, le choix "assemblyai"
  -- n'atteignait jamais le pipeline et tout repassait en ElevenLabs.
  v = jv("asr_provider"); if v == "elevenlabs" or v == "assemblyai" then ASR_PROVIDER = v end
  v = jv("llm_model");    if v and v ~= "" then LLM_MODEL = v end
  -- "" est VRAI en Lua : sans le test de chaine vide, un champ Reasoning
  -- efface dans les Settings ecrasait le defaut "none" par du vide, et le
  -- vide laisse le modele raisonner (facture x4,2). On garde le defaut.
  v = jv("llm_reasoning"); if v and v ~= "" then LLM_REASONING = v end
  v = jv("llm_base_url"); if v then LLM_BASE_URL = v end
  v = jv("asr_base_url"); if v then ASR_BASE_URL = v end
  v = jv("python_cmd");   if v and v ~= "" then PYTHON_CMD = v end
end

migrate_legacy_files()
load_settings()
load_llm_config()


-- ═══════════════════════════════════════════════════════════
-- SETTINGS DIALOG
-- ═══════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════
-- UTILITY FUNCTIONS
-- ═══════════════════════════════════════════════════════════

local function log(msg)
  reaper.ShowConsoleMsg(msg .. "\n")
end

local function find_track_by_name(name)
  for i = 0, reaper.CountTracks(0) - 1 do
    local t = reaper.GetTrack(0, i)
    local _, tname = reaper.GetTrackName(t)
    if tname == name then return t end
  end
  return nil
end

local function find_or_create_track(name)
  local t = find_track_by_name(name)
  if t then return t end
  local idx = reaper.CountTracks(0)
  reaper.InsertTrackAtIndex(idx, true)
  t = reaper.GetTrack(0, idx)
  reaper.GetSetMediaTrackInfo_String(t, "P_NAME", name, true)
  return t
end

-- Returns items sorted by timeline position.
-- Each entry: { item, pos, len, seq }
-- seq = 1-based sequential number in sorted order (used as ID in Python)
local function get_items_sorted(track)
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    local item = reaper.GetTrackMediaItem(track, i)
    local pos  = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local len  = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    items[#items + 1] = { item = item, pos = pos, len = len }
  end
  table.sort(items, function(a, b) return a.pos < b.pos end)
  -- Assign sequential IDs AFTER sorting so they match Python output
  for i, v in ipairs(items) do v.seq = i end
  return items
end

local function get_script_dir()
  local info = debug.getinfo(1, "S")
  local src  = info.source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end

local function file_exists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local c = f:read("*a"); f:close(); return c
end

-- FIX: GetMediaSourceFileName requires TWO arguments in Reaper's Lua API.
-- The second argument is a string buffer — pass "" and use the return value.
local function get_source_path(item)
  local take = reaper.GetActiveTake(item)
  if not take then return "" end
  local src = reaper.GetMediaItemTake_Source(take)
  if not src then return "" end
  local path = reaper.GetMediaSourceFileName(src, "")   -- ← BUG 1 fixed: added ""
  return path or ""
end

local function get_take_offset(item)
  local take = reaper.GetActiveTake(item)
  if not take then return 0 end
  return reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS") or 0
end


-- ═══════════════════════════════════════════════════════════
-- BUILD CONFIG JSON  (written to disk, read by Python)
-- ═══════════════════════════════════════════════════════════

local function esc(s)
  -- Escape a string for JSON
  s = tostring(s)
  s = s:gsub('\\', '\\\\')
  s = s:gsub('"',  '\\"')
  s = s:gsub('\n', '\\n')
  s = s:gsub('\r', '\\r')
  s = s:gsub('\t', '\\t')
  return s
end

local function build_item_json(id, pos, dur, wav_path, take_offset)
  return string.format(
    '{"id":%d,"position":%.6f,"duration":%.6f,"wav_path":"%s","take_offset":%.6f}',
    id, pos, dur, esc(wav_path), take_offset
  )
end

local function write_config(en_items, dub_items, results_path)
  local config_path = run_path("sync_config.json")

  local lines = {}
  lines[#lines+1] = '{'
  lines[#lines+1] = string.format('  "output_path": "%s",', esc(results_path))
  lines[#lines+1] = string.format('  "gemini_window": %d,', GEMINI_WINDOW)

  -- Optional dubbing-script path — Python reads it if non-empty
  if SCRIPT_PATH and SCRIPT_PATH ~= "" then
    lines[#lines+1] = string.format('  "script_path": "%s",', esc(SCRIPT_PATH))
  end
  if OV_SCRIPT_PATH and OV_SCRIPT_PATH ~= "" then
    lines[#lines+1] = string.format('  "ov_script_path": "%s",', esc(OV_SCRIPT_PATH))
  end

  -- EN items array
  lines[#lines+1] = '  "en_items": ['
  for i, v in ipairs(en_items) do
    local comma = (i < #en_items) and "," or ""
    lines[#lines+1] = "    " ..
      build_item_json(v.seq, v.pos, v.len,
                      get_source_path(v.item),
                      get_take_offset(v.item)) .. comma
  end
  lines[#lines+1] = '  ],'

  -- Dub items array
  lines[#lines+1] = '  "dub_items": ['
  for i, v in ipairs(dub_items) do
    local comma = (i < #dub_items) and "," or ""
    lines[#lines+1] = "    " ..
      build_item_json(v.seq, v.pos, v.len,
                      get_source_path(v.item),
                      get_take_offset(v.item)) .. comma
  end
  lines[#lines+1] = '  ]'
  lines[#lines+1] = '}'

  local f = io.open(config_path, "w")
  if not f then
    reaper.ShowMessageBox("Cannot write config to:\n" .. config_path, "Error", 0)
    return nil
  end
  f:write(table.concat(lines, "\n"))
  f:close()
  return config_path
end


-- ═══════════════════════════════════════════════════════════
-- RUN PYTHON MATCHER (non-blocking with live console output)
-- ═══════════════════════════════════════════════════════════

-- Locate a frozen engine binary (packaged mode). Returns path or nil (dev mode).
local function find_engine() return PLAT.find_engine({ get_script_dir() }) end

local function build_python_cmd(config_path)
  local script_dir  = get_script_dir()
  local matcher     = PLAT.join(script_dir, "sync_matcher_V2.py")
  local log_path    = run_path("sync_python_log.txt")
  local pid_path    = run_path("sync_python_pid.txt")
  local done_path   = run_path("sync_python_done.txt")
  local cache_path  = run_path("sync_cache.json")
  -- Seed the project cache once from the global cache, so identical audio already
  -- transcribed elsewhere is reused (no ElevenLabs re-transcription).
  if not file_exists(cache_path) then
    local gcache = data_path("sync_cache.json")
    if gcache ~= cache_path and file_exists(gcache) then
      local src = io.open(gcache, "rb")
      if src then
        local c = src:read("*a"); src:close()
        local dst = io.open(cache_path, "wb")
        if dst then dst:write(c); dst:close() end
      end
    end
  end

  -- Packaged: run the frozen engine directly (no Python needed).
  -- Dev fallback: PYTHON_CMD + sync_matcher_V2.py.
  local engine   = find_engine()
  -- Le moteur fige est desormais construit depuis sync_matcher_V2.py
  -- (packaging/build_engine_V2.command), il connait donc AssemblyAI, les
  -- timings mot-a-mot, --mode transcribe et --mode srt. On l'utilise.
  -- ATTENTION : un binaire issu du LIGHT porte le meme nom et serait accepte
  -- ici alors qu'il ignore ces options. L'installeur V2 doit donc toujours
  -- ecraser autosync-engine dans le data dir.
  local run_part
  if engine then
    run_part = string.format('"%s"', engine)                 -- frozen binary, same CLI
    log("  Engine   : frozen -> " .. engine)
  else
    if not file_exists(matcher) then
      reaper.ShowMessageBox(
        "No engine found.\n\nExpected a frozen 'autosync-engine' in:\n" ..
        data_path("") .. "\nor sync_matcher_V2.py next to this script:\n" .. matcher,
        "Samahita — engine not found", 0)
      return nil
    end
    -- Le chemin Python n'est plus editable dans les Settings : on verifie donc
    -- ici qu'il existe, sinon le run echouerait avec un simple
    -- "command not found" noye dans le log.
    local pf = io.open(PYTHON_CMD, "r")
    if pf then pf:close() else
      reaper.ShowMessageBox(
        "The Python engine is not where Samahita expects it:\n\n    " ..
        PYTHON_CMD .. "\n\nFix \"python_cmd\" in:\n    " ..
        data_path("autosync_config.json"),
        "Samahita — Python not found", 0)
      return nil
    end
    run_part = string.format('"%s" -u "%s"', PYTHON_CMD, matcher)  -- dev
    log("  Engine   : dev python -> " .. PYTHON_CMD)
  end

  -- Build the Python command — append API key flags as needed.
  local key_arg = ""
  -- ASR credential: when an ASR relay is configured (ASR_BASE_URL set), authenticate
  -- with the LLM token; otherwise use the direct ElevenLabs/Bhashini key.
  -- V2 : AssemblyAI est appele EN DIRECT avec sa propre cle (le relais serveur
  -- ASR_BASE_URL ne concerne qu'ElevenLabs), d'ou une branche distincte.
  if ASR_PROVIDER == "assemblyai" then
    if ASSEMBLYAI_KEY ~= "" then
      key_arg = string.format(' --assemblyai-key "%s"', ASSEMBLYAI_KEY)
    end
  else
    local asr_key = (ASR_BASE_URL ~= "") and LLM_API_KEY or API_KEY
    if asr_key and asr_key ~= "" then
      key_arg = string.format(' --elevenlabs-key "%s"', asr_key)
    end
  end

  local gemini_arg = ""
  if GEMINI_KEY and GEMINI_KEY ~= "" then
    gemini_arg = string.format(' --gemini-key "%s"', GEMINI_KEY)
  end

  -- run_part = frozen engine OR "python -u matcher.py" (both accept the same flags)
  local python_part = string.format(
    '%s --config "%s" --cache "%s" --language %s --mode %s --asr %s --dub-source %s%s%s',
    run_part, config_path, cache_path,
    DUB_LANGUAGE, MATCH_MODE,
    ASR_PROVIDER, DUB_SOURCE, key_arg, gemini_arg
  )

  -- PYTHONUNBUFFERED=1 (ajouté par PLAT.bg_command) -> le moteur figé écrit son log en direct.
  -- Variables OpenAI-compatibles (si présentes), pour le seul processus enfant.
  -- Desactivation du raisonnement (modeles type Luna) : TOUJOURS transmise.
  -- Une variable absente ne veut pas dire "pas de raisonnement" mais "defaut
  -- du modele", donc raisonnement actif.
  if LLM_REASONING == nil or LLM_REASONING == '' then LLM_REASONING = 'none' end
  -- Commande Mac (shell) ou Windows (cmd.exe, sans fenetre) : autosync_platform.lua.
  local cmd = PLAT.bg_command(python_part, {
    SYNC_LLM_BASE_URL = LLM_BASE_URL, SYNC_LLM_API_KEY = LLM_API_KEY, SYNC_LLM_MODEL = LLM_MODEL,
    SYNC_LLM_REASONING = LLM_REASONING, SYNC_ELEVENLABS_BASE_URL = ASR_BASE_URL,
  }, log_path, done_path)

  return cmd, log_path, done_path
end


-- ═══════════════════════════════════════════════════════════
-- PARSE RESULTS AND MOVE ITEMS
-- ═══════════════════════════════════════════════════════════

local function apply_results(results_path, dub_items)
  local content = read_file(results_path)
  if not content then
    reaper.ShowMessageBox(
      "Results file not found:\n" .. results_path ..
      "\n\nThe Python matcher may have failed or produced no output.",
      "Missing results", 0)
    return 0, 0
  end

  -- Parse results line by line
  -- Each result block in JSON looks like:
  --   { "dub_id": N, "status": "matched", "new_position": X.XXX, ... }
  local results_data = {}
  local cur = nil

  for line in (content .. "\n"):gmatch("([^\n]*)\n") do
    local dub_id = line:match('"dub_id"%s*:%s*(%d+)')
    if dub_id then
      cur = { dub_id = tonumber(dub_id) }
      results_data[#results_data + 1] = cur
    end
    if cur then
      local status  = line:match('"status"%s*:%s*"([^"]+)"')
      local new_pos = line:match('"new_position"%s*:%s*(%-?[%d%.]+)')
      local en_id   = line:match('"en_id"%s*:%s*(%d+)')
      if status  then cur.status      = status            end
      if new_pos then cur.new_position = tonumber(new_pos) end
      if en_id   then cur.en_id        = tonumber(en_id)   end
    end
  end

  -- FIX BUG 2: Build lookup keyed on seq (1-based sorted position),
  -- which is exactly what Python uses as dub_id.
  local dub_lookup = {}
  for _, d in ipairs(dub_items) do
    dub_lookup[d.seq] = d        -- seq == the id Python was given
  end

  local unsync_track  = nil
  local moved         = 0
  local unmatched_cnt = 0
  local placements    = {}   -- matched clips -> {item, en_id, dub_id} for VO anchoring

  for _, r in ipairs(results_data) do
    local d = dub_lookup[r.dub_id]
    if not d then
      log(string.format("  [WARN] No item found for dub_id=%d", r.dub_id))
      goto continue
    end

    if r.status == "matched" and r.new_position then
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", r.new_position)
      moved = moved + 1
      if r.en_id then
        placements[#placements + 1] = { item = d.item, en_id = r.en_id, dub_id = r.dub_id }
      end
      log(string.format("  MOVED  dub[%d] → %.3fs", r.dub_id, r.new_position))

    elseif r.status == "unmatched" then
      if not unsync_track then
        unsync_track = find_or_create_track(TRACK_UNSYNC)
      end
      -- Use the Python-computed new_position (beside previous DUB in
      -- chronological order). Fall back to the clip's original position
      -- if new_position is absent (e.g. older results file).
      local place_pos
      if r.new_position then
        place_pos = r.new_position
      else
        place_pos = reaper.GetMediaItemInfo_Value(d.item, "D_POSITION")
      end
      reaper.MoveMediaItemToTrack(d.item, unsync_track)
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", place_pos)
      unmatched_cnt = unmatched_cnt + 1
      log(string.format("  UNSYNC dub[%d] at %.3fs", r.dub_id, place_pos))

    elseif r.status == "missing_file" then
      if not unsync_track then
        unsync_track = find_or_create_track(TRACK_UNSYNC)
      end
      local orig = reaper.GetMediaItemInfo_Value(d.item, "D_POSITION")
      reaper.MoveMediaItemToTrack(d.item, unsync_track)
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", orig)
      unmatched_cnt = unmatched_cnt + 1
      log(string.format("  MISSING dub[%d] (audio file not found, moved to unsync)", r.dub_id))
    end

    ::continue::
  end

  return moved, unmatched_cnt, placements
end


-- ═══════════════════════════════════════════════════════════
-- POST ALIGNMENT — align remaining Dub blocks to nearest VO offset
-- ═══════════════════════════════════════════════════════════

local function get_items_sorted_with_snap(track)
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    local item = reaper.GetTrackMediaItem(track, i)
    local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local snap = reaper.GetMediaItemInfo_Value(item, "D_SNAPOFFSET")
    items[#items + 1] = {
      item = item,
      pos = pos,
      len = len,
      snap = snap,
      end_pos = pos + len,
    }
  end
  table.sort(items, function(a, b) return a.pos < b.pos end)
  return items
end

local function find_anchor_vo_by_offset(vo_items, target_offset)
  local anchor = nil
  for _, vo in ipairs(vo_items) do
    local vo_offset = vo.pos + vo.snap
    if vo_offset <= target_offset then
      anchor = vo
    else
      break
    end
  end
  return anchor or vo_items[1]
end

local function collides_with_placed(placed, start_pos, end_pos)
  local margin = 0.0001
  local latest_end = nil
  for _, p in ipairs(placed) do
    if start_pos < p.end_pos - margin and end_pos > p.start_pos + margin then
      if not latest_end or p.end_pos > latest_end then
        latest_end = p.end_pos
      end
    end
  end
  return latest_end ~= nil, latest_end
end

local function align_dub_blocks_to_vo_offsets()
  local track_vo = find_track_by_name(TRACK_VO_NAME)
  local track_dub = find_track_by_name(TRACK_DUB_NAME)
  if not track_vo or not track_dub then
    log("  [POST ALIGN] Skipped: VO or Dub track not found")
    return 0
  end

  local vo_items = get_items_sorted_with_snap(track_vo)
  local dub_items = get_items_sorted_with_snap(track_dub)
  if #vo_items == 0 or #dub_items == 0 then
    log("  [POST ALIGN] Skipped: no VO or Dub items")
    return 0
  end

  log("")
  log("[STEP 4] Post-aligning Dub blocks to nearest Dialogue offset...")
  log(string.format("  VO blocks : %d", #vo_items))
  log(string.format("  Dub blocks: %d", #dub_items))

  local placed = {}
  for i, dub in ipairs(dub_items) do
    local dub_abs_offset = dub.pos + dub.snap
    local anchor_vo = find_anchor_vo_by_offset(vo_items, dub_abs_offset)
    if anchor_vo then
      local vo_abs_offset = anchor_vo.pos + anchor_vo.snap
      local ideal_start = vo_abs_offset - dub.snap
      if ideal_start < 0 then ideal_start = 0 end

      local final_start = ideal_start
      local final_end = final_start + dub.len
      local collided, collision_end = collides_with_placed(placed, final_start, final_end)
      while collided do
        final_start = collision_end
        final_end = final_start + dub.len
        collided, collision_end = collides_with_placed(placed, final_start, final_end)
      end

      placed[#placed + 1] = {
        start_pos = final_start,
        end_pos = final_end,
        item = dub.item,
      }

      if math.abs(final_start - ideal_start) > 0.0001 then
        log(string.format(
          "  ALIGN dub[%d] collision -> %.3fs (ideal %.3fs)",
          i, final_start, ideal_start))
      else
        log(string.format(
          "  ALIGN dub[%d] -> %.3fs (VO offset %.3fs)",
          i, final_start, vo_abs_offset))
      end
    end
  end

  for _, p in ipairs(placed) do
    reaper.SetMediaItemInfo_Value(p.item, "D_POSITION", p.start_pos)
  end

  return #placed
end


-- ═══════════════════════════════════════════════════════════
-- ANCHOR DUB TO MATCHED VO  (Essai 1 — en_id anchoring, mode "start")
--
-- Instead of the geometric "nearest VO offset" search, snap each
-- matched Dub clip onto the EXACT VO clip it was matched to
-- (en_id from sync_results.json). VO items sorted by position have
-- sorted index == en_id (same rule as Python's get_items_sorted).
--
-- Order-preserving: clips are placed in dub_id (recording) order and
-- never allowed to start before the previous clip ends. This keeps
-- out-of-order Gemini matches (a late Dub matched to an early VO)
-- from being yanked backwards — they get pushed forward to stay in
-- sequence, exactly like the Python order sweep.
-- ═══════════════════════════════════════════════════════════

local function anchor_dub_to_matched_vo(placements, align_mode)
  local track_vo = find_track_by_name(TRACK_VO_NAME)
  if not track_vo then
    log("  [ANCHOR] Skipped: VO track not found")
    return 0
  end
  if not placements or #placements == 0 then
    log("  [ANCHOR] Skipped: no matched clips to anchor")
    return 0
  end

  -- VO items sorted by position; sorted index (1-based) == en_id
  local vo = get_items_sorted_with_snap(track_vo)
  if #vo == 0 then
    log("  [ANCHOR] Skipped: no VO items")
    return 0
  end

  log("")
  log("[STEP 4] Anchoring Dub clips to matched VO markers (mode: start)...")
  log(string.format("  VO markers : %d", #vo))
  log(string.format("  Dub clips  : %d", #placements))

  -- Compute ideal start for each clip: align dub snap point to VO snap point
  local list = {}
  for _, p in ipairs(placements) do
    local vo_it = vo[p.en_id]
    if vo_it then
      local dub_snap = reaper.GetMediaItemInfo_Value(p.item, "D_SNAPOFFSET") or 0
      local dub_len  = reaper.GetMediaItemInfo_Value(p.item, "D_LENGTH") or 0
      local ideal = (vo_it.pos + vo_it.snap) - dub_snap  -- start: speech onsets aligned
      if ideal < 0 then ideal = 0 end
      list[#list + 1] = {
        item   = p.item,
        dub_id = p.dub_id,
        ideal  = ideal,
        len    = dub_len,
      }
    else
      log(string.format("  [ANCHOR] dub[%d]: en_id %d has no VO item (skipped)",
        p.dub_id, p.en_id))
    end
  end

  -- Place in dub_id (recording) order; forbid overlap / backward moves
  table.sort(list, function(a, b) return a.dub_id < b.dub_id end)

  local OVERLAP_TOL = 0.100  -- tolerate up to 100 ms overlap before pushing
  local prev_end = 0
  local count    = 0
  for _, it in ipairs(list) do
    local final_start = it.ideal
    local min_start = prev_end - OVERLAP_TOL
    if final_start < min_start then
      final_start = min_start         -- push forward, but keep <=100ms overlap
      log(string.format("  ANCHOR dub[%d] -> %.3fs (pushed, <=100ms overlap)",
        it.dub_id, final_start))
    else
      log(string.format("  ANCHOR dub[%d] -> %.3fs",
        it.dub_id, final_start))
    end
    if final_start < 0 then final_start = 0 end
    reaper.SetMediaItemInfo_Value(it.item, "D_POSITION", final_start)
    prev_end = final_start + it.len
    count = count + 1
  end

  return count
end


-- ═══════════════════════════════════════════════════════════
-- READ SUMMARY FROM RESULTS JSON
-- ═══════════════════════════════════════════════════════════

local function read_summary(results_path)
  local c = read_file(results_path)
  if not c then return nil end
  return {
    total_en  = c:match('"total_en"%s*:%s*(%d+)')  or "?",
    total_dub = c:match('"total_dub"%s*:%s*(%d+)') or "?",
    matched   = c:match('"matched"%s*:%s*(%d+)')   or "?",
    unmatched = c:match('"unmatched"%s*:%s*(%d+)') or "?",
    model     = c:match('"model"%s*:%s*"([^"]+)"') or "?",
    language  = c:match('"language"%s*:%s*"([^"]+)"') or "?",
    backend   = c:match('"backend"%s*:%s*"([^"]+)"') or "?",
  }
end


-- Erreurs d'acces aux services dans le journal du moteur (repris de reaper-mcp,
-- _llm_access_errors) : par service, cle refusee (401/403), quota (429) ou panne
-- (5xx). Renvoie (message, bloquant) ou nil. Une cle refusee bloque toujours ;
-- un quota ou une panne seulement si rien n'a ete cale (le moteur reessaie :
-- ces erreurs peuvent avoir ete rattrapees).
local API_SERVICES = {
  { name = "ElevenLabs (transcription)", pats = { "%[11LABS%] HTTP (%d%d%d)" } },
  { name = "AssemblyAI (transcription)", pats = { "%[ASSEMBLY%] HTTP (%d%d%d)", "%[ASSEMBLY%][^\n]-HTTP Error (%d%d%d)" } },
  { name = "LLM (matching)",             pats = { "%[OpenAI%-compatible%] HTTP (%d%d%d)", "%[GEMINI%] HTTP (%d%d%d)" } },
}

local function detect_api_problem(log_path, matched)
  local c = read_file(log_path)
  if not c then return nil end

  local lines, auth = {}, false
  for _, svc in ipairs(API_SERVICES) do
    local n = { auth = 0, quota = 0, server = 0 }
    for _, pat in ipairs(svc.pats) do
      for raw in c:gmatch(pat) do
        local code = tonumber(raw)
        if code == 401 or code == 403 then n.auth = n.auth + 1
        elseif code == 429 then n.quota = n.quota + 1
        elseif code >= 500 then n.server = n.server + 1 end
      end
    end
    if n.auth > 0 then
      auth = true
      lines[#lines + 1] = string.format("  - %s: KEY REFUSED (%d error(s))", svc.name, n.auth)
    end
    if n.quota > 0 then
      lines[#lines + 1] = string.format("  - %s: quota / rate limit reached (%d)", svc.name, n.quota)
    end
    if n.server > 0 then
      lines[#lines + 1] = string.format("  - %s: service error (%d)", svc.name, n.server)
    end
  end
  if #lines > 0 then
    local blocking = auth or tonumber(matched or "") == 0
    local out = { "Problem with an online service:", "" }
    for _, l in ipairs(lines) do out[#out + 1] = l end
    out[#out + 1] = ""
    if auth then
      out[#out + 1] = "Enter a valid key in Samahita Settings (copy it in full;"
      out[#out + 1] = "leaving the masked value keeps the old key)."
    else
      out[#out + 1] = "Check your plan on the service, or try again later."
    end
    out[#out + 1] = ""
    out[#out + 1] = blocking and "The timeline was not modified." or "Results were applied: check the unmatched blocks."
    out[#out + 1] = ""
    out[#out + 1] = "Full log:"
    out[#out + 1] = log_path
    return table.concat(out, "\n"), blocking
  end

  if c:match("%[OpenAI%-compatible%] HTTP 404") or c:match("All Gemini paths failed") then
    return table.concat({
      "The Gemini / LiteLLM endpoint did not respond correctly.",
      "",
      "Check:",
      "  - LiteLLM/OpenAI base URL, usually ending with /v1",
      "  - model name",
      "  - API key",
      "",
      "The timeline was not modified.",
      "",
      "Full log:",
      log_path,
    }, "\n"), true
  end

  return nil
end


-- ═══════════════════════════════════════════════════════════
-- LIVE LOG TAIL — polls log file and prints new lines to console
-- ═══════════════════════════════════════════════════════════

-- These are set by main() and read by the polling loop
local _poll_log_path    = nil
local _poll_done_path   = nil
local _poll_results_path = nil
local _poll_dub_items   = nil
local _poll_last_size   = 0
local _poll_start_time  = 0
-- (08/12) Sans log ni done apres ce delai, le moteur n'a pas demarre : on arrete d'attendre.
-- (Le log est cree par la redirection des le lancement, avant meme le moteur.)
local ENGINE_START_TIMEOUT = 30

-- 08/12 : si la synchro echoue apres la preparation, la preparation est annulee (son bloc d'annulation)
-- et les fichiers qu'elle a ecrits dans le dossier du projet sont effaces. Sinon une relance refait la
-- preparation par-dessus la precedente (Dialogue deja coupe, "Dialogue -20" empile, un render par morceau).
local PREP_UNDO_NAME = "Prepare tracks: normalize -20 LUFS + split + fades"
local _prep_pending  = nil   -- { dirs = { [dossier] = { [fichier] = true } } } : etat avant la preparation
local _python_launched = false

local function prep_snapshot_dirs()
  local dirs = {}
  local _, pf = reaper.EnumProjects(-1, "")
  local d1 = pf and pf:match("^(.*)[/\\][^/\\]+$")
  local d2 = reaper.GetProjectPath("")
  for _, d in ipairs({ d1 or "", d2 or "" }) do
    if d ~= "" and not dirs[d] then
      local set = {}
      reaper.EnumerateFiles(d, -1)                     -- -1 : relire le dossier (pas de cache)
      local i = 0
      while true do
        local f = reaper.EnumerateFiles(d, i)
        if not f then break end
        set[f] = true; i = i + 1
      end
      dirs[d] = set
    end
  end
  return dirs
end

local function rollback_prep(reason)
  local p = _prep_pending
  _prep_pending = nil
  if not p then return end
  local sep = package.config:sub(1, 1)
  if reaper.Undo_CanUndo2(0) ~= PREP_UNDO_NAME then
    log("\n[PREP] not undone (" .. tostring(reason) .. "): the project was changed in the meantime.")
    return
  end
  reaper.Undo_DoUndo2(0)
  reaper.UpdateArrange()
  local removed, left = 0, 0
  local now_all = prep_snapshot_dirs()
  for d, before in pairs(p.dirs) do
    for f in pairs(now_all[d] or {}) do
      if not before[f] and f:lower():match("%.wav$") then
        if os.remove(d .. sep .. f) then removed = removed + 1 else left = left + 1 end
      end
    end
  end
  log(string.format("\n[PREP] undone (%s): tracks back as before this run ; %d file(s) written by the preparation deleted%s.",
    tostring(reason), removed, left > 0 and (", " .. left .. " could not be deleted") or ""))
end

-- ═══════════════════════════════════════════════════════════
-- EMBEDDED PREP + FINALIZE  (portés des briques validées :
--   prepare_normalize_split.lua  &  finalize_dialogue.lua)
-- run_prep()     -> normalise -20 LUFS + "Dialogue -20" + split silence + fades
-- run_finalize() -> Dialogue continu audible + "Dialogue split" muté
-- Chaque fonction renvoie (ok:boolean, summary:table<string>). Noms de pistes
-- par défaut (Dialogue/Dub) — comme les briques standalone validées.
-- ═══════════════════════════════════════════════════════════
local run_prep, run_finalize
do
local TARGET_LUFS = -20.0
local FADE_LEN    = 0.100          -- 100 ms
local RENDER_SR   = 48000          -- Hz pour l'extraction Dialogue
local FFMPEG_OVERRIDE = ""          -- ex: "/opt/homebrew/bin/ffmpeg"
local EXT_SECTION = "prep_normalize_split"

local TRACK = { dialogue = "Dialogue", dub = "Dub", video = "video" }

-- Split silence (brique validée SplitSilencesansSMS) — UN preset par piste.
-- (fade_pad obsolète : les fades sont posés à l'étape 4.)
local P_DUB = {           -- fallback ; les 4 premiers sont overridés par SPLIT_DUB_* (dialogue)
  threshold_db  = -32.0,   -- seuil d'ouverture : au-dessus = son
  hysteresis_db = -10.0,   -- ferme à threshold + hysteresis
  min_slice     = 0.122,   -- durée mini d'un segment de son
  min_silence   = 0.149,   -- durée mini d'un silence pour couper
  leading_pad   = 0.100,   -- marge avant chaque segment (s)
  trailing_pad  = 0.200,   -- marge après chaque segment (s)
}
local P_DIALOGUE = {       -- fallback ; les 4 premiers sont overridés par SPLIT_DLG_* (dialogue)
  threshold_db  = -28.0,
  hysteresis_db = -10.0,
  min_slice     = 0.122,
  min_silence   = 0.149,
  leading_pad   = 0.100,
  trailing_pad  = 0.100,
}
local ANALYSIS_WIN = 0.005 -- résolution d'analyse (5 ms)

-- ─────────────────────────────────────────────────────
-- Utilitaires
-- ─────────────────────────────────────────────────────
local function db_to_amp(db) return 10 ^ (db / 20) end

local function track_name(tr)
  local _, n = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
  return n or ""
end

local function find_track(name)
  local target = name:lower()
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if track_name(tr):lower() == target then return tr end
  end
  return nil
end

local function find_or_create_track(name)
  local tr = find_track(name)
  if tr then return tr end
  local idx = reaper.CountTracks(0)
  reaper.InsertTrackAtIndex(idx, true)
  tr = reaper.GetTrack(0, idx)
  reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", name, true)
  return tr
end

local function collect_items(track)
  local items = {}
  if not track then return items end
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    items[#items + 1] = reaper.GetTrackMediaItem(track, i)
  end
  return items
end

local function get_project_folder()
  local _, pf = reaper.EnumProjects(-1, "")
  if pf and pf ~= "" then
    local folder = pf:match("^(.*)[/\\][^/\\]+$")
    if folder and folder ~= "" then return folder end
  end
  local fb = reaper.GetProjectPath("")
  if fb and fb ~= "" then return fb end
  return nil
end

local function basename_noext(path)
  local base = path:match("[^/\\]+$") or path
  return (base:gsub("%.[^%.]+$", ""))
end

-- ───── LUFS (SWS) ─────
local function get_take_lufs(take)
  if not reaper.NF_AnalyzeTakeLoudness_IntegratedOnly then
    error("SWS est requis pour la normalisation LUFS.")
  end
  local a, b = reaper.NF_AnalyzeTakeLoudness_IntegratedOnly(take, 0.0)
  if type(a) == "number" and a < 100 then return a end
  if type(b) == "number" and b < 100 then return b end
  return nil
end

local function normalize_one_item(item)
  local take = reaper.GetActiveTake(item)
  if not take or reaper.TakeIsMIDI(take) then return false end
  local lufs = get_take_lufs(take)
  if not lufs or lufs <= -150 then return false end
  local gain = 10 ^ ((TARGET_LUFS - lufs) / 20)
  local cur = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL")
  reaper.SetMediaItemTakeInfo_Value(take, "D_VOL", cur * gain)
  return true
end

-- Plusieurs items → UN gain commun (comme un seul fichier).
local function normalize_items_as_one(items)
  -- Collecte des items audio valides + duree totale
  local list, total_dur = {}, 0.0
  for _, item in ipairs(items) do
    local take = reaper.GetActiveTake(item)
    if take and not reaper.TakeIsMIDI(take) then
      local dur = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
      if dur and dur > 0 then
        list[#list + 1] = { take = take, dur = dur }
        total_dur = total_dur + dur
      end
    end
  end
  if total_dur <= 0 then return false end

  -- > 5 min : on n'analyse que les blocs les plus LONGS couvrant ~85% de la duree
  -- (max 25). La formule etant ponderee par la duree, les petits blocs omis ne
  -- changent quasi rien. <= 5 min : analyse complete (exacte).
  local SAMPLE_OVER_SEC, COVER_FRAC, MAX_ANALYZE = 300.0, 0.85, 25
  local sampled = (total_dur > SAMPLE_OVER_SEC)
  if sampled then
    table.sort(list, function(a, b) return a.dur > b.dur end)
  end

  local sum_pow_dur, sum_dur, n_analyzed, acc = 0.0, 0.0, 0, 0.0
  for _, e in ipairs(list) do
    local lufs = get_take_lufs(e.take)
    if lufs and lufs > -150 then
      sum_pow_dur = sum_pow_dur + (10 ^ (lufs / 10)) * e.dur
      sum_dur = sum_dur + e.dur
    end
    n_analyzed = n_analyzed + 1
    acc = acc + e.dur
    if sampled and (acc >= COVER_FRAC * total_dur or n_analyzed >= MAX_ANALYZE) then
      break
    end
  end
  if sum_dur <= 0 then return false end

  local combined_lufs = 10 * (math.log(sum_pow_dur / sum_dur) / math.log(10))
  local gain = 10 ^ ((TARGET_LUFS - combined_lufs) / 20)
  for _, e in ipairs(list) do
    local cur = reaper.GetMediaItemTakeInfo_Value(e.take, "D_VOL")
    reaper.SetMediaItemTakeInfo_Value(e.take, "D_VOL", cur * gain)
  end
  return true, combined_lufs, sampled, n_analyzed, #list
end

-- 19/12 : AI Dubbing (Shift+Ctrl+G) : un fichier de doublage IA melange plusieurs voix a des niveaux
-- differents. Apres le gain commun et le split, chaque bloc est remis a -20 LUFS. Garde-fous : un bloc de
-- moins de BLK_MIN_LEN s (mot, souffle, rire) prend la correction du bloc long le plus proche (LUFS peu
-- fiable sur si peu de son) ; la correction reste dans +/- BLK_MAX_DB du gain commun (un chuchotement
-- n'est pas remonte au niveau d'une phrase normale). La mesure SWS inclut deja le volume du bloc.
local BLK_MIN_LEN, BLK_MAX_DB = 1.5, 10.0
local function normalize_dub_blocks(items)
  local list = {}
  for _, it in ipairs(items) do
    local tk = reaper.GetActiveTake(it)
    if tk and not reaper.TakeIsMIDI(tk) then
      local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
      local len = reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
      local e = { take = tk, mid = pos + len / 2 }
      if len >= BLK_MIN_LEN then
        local lufs = get_take_lufs(tk)
        if lufs and lufs > -150 then
          e.db = math.max(-BLK_MAX_DB, math.min(BLK_MAX_DB, TARGET_LUFS - lufs))
        end
      end
      list[#list + 1] = e
    end
  end
  local long = {}
  for _, e in ipairs(list) do if e.db then long[#long + 1] = e end end
  if #long == 0 then return "AI Dubbing : aucun bloc assez long, niveaux par bloc inchanges" end
  local n_short, n_cap, maxd = 0, 0, 0
  for _, e in ipairs(list) do
    local d = e.db
    if not d then
      local best, bd = nil, math.huge
      for _, l in ipairs(long) do
        local dist = math.abs(l.mid - e.mid)
        if dist < bd then best, bd = l, dist end
      end
      d = best.db; n_short = n_short + 1
    end
    if math.abs(d) >= BLK_MAX_DB - 1e-9 then n_cap = n_cap + 1 end
    maxd = math.max(maxd, math.abs(d))
    local cur = reaper.GetMediaItemTakeInfo_Value(e.take, "D_VOL")
    reaper.SetMediaItemTakeInfo_Value(e.take, "D_VOL", cur * 10 ^ (d / 20))
  end
  return string.format("AI Dubbing : %d blocs remis a -20 LUFS un par un (%d courts alignes sur le bloc voisin, %d limites a +/-%.0f dB, correction max %.1f dB)",
    #list, n_short, n_cap, BLK_MAX_DB, maxd)
end

local function normalize_track(items)
  if #items == 0 then return "vide" end
  if #items == 1 then
    normalize_one_item(items[1])
    return "1 item -> -20 LUFS"
  end
  local ok, comb, sampled, na, ntot = normalize_items_as_one(items)
  if ok then
    if sampled then
      return string.format("%d items -> gain commun (%.1f LUFS -> -20 ; echantillon %d/%d blocs longs, >5min)", #items, comb, na, ntot)
    end
    return string.format("%d items -> gain commun (combiné %.1f LUFS -> -20)", #items, comb)
  end
  return string.format("%d items -> non normalisés (LUFS illisible)", #items)
end

-- ───── Split silence (brique validée SplitSilencesansSMS : pic + hystérésis) ─────
local function lin_to_db(x)
  if x <= 1e-9 then return -150.0 end
  return 20.0 * math.log(x, 10)
end

-- Détecte les segments de SON d'un item (temps projet).
-- Renvoie (padded, item_pos, item_end) ou nil si non audio.
-- Tient compte du gain de take (D_VOL = normalisation) : le split tourne APRÈS
-- la normalisation, donc on analyse le niveau RÉEL entendu (retirer * take_vol
-- pour revenir au pic brut de la source, comme le test standalone).
local function detect_sound_regions(item, p)
  local take = reaper.GetActiveTake(item)
  if not take or reaper.TakeIsMIDI(take) then return nil end

  local source = reaper.GetMediaItemTake_Source(take)
  local samplerate = reaper.GetMediaSourceSampleRate(source)
  if samplerate == 0 then return nil end
  local numch = reaper.GetMediaSourceNumChannels(source)
  if numch == 0 then numch = 1 end

  local playrate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  if playrate == 0 then playrate = 1 end
  local take_vol = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL") or 1.0

  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local item_end = item_pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")

  local aa = reaper.CreateTakeAudioAccessor(take)
  local aa_start = reaper.GetAudioAccessorStartTime(aa)
  local aa_end   = reaper.GetAudioAccessorEndTime(aa)
  local src_dur  = aa_end - aa_start
  if src_dur <= 0 then reaper.DestroyAudioAccessor(aa); return nil end

  local block_len    = math.max(1, math.floor(ANALYSIS_WIN * samplerate))
  local total_samps  = math.floor(src_dur * samplerate)
  local total_blocks = math.floor(total_samps / block_len)

  local function block_pos(b)
    return item_pos + (b * block_len) / samplerate / playrate
  end

  local open_th  = p.threshold_db                    -- silence -> son
  local close_th = p.threshold_db + p.hysteresis_db  -- son -> silence

  local blocks_per_chunk = 2048
  local chunk_samps = block_len * blocks_per_chunk
  local buffer = reaper.new_array(chunk_samps * numch)

  local regions, in_sound, cur_start = {}, false, 0
  local b, read_off = 0, 0
  while b < total_blocks do
    local samps_left = total_samps - read_off
    local n = math.min(chunk_samps, samps_left)
    if n <= 0 then break end
    buffer.clear()
    reaper.GetAudioAccessorSamples(aa, samplerate, numch,
      aa_start + read_off / samplerate, n, buffer)
    local nblocks = math.floor(n / block_len)
    for cb = 0, nblocks - 1 do
      local peak = 0.0
      local base = cb * block_len * numch
      for s = 0, block_len - 1 do
        local idx = base + s * numch
        for c = 1, numch do
          local v = buffer[idx + c]
          if v < 0 then v = -v end
          if v > peak then peak = v end
        end
      end
      local db = lin_to_db(peak * take_vol)   -- niveau réel = source × gain de normalisation
      if not in_sound then
        if db > open_th then in_sound = true; cur_start = block_pos(b) end
      else
        if db < close_th then
          in_sound = false
          regions[#regions + 1] = { s = cur_start, e = block_pos(b) }
        end
      end
      b = b + 1
    end
    read_off = read_off + nblocks * block_len
  end
  if in_sound then regions[#regions + 1] = { s = cur_start, e = item_end } end
  reaper.DestroyAudioAccessor(aa)

  -- 1) fusionner les silences trop courts (< min_silence)
  local merged = {}
  for _, r in ipairs(regions) do
    local last = merged[#merged]
    if last and (r.s - last.e) < p.min_silence then last.e = r.e
    else merged[#merged + 1] = { s = r.s, e = r.e } end
  end
  -- 2) éliminer les segments trop courts (< min_slice)
  local kept = {}
  for _, r in ipairs(merged) do
    if (r.e - r.s) >= p.min_slice then kept[#kept + 1] = r end
  end
  -- 3) pads + clamp aux bornes + fusion des recouvrements
  local padded = {}
  for _, r in ipairs(kept) do
    local s = math.max(item_pos, r.s - p.leading_pad)
    local e = math.min(item_end, r.e + p.trailing_pad)
    local last = padded[#padded]
    if last and s <= last.e then if e > last.e then last.e = e end
    else padded[#padded + 1] = { s = s, e = e } end
  end
  return padded, item_pos, item_end
end

-- Découpe un item selon les intervalles à garder, supprime le silence,
-- et pose le fade in/out (100 ms) sur chaque clip conservé (logique SplitSilencesansSMS).
local function split_and_clean(track, item, keep, item_pos, item_end)
  if #keep == 0 then
    reaper.DeleteTrackMediaItem(track, item)  -- tout silence -> on retire l'item
    return 0
  end
  local eps = 1e-6
  local cuts = {}
  for _, r in ipairs(keep) do
    if r.s > item_pos + eps and r.s < item_end - eps then cuts[#cuts + 1] = r.s end
    if r.e > item_pos + eps and r.e < item_end - eps then cuts[#cuts + 1] = r.e end
  end
  table.sort(cuts)

  local pieces, cur = { item }, item
  for _, cp in ipairs(cuts) do
    local right = reaper.SplitMediaItem(cur, cp)
    if right then pieces[#pieces + 1] = right; cur = right end
  end

  local function in_keep(pos)
    for _, r in ipairs(keep) do
      if pos >= r.s and pos <= r.e then return true end
    end
    return false
  end

  local kept_count = 0
  for _, pc in ipairs(pieces) do
    local pos = reaper.GetMediaItemInfo_Value(pc, "D_POSITION")
    local len = reaper.GetMediaItemInfo_Value(pc, "D_LENGTH")
    if in_keep(pos + len / 2) then
      kept_count = kept_count + 1
      local fade = math.min(FADE_LEN, len / 2)   -- fade in/out, bridé pour les clips courts
      reaper.SetMediaItemInfo_Value(pc, "D_FADEINLEN", fade)
      reaper.SetMediaItemInfo_Value(pc, "D_FADEOUTLEN", fade)
    else
      reaper.DeleteTrackMediaItem(track, pc)
    end
  end
  return kept_count
end

-- Applique le split silence à tous les items d'une piste. Retourne le nb de clips.
local function split_track(track, p)
  if not track then return 0 end
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    items[#items + 1] = reaper.GetTrackMediaItem(track, i)
  end
  local kept = 0
  for _, item in ipairs(items) do
    local keep, ipos, iend = detect_sound_regions(item, p)
    if keep ~= nil then
      kept = kept + split_and_clean(track, item, keep, ipos, iend)
    end
  end
  return kept
end

-- ───── ffmpeg (repris de MP4toWAVEviaFFMMPEG_Multi) ─────
local function test_ffmpeg(path)
  if not path or path == "" then return false end
  if path:find("[/\\]") and not reaper.file_exists(path) then return false end
  local out = PLAT.run('"' .. path .. '" -version', 5000)
  return out ~= nil and out:find("ffmpeg version") ~= nil
end

-- Chemin forcé (FFMPEG_OVERRIDE) s'il marche, sinon recherche Mac/Windows (autosync_platform.lua).
local function resolve_ffmpeg()
  if test_ffmpeg(FFMPEG_OVERRIDE) then
    reaper.SetExtState(EXT_SECTION, "ffmpeg_path", FFMPEG_OVERRIDE, true)
    return FFMPEG_OVERRIDE
  end
  return PLAT.find_ffmpeg(EXT_SECTION)
end

-- Construit Dialogue depuis les items Video (extraction audio 48k/16bit).
-- Retourne (nb_importes, message_erreur_ou_nil).
-- Vrai s'il existe une piste dont le nom CONTIENT "Dialogue" (VO/OV...) AVEC du son.
local function has_dialogue_track_with_audio()
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if track_name(tr):lower():find("dialogue", 1, true) and reaper.CountTrackMediaItems(tr) > 0 then
      return true
    end
  end
  return false
end

-- Plan video ("All video..." / "Plan...", image seule 18/11) : pas de son, jamais source de Dialogue.
local function video_has_sound(video_tr)
  for _, it in ipairs(collect_items(video_tr)) do
    local tk = reaper.GetActiveTake(it)
    local src = tk and reaper.GetMediaItemTake_Source(tk)
    local fn = (src and reaper.GetMediaSourceFileName(src, "") or ""):match("([^/\\]+)$") or ""
    fn = fn:lower()
    local fn2 = fn:gsub("[%s_%-%.]+", " ")   -- "All_video" (25/11)
    -- 28/11 : "Plan" n'importe ou (debut de mot) ; "All titles" n'est jamais la source du Dialogue
    if fn ~= "" and not fn2:find("%f[%a]all ?videos?%f[%A]") and not fn2:find("%f[%a]plan")
       and not fn2:find("%f[%a]all ?titles?%f[%A]") then return true end
  end
  return false
end

local function build_dialogue_from_video(dialogue_tr, video_tr, folder)
  local vitems = collect_items(video_tr)
  if #vitems == 0 then return 0, nil end
  local ffmpeg = resolve_ffmpeg()
  if not ffmpeg then
    return 0, "ffmpeg introuvable : impossible de construire Dialogue depuis Video."
  end

  table.sort(vitems, function(a, b)
    return reaper.GetMediaItemInfo_Value(a, "D_POSITION") < reaper.GetMediaItemInfo_Value(b, "D_POSITION")
  end)

  local imported = 0
  for idx, item in ipairs(vitems) do
    local take = reaper.GetActiveTake(item)
    if take then
      local src = reaper.GetMediaSourceFileName(reaper.GetMediaItemTake_Source(take), "")
      if src and src ~= "" then
        local suffix = (#vitems > 1) and ("_dialogue_" .. idx) or "_dialogue"
        local out = PLAT.join(folder, basename_noext(src) .. suffix .. ".wav")
        local cmd = string.format('"%s" -y -i "%s" -vn -ar %d -c:a pcm_s16le "%s"',
          ffmpeg, src, RENDER_SR, out)
        reaper.ExecProcess(cmd, 0)
        if reaper.file_exists(out) then
          local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
          reaper.SetOnlyTrackSelected(dialogue_tr)
          reaper.SetEditCurPos(pos, false, false)
          reaper.InsertMedia(out, 0)
          imported = imported + 1
        end
      end
    end
  end
  return imported, nil
end

-- ───── Duplication d'items vers une nouvelle piste (chunk = copie fidèle) ─────
local function create_track_after(after_tr, name)
  -- IP_TRACKNUMBER (1-based) = index 0-based du slot juste APRÈS after_tr
  local idx = math.floor(reaper.GetMediaTrackInfo_Value(after_tr, "IP_TRACKNUMBER"))
  reaper.InsertTrackAtIndex(idx, true)
  local tr = reaper.GetTrack(0, idx)
  reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", name, true)
  return tr
end

local function duplicate_items_to_track(items, target)
  local n = 0
  for _, item in ipairs(items) do
    local ni = reaper.AddMediaItemToTrack(target)
    local _, chunk = reaper.GetItemStateChunk(item, "", false)
    if chunk and chunk ~= "" then
      reaper.SetItemStateChunk(ni, chunk, false)  -- copie position, source, offset, D_VOL, fades
      n = n + 1
    end
  end
  return n
end

local NAME_DIALOGUE = "Dialogue"
local NAME_D20      = "Dialogue -20"
local NAME_SPLIT    = "Dialogue split"

-- ── Voix IA (05/11/2026) ─────────────────────────────
-- Un doublage IA est un peu plus long que l'anglais et marque des pauses
-- courtes et nettes. Reponse "IA" a la question de Shift+Ctrl+E :
--   1. toute la piste Dub est acceleree pour que sa PAROLE ACTIVE (pauses de
--      200 ms et plus retirees, seuil = voix - 30 dB) egale celle de l'anglais
--      (l'avait fait a l'oreille : +3,5 % -> parole active a 0,3 % pres) ;
--      accelerer seulement, de +1 % a +10 %, hauteur conservee, puis chaque
--      item est "colle" (Glue -> WAV) : a constate des coupes bizarres en
--      decoupant un mp3 lu avec une vitesse modifiee, et passait par un WAV ;
--   2. marge de fin du Dub a 0,1 s au lieu de 0,2 s pour le decoupage : coupe
--      les pauses de 0,2 s (sur une voix humaine, ca tronque parfois des fins de
--      mots douces : OCD-7569, d'ou une question et pas un reglage par defaut).
--   Regle  : le depassement (etendue parlee du Dub - celle de l'anglais)
--   = parole en trop + silence en trop. Seule la PAROLE en trop se corrige en
--   accelerant ; le silence en trop est retire par le decoupage. Vitesse =
--   parole Dub / parole anglaise, plafonnee par etendue Dub / etendue anglaise
--   (jamais plus court que l'anglais) et a +10 %.
-- Tout doublage en mp3 (humain ou IA) est rendu en WAV 48 kHz avant le
-- decoupage : un mp3 se decoupe mal (decalage d'encodeur, trames de 24 ms).
local AI_MIN_SPEEDUP, AI_MAX_SPEEDUP = 0.01, 0.10

-- Niveaux (dB, tranches de 5 ms, 8 kHz) de la prise de chaque item.
local function item_levels(item)
  local take = reaper.GetActiveTake(item)
  if not take or reaper.TakeIsMIDI(take) then return {} end
  local src = reaper.GetMediaItemTake_Source(take)
  local nch = math.max(1, reaper.GetMediaSourceNumChannels(src))
  local SR, BL = 8000, 40
  local aa = reaper.CreateTakeAudioAccessor(take)
  local t0, t1 = reaper.GetAudioAccessorStartTime(aa), reaper.GetAudioAccessorEndTime(aa)
  local nb = math.floor((t1 - t0) * SR / BL)
  local chunk = 1024
  local buf = reaper.new_array(chunk * BL * nch)
  local out, b = {}, 0
  while b < nb do
    local n = math.min(chunk, nb - b)
    buf.clear()
    reaper.GetAudioAccessorSamples(aa, SR, nch, t0 + b * BL / SR, n * BL, buf)
    for k = 0, n - 1 do
      local e, base = 0, k * BL * nch
      for i = 1, BL * nch do local v = buf[base + i]; e = e + v * v end
      out[#out + 1] = 10 * math.log(e / (BL * nch) + 1e-12, 10)
    end
    b = b + n
  end
  reaper.DestroyAudioAccessor(aa)
  return out
end

-- Parole active (s) d'une piste : tranches au-dessus de (90e centile - 30 dB),
-- trous de moins de 200 ms comptes comme parole.
local function active_speech(items)
  local all, per = {}, {}
  for i, it in ipairs(items) do
    per[i] = item_levels(it)
    for _, v in ipairs(per[i]) do if v > -60 then all[#all + 1] = v end end
  end
  if #all == 0 then return 0, 0 end
  table.sort(all)
  local x = 0.9 * (#all - 1); local lo = math.floor(x)
  local p90 = all[lo + 1] + ((all[math.min(lo + 1, #all - 1) + 1]) - all[lo + 1]) * (x - lo)
  local thr, gap = p90 - 30, math.floor(0.2 / 0.005)
  local total, t_first, t_last = 0, math.huge, -math.huge
  for i, lv in ipairs(per) do
    local first, last, k0
    for k, v in ipairs(lv) do
      if v > thr then
        k0 = k0 or k
        if last and k - last >= gap then total = total + (last - first + 1); first = k end
        first = first or k; last = k
      end
    end
    if first then
      total = total + (last - first + 1)
      local pos = reaper.GetMediaItemInfo_Value(items[i], "D_POSITION")
      t_first = math.min(t_first, pos + (k0 - 1) * 0.005)
      t_last = math.max(t_last, pos + last * 0.005)
    end
  end
  return total * 0.005, (t_last > t_first) and (t_last - t_first) or 0, (t_first < math.huge) and t_first or nil
end

-- Voix IA : un doublage IA commence souvent tout de suite, alors que l'anglais
-- commence plus loin. Si le premier son du Dub arrive plus de AI_ALIGN_MIN_S
-- avant le premier son du Dialogue, toute la piste Dub est decalee pour que
-- les deux premiers sons coincident (demande 08/11/2026). Le reste de
-- l'auto-sync part ensuite de cette position.
local AI_ALIGN_MIN_S = 3.0
local function ai_align_start(dub, dlg, summary)
  if #dub == 0 or #dlg == 0 then return end
  local _, _, dub_first = active_speech(dub)
  local _, _, dlg_first = active_speech(dlg)
  if not dub_first or not dlg_first then
    summary[#summary + 1] = "Voix IA : premier son non mesuré, Dub non recalé"; return
  end
  local delta = dlg_first - dub_first
  if delta <= AI_ALIGN_MIN_S then
    summary[#summary + 1] = string.format("Voix IA : début du Dub non recalé (premier son %.2f s, anglais %.2f s, écart %+.2f s ≤ %.0f s)",
      dub_first, dlg_first, delta, AI_ALIGN_MIN_S)
    return
  end
  for _, it in ipairs(dub) do
    reaper.SetMediaItemInfo_Value(it, "D_POSITION", reaper.GetMediaItemInfo_Value(it, "D_POSITION") + delta)
  end
  summary[#summary + 1] = string.format("Voix IA : Dub décalé de %+.2f s (premier son %.2f s → %.2f s, sur le premier son de l'anglais)",
    delta, dub_first, dlg_first)
end

-- Rend les items en WAV a 48 kHz (Item: Glue items, un par un : n'applique ni
-- les FX de la piste ni ceux du master), taux d'echantillonnage du projet remis apres.
local function glue_items_48k(items)
  if #items == 0 then return 0 end
  local sr0, use0 = reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false), reaper.GetSetProjectInfo(0, "PROJECT_SRATE_USE", 0, false)
  reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 48000, true)
  reaper.GetSetProjectInfo(0, "PROJECT_SRATE_USE", 1, true)
  for _, it in ipairs(items) do
    reaper.SelectAllMediaItems(0, false)
    reaper.SetMediaItemSelected(it, true)
    reaper.Main_OnCommand(40362, 0)   -- Item: Glue items
  end
  reaper.SelectAllMediaItems(0, false)
  reaper.GetSetProjectInfo(0, "PROJECT_SRATE", sr0, true)
  reaper.GetSetProjectInfo(0, "PROJECT_SRATE_USE", use0, true)
  return #items
end

local function is_mp3(item)
  local tk = reaper.GetActiveTake(item)
  local src = tk and reaper.GetMediaItemTake_Source(tk)
  local fn = src and reaper.GetMediaSourceFileName(src, "") or ""
  return fn:lower():match("%.mp3$") ~= nil
end

-- Voix IA : decide l'acceleration (part du depassement due a la parole). Renvoie la vitesse ou nil.
local function ai_rate(dub_tr, dub, dlg, summary)
  if #dub == 0 or #dlg == 0 then
    summary[#summary + 1] = "Voix IA : vitesse non calculée (piste Dub ou Dialogue vide)"; return nil
  end
  local _, done = reaper.GetSetMediaTrackInfo_String(dub_tr, "P_EXT:AutoSync_ai_speed", "", false)
  if done ~= "" then
    summary[#summary + 1] = "Voix IA : Dub déjà accéléré (" .. done .. "), pas de nouvelle accélération"; return nil
  end
  for _, it in ipairs(dub) do
    local tk = reaper.GetActiveTake(it)
    if tk and math.abs(reaper.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE") - 1) > 1e-6 then
      summary[#summary + 1] = "Voix IA : Dub déjà à une autre vitesse, pas de nouvelle accélération"; return nil
    end
  end
  local fr, fr_span = active_speech(dub)
  local en, en_span = active_speech(dlg)
  if en <= 0 or fr_span <= 0 or en_span <= 0 then summary[#summary + 1] = "Voix IA : parole non mesurée"; return nil end
  local over = fr_span - en_span                       -- depassement
  -- Methode de l'auteur : dernier son du Dub sur le dernier son de l'anglais (etendues),
  -- relativise par la densite (parole / etendue) : etendue x densite = parole active.
  local info = string.format("fin du Dub %+.1f %% après l'anglais (%.1f s / %.1f s) ; densité Dub %.1f %% / anglais %.1f %%",
    (fr_span / en_span - 1) * 100, fr_span, en_span, fr / fr_span * 100, en / en_span * 100)
  if over <= 0 then
    summary[#summary + 1] = "Voix IA : ne déborde pas, pas d'accélération — " .. info; return nil
  end
  local rate = math.min(fr / en, fr_span / en_span, 1 + AI_MAX_SPEEDUP)
  if rate - 1 < AI_MIN_SPEEDUP then
    summary[#summary + 1] = "Voix IA : parole en trop sous 1 % (le silence en trop sera retiré par le découpage) — pas d'accélération — " .. info; return nil
  end
  summary[#summary + 1] = string.format("Voix IA : Dub accéléré de %+.1f %% (écart de fin relativisé par la densité) — %s", (rate - 1) * 100, info)
  return rate
end

-- Avant le decoupage : acceleration eventuelle (voix IA), puis WAV 48 kHz pour
-- les items en mp3 ou acceleres.
local function prepare_dub_audio(summary)
  local dub_tr, dlg_tr = find_track(TRACK.dub), find_track(TRACK.dialogue)
  local dub = collect_items(dub_tr)
  if #dub == 0 then return end
  if AI_VOICE then ai_align_start(dub, collect_items(dlg_tr), summary) end
  -- 30/11  : plus d'acceleration de la voix IA (ni rendu WAV accelere), meme si le Dub est plus long
  -- que l'anglais ; reste le debut recale sur l'anglais (marge de fin = humain depuis le 30/11). ai_rate() garde pour memoire.
  local rate = nil
  if AI_VOICE then summary[#summary + 1] = "Voix IA : pas d'accélération (désactivée le 30/11), début recalé sur l'anglais" end
  local to_glue = {}
  if rate then
    local p0 = math.huge
    for _, it in ipairs(dub) do p0 = math.min(p0, reaper.GetMediaItemInfo_Value(it, "D_POSITION")) end
    for _, it in ipairs(dub) do
      local tk = reaper.GetActiveTake(it)
      reaper.SetMediaItemTakeInfo_Value(tk, "D_PLAYRATE", rate)
      reaper.SetMediaItemTakeInfo_Value(tk, "B_PPITCH", 1)            -- hauteur conservee
      local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
      reaper.SetMediaItemInfo_Value(it, "D_POSITION", p0 + (pos - p0) / rate)
      reaper.SetMediaItemInfo_Value(it, "D_LENGTH", reaper.GetMediaItemInfo_Value(it, "D_LENGTH") / rate)
      to_glue[#to_glue + 1] = it
    end
    reaper.GetSetMediaTrackInfo_String(dub_tr, "P_EXT:AutoSync_ai_speed", string.format("%+.1f %%", (rate - 1) * 100), true)
  else
    for _, it in ipairs(dub) do if is_mp3(it) then to_glue[#to_glue + 1] = it end end
  end
  local n = glue_items_48k(to_glue)
  if n > 0 then
    summary[#summary + 1] = string.format("Dub : %d item(s) rendu(s) en WAV 48 kHz%s", n, rate and " (accélérés)" or " (sources mp3)")
  end
end

-- Nettoyage de l'anglais pour les coupes (23/11) : filtres + Voice De-noise Delta en effets de prise,
-- calcules dans un nouveau fichier (action REAPER "Apply track/take FX to items", FX de PISTE coupes le
-- temps du calcul), ancienne prise retiree, puis le Dialogue est renormalise a -20 LUFS (le split depend
-- du niveau). Renvoie le texte du recapitulatif ou leve une erreur.
local APPLY_FX_TO_ITEMS, CROP_TO_ACTIVE_TAKE = 40209, 40131
local function clean_dialogue_for_split(dialogue_tr)
  local items = collect_items(dialogue_tr)
  if #items == 0 then return "Dialogue clean: no item" end
  local sel = {}
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i); sel[#sel + 1] = { it, reaper.IsMediaItemSelected(it) }
  end
  reaper.SelectAllMediaItems(0, false)
  local n = 0
  for _, it in ipairs(items) do
    local tk = reaper.GetActiveTake(it)
    if tk and not reaper.TakeIsMIDI(tk) then
      for _ = 1, 2 do                                   -- 2 filtres en serie : 24 dB/octave
        local f = reaper.TakeFX_AddByName(tk, CLEAN_FX_FILTER, -1)
        if f < 0 then error("REAPER does not find the plug-in " .. CLEAN_FX_FILTER) end
        reaper.TakeFX_SetParam(tk, f, 0, CLEAN_HPF_HZ)
        reaper.TakeFX_SetParam(tk, f, 1, CLEAN_LPF_HZ)
      end
      local d = reaper.TakeFX_AddByName(tk, CLEAN_FX_DENOISE, -1)
      if d < 0 then error("REAPER does not find the plug-in " .. CLEAN_FX_DENOISE .. " (Samahita installer)") end
      reaper.TakeFX_SetParam(tk, d, 0, CLEAN_DN_THR_DB)
      reaper.TakeFX_SetParam(tk, d, 1, CLEAN_DN_RED_DB)
      reaper.SetMediaItemSelected(it, true)
      n = n + 1
    end
  end
  local fxen = reaper.GetMediaTrackInfo_Value(dialogue_tr, "I_FXEN")
  reaper.SetMediaTrackInfo_Value(dialogue_tr, "I_FXEN", 0)   -- FX de la piste hors du calcul
  local ok, err = pcall(function()
    if n > 0 then
      reaper.Main_OnCommand(APPLY_FX_TO_ITEMS, 0)
      reaper.Main_OnCommand(CROP_TO_ACTIVE_TAKE, 0)
    end
  end)
  reaper.SetMediaTrackInfo_Value(dialogue_tr, "I_FXEN", fxen)
  -- prises calculees : sans effet restant, volume de prise remis a 1 avant la renormalisation
  local done = 0
  for _, it in ipairs(collect_items(dialogue_tr)) do
    local tk = reaper.GetActiveTake(it)
    if tk then
      for i = reaper.TakeFX_GetCount(tk) - 1, 0, -1 do reaper.TakeFX_Delete(tk, i) end
      reaper.SetMediaItemTakeInfo_Value(tk, "D_VOL", 1.0)
      done = done + 1
    end
  end
  reaper.SelectAllMediaItems(0, false)
  for _, x in ipairs(sel) do if reaper.ValidatePtr2(0, x[1], "MediaItem*") then reaper.SetMediaItemSelected(x[1], x[2]) end end
  if not ok then error("Dialogue clean: " .. tostring(err)) end
  local norm = normalize_track(collect_items(dialogue_tr))
  return string.format("Dialogue clean (cuts only): %d item(s) HPF %d Hz / LPF %d Hz + Voice De-noise Delta (-%g dB) ; %s",
    done, CLEAN_HPF_HZ, CLEAN_LPF_HZ, CLEAN_DN_RED_DB, norm) .. (CLEAN_DN_THR_DB ~= 0 and string.format(" ; strong (threshold %+g dB)", CLEAN_DN_THR_DB) or "")
end

function run_prep()
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local summary = {}
  local ok, err = pcall(function()
    local dialogue_tr = find_track(TRACK.dialogue)
    local dub_tr = find_track(TRACK.dub)
    local video_tr = find_track(TRACK.video)

    -- Étape 1 : Dialogue vide + Video présente -> construire Dialogue depuis Video
    local dlg_items = collect_items(dialogue_tr)
    if #dlg_items == 0 and video_tr and #collect_items(video_tr) > 0 and video_has_sound(video_tr)
       and not has_dialogue_track_with_audio() then
      local folder = get_project_folder()
      if not folder then
        error("Session non enregistrée : impossible de savoir où écrire le WAV.")
      end
      dialogue_tr = dialogue_tr or find_or_create_track(TRACK.dialogue)
      local n, e = build_dialogue_from_video(dialogue_tr, video_tr, folder)
      if e then summary[#summary + 1] = "[Dialogue<-Video] " .. e
      else summary[#summary + 1] = string.format("Dialogue construite depuis Video : %d item(s) (48k/16bit)", n) end
    end

    dialogue_tr = find_track(TRACK.dialogue)  -- rafraîchi (peut avoir été créé à l'étape 1)

    -- Étape 1b : Dub en mp3 -> WAV 48 kHz ; voix IA -> acceleration (avant normalisation et decoupage)
    prepare_dub_audio(summary)

    -- Étape 2 : normaliser Dub puis Dialogue
    if dub_tr and #collect_items(dub_tr) > 0 then
      local _t = reaper.time_precise()
      summary[#summary + 1] = "Dub : " .. normalize_track(collect_items(dub_tr))
      timer("normalize Dub", reaper.time_precise() - _t)
    end
    if dialogue_tr and #collect_items(dialogue_tr) > 0 then
      local _t = reaper.time_precise()
      summary[#summary + 1] = "Dialogue : " .. normalize_track(collect_items(dialogue_tr))
      timer("normalize Dialogue", reaper.time_precise() - _t)
    end

    -- Étape 2b : dupliquer la Dialogue normalisée (continue) -> "Dialogue -20" AVANT le split
    if dialogue_tr and #collect_items(dialogue_tr) > 0 then
      local d20 = find_track("Dialogue -20") or create_track_after(dialogue_tr, "Dialogue -20")
      local _t = reaper.time_precise()
      local n = duplicate_items_to_track(collect_items(dialogue_tr), d20)
      summary[#summary + 1] = string.format('"Dialogue -20" : %d item(s) copiés (continu, normalisé)', n)
      timer("duplicate Dialogue -20", reaper.time_precise() - _t)
    end

    -- Étape 2c (23/11) : anglais nettoye pour les coupes seulement (la copie "Dialogue -20" reste intacte)
    if DLG_CLEAN and dialogue_tr and #collect_items(dialogue_tr) > 0 and find_track("Dialogue -20") then
      local _t = reaper.time_precise()
      summary[#summary + 1] = clean_dialogue_for_split(dialogue_tr)
      timer("clean Dialogue", reaper.time_precise() - _t)
    end

    -- Réglages de split depuis la fenêtre "Split Settings"
    P_DUB.threshold_db      = SPLIT_DUB_THRESH
    P_DUB.hysteresis_db     = SPLIT_DUB_HYST
    P_DUB.leading_pad       = SPLIT_DUB_LEAD
    P_DUB.trailing_pad      = SPLIT_DUB_TRAIL
    P_DIALOGUE.threshold_db  = SPLIT_DLG_THRESH
    P_DIALOGUE.hysteresis_db = SPLIT_DLG_HYST
    P_DIALOGUE.leading_pad  = SPLIT_DLG_LEAD
    P_DIALOGUE.trailing_pad = SPLIT_DLG_TRAIL
    P_DUB.min_silence       = SPLIT_MIN_SILENCE
    P_DIALOGUE.min_silence  = SPLIT_MIN_SILENCE

    -- Étape 3 : split silence Dub + Dialogue (brique SplitSilencesansSMS)
    if dub_tr and #collect_items(dub_tr) > 0 then
      local _t = reaper.time_precise()
      local n = split_track(dub_tr, P_DUB)
      summary[#summary + 1] = string.format("Dub : split -> %d clips", n)
      timer("split Dub", reaper.time_precise() - _t)
      if AI_DUBBING then
        _t = reaper.time_precise()
        summary[#summary + 1] = normalize_dub_blocks(collect_items(dub_tr))
        timer("normalize Dub blocks (AI Dubbing)", reaper.time_precise() - _t)
      end
    end
    if dialogue_tr and #collect_items(dialogue_tr) > 0 then
      local _t = reaper.time_precise()
      local n = split_track(dialogue_tr, P_DIALOGUE)
      summary[#summary + 1] = string.format("Dialogue : split -> %d clips", n)
      timer("split Dialogue", reaper.time_precise() - _t)
    end

    -- Fades : posés pendant le split (étape 3), 100 ms in/out par clip conservé.
    summary[#summary + 1] = string.format("Fades %d ms posés pendant le split", math.floor(FADE_LEN * 1000))
  end)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Prepare tracks: normalize -20 LUFS + split + fades", -1)

  if not ok then return false, { tostring(err) } end
  return true, summary
end


function run_finalize()
  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local summary = {}
  local ok, err = pcall(function()
    local dialogue_tr = find_track(NAME_DIALOGUE)
    local d20_tr = find_track(NAME_D20)
    if not dialogue_tr then error('Piste "' .. NAME_DIALOGUE .. '" introuvable.') end
    if not d20_tr then
      error('Piste "' .. NAME_D20 .. '" introuvable.\nLe script de préparation a-t-il bien tourné avant Samahita ?')
    end

    -- 1. Créer "Dialogue split" (après Dialogue)
    local split_tr = find_track(NAME_SPLIT) or create_track_after(dialogue_tr, NAME_SPLIT)

    -- 2. Déplacer les clips splittés Dialogue -> Dialogue split (position préservée)
    local split_items = collect_items(dialogue_tr)
    for _, item in ipairs(split_items) do
      reaper.MoveMediaItemToTrack(item, split_tr)
    end
    summary[#summary + 1] = string.format('%d clip(s) splitté(s) -> "%s"', #split_items, NAME_SPLIT)

    -- 3. Déplacer la Dialogue continue -20 -> Dialogue (maintenant vide)
    local cont_items = collect_items(d20_tr)
    for _, item in ipairs(cont_items) do
      reaper.MoveMediaItemToTrack(item, dialogue_tr)
    end
    summary[#summary + 1] = string.format('%d item(s) continu(s) "%s" -> "%s"', #cont_items, NAME_D20, NAME_DIALOGUE)

    -- 4. Supprimer "Dialogue -20" (vide)
    reaper.DeleteTrack(d20_tr)
    summary[#summary + 1] = '"' .. NAME_D20 .. '" supprimée'

    -- 5. Mute "Dialogue split" ; "Dialogue" NON mutée
    reaper.SetMediaTrackInfo_Value(split_tr, "B_MUTE", 1)
    reaper.SetMediaTrackInfo_Value(dialogue_tr, "B_MUTE", 0)
    -- "Dialogue split" ne doit envoyer son audio NULLE PART : on coupe aussi
    -- l'envoi au master. Le mute seul ne suffit pas — la piste se reentend si
    -- quelqu'un la demute, et peut fuiter dans un rendu. Applique a chaque
    -- finalize, donc aussi aux projets ou la piste existait deja.
    reaper.SetMediaTrackInfo_Value(split_tr, "B_MAINSEND", 0)
    summary[#summary + 1] = '"' .. NAME_SPLIT .. '" mutée, sans envoi master ; "' .. NAME_DIALOGUE .. '" audible (continu)'
    -- 18/11 : piste cachee (arrangement et mixeur), Shift+Q l'affiche / la cache
    -- (autosync_toggle_split.lua). Les scripts la trouvent toujours par son nom.
    reaper.SetMediaTrackInfo_Value(split_tr, "B_SHOWINTCP", 0)
    reaper.SetMediaTrackInfo_Value(split_tr, "B_SHOWINMIXER", 0)
    reaper.TrackList_AdjustWindows(false)
    summary[#summary + 1] = '"' .. NAME_SPLIT .. '" cachée (Shift+Q pour l\'afficher)'

    -- 6. Réordonner : Unmatched juste AU-DESSUS de Dub, Dialogue split juste EN-DESSOUS
    local dub_tr = find_track(TRACK.dub)
    if dub_tr then
      local unsync_tr = find_track(TRACK_UNSYNC)
      if unsync_tr then
        local dub_idx0 = math.floor(reaper.GetMediaTrackInfo_Value(dub_tr, "IP_TRACKNUMBER")) - 1  -- 0-based
        reaper.SetOnlyTrackSelected(unsync_tr)
        reaper.ReorderSelectedTracks(dub_idx0, 0)          -- avant Dub = au-dessus
      end
      if split_tr and reaper.ValidatePtr2(0, split_tr, "MediaTrack*") then
        local dub_idx0 = math.floor(reaper.GetMediaTrackInfo_Value(dub_tr, "IP_TRACKNUMBER")) - 1  -- recalculé (a pu bouger)
        reaper.SetOnlyTrackSelected(split_tr)
        reaper.ReorderSelectedTracks(dub_idx0 + 1, 0)      -- avant (Dub+1) = juste sous Dub
      end
      summary[#summary + 1] = 'Pistes réordonnées : Unmatched au-dessus de Dub, Dialogue split en-dessous'
    end
  end)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Finalize Dialogue : restaurer continu + split muté", -1)

  if not ok then return false, { tostring(err) } end
  return true, summary
end

end


local function on_python_done(success)
  if not success then return end

  local s0 = read_summary(_poll_results_path)
  local api_problem, api_blocking = detect_api_problem(_poll_log_path, s0 and s0.matched)
  if api_problem and api_blocking then
    rollback_prep("API / key problem")
    reaper.ShowMessageBox(api_problem, "Auto Sync — API / key problem", 0)
    log("")
    log("[ERROR] API/key problem detected. Results were not applied.")
    return
  end
  _prep_pending = nil   -- resultats appliques : la preparation est gardee

  reaper.ShowConsoleMsg("\n[STEP 3] Applying results to timeline...\n")

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local _t_apply = reaper.time_precise()
  local moved, unmatched, placements = apply_results(_poll_results_path, _poll_dub_items)
  timer("clips (apply)", reaper.time_precise() - _t_apply)
  local post_aligned = 0
  local post_align_label
  if ALIGN_MODE == 1 then
    post_align_label = "medium (Gemini placement kept)"
    log("")
    log("[STEP 4] Post-alignment: MEDIUM — keeping Gemini's geometric placement (no re-anchor)")
  else
    post_aligned = anchor_dub_to_matched_vo(placements, ALIGN_MODE)
    post_align_label = tostring(post_aligned)
  end

  -- Optional global offset (ms) applied AFTER post-alignment, to all matched clips
  if ALIGN_OFFSET_MS ~= 0 and placements and #placements > 0 then
    local offset_s = ALIGN_OFFSET_MS / 1000.0
    for _, p in ipairs(placements) do
      local cur = reaper.GetMediaItemInfo_Value(p.item, "D_POSITION")
      local np = cur + offset_s
      if np < 0 then np = 0 end
      reaper.SetMediaItemInfo_Value(p.item, "D_POSITION", np)
    end
    log(string.format("[STEP 5] Offset %+d ms applied to %d matched clips", ALIGN_OFFSET_MS, #placements))
  end

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Auto Sync Pipeline", -1)

  -- ── FINALIZE (Dialogue continu audible + "Dialogue split" muté) ──
  if FINALIZE_ENABLED then
    reaper.ShowConsoleMsg("\n[FINALIZE] Restauration Dialogue continue + mute split...\n")
    local _t_fin = reaper.time_precise()
    local ok_fin, sum_fin = run_finalize()
    timer("finalize", reaper.time_precise() - _t_fin)
    for _, line in ipairs(sum_fin or {}) do reaper.ShowConsoleMsg("  " .. line .. "\n") end
    if not ok_fin then
      reaper.ShowConsoleMsg("  [!] Finalize ignoré : " .. ((sum_fin and sum_fin[1]) or "erreur") .. "\n")
    end
  end

  -- Summary popup
  local s = read_summary(_poll_results_path)
  local elapsed = os.time() - _poll_start_time
  local msg
  if s then
    msg = string.format(
      "Done in %ds!\n\n"                          ..
      "VO items analysed  : %s\n"                 ..
      "Dub items matched  : %s / %s\n"            ..
      "Dub items unmatched: %s\n\n"               ..
      "Post-aligned Dub blocks: %s\n\n"           ..
      'Unmatched → "%s" track\n\n'                ..
      "Model   : %s\n"                            ..
      "Language: %s\n"                            ..
      "Backend : %s\n\n"                          ..
      "Tip: use Sync_Item.lua to manually\n"      ..
      "fix any remaining unmatched items.",
      elapsed, s.total_en, s.matched, s.total_dub,
      s.unmatched, post_align_label, TRACK_UNSYNC,
      s.model, s.language, s.backend)
  else
    msg = string.format(
      "Done in %ds!\n\nMoved: %d\nUnmatched: %d\nPost-aligned: %s\n\n" ..
      'Unmatched items are on "%s" track.',
      elapsed, moved, unmatched, post_align_label, TRACK_UNSYNC)
  end

  if api_problem then msg = msg .. "\n\n" .. api_problem end   -- quota / panne rattrapes : avertissement
  timers_print()
  reaper.ShowMessageBox(msg, "Auto Sync — Complete", 0)
end

local CHAIN_MODE = false   -- 15/12 : vrai si lance par la chaine Shift+Ctrl+G (bouton Stop)
local function poll_python_log()
  -- 15/12 : Stop de la chaine : le moteur est ferme par la chaine ; on n'applique rien et
  -- le projet revient a son etat d'avant la synchro.
  if CHAIN_MODE and reaper.GetExtState("AutoSync_chain", "cancel") == "1" then
    rollback_prep("stopped by the user")
    return
  end
  -- Read new content from log file
  local f = io.open(_poll_log_path, "r")
  if f then
    local content = f:read("*a")
    f:close()
    if content and #content > _poll_last_size then
      local new_text = content:sub(_poll_last_size + 1)
      -- Print each new line to Reaper console
      for line in new_text:gmatch("([^\n]*)\n?") do
        if line and line ~= "" then
          reaper.ShowConsoleMsg("  " .. line .. "\n")
        end
      end
      _poll_last_size = #content
    end
  end

  -- Check if Python is done (done file exists with exit code)
  local df = io.open(_poll_done_path, "r")
  if df then
    local exit_code_str = df:read("*a")
    df:close()
    if exit_code_str and exit_code_str:match("%d") then
      local exit_code = tonumber(exit_code_str:match("(%d+)"))
      -- Flush any remaining log content
      local f2 = io.open(_poll_log_path, "r")
      if f2 then
        local final = f2:read("*a")
        f2:close()
        if final and #final > _poll_last_size then
          for line in final:sub(_poll_last_size + 1):gmatch("([^\n]*)\n?") do
            if line and line ~= "" then
              reaper.ShowConsoleMsg("  " .. line .. "\n")
            end
          end
        end
      end

      local elapsed = os.time() - _poll_start_time
      reaper.ShowConsoleMsg(string.format(
        "\n──── Python finished in %ds (exit code %d) ────\n",
        elapsed, exit_code or -1))

      -- Clean up done file
      os.remove(_poll_done_path)

      if (exit_code == 0) and file_exists(_poll_results_path) then
        on_python_done(true)
      else
        rollback_prep("engine failed")
        local python_log = read_file(_poll_log_path) or "(no output)"
        local short_log = python_log
        if #short_log > 800 then
          short_log = "...\n" .. short_log:sub(-800)
        end
        reaper.ShowMessageBox(
          "The Python matcher failed.\n\n" ..
          "Error output (see console for full log):\n" ..
          "──────────────────\n" ..
          short_log ..
          "\n──────────────────\n\n" ..
          "Common fixes:\n" ..
          "  pip install faster-whisper\n" ..
          "  pip install soundfile\n\n" ..
          "Full log saved at:\n" .. _poll_log_path,
          "Python Error", 0)
      end
      return  -- stop polling
    end
  end

  -- (08/12) Moteur jamais demarre (ex. chemin que cmd.exe a coupe) : ni log ni done.
  -- Avant, Samahita attendait sans fin a l'etape "matching LLM".
  if os.time() - _poll_start_time >= ENGINE_START_TIMEOUT
     and not file_exists(_poll_log_path) and not file_exists(_poll_done_path) then
    reaper.ShowConsoleMsg("\n──── Engine did not start ────\n")
    rollback_prep("engine did not start")
    reaper.ShowMessageBox(
      "The sync engine did not start: no log after " .. ENGINE_START_TIMEOUT .. " s.\n\n" ..
      "Expected log:\n" .. tostring(_poll_log_path) .. "\n\n" ..
      "Run Samahita - Update, then try again. If it still fails, rename the project\n" ..
      "folder without special characters (& ^ % ! ( )) and send this message to support.",
      "Samahita - Engine error", 0)
    return  -- stop polling
  end

  -- Not done yet — schedule next poll
  reaper.defer(poll_python_log)
end


-- ═══════════════════════════════════════════════════════════
-- MAIN
-- ═══════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════
-- LIGHT — MOTEUR MÉCANIQUE (sans IA), porté de auto_sync_Mecanique_SHIFT.lua
-- shift moyen (hors écarts > SHIFT_MAX_GAP) + snap sur le Dialogue le plus
-- proche + crossfades. Réutilise get_items_sorted / get_items_sorted_with_snap
-- / find_track_by_name / log (déjà définis plus haut).
-- ═══════════════════════════════════════════════════════════
local SHIFT_MAX_GAP = 1.5      -- exclure les écarts > 1.5 s de la moyenne
local SNAP_ENABLED  = true     -- snap sur l'offset Dialogue le plus proche
local SNAP_XFADE    = 0.050    -- recouvrement toléré au snap (s) -> crossfade
local CASCADE_MIN   = 2        -- collisions enchaînées (>1) qui déclenchent la relocalisation de tête (ANTI-CASCADE V4)

local function mech_collides_with_placed(placed, start_pos, end_pos, tol)
  tol = tol or 0.0001
  local margin = 0.0001
  local latest_end = nil
  for _, pp in ipairs(placed) do
    if start_pos < pp.end_pos - tol and end_pos > pp.start_pos + margin then
      if not latest_end or pp.end_pos > latest_end then latest_end = pp.end_pos end
    end
  end
  return latest_end ~= nil, latest_end
end

-- ANTI-CASCADE V4 : index du Dialogue dont le DÉBUT est le plus proche de target.
local function mech_find_nearest_vo_idx(vo_items, target_offset)
  local best_i, best_d = nil, math.huge
  for i, vo in ipairs(vo_items) do
    local d = vo.pos - target_offset
    if d < 0 then d = -d end
    if d < best_d then best_d = d; best_i = i end
  end
  return best_i
end

local function run_mechanical_sync()
  local track_vo  = find_track_by_name(TRACK_VO_NAME)
  local track_dub = find_track_by_name(TRACK_DUB_NAME)
  if not track_vo or not track_dub then return false, { "Piste Dialogue ou Dub introuvable." } end
  local vo  = get_items_sorted(track_vo)
  local dub = get_items_sorted(track_dub)
  if #vo == 0 or #dub == 0 then return false, { "Aucun item sur Dialogue ou Dub." } end
  local n_kept, sum_kept, n_excl, n_nomatch = 0, 0.0, 0, 0
  for _, d in ipairs(dub) do
    local anchor = nil
    for _, v in ipairs(vo) do
      if v.pos <= d.pos + 1e-9 then anchor = v else break end
    end
    if anchor then
      local gap = d.pos - anchor.pos
      if gap <= SHIFT_MAX_GAP then n_kept = n_kept + 1; sum_kept = sum_kept + gap
      else n_excl = n_excl + 1 end
    else n_nomatch = n_nomatch + 1 end
  end
  if n_kept == 0 then return false, { string.format("Aucun écart <= %.2f s : rien à moyenner.", SHIFT_MAX_GAP) } end
  local mean_gap = sum_kept / n_kept
  reaper.PreventUIRefresh(1); reaper.Undo_BeginBlock()
  for _, d in ipairs(dub) do
    local np = d.pos - mean_gap; if np < 0 then np = 0 end
    reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", np)
  end
  reaper.Undo_EndBlock(string.format("Sync mécanique : shift -%.3f s", mean_gap), -1)
  reaper.PreventUIRefresh(-1); reaper.UpdateArrange()
  local summary = {
    string.format("Blocs Dub               : %d", #dub),
    string.format("Écarts retenus (<=%.2fs): %d", SHIFT_MAX_GAP, n_kept),
    string.format("Écarts exclus (>%.2fs)  : %d", SHIFT_MAX_GAP, n_excl),
    string.format("Dub avant 1er Dialogue  : %d", n_nomatch),
    string.format("ÉCART MOYEN (shift)     : %.3f s", mean_gap),
  }
  return true, summary, mean_gap
end

-- Place les Dub de gauche à droite, push à droite sur collision (recouvrement
-- toléré = SNAP_XFADE). Renvoie pour chaque Dub sa position finale + "pushed".
local function mech_place_dubs_with_push(dubs)
  local placed, result = {}, {}
  for i, d in ipairs(dubs) do
    local ideal = d.ideal_start
    if ideal < 0 then ideal = 0 end
    local final_start = ideal
    local final_end   = final_start + d.len
    local collided, collision_end = mech_collides_with_placed(placed, final_start, final_end, SNAP_XFADE)
    while collided do
      final_start = collision_end - SNAP_XFADE
      if final_start < 0 then final_start = 0; final_end = final_start + d.len; break end
      final_end = final_start + d.len
      collided, collision_end = mech_collides_with_placed(placed, final_start, final_end, SNAP_XFADE)
    end
    placed[#placed + 1] = { start_pos = final_start, end_pos = final_end, item = d.item }
    result[i] = {
      start_pos = final_start,
      end_pos   = final_end,
      pushed    = (final_start - ideal) > 0.0005,
      item      = d.item,
    }
  end
  return result
end

-- Plus grand trou libre contigu dans [range_s, range_e] compte tenu des
-- intervalles occupés (occ = {start_pos, end_pos}). Renvoie (gap_start, gap_len).
local function mech_largest_free_gap(range_s, range_e, occ)
  local segs = {}
  for _, o in ipairs(occ) do
    local a, b = o.start_pos, o.end_pos
    if b > range_s and a < range_e then
      if a < range_s then a = range_s end
      if b > range_e then b = range_e end
      segs[#segs + 1] = { a = a, b = b }
    end
  end
  table.sort(segs, function(x, y) return x.a < y.a end)
  local best_start, best_len = range_s, 0
  local cursor = range_s
  for _, sg in ipairs(segs) do
    if sg.a > cursor then
      local gap = sg.a - cursor
      if gap > best_len then best_len = gap; best_start = cursor end
    end
    if sg.b > cursor then cursor = sg.b end
  end
  if range_e > cursor then
    local gap = range_e - cursor
    if gap > best_len then best_len = gap; best_start = cursor end
  end
  return best_start, best_len
end

-- SNAP + ANTI-CASCADE V4 (porté de auto_sync_Mecanique_SHIFT.lua, 2026-08-05).
local function snap_dub_to_nearest_dialogue()
  local track_vo  = find_track_by_name(TRACK_VO_NAME)
  local track_dub = find_track_by_name(TRACK_DUB_NAME)
  if not track_vo or not track_dub then return 0 end
  local vo_items  = get_items_sorted_with_snap(track_vo)
  local dub_items = get_items_sorted_with_snap(track_dub)
  if #vo_items == 0 or #dub_items == 0 then return 0 end
  log(string.format("  VO offsets : %d   Dub blocs : %d", #vo_items, #dub_items))

  -- 1) Match : chaque Dub -> Dialogue dont le début est le plus proche.
  local dubs = {}
  for i, dub in ipairs(dub_items) do
    local ai = mech_find_nearest_vo_idx(vo_items, dub.pos)
    dubs[i] = {
      item        = dub.item,
      len         = dub.len,
      anchor_idx  = ai,
      ideal_start = ai and vo_items[ai].pos or dub.pos,
      relocated   = false,
    }
  end

  -- 2) Placement initial (push) : repère les cascades de collision.
  local result = mech_place_dubs_with_push(dubs)

  -- 3) Cascades (>= CASCADE_MIN collisions enchaînées) -> relocalisation de la
  --    tête sur le Dialogue libre juste avant son match, si dispo (débordement libre autorisé).
  local relocations = 0
  local i = 1
  while i <= #dubs do
    if not result[i].pushed then
      local j = i + 1
      while j <= #dubs and result[j].pushed do j = j + 1 end
      local pushed_count = (j - 1) - i
      if pushed_count >= CASCADE_MIN then
        local head = dubs[i]
        local ai = head.anchor_idx
        if ai and ai > 1 then
          local prev_vo = vo_items[ai - 1]
          local occ = {}
          for k, r in ipairs(result) do
            if k ~= i then occ[#occ + 1] = r end
          end
          local gap_start, gap_len = mech_largest_free_gap(prev_vo.pos, prev_vo.end_pos, occ)
          local tol = 0.0005
          local free_end = math.huge
          for k, r in ipairs(result) do
            if k ~= i and r.start_pos >= gap_start - tol and r.start_pos < free_end then
              free_end = r.start_pos
            end
          end
          local free_space = free_end - gap_start
          local ok_fit = (gap_len > 0) and (head.len <= free_space + SNAP_XFADE)
          if ok_fit then
            head.ideal_start = gap_start
            head.relocated   = true
            relocations = relocations + 1
            log(string.format(
              "  CASCADE dub[%d] (%d collisions) -> tête relocalisée %.3fs (tient dans %.2fs libre, dub %.2fs)",
              i, pushed_count, gap_start, free_space, head.len))
          else
            local why = (gap_len <= 0) and "aucun trou libre" or "le dub ne tient pas (percute le bloc suivant)"
            log(string.format(
              "  CASCADE dub[%d] (%d collisions) : pas de relocalisation (%s)",
              i, pushed_count, why))
          end
        else
          log(string.format(
            "  CASCADE dub[%d] (%d collisions) : pas de Dialogue avant le match",
            i, pushed_count))
        end
      end
      i = j
    else
      i = i + 1
    end
  end

  -- 4) Re-placement avec les têtes relocalisées : cascade cassée, les suivants
  --    retombent sur leur vrai match.
  if relocations > 0 then
    result = mech_place_dubs_with_push(dubs)
    log(string.format("  %d tête(s) de cascade relocalisée(s) -> re-placement", relocations))
  end

  -- 5) Application des positions finales.
  for idx, r in ipairs(result) do
    reaper.SetMediaItemInfo_Value(r.item, "D_POSITION", r.start_pos)
    if dubs[idx].relocated then
      log(string.format("  SNAP dub[%d] -> %.3fs (relocalisé sur Dialogue libre)", idx, r.start_pos))
    elseif r.pushed then
      log(string.format("  SNAP dub[%d] -> %.3fs (poussé, collision)", idx, r.start_pos))
    else
      log(string.format("  SNAP dub[%d] -> %.3fs (offset le plus proche)", idx, r.start_pos))
    end
  end

  return #result
end

local function crossfade_overlaps_on_track(track)
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    local it = reaper.GetTrackMediaItem(track, i)
    local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
    local len = reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
    items[#items + 1] = { it = it, pos = pos, e = pos + len }
  end
  table.sort(items, function(a, b) return a.pos < b.pos end)
  local n = 0
  for k = 1, #items - 1 do
    local a, b = items[k], items[k + 1]
    local overlap = a.e - b.pos
    if overlap > 0.0005 then
      reaper.SetMediaItemInfo_Value(a.it, "D_FADEOUTLEN", 0)
      reaper.SetMediaItemInfo_Value(b.it, "D_FADEINLEN",  0)
      reaper.SetMediaItemInfo_Value(a.it, "D_FADEOUTLEN_AUTO", overlap)
      reaper.SetMediaItemInfo_Value(b.it, "D_FADEINLEN_AUTO",  overlap)
      n = n + 1
    end
  end
  return n
end

-- Cles API : Trousseau macOS / DPAPI Windows (autosync_platform.lua). Comptes fixes (surs).
local function keychain_get(account) return PLAT.secret_get(account) end

local function run_pipeline()
  timers_reset()

  -- ── Pre-flight length check (before the long transcription) ──
  -- If the Dialogue and Dub tracks differ a lot in total length, the wrong audio
  -- is probably loaded. Ask before doing any expensive work. Skipped if a track
  -- is missing/empty (e.g. Dialogue is about to be built from the video).
  do
    local function span(tr)
      if not tr then return nil end
      local n = reaper.CountTrackMediaItems(tr)
      if n == 0 then return nil end
      local mn, mx = math.huge, -math.huge
      for i = 0, n - 1 do
        local it = reaper.GetTrackMediaItem(tr, i)
        local pp = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
        local ee = pp + reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
        if pp < mn then mn = pp end
        if ee > mx then mx = ee end
      end
      return mx - mn
    end
    local dlg = span(find_track_by_name(TRACK_VO_NAME))
    local dub = span(find_track_by_name(TRACK_DUB_NAME))
    if dlg and dub and dlg > 0 and dub > 0 then
      local ratio = math.max(dlg, dub) / math.min(dlg, dub)
      if ratio > LEN_MISMATCH_RATIO then
        local function mmss(x) return string.format("%d:%02d", math.floor(x / 60), math.floor(x % 60)) end
        local r = reaper.MB(string.format(
          "The Dialogue and Dub audio lengths look very different:\n\n" ..
          "    Dialogue : %s\n    Dub      : %s   (about %.0f%% difference)\n\n" ..
          "This usually means the wrong audio is loaded.\nContinue anyway?",
          mmss(dlg), mmss(dub), (ratio - 1) * 100),
          "Samahita - Length check", 4)   -- 4 = Yes/No
        if r ~= 6 then return end          -- 6 = Yes ; anything else cancels
      end
    end
  end

  -- ── Existing transcript: reuse or redo (semantic runs only) ──
  -- If a transcript/cache already exists for this project, ask before working.
  -- "Redo" empties the cache so everything is transcribed fresh (use it if the
  -- audio had an error). "Reuse" keeps it (fast, no ElevenLabs cost).
  if MATCH_ENGINE ~= "mechanical" then
    local cache_file = run_path("sync_cache.json")
    if file_exists(cache_file) then
      local r = reaper.MB(
        "A transcript already exists for this project.\n\n" ..
        "Yes    = Reuse it (fast, no cost)\n" ..
        "No     = Re-transcribe from scratch (use this if the audio had an error)\n" ..
        "Cancel = Abort",
        "Samahita - existing transcript", 3)   -- 3 = Yes / No / Cancel
      if r == 2 then return end                -- Cancel
      if r == 7 then                           -- No = Redo -> empty the cache
        local f = io.open(cache_file, "wb")
        if f then f:write("{}"); f:close() end
      end
      -- r == 6 (Yes = Reuse) -> keep the cache as-is
    end
  end
  if AI_VOICE then log("\n[AI VOICE] no speed-up, same split settings as a human voice (since 30/11)") end

  -- ── PREP (normalize -20 LUFS + "Dialogue -20" + split silence) ──
  if PREP_ENABLED then
    log("\n[PREP] Normalisation -20 LUFS + \"Dialogue -20\" + split silence...")
    local prep_snap = { dirs = prep_snapshot_dirs() }
    local ok_prep, sum_prep = run_prep()
    _prep_pending = prep_snap
    for _, line in ipairs(sum_prep or {}) do log("  " .. line) end
    if not ok_prep then
      rollback_prep("preparation failed")
      reaper.ShowMessageBox("Le prep a échoué :\n" .. ((sum_prep and sum_prep[1]) or "erreur inconnue"),
        "Auto Sync — Prep error", 0)
      return
    end
  end

  -- LIGHT — moteur MÉCANIQUE (sans IA) : tout en Lua, pas de Python
  if MATCH_ENGINE == "mechanical" then
    log("\n[MÉCANIQUE] shift moyen + snap (sans IA)...")
    local _t_mech = reaper.time_precise()
    local ok2, sum2, mean_gap = run_mechanical_sync()
    timer("clips (shift)", reaper.time_precise() - _t_mech)
    for _, l in ipairs(sum2 or {}) do log("  " .. l) end
    if not ok2 then
      reaper.ShowMessageBox("Sync mécanique impossible :\n" .. ((sum2 and sum2[1]) or "erreur"),
        "Light — Mécanique", 0)
      return
    end
    local snapped = 0
    if SNAP_ENABLED then
      reaper.Undo_BeginBlock(); reaper.PreventUIRefresh(1)
      local _t_snap = reaper.time_precise()
      snapped = snap_dub_to_nearest_dialogue()
      timer("snap", reaper.time_precise() - _t_snap)
      reaper.PreventUIRefresh(-1); reaper.UpdateArrange()
      reaper.Undo_EndBlock("Snap Dub -> offset Dialogue le plus proche", -1)
    end
    if ALIGN_OFFSET_MS ~= 0 then
      local off_s = ALIGN_OFFSET_MS / 1000.0
      local track_dub = find_track_by_name(TRACK_DUB_NAME)
      if track_dub then
        reaper.Undo_BeginBlock(); reaper.PreventUIRefresh(1)
        for i = 0, reaper.CountTrackMediaItems(track_dub) - 1 do
          local it = reaper.GetTrackMediaItem(track_dub, i)
          local np = reaper.GetMediaItemInfo_Value(it, "D_POSITION") + off_s
          if np < 0 then np = 0 end
          reaper.SetMediaItemInfo_Value(it, "D_POSITION", np)
        end
        reaper.PreventUIRefresh(-1); reaper.UpdateArrange()
        reaper.Undo_EndBlock(string.format("Offset final %+d ms", ALIGN_OFFSET_MS), -1)
      end
    end
    local track_dub_xf = find_track_by_name(TRACK_DUB_NAME)
    if track_dub_xf then
      reaper.Undo_BeginBlock(); reaper.PreventUIRefresh(1)
      crossfade_overlaps_on_track(track_dub_xf)
      reaper.PreventUIRefresh(-1); reaper.UpdateArrange()
      reaper.Undo_EndBlock("Crossfades Dub", -1)
    end
    if FINALIZE_ENABLED then
      log("\n[FINALIZE]...")
      local _t_fin = reaper.time_precise()
      local okf, sumf = run_finalize()
      timer("finalize", reaper.time_precise() - _t_fin)
      for _, l in ipairs(sumf or {}) do log("  " .. l) end
    end
    reaper.UpdateArrange()
    timers_print()
    reaper.ShowMessageBox(string.format(
      "Light mécanique terminé.\n\nÉcart moyen : %.3f s\nBlocs recollés (snap) : %d\nOffset final : %+d ms",
      mean_gap or 0, snapped, ALIGN_OFFSET_MS),
      "Light — Mécanique", 0)
    _prep_pending = nil
    return
  end

  -- Semantic (AI) : besoin d'un LLM utilisable + d'une cle ASR.
  -- V2 : deux facons valides d'avoir un LLM —
  --   a) endpoint OpenAI-compatible : base URL + cle (Mammouth, OpenAI, serveur)
  --   b) Gemini NATIF : base URL VIDE + cle Google (--gemini-key)
  -- L'ancien test exigeait une base URL non vide, ce qui bloquait (b).
  local _llm_ok = (LLM_BASE_URL ~= "" and LLM_API_KEY ~= "")
               or (GEMINI_KEY ~= "")
               or ((os.getenv("GEMINI_API_KEY") or "") ~= "")
  -- Cle ASR : celle du moteur reellement choisi.
  local _asr_key
  if ASR_PROVIDER == "assemblyai" then
    _asr_key = ASSEMBLYAI_KEY
  else
    _asr_key = (ASR_BASE_URL ~= "") and LLM_API_KEY or API_KEY
  end
  -- Incoherence classique : chemin Gemini NATIF (URL vide) mais la cle n'est
  -- pas une cle Google. Le moteur la rejette avec un message noye dans le log,
  -- et le run echoue sans explication visible. On previent AVANT de lancer.
  -- Les cles Google commencent par "AIza" ; celles des endpoints
  -- OpenAI-compatibles par "sk-".
  if LLM_BASE_URL == "" and GEMINI_KEY ~= "" and not GEMINI_KEY:match("^AIza") then
    reaper.ShowMessageBox(
      "Your settings are inconsistent:\n\n" ..
      "  Provider = gemini (direct Google)\n" ..
      "  but the key does not look like a Google key\n" ..
      "  (it starts with \"" .. GEMINI_KEY:sub(1, 4) .. "...\", Google keys start with \"AIza\")\n\n" ..
      "Open \"Samahita — Settings\" and either:\n" ..
      "  - enter a Google key (AIza...) to use gemini directly, or\n" ..
      "  - put your endpoint URL in \"Provider or URL\"\n" ..
      "    (openai, or https://... for any OpenAI-compatible service)",
      "Samahita — Settings mismatch", 0)
    return
  end

  if not _llm_ok or _asr_key == "" then
    local why = {}
    if not _llm_ok then why[#why+1] = "  - no usable LLM: set a base URL + key, or a Gemini key" end
    if _asr_key == "" then why[#why+1] = "  - no API key for transcription engine \"" .. ASR_PROVIDER .. "\"" end
    reaper.ShowMessageBox(
      "Semantic (AI) matching is missing something:\n\n" ..
      table.concat(why, "\n") ..
      "\n\nRun the \"Samahita — Settings\" action to fix it.",
      "Samahita — Setup needed", 0)
    return
  end

  -- ── 1. Find tracks ────────────────────────────────────────
  local track_vo  = find_track_by_name(TRACK_VO_NAME)
  local track_dub = find_track_by_name(TRACK_DUB_NAME)

  if not track_vo then
    reaper.ShowMessageBox(
      'Track "' .. TRACK_VO_NAME .. '" not found.\n\n' ..
      'Check the track name matches exactly\n(capital letters matter).',
      "Track not found", 0)
    return
  end
  if not track_dub then
    reaper.ShowMessageBox(
      'Track "' .. TRACK_DUB_NAME .. '" not found.\n\n' ..
      'Check the track name matches exactly\n(capital letters matter).',
      "Track not found", 0)
    return
  end

  -- ── 2. Get items ──────────────────────────────────────────
  local vo_items  = get_items_sorted(track_vo)
  local dub_items = get_items_sorted(track_dub)

  if #vo_items == 0 then
    reaper.ShowMessageBox(
      'No items on track "' .. TRACK_VO_NAME .. '".\n\n' ..
      'Import English audio and use Dynamic Split first.',
      "No items", 0)
    return
  end
  if #dub_items == 0 then
    reaper.ShowMessageBox(
      'No items on track "' .. TRACK_DUB_NAME .. '".\n\n' ..
      'Import dubbed audio and use Dynamic Split first.',
      "No items", 0)
    return
  end

  log("\n" .. string.rep("=", 60))
  log("  AUTO SYNC PIPELINE v1.1")
  log(string.rep("=", 60))
  log(string.format("  VO items  : %d", #vo_items))
  log(string.format("  Dub items : %d", #dub_items))
  log(string.format("  Language  : %s", DUB_LANGUAGE))
  log(string.format("  ASR       : %s", ASR_PROVIDER))
  if SCRIPT_PATH and SCRIPT_PATH ~= "" then
    if file_exists(SCRIPT_PATH) then
      log(string.format("  Script    : %s", SCRIPT_PATH))
    else
      log(string.format("  Script    : NOT FOUND -> %s", SCRIPT_PATH))
    end
  end

  -- ── 3. Prepare paths ─────────────────────────────────────
  local results_path = run_path("sync_results.json")

  -- Delete old results so we don't accidentally use stale data
  os.remove(results_path)

  -- ── 4. Write config JSON ──────────────────────────────────
  log("\n[STEP 1] Writing config JSON...")
  local config_path = write_config(vo_items, dub_items, results_path)
  if not config_path then return end
  log("  Written: " .. config_path)

  -- ── 5. Build and launch Python (non-blocking) ────────────
  local cmd, log_path, done_path = build_python_cmd(config_path)
  if not cmd then return end

  -- Delete old done marker
  os.remove(done_path)
  -- (08/12) ...et l'ancien log : sinon il ferait croire que le moteur a demarre.
  os.remove(log_path)

  local asr_info = "ASR: " .. ASR_PROVIDER
  if ASR_PROVIDER == "bhashini" then
    asr_info = asr_info .. " (Bhashini API)"
  elseif ASR_PROVIDER == "elevenlabs" then
    if MATCH_MODE == "gemini" then
      asr_info = asr_info .. " (ElevenLabs + Gemini semantic match)"
    elseif GEMINI_KEY and GEMINI_KEY ~= "" then
      asr_info = asr_info .. " (ElevenLabs + Gemini translate)"
    else
      asr_info = asr_info .. " (ElevenLabs Scribe)"
    end
  elseif ASR_PROVIDER == "whisper" then
    asr_info = asr_info .. " (Local Whisper)"
  end

  log("\n[STEP 2] Launching AI matcher in background...")
  log("  Mode     : " .. MATCH_MODE)
  log("  " .. asr_info)
  log("  Language : " .. DUB_LANGUAGE)
  log("  Log file : " .. log_path)
  log("\n──── Live Python output ────────────────────────────────")

  -- Set up polling state
  _poll_log_path     = log_path
  _poll_done_path    = done_path
  _poll_results_path = results_path
  _poll_dub_items    = dub_items
  _poll_last_size    = 0
  _poll_start_time   = os.time()

  -- Preflight key checks to avoid noisy Python errors
  local _asr_key2 = (ASR_BASE_URL ~= "") and LLM_API_KEY or API_KEY
  if ASR_PROVIDER == "elevenlabs" and (not _asr_key2 or _asr_key2 == "") and MATCH_MODE ~= "duration" then
    reaper.ShowMessageBox(
      'ASR is set to ElevenLabs but no API key is configured.\n\n' ..
      'Options:\n' ..
      '  • Enter your ElevenLabs key in Settings\n' ..
      '  • Switch ASR provider to "whisper" (no key)\n' ..
      '  • Or set Match mode to "duration"',
      "Missing ElevenLabs key", 0)
    return
  end
  if MATCH_MODE == "gemini" then
    local has_gem = GEMINI_KEY and GEMINI_KEY ~= ""
    local has_env_gem = os.getenv("GEMINI_API_KEY") and os.getenv("GEMINI_API_KEY") ~= ""
    local has_openai_compat = (LLM_BASE_URL and LLM_BASE_URL ~= "") and (LLM_API_KEY and LLM_API_KEY ~= "")
    if not (has_gem or has_env_gem or has_openai_compat) then
      local detail = ""
      if LLM_API_KEY and LLM_API_KEY ~= "" and (not LLM_BASE_URL or LLM_BASE_URL == "") then
        detail = "\n\nYou entered a LiteLLM/OpenAI API key, but the base URL is empty."
      end
      reaper.ShowMessageBox(
        'Gemini mode requires either:\n' ..
        '  • a direct Gemini API key in Settings or GEMINI_API_KEY, or\n' ..
        '  • a LiteLLM/OpenAI-compatible endpoint (base URL + API key).' ..
        detail,
        "Missing Gemini/LiteLLM credentials", 0)
      return
    end
  end

  -- Launch Python in background
  _python_launched = true
  _poll_start_time = os.time()
  os.execute(cmd)

  -- Start polling loop (runs via reaper.defer, non-blocking)
  reaper.defer(poll_python_log)
end

-- ═══════════════════════════════════════════════════════════
-- DIALOGS : Sync Gap (gfx) → Window 2 (mode) → Window 3 (split)
-- ═══════════════════════════════════════════════════════════

-- Window 2 : champs selon le mode
local function show_mode_dialog()
  local function num(x) local y=(x or ""):gsub(",", "."); return tonumber(y) end
  if MATCH_ENGINE == "mechanical" then
    local ret, csv = reaper.GetUserInputs(
      "Stable — Tracks", 3,
      "English Track:,Dubbing Track:,Exclude gaps > (s):,extrawidth=300",
      TRACK_VO_NAME .. "," .. TRACK_DUB_NAME .. "," .. tostring(SHIFT_MAX_GAP))
    if not ret then return false end
    local f={}; for v in (csv..","):gmatch("([^,]*),") do f[#f+1]=v:match("^%s*(.-)%s*$") end
    if f[1] and f[1]~="" then TRACK_VO_NAME=f[1] end
    if f[2] and f[2]~="" then TRACK_DUB_NAME=f[2] end
    local g=num(f[3]); if g and g>0 then SHIFT_MAX_GAP=g end
    return true
  elseif DUB_SOURCE == "human" then
    local ret, csv = reaper.GetUserInputs(
      "Fluctuating — Setup", 6,
      "OV Track:,DUB Track:,Language:,OV script .txt (optional):,Dub script .txt (optional):,Search Window (2-7):,extrawidth=340",
      TRACK_VO_NAME .. "," .. TRACK_DUB_NAME .. "," .. DUB_LANGUAGE .. ",,," .. tostring(GEMINI_WINDOW))
    if not ret then return false end
    local f={}; for v in (csv..","):gmatch("([^,]*),") do f[#f+1]=v:match("^%s*(.-)%s*$") end
    if f[1] and f[1]~="" then TRACK_VO_NAME=f[1] end
    if f[2] and f[2]~="" then TRACK_DUB_NAME=f[2] end
    if f[3] and f[3]~="" then DUB_LANGUAGE=f[3] end
    OV_SCRIPT_PATH = f[4] or ""
    SCRIPT_PATH    = f[5] or ""
    local w=num(f[6]); if w then GEMINI_WINDOW=math.max(2, math.min(7, math.floor(w))) end
    return true
  else
    local ret, csv = reaper.GetUserInputs(
      "Chaotic — Setup", 5,
      "OV Track:,DUB Track:,Language:,OV script .txt (optional):,Dub script .txt (optional):,extrawidth=340",
      TRACK_VO_NAME .. "," .. TRACK_DUB_NAME .. "," .. DUB_LANGUAGE .. ",,")
    if not ret then return false end
    local f={}; for v in (csv..","):gmatch("([^,]*),") do f[#f+1]=v:match("^%s*(.-)%s*$") end
    if f[1] and f[1]~="" then TRACK_VO_NAME=f[1] end
    if f[2] and f[2]~="" then TRACK_DUB_NAME=f[2] end
    if f[3] and f[3]~="" then DUB_LANGUAGE=f[3] end
    OV_SCRIPT_PATH = f[4] or ""
    SCRIPT_PATH    = f[5] or ""
    return true
  end
end

-- Window 3 : split settings + min silence (partagé Dub/Dialogue)
local function show_split_dialog()
  local function num(x) local y=(x or ""):gsub(",", "."); return tonumber(y) end
  local ret, csv = reaper.GetUserInputs(
    "Samahita — Split Settings", 10,
    "Dub threshold dB (e.g. -32):,"         ..
    "Dub hysteresis dB (e.g. -10):,"        ..
    "Dub leading pad s (e.g. 0.10):,"       ..
    "Dub trailing pad s (e.g. 0.20):,"      ..
    "Dialogue threshold dB (e.g. -28):,"    ..
    "Dialogue hysteresis dB (e.g. -10):,"   ..
    "Dialogue leading pad s (e.g. 0.10):,"  ..
    "Dialogue trailing pad s (e.g. 0.10):," ..
    "Min silence length s (e.g. 0.15):,"    ..
    "Dialogue clean for cuts only (1 = yes, 0 = no):," ..
    "extrawidth=260",
    tostring(SPLIT_DUB_THRESH)  .. "," ..
    tostring(SPLIT_DUB_HYST)    .. "," ..
    tostring(SPLIT_DUB_LEAD)    .. "," ..
    tostring(SPLIT_DUB_TRAIL)   .. "," ..
    tostring(SPLIT_DLG_THRESH)  .. "," ..
    tostring(SPLIT_DLG_HYST)    .. "," ..
    tostring(SPLIT_DLG_LEAD)    .. "," ..
    tostring(SPLIT_DLG_TRAIL)   .. "," ..
    tostring(SPLIT_MIN_SILENCE) .. "," ..
    (DLG_CLEAN and "1" or "0"))
  if not ret then return false end
  local h={}; for v in (csv..","):gmatch("([^,]*),") do h[#h+1]=v:match("^%s*(.-)%s*$") end
  local a0=num(h[1]); if a0 then SPLIT_DUB_THRESH=a0 end
  local a =num(h[2]); if a  then SPLIT_DUB_HYST =a end
  local b =num(h[3]); if b  then SPLIT_DUB_LEAD =math.max(0,b) end
  local c =num(h[4]); if c  then SPLIT_DUB_TRAIL=math.max(0,c) end
  local d0=num(h[5]); if d0 then SPLIT_DLG_THRESH=d0 end
  local d1=num(h[6]); if d1 then SPLIT_DLG_HYST =d1 end
  local d =num(h[7]); if d  then SPLIT_DLG_LEAD =math.max(0,d) end
  local e =num(h[8]); if e  then SPLIT_DLG_TRAIL=math.max(0,e) end
  local ms=num(h[9]); if ms then SPLIT_MIN_SILENCE=math.max(0,ms) end
  local cl=num(h[10]); if cl then set_clean_level(math.floor(cl)) end
  return true
end

-- Enchaînement après choix du mode (fenêtre gfx)
local function on_mode_chosen(modekey)
  if modekey == "Stable" then
    MATCH_ENGINE = "mechanical"
  elseif modekey == "Fluctuating" then
    MATCH_ENGINE = "semantic"; DUB_SOURCE = "human"
  elseif modekey == "Chaotic" then
    MATCH_ENGINE = "semantic"; DUB_SOURCE = "ai"
  else
    return
  end
  -- V2 : NE PAS forcer le moteur ASR ici. Cette ligne valait pour le light,
  -- ou ElevenLabs etait l'unique option ; en V2 elle ecrasait le choix fait
  -- dans Settings (charge par load_llm_config) puisqu'elle s'execute apres.
  -- On se contente de garantir une valeur valide.
  if ASR_PROVIDER ~= "elevenlabs" and ASR_PROVIDER ~= "assemblyai" then
    ASR_PROVIDER   = "elevenlabs"
  end
  MATCH_MODE       = "gemini"
  PREP_ENABLED     = true
  FINALIZE_ENABLED = true
  -- Voix IA ? (Fluctuating / Chaotic) : preremplit le decoupage de la fenetre suivante
  AI_VOICE = false
  AI_DUBBING = false                   -- hors chaine : gain commun comme avant (19/12)
  if modekey == "Fluctuating" or modekey == "Chaotic" then
    AI_VOICE = reaper.MB("Is the dubbing an AI voice?", "Samahita", 4) == 6   -- 4 = Yes / No
  end
  SPLIT_DUB_TRAIL   = AI_VOICE and AI_DUB_TRAIL or HUMAN_DUB_TRAIL
  reaper.SetProjExtState(0, "AutoSync", "ai_voice", AI_VOICE and "1" or "0")   -- lu par R8 (Ctrl+Shift+B)
  reaper.SetProjExtState(0, "AutoSync", "r8_lead", "0")   -- nouvelle synchro : debut anglais bruite a refaire
  reaper.SetProjExtState(0, "AutoSync", "r8_done", "0")
  SPLIT_MIN_SILENCE = DEFAULT_MIN_SILENCE
  if not show_mode_dialog()  then return end
  if not show_split_dialog() then return end
  save_settings()
  _python_launched = false
  run_pipeline()
  if not _python_launched then rollback_prep("stopped before the engine") end
end

-- Window 1 : Sync Gap (gfx maison)
local function open_sync_gap(proceed)
  local MODES = {
    { key="Stable",      tag="Stable",      price="",
      desc="The fastest option.\n\nIdeal for human dubbing where the voice actor speaks at a constant timing offset relative to the English voice.\n\n⚠️ To work correctly, the dubbed audio must remain exactly positioned as it was originally recorded.\n\nWorks without AI — can be used for confidential programs." },
    { key="Fluctuating", tag="Fluctuating", price="",
      desc="Works well when the dubbing stays close to the original source, give or take a few lines. Like human dubbing that has been lightly edited, or AI dubbing.\n\nYou can specify the number of dialogue blocks to include in the \"search window.\"\n\nWorks with AI — ⚠️ Not for confidential programs" },
    { key="Chaotic",     tag="Chaotic",     price="",
      desc="Works well when the audio is no longer aligned at all with the position of the English source. Like AI dubbing or difficult human dubbing.\n\nWorks with AI — ⚠️ Not for confidential programs" },
  }
  local sel = 1
  local W, H = 580, 470
  local PAD  = 26
  local DD   = { x=PAD, y=60,  w=W-2*PAD, h=38 }
  local DESC = { x=PAD, y=120, w=W-2*PAD }
  local BTN  = { x=W-PAD-130, y=H-PAD-42, w=130, h=42 }
  local last_mouse = 0
  gfx.init("Sync Gap", W, H, 0)
  local function set_bg() gfx.set(0.13,0.13,0.16,1); gfx.rect(0,0,gfx.w,gfx.h,1) end
  local function hit(r) return gfx.mouse_x>=r.x and gfx.mouse_x<=r.x+r.w and gfx.mouse_y>=r.y and gfx.mouse_y<=r.y+r.h end
  local function wrap_par(text, maxw)
    local lines, cur = {}, ""
    for word in text:gmatch("%S+") do
      local trial = (cur=="") and word or (cur.." "..word)
      if gfx.measurestr(trial)>maxw and cur~="" then lines[#lines+1]=cur; cur=word else cur=trial end
    end
    if cur~="" then lines[#lines+1]=cur end
    return lines
  end
  local function draw()
    set_bg()
    gfx.setfont(2, "Arial", 15); gfx.set(0.62,0.62,0.68,1)
    gfx.x, gfx.y = PAD, DD.y-22; gfx.drawstr("Matching mode")
    local over = hit(DD)
    gfx.set(over and 0.22 or 0.18, over and 0.22 or 0.18, over and 0.26 or 0.22, 1)
    gfx.rect(DD.x, DD.y, DD.w, DD.h, 1)
    gfx.set(0.35,0.35,0.42,1); gfx.rect(DD.x, DD.y, DD.w, DD.h, 0)
    gfx.setfont(2, "Arial", 18); gfx.set(0.96,0.96,0.98,1)
    gfx.x, gfx.y = DD.x+12, DD.y+9
    local m = MODES[sel]
    gfx.drawstr(m.tag .. (m.price~="" and ("  "..m.price) or ""))
    gfx.set(0.7,0.7,0.78,1); gfx.x, gfx.y = DD.x+DD.w-26, DD.y+10; gfx.drawstr("v")
    gfx.setfont(3, "Arial", 16, 98); gfx.set(0.55,0.78,1.0,1)
    gfx.x, gfx.y = DESC.x, DESC.y
    gfx.drawstr(m.tag .. (m.price~="" and ("  "..m.price) or ""))
    gfx.setfont(4, "Arial", 15); gfx.set(0.82,0.82,0.86,1)
    local y = DESC.y + 30
    for para in (m.desc.."\n\n"):gmatch("(.-)\n\n") do
      if para=="" then y = y + 8
      else
        for _, ln in ipairs(wrap_par(para, DESC.w)) do
          gfx.x, gfx.y = DESC.x, y; gfx.drawstr(ln); y = y + 21
        end
        y = y + 10
      end
    end
    local bover = hit(BTN)
    gfx.set(bover and 0.30 or 0.24, bover and 0.55 or 0.45, bover and 0.85 or 0.72, 1)
    gfx.rect(BTN.x, BTN.y, BTN.w, BTN.h, 1)
    gfx.setfont(2, "Arial", 18, 98); gfx.set(1,1,1,1)
    local tw = gfx.measurestr("Run")
    gfx.x, gfx.y = BTN.x + (BTN.w-tw)/2, BTN.y + 11; gfx.drawstr("Run")
    gfx.setfont(2, "Arial", 13); gfx.set(0.5,0.5,0.55,1)
    gfx.x, gfx.y = PAD, H-PAD-30; gfx.drawstr("Esc = cancel")
  end
  local function loop()
    local ch = gfx.getchar()
    if ch == -1 or ch == 27 then gfx.quit(); return end
    local mc = (gfx.mouse_cap & 1)
    local clicked = (mc==1 and last_mouse==0); last_mouse = mc
    if clicked then
      if hit(DD) then
        gfx.x, gfx.y = DD.x, DD.y + DD.h
        local c = gfx.showmenu(MODES[1].tag.."|"..MODES[2].tag.."|"..MODES[3].tag)
        if c and c>0 then sel=c end
      elseif hit(BTN) then
        local key = MODES[sel].key; gfx.quit(); proceed(key); return
      end
    end
    draw(); gfx.update(); reaper.defer(loop)
  end
  loop()
end

-- Safety: count tracks whose name matches a given name (case-insensitive, same
-- rule as find_track). More than one match is ambiguous — the pipeline would
-- silently pick only the first one — so we abort before doing anything.
local function count_tracks_named(name)
  local target = name:lower()
  local n, names = 0, {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    local _, tn = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    tn = tn or ""
    if tn:lower() == target then
      n = n + 1
      names[#names + 1] = string.format("  #%d  %s", i + 1, tn)
    end
  end
  return n, names
end


-- ═══════════════════════════════════════════════════════════
-- MODE CHAINE (autosync_chain.lua, Shift+Ctrl+G ; 16/11/2026)
-- La chaine depose une demande dans l'ExtState "AutoSync_chain"/"sync_request"
-- ("id|mode|langue|ia") puis lance cette action. On repond alors seul aux
-- fenetres (comme le mode sans interface de reaper-mcp) et on ecrit le compte
-- rendu dans "AutoSync_chain"/"sync_report" ("id|ok ou error|part calee|message").
-- Sans demande, rien ne change. Les reglages enregistres ne sont pas modifies.
-- ═══════════════════════════════════════════════════════════
local CH = nil
local CH_ERROR_WORDS = { "error", "erreur", "failed", "échoué", "impossible", "missing", "not found",
                         "cannot", "problem", "mismatch", "save project first", "no items" }

local function ch_report(status, message)
  if not CH or CH.done then return end
  CH.done = true
  local ratio = ""
  if status == "ok" then
    local c = _poll_results_path and read_file(_poll_results_path) or nil
    if c then
      local tot = tonumber(c:match('"total_dub"%s*:%s*(%d+)'))
      local m = tonumber(c:match('"matched"%s*:%s*(%d+)'))
      if tot and tot > 0 and m then ratio = string.format("%.4f", m / tot) end
    end
  end
  local txt = tostring(message or ""):gsub("[\r\n|]+", " ")
  reaper.SetExtState("AutoSync_chain", "sync_report",
    table.concat({ CH.id, status, ratio, txt:sub(1, 900) }, "|"), false)
end

local function ch_dialog(msgtxt, title, kind)
  title, msgtxt = tostring(title or ""), tostring(msgtxt or "")
  log("[CHAIN] window \"" .. title .. "\" answered automatically")
  if title == "Auto Sync — Complete" then ch_report("ok", msgtxt); return 1 end
  if title == "Samahita - existing transcript" then return 6 end              -- Oui : reutiliser
  if title == "Samahita - Length check" then
    ch_report("error", "Dialogue and Dub durations are very different: check the imported files")
    return 7
  end
  local low = (title .. " " .. msgtxt:sub(1, 200)):lower()
  for _, w in ipairs(CH_ERROR_WORDS) do
    if low:find(w, 1, true) then ch_report("error", title .. ": " .. msgtxt); break end
  end
  if kind == 4 or kind == 3 then return 7 end
  if kind == 1 then return 2 end
  return 1
end

-- Lit la demande (et l'efface). Si presente : les fenetres de CE script repondent seules.
local function ch_take_request()
  local v = reaper.GetExtState("AutoSync_chain", "sync_request")
  if v == "" then return false end
  reaper.DeleteExtState("AutoSync_chain", "sync_request", false)
  -- id|mode|langue|ia|nettoyage|type de voix IA (19/12 : "dubbing" / "tts", champ facultatif)
  local f = {}
  for x in (v .. "|"):gmatch("([^|]*)|") do f[#f + 1] = x end
  local id, mode, lang, ai, clean, kind = f[1], f[2], f[3], f[4], f[5], f[6]
  if not id or id == "" or not mode then return false end
  CH = { id = id, mode = mode, language = lang or "", ai = (ai == "1"), clean = tonumber(clean) or 0,
         kind = kind or "", done = false }
  CHAIN_MODE = true
  reaper.MB = ch_dialog
  reaper.ShowMessageBox = ch_dialog
  reaper.GetUserInputs = function(title)
    ch_report("error", "unexpected input window: " .. tostring(title))
    return false, ""
  end
  -- 05/12  : pas de console pendant la chaine : tout va dans <projet>/AutoSync/sync_console_log.txt
  -- et la derniere ligne s'affiche dans la fenetre de la chaine (AutoSync_chain/progress).
  local _, fn = reaper.EnumProjects(-1, "")
  local pd = fn and fn:match("(.+)[/\\]")
  local sp = package.config:sub(1, 1)
  if pd then reaper.RecursiveCreateDirectory(pd .. sp .. "AutoSync", 0) end
  local lf = pd and io.open(pd .. sp .. "AutoSync" .. sp .. "sync_console_log.txt", "w")
  reaper.ShowConsoleMsg = function(s)
    s = tostring(s or "")
    if lf then lf:write(s); lf:flush() end
    local last
    for ln in s:gmatch("[^\r\n]+") do if ln:find("%S") then last = ln end end
    if last then
      reaper.SetExtState("AutoSync_chain", "progress", "Sync: " .. last:gsub("^%s+", ""):gsub("═", ""):gsub("─", ""):sub(1, 140), false)
    end
  end
  reaper.ClearConsole = function() end
  return true
end

local function ch_run()
  if CH.mode == "Fluctuating" then
    MATCH_ENGINE = "semantic"; DUB_SOURCE = "human"
  elseif CH.mode == "Chaotic" then
    MATCH_ENGINE = "semantic"; DUB_SOURCE = "ai"
  else
    return ch_report("error", "unknown mode: " .. tostring(CH.mode))
  end
  if CH.language ~= "" then DUB_LANGUAGE = CH.language end
  OV_SCRIPT_PATH, SCRIPT_PATH = "", ""
  if ASR_PROVIDER ~= "elevenlabs" and ASR_PROVIDER ~= "assemblyai" then ASR_PROVIDER = "elevenlabs" end
  MATCH_MODE, PREP_ENABLED, FINALIZE_ENABLED = "gemini", true, true
  set_clean_level(CH.clean)            -- anglais nettoye avant les coupes : 0 non, 1 oui, 2 fort (23-24/11)
  AI_DUBBING = CH.ai and CH.kind == "dubbing"   -- 19/12 : niveau par bloc apres le split
  AI_VOICE = CH.ai                     -- voix IA : debut du Dub recale sur l'anglais (+ acceleration)
  SPLIT_DUB_TRAIL = AI_VOICE and AI_DUB_TRAIL or HUMAN_DUB_TRAIL
  reaper.SetProjExtState(0, "AutoSync", "ai_voice", AI_VOICE and "1" or "0")   -- lu par R8 (Ctrl+Shift+B)
  reaper.SetProjExtState(0, "AutoSync", "r8_lead", "0")   -- nouvelle synchro : debut anglais bruite a refaire
  reaper.SetProjExtState(0, "AutoSync", "r8_done", "0")
  SPLIT_MIN_SILENCE = DEFAULT_MIN_SILENCE
  log("[CHAIN] mode " .. CH.mode .. ", language " .. DUB_LANGUAGE .. (AI_VOICE and ", AI voice" or ""))
  _python_launched = false
  local ok, err = pcall(run_pipeline)
  if not _python_launched then rollback_prep(ok and "stopped before the engine" or "exception") end
  if not ok then return ch_report("error", "exception: " .. tostring(err)) end
  if not _poll_done_path and not CH.done then
    ch_report("error", "Samahita stopped before starting the engine")
  end
end

local function main()
  ch_take_request()          -- mode chaine (Shift+Ctrl+G) : demande deposee par autosync_chain.lua
  reaper.ShowConsoleMsg("")
  reaper.ClearConsole()
  -- Require a saved project so generated files land in <project>/AutoSync/.
  do
    local _p, projfn = reaper.EnumProjects(-1, "")
    if not projfn or projfn == "" then
      reaper.MB(
        "Please save your REAPER project first.\n\n" ..
        "Samahita writes its files (transcript, results, log) next to the project, " ..
        "so the project must be saved before running.",
        "Samahita - save project first", 0)
      return
    end
  end
  local _ek = keychain_get("elevenlabs_api_key"); if _ek ~= "" then API_KEY = _ek end
  local _ak = keychain_get("assemblyai_api_key");  if _ak ~= "" then ASSEMBLYAI_KEY = _ak end
  -- V2 : Gemini NATIF (llm_base_url vide) -> le moteur appelle directement
  -- generativelanguage.googleapis.com et attend --gemini-key. Cette clef n'etait
  -- lue nulle part : on la prend au trousseau. Settings enregistre la clef LLM
  -- sous "llm_api_key" ; "gemini_api_key" reste accepte pour les installations
  -- plus anciennes.
  if GEMINI_KEY == "" then
    local _gk = keychain_get("gemini_api_key")
    if _gk == "" and LLM_BASE_URL == "" then _gk = keychain_get("llm_api_key") end
    if _gk ~= "" then GEMINI_KEY = _gk end
  end
  local _lk = keychain_get("llm_api_key");        if _lk ~= "" then LLM_API_KEY = _lk end
  -- Abort if any expected track name is duplicated (ambiguous match).
  local dup_msgs = {}
  for _, cfg in ipairs({
    { name = TRACK_VO_NAME },   -- Dialogue
    { name = TRACK_DUB_NAME },  -- Dub
  }) do
    local cnt, names = count_tracks_named(cfg.name)
    if cnt > 1 then
      dup_msgs[#dup_msgs + 1] = string.format(
        "%d tracks named \"%s\":\n%s", cnt, cfg.name, table.concat(names, "\n"))
    end
  end
  if #dup_msgs > 0 then
    reaper.MB(
      table.concat(dup_msgs, "\n\n")
        .. "\n\nAuto Sync needs exactly one track for each name.\n"
        .. "Please keep a single track per name (merge or rename the others) and run again.",
      "Auto Sync - cannot start", 0)
    return
  end
  if CH then ch_run() else open_sync_gap(on_mode_chosen) end
end

reaper.defer(main)
