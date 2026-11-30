-- @description Samahita — Generate .srt from the Dub track (V2)
-- @about
--   Shift+Ctrl+T. Builds a subtitle file timed on the CURRENT Dub track.
--
--   Words come from AutoSync/transcript_words.json (written by a V2 sync), but
--   their timing is re-anchored on the items as they are RIGHT NOW: clips you
--   moved, split, trimmed or deleted since the sync are taken into account.
--
--   If that transcript is missing — typically because the session was synced in
--   Stable mode, which never transcribes — the script offers to run a
--   transcription-only pass to create it.

local r = reaper

-- ── helpers ─────────────────────────────────────────────────
local function msg(s, title) r.ShowMessageBox(s, title or "Samahita — Subtitles", 0) end
local function ask(s, title) return r.ShowMessageBox(s, title or "Samahita — Subtitles", 4) == 6 end

local function script_dir()
  local src = debug.getinfo(1, "S").source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end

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

-- Dossier AutoSync a cote du projet (identique au pipeline V2).
local function run_dir()
  local _p, projfn = r.EnumProjects(-1, "")
  if projfn and projfn ~= "" then
    local d = projfn:match("(.+)[/\\]")
    if d then
      local dir = d .. sep() .. "AutoSync"
      r.RecursiveCreateDirectory(dir, 0)
      return dir
    end
  end
  local dir = r.GetResourcePath() .. sep() .. "AutoSync"
  r.RecursiveCreateDirectory(dir, 0)
  return dir
end

local function file_exists(p)
  local f = io.open(p, "r"); if f then f:close(); return true end
  return false
end

local function jesc(s)
  return (tostring(s or ""):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("[\r\n]", ""))
end

-- Lit python_cmd depuis autosync_config.json (meme reglage que le pipeline).
local function python_cmd()
  local paths = {
    run_dir() .. sep() .. "autosync_config.json",
    r.GetResourcePath() .. sep() .. "AutoSync" .. sep() .. "autosync_config.json",
  }
  for _, p in ipairs(paths) do
    local f = io.open(p, "r")
    if f then
      local c = f:read("*a"); f:close()
      local v = c:match('"python_cmd"%s*:%s*"([^"]*)"')
      if v and v ~= "" then return (v:gsub("[\r\n]", "")) end
    end
  end
  return "python3"
end

-- Secrets : macOS Keychain / Windows DPAPI (autosync_platform.lua).
local function keychain_get(account) return PLAT.secret_get(account) end

local function cfg_value(key)
  for _, p in ipairs({ run_dir() .. sep() .. "autosync_config.json",
                       r.GetResourcePath() .. sep() .. "AutoSync" .. sep() .. "autosync_config.json" }) do
    local f = io.open(p, "r")
    if f then
      local c = f:read("*a"); f:close()
      local v = c:match('"' .. key .. '"%s*:%s*"([^"]*)"')
      if v and v ~= "" then return v end
    end
  end
  return ""
end

-- Ecrit un sync_config.json minimal (dub seulement) pour --mode transcribe.
local function write_transcribe_config(tr, path, out_results)
  local rows, n = {}, r.CountTrackMediaItems(tr)
  local id = 0
  for i = 0, n - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    local take = r.GetActiveTake(it)
    if take and not r.TakeIsMIDI(take) then
      local src = r.GetMediaItemTake_Source(take)
      if r.GetMediaSourceType(src, "") == "SECTION" then
        local par = r.GetMediaSourceParent(src); if par then src = par end
      end
      id = id + 1
      rows[#rows + 1] = string.format(
        '    {"id": %d, "position": %.6f, "duration": %.6f, "wav_path": "%s", "take_offset": %.6f}',
        id,
        r.GetMediaItemInfo_Value(it, "D_POSITION"),
        r.GetMediaItemInfo_Value(it, "D_LENGTH"),
        jesc(r.GetMediaSourceFileName(src, "")),
        r.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS"))
    end
  end
  local f = io.open(path, "w")
  if not f then return 0 end
  f:write('{\n  "output_path": "' .. jesc(out_results) .. '",\n')
  f:write('  "en_items": [],\n  "dub_items": [\n' .. table.concat(rows, ",\n") .. "\n  ]\n}\n")
  f:close()
  return id
end

-- Moteur fige (installe) ou repli dev sur Python + les .py du dossier.
local function find_engine() return PLAT.find_engine({ script_dir() }) end

-- ── 1. trouver la piste Dub ─────────────────────────────────
local function find_dub_track()
  local found, n = {}, r.CountTracks(0)
  for i = 0, n - 1 do
    local tr = r.GetTrack(0, i)
    local _, name = r.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    local lname = (name or ""):lower()
    -- "Dub" mais pas "Dub2"/"Dubbing" : on privilegie une correspondance exacte,
    -- sinon on accepte tout nom contenant "dub" s'il n'y a pas d'exact.
    if lname == "dub" then return tr, name end
    if lname:find("dub", 1, true) then found[#found + 1] = { tr, name } end
  end
  if #found == 1 then return found[1][1], found[1][2] end
  if #found > 1 then
    local names = {}
    for _, t in ipairs(found) do names[#names + 1] = t[2] end
    return nil, "AMBIGUOUS:" .. table.concat(names, ", ")
  end
  return nil, nil
end

-- ── 2. exporter l'etat COURANT des items ────────────────────
local function export_items(tr, path)
  local n = r.CountTrackMediaItems(tr)
  local rows = {}
  for i = 0, n - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    local take = r.GetActiveTake(it)
    if take and not r.TakeIsMIDI(take) then
      local src = r.GetMediaItemTake_Source(take)
      -- Un take peut pointer sur une section (SECTION) : on remonte a la source reelle.
      local stype = r.GetMediaSourceType(src, "")
      if stype == "SECTION" then
        local parent = r.GetMediaSourceParent(src)
        if parent then src = parent end
      end
      local fn = r.GetMediaSourceFileName(src, "")
      local pos = r.GetMediaItemInfo_Value(it, "D_POSITION")
      local len = r.GetMediaItemInfo_Value(it, "D_LENGTH")
      local off = r.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS")
      local rate = r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
      if rate == 0 then rate = 1 end
      -- length exprimee DANS LA SOURCE (si l'item est etire, playrate ~= 1).
      rows[#rows + 1] = string.format(
        '    {"source": "%s", "position": %.6f, "length": %.6f, "start_offset": %.6f, "playrate": %.6f}',
        jesc(fn), pos, len * rate, off, rate)
    end
  end
  local f = io.open(path, "w")
  if not f then return 0 end
  f:write("{\n  \"items\": [\n" .. table.concat(rows, ",\n") .. "\n  ]\n}\n")
  f:close()
  return #rows
end

-- ── main ────────────────────────────────────────────────────
-- Genere le .srt a partir de l'etat COURANT de la piste Dub.
local function build_srt(tr, tname, dir, words, items, gen, max_chars)
  local n = export_items(tr, items)
  if n == 0 then
    msg("Track \"" .. (tname or "Dub") .. "\" holds no audio item.")
    return
  end

  local out = dir .. sep() .. "subtitles.srt"
  local eng = find_engine()
  local cmd
  if eng then
    -- Le binaire embarque le generateur : aucun Python requis.
    cmd = string.format(
      '"%s" --mode srt --srt-words "%s" --srt-items "%s" --srt-out "%s" ' ..
      '--srt-track dub --max-line-chars %d',
      eng, words, items, out, max_chars or 36)
  else
    cmd = string.format(
      '"%s" "%s" --words "%s" --items "%s" --out "%s" --track dub --max-line-chars %d',
      python_cmd(), gen, words, items, out, max_chars or 36)
  end
  local log = dir .. sep() .. "srt_log.txt"
  PLAT.run_to_log(cmd, log)

  local lf = io.open(log, "r")
  local report = lf and lf:read("*a") or ""
  if lf then lf:close() end

  if file_exists(out) then
    msg("Subtitles written (" .. (max_chars or 36) .. " chars/line):\n" .. out ..
        "\n\n" .. (report ~= "" and report or ""))
  else
    msg("No subtitle file was produced.\n\nEngine output:\n" ..
        (report ~= "" and report or "(empty — check python_cmd in Settings)") ..
        "\n\nLog: " .. log)
  end
end

local function main()
  local dir    = run_dir()
  local words  = dir .. sep() .. "transcript_words.json"
  local items  = dir .. sep() .. "dub_items_now.json"
  local gen    = script_dir() .. sep() .. "autosync_srt.py"

  if not find_engine() and not file_exists(gen) then
    msg("No engine found.\n\nExpected the frozen 'autosync-engine', or " ..
        "autosync_srt.py + _srt_core.py + _srt_config.py next to this script.")
    return
  end

  -- Format de sortie : la largeur de ligne depend du support de diffusion.
  -- 16:9 laisse de la place ; en 9:16 le texte deborde vite, d'ou 26/22.
  -- (le generateur derive target = max - 4, soit 32 et 22)
  -- Les libelles de GetUserInputs sont tronques au-dela de ~30 caracteres :
  -- on met donc les options dans le TITRE, qui dispose de bien plus de place,
  -- et on garde un libelle court.
  local ret, csv = reaper.GetUserInputs(
    "Subtitles     1 = Landscape 16:9     2 = Vertical 9:16", 1,
    "Format (1 or 2):,extrawidth=200", "1")
  if not ret then return end
  local pick = (csv or "1"):match("%d") or "1"
  local max_chars = (pick == "2") and 26 or 36

  local tr, tname = find_dub_track()
  if not tr then
    if tname and tname:find("AMBIGUOUS:") then
      msg("Several tracks look like the Dub track:\n  " ..
          tname:gsub("AMBIGUOUS:", "") ..
          "\n\nRename so that exactly one is called \"Dub\".")
    else
      msg("No track named \"Dub\" was found.\n\nSubtitles are timed on that track.")
    end
    return
  end

  -- Pas de transcript (typiquement apres un sync Stable, qui ne transcrit pas).
  if not file_exists(words) then
    if not ask("No transcript found for this project.\n\n" ..
               "Create it now? (transcribes the Dub track, uses ASR credit)") then
      return
    end

    local eng0 = find_engine()
    local matcher = script_dir() .. sep() .. "sync_matcher_V2.py"
    if not eng0 and not file_exists(matcher) then
      msg("No engine found for transcription."); return
    end
    local provider = cfg_value("asr_provider"); if provider == "" then provider = "elevenlabs" end
    local key = keychain_get(provider == "assemblyai" and "assemblyai_api_key" or "elevenlabs_api_key")
    if key == "" then
      msg("No API key stored for \"" .. provider .. "\".\n\nOpen Samahita — Settings first.")
      return
    end
    local lang = cfg_value("dub_language"); if lang == "" then lang = "French" end

    local cfgp = dir .. sep() .. "srt_transcribe_config.json"
    local resp = dir .. sep() .. "srt_transcribe_results.json"
    local cnt = write_transcribe_config(tr, cfgp, resp)
    if cnt == 0 then msg("Track \"" .. (tname or "Dub") .. "\" holds no audio item."); return end

    local keyflag = (provider == "assemblyai") and "--assemblyai-key" or "--elevenlabs-key"
    local tlog  = dir .. sep() .. "srt_transcribe_log.txt"
    local tdone = dir .. sep() .. "srt_transcribe_done.txt"
    os.remove(tdone)
    local runner = eng0 and string.format('"%s"', eng0)
                        or string.format('"%s" -u "%s"', python_cmd(), matcher)
    local tcmd = string.format(
      '%s --config "%s" --cache "%s" --language %s --mode transcribe --asr %s %s "%s"',
      runner, cfgp, dir .. sep() .. "sync_cache.json",
      lang, provider, keyflag, key)
    -- Tache de fond + fichier temoin : transcrire des centaines de clips
    -- figerait REAPER si on attendait de maniere bloquante.
    PLAT.run_engine_bg(tcmd, {}, tlog, tdone)

    -- Attente NON bloquante, puis enchainement automatique sur le .srt.
    local waited, LIMIT = 0, 900   -- ~15 min max (30 sondages/s * 900 = large)
    local function wait_then_build()
      waited = waited + 1
      if not file_exists(tdone) then
        if waited > LIMIT then
          msg("Transcription is taking too long.\n\nCheck:\n" .. tlog)
          return
        end
        reaper.defer(wait_then_build)
        return
      end
      local fh = io.open(tdone, "r")
      local code = fh and (fh:read("*a") or ""):match("%d+") or "1"
      if fh then fh:close() end
      if code ~= "0" or not file_exists(words) then
        local lf = io.open(tlog, "r")
        local tail = lf and (lf:read("*a") or ""):sub(-400) or ""
        if lf then lf:close() end
        msg("Transcription failed (exit " .. code .. ").\n\n" .. tail .. "\n\nLog: " .. tlog)
        return
      end
      build_srt(tr, tname, dir, words, items, gen, max_chars)  -- enchainement
    end
    reaper.defer(wait_then_build)
    return
  end

  build_srt(tr, tname, dir, words, items, gen, max_chars)
end

main()
