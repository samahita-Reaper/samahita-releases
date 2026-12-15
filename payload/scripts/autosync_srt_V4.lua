-- @description Samahita — Subtitles V4 (server-based)
-- @about
--   Shift+Ctrl+T (V4). Genere un .srt cale sur la piste Dub, via un serveur.
--
--   Difference avec la V2 : on NE reutilise PLUS le transcript par clip de
--   l'auto-sync. On exporte les metadonnees des clips Dub ; le moteur assemble
--   l'audio SEC continu (positions = timeline), le transcrit chez AssemblyAI
--   (mot a mot), puis envoie la transcription a un SERVEUR qui fabrique le .srt.
--   Avantage : la mise en forme des sous-titres s'ameliore cote serveur, sans
--   que personne reinstalle quoi que ce soit.
--
--   Tout atterrit dans <projet>/AutoSync/subtitles/ (sous-dossier dedie, pour
--   ne pas se melanger avec les fichiers de l'auto-sync).
--
--   Quand le .srt arrive : piste "Sous-titres" + debuts recales + style +
--   subtitles.srt reecrit depuis la piste (autosync_subtitles_lib.lua, repris de
--   la chaine reaper-mcp). Si un autre projet est ouvert a ce moment-la, la pose
--   attend le retour sur le projet d'origine.

local r = reaper

-- ── helpers (miroir de autosync_srt_V2.lua) ─────────────────
-- Mode chaine (Shift+Ctrl+G) : demande "id|caracteres|langue" dans AutoSync_chain/subs_request.
-- Pas de question ni de fenetre de message : compte rendu dans subs_report ("id|ok|texte" / "id|error|texte").
-- 05/12  : dans la chaine Shift+Ctrl+G, pas de fenetre : le texte que ce script affichait part dans la
-- fenetre de la chaine (ExtState AutoSync_chain/progress). gfx remplace par une fenetre invisible (la boucle continue).
local function chain_quiet()
  local txt = {}
  gfx = setmetatable({
    w = 480, h = 170, x = 0, y = 0,
    init = function() end, quit = function() end, getchar = function() return 0 end, showmenu = function() return 0 end,
    measurestr = function() return 0, 0 end,
    drawstr = function(s) s = tostring(s or ""); if s:find("%S") then txt[#txt + 1] = s end end,
    update = function()
      if #txt > 0 then reaper.SetExtState("AutoSync_chain", "progress", "Subtitles: " .. table.concat(txt, " - "), false) end
      txt = {}
    end,
  }, { __index = function() return function() end end })
end
local CHS = nil
local function chain_report(status, text)
  if not CHS then return false end
  local t = tostring(text or ""):gsub("|", "/"):gsub("\r", ""):gsub("\n+", "\t")
  r.SetExtState("AutoSync_chain", "subs_report", CHS.id .. "|" .. status .. "|" .. t, false)
  CHS = nil
  return true
end
local function msg(s, t)
  if chain_report("error", s) then return end
  r.ShowMessageBox(s, t or "Samahita — Subtitles", 0)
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

local function script_dir()
  local src = debug.getinfo(1, "S").source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end

local function file_exists(p)
  local f = io.open(p, "r"); if f then f:close(); return true end
  return false
end

-- Dossier AutoSync a cote du projet, + sous-dossier subtitles/.
local function subs_dir()
  local _p, projfn = r.EnumProjects(-1, "")
  local base
  if projfn and projfn ~= "" then
    local d = projfn:match("(.+)[/\\]")
    base = d and (d .. sep() .. "AutoSync") or nil
  end
  base = base or (r.GetResourcePath() .. sep() .. "AutoSync")
  local dir = base .. sep() .. "subtitles"
  r.RecursiveCreateDirectory(dir, 0)
  return dir
end

local function jesc(s)
  return (tostring(s or ""):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("[\r\n]", ""))
end

local function cfg_value(key)
  for _, p in ipairs({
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

-- Secrets : macOS Keychain / Windows DPAPI (autosync_platform.lua).
local function keychain_get(account) return PLAT.secret_get(account) end

-- Moteur fige (installe) ou repli dev.
local function find_engine() return PLAT.find_engine({ script_dir() }) end

-- Langue du doublage : la MEME que celle de l'auto-sync (champ "Language:" des
-- fenetres Fluctuating/Chaotic, memorise dans <REAPER>/AutoSync/
-- sync_pipeline_settings.json). Avant : lue dans autosync_config.json, que rien
-- n'ecrit -> toujours "fr", meme pour un doublage dans une autre langue.
local function pipeline_language()
  local p = r.GetResourcePath() .. sep() .. "AutoSync" .. sep() .. "sync_pipeline_settings.json"
  local f = io.open(p, "r")
  if f then
    local c = f:read("*a"); f:close()
    local v = c:match('"language"%s*:%s*"([^"]*)"')
    if v and v ~= "" then return v end
  end
  local v = cfg_value("dub_language")
  if v ~= "" then return v end
  return "fr"
end

local function python_cmd()
  local p = r.GetResourcePath() .. sep() .. "AutoSync" .. sep() .. "autosync_config.json"
  local f = io.open(p, "r")
  if f then local c = f:read("*a"); f:close()
    local v = c:match('"python_cmd"%s*:%s*"([^"]*)"')
    if v and v ~= "" then return (v:gsub("[\r\n]", "")) end
  end
  return "python3"
end

-- ffmpeg : lance depuis REAPER, le moteur n'herite que d'un PATH minimal
-- (macOS : /usr/bin:/bin, sans Homebrew). On lui passe donc un chemin
-- explicite : celui memorise par le prep de l'auto-sync, sinon les
-- emplacements habituels. Vide = le moteur cherche seul, puis se passe de
-- ffmpeg (lecture directe des WAV source).
local function resolve_ffmpeg() return PLAT.ffmpeg_path("prep_normalize_split") end

-- ── trouver la piste Dub (exact d'abord, sinon unique "dub") ─
local function find_dub_track()
  local found, n = {}, r.CountTracks(0)
  for i = 0, n - 1 do
    local tr = r.GetTrack(0, i)
    local _, name = r.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    local lname = (name or ""):lower()
    if lname == "dub" then return tr, name end
    if lname:find("dub", 1, true) then found[#found + 1] = { tr, name } end
  end
  if #found == 1 then return found[1][1], found[1][2] end
  if #found > 1 then
    local names = {}; for _, t in ipairs(found) do names[#names + 1] = t[2] end
    return nil, "AMBIGUOUS:" .. table.concat(names, ", ")
  end
  return nil, nil
end

-- ── exporter les metadonnees des clips Dub ──────────────────
-- position/length (timeline), source (fichier), start_offset (D_STARTOFFS),
-- take_vol (D_VOL = gain de normalisation -20 LUFS), playrate (D_PLAYRATE).
local function export_dub_items(tr, path)
  local rows, n = {}, r.CountTrackMediaItems(tr)
  local kept = 0
  for i = 0, n - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    local take = r.GetActiveTake(it)
    if take and not r.TakeIsMIDI(take) then
      local src = r.GetMediaItemTake_Source(take)
      if r.GetMediaSourceType(src, "") == "SECTION" then
        local par = r.GetMediaSourceParent(src); if par then src = par end
      end
      local fn = r.GetMediaSourceFileName(src, "")
      if fn and fn ~= "" then
        kept = kept + 1
        rows[#rows + 1] = string.format(
          '  {"position": %.6f, "length": %.6f, "source": "%s", ' ..
          '"start_offset": %.6f, "take_vol": %.6f, "playrate": %.6f}',
          r.GetMediaItemInfo_Value(it, "D_POSITION"),
          r.GetMediaItemInfo_Value(it, "D_LENGTH"),
          jesc(fn),
          r.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS"),
          r.GetMediaItemTakeInfo_Value(take, "D_VOL"),
          r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE"))
      end
    end
  end
  local f = io.open(path, "w"); if not f then return 0 end
  f:write("[\n" .. table.concat(rows, ",\n") .. "\n]\n"); f:close()
  return kept
end

-- ── main ────────────────────────────────────────────────────
local function main()
  do
    local v = r.GetExtState("AutoSync_chain", "subs_request")
    if v ~= "" then
      r.DeleteExtState("AutoSync_chain", "subs_request", false)
      local id, ch, lg = v:match("^([^|]*)|([^|]*)|([^|]*)")
      if id then CHS = { id = id, chars = tonumber(ch), lang = lg }; chain_quiet() end
    end
  end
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
  if r.CountTrackMediaItems(tr) == 0 then
    msg("Track \"" .. (tname or "Dub") .. "\" holds no audio item.")
    return
  end

  -- Reglages : max caracteres/ligne (libre) + langue du doublage + fournisseur ASR.
  -- Reperes de format dans le TITRE (REAPER tronque les libelles longs).
  -- Langue pre-remplie : celle deja utilisee pour les sous-titres de CE projet,
  -- sinon la derniere langue de synchro (qui peut venir d'un autre projet :
  -- d'ou le champ visible, a verifier).
  local proj0 = r.EnumProjects(-1, "")
  local _, proj_lang = r.GetProjExtState(proj0, "AutoSync", "subtitle_language")
  local lang_default = (proj_lang ~= "" and proj_lang) or pipeline_language()
  local ret, csv
  if CHS then
    ret, csv = true, tostring(CHS.chars or 29) .. "," .. ((CHS.lang ~= "" and CHS.lang) or lang_default) .. ",assemblyai"
  else
    ret, csv = r.GetUserInputs(
      "Subtitles   16:9=36  9:16=23  MOM=29", 3,
      "Max chars per line:,Dub language (fr, it...):,ASR (assemblyai):,extrawidth=120",
      "29," .. lang_default .. ",assemblyai")
  end
  if not ret then return end
  local fields = {}
  for v in (csv .. ","):gmatch("([^,]*),") do fields[#fields + 1] = v end
  local max_chars = tonumber(fields[1] or "29") or 29
  if max_chars < 18 then max_chars = 18 elseif max_chars > 60 then max_chars = 60 end
  local lang = (fields[2] or ""):gsub('["%s]', ""):lower()
  if lang == "" then lang = lang_default end
  local provider = (fields[3] or "assemblyai"):gsub("%s", ""):lower()
  if provider == "" then provider = "assemblyai" end
  if provider ~= "assemblyai" then
    msg("Subtitles currently support AssemblyAI only (the server expects " ..
        "that format).\n\nElevenLabs will come later. Continuing with AssemblyAI.")
    provider = "assemblyai"
  end

  local key = keychain_get("assemblyai_api_key")
  if key == "" then
    msg("No AssemblyAI key found in the keychain.\n\n" ..
        "Open Samahita Settings and enter your AssemblyAI key.")
    return
  end

  local proj  = r.EnumProjects(-1, "")
  -- Caracteres par ligne gardes dans le projet : l'action "Update subtitles"
  -- en a besoin si elle doit poser des sous-titres en attente.
  r.SetProjExtState(proj, "AutoSync", "subtitle_chars", tostring(max_chars))
  r.SetProjExtState(proj, "AutoSync", "subtitle_language", lang)
  local dir   = subs_dir()
  local items = dir .. sep() .. "dub_items.json"
  local out   = dir .. sep() .. "subtitles.srt"
  local log   = dir .. sep() .. "subtitles_log.txt"
  local done  = dir .. sep() .. "subtitles_done.txt"

  local cnt = export_dub_items(tr, items)
  if cnt == 0 then
    msg("No usable item on track \"" .. (tname or "Dub") .. "\".")
    return
  end
  -- Purge du run precedent : sinon l'ancien dub_mix ferait croire a la fenetre
  -- que l'export est deja fini.
  os.remove(done); os.remove(out)
  os.remove(dir .. sep() .. "dub_mix.wav"); os.remove(dir .. sep() .. "dub_mix.mp3")

  local eng  = find_engine()
  local runner = eng and string.format('"%s"', eng)
                     or string.format('"%s" -u "%s"', python_cmd(),
                        script_dir() .. sep() .. "sync_matcher_V2.py")

  -- La cle part en VARIABLE D'ENVIRONNEMENT (pas en argument : evite de
  -- l'exposer dans la liste des process). Le moteur lit SYNC_ASSEMBLYAI_KEY.
  local base = string.format(
    '%s --mode subtitles --sub-items "%s" --sub-out "%s" --language "%s" --max-line-chars %d',
    runner, items, out, lang, max_chars)

  local ffmpeg = resolve_ffmpeg()
  PLAT.run_engine_bg(base, { SYNC_ASSEMBLYAI_KEY = key, SYNC_FFMPEG = ffmpeg }, log, done)

  -- ── Fenetre de progression NON bloquante (gfx) ───────────
  -- REAPER n'est PAS bloque : l'assemblage + la transcription tournent dans un
  -- processus moteur separe. Cette fenetre informe seulement, et se ferme
  -- toute seule quand l'AUDIO est pret (le .mp3 apparait). Les sous-titres
  -- finissent ensuite en arriere-plan ; le .srt arrive quelques minutes apres.
  local mp3  = dir .. sep() .. "dub_mix.mp3"
  local wav  = dir .. sep() .. "dub_mix.wav"
  local t0   = os.time()
  local phase = "export"          -- "export" -> "ready" -> "fail"
  local ready_at = nil

  gfx.init("Samahita — Subtitles", 480, 170, 0, 200, 200)

  local function draw(lines, rr, gg, bb)
    gfx.set(0.12, 0.12, 0.14, 1); gfx.rect(0, 0, gfx.w, gfx.h, true)
    gfx.setfont(1, "Arial", 19)
    gfx.set(rr or 0.9, gg or 0.9, bb or 0.92, 1)
    local y = 22
    for _, ln in ipairs(lines) do
      gfx.x = 22; gfx.y = y; gfx.drawstr(ln); y = y + 28
    end
    gfx.update()
  end

  -- Pose sur la piste "Sous-titres" (meme regles que la chaine reaper-mcp).
  -- Silence en cas de succes : la piste apparait. Le fichier "done" est retire
  -- une fois la pose faite (sinon "Update subtitles" la referait).
  local function place_on_track()
    local ok, lib = pcall(dofile, script_dir() .. sep() .. "autosync_subtitles_lib.lua")
    if not ok then
      msg("Subtitles were generated but could not be placed on a track:\n" .. tostring(lib) .. "\n\nFile: " .. out)
      return
    end
    local res, err = lib.place({ proj = proj, subs_dir = dir, autosync_dir = dir:match("^(.*)[/\\]") or dir,
                                 script_dir = script_dir(), max_chars = max_chars, ffmpeg = ffmpeg })
    if not res then
      msg("Subtitles were generated but could not be placed on a track:\n" .. tostring(err) .. "\n\nFile: " .. out)
      return
    end
    os.remove(done)
    local warn = {}
    if res.style_error then warn[#warn + 1] = res.style_error end
    if res.write_error then warn[#warn + 1] = res.write_error end
    -- 18/11 : video anglaise "OCD-..." remplacee par le plan video s'il existe
    local okv, vmsg = pcall(lib.video_to_plan, proj)
    if not okv then warn[#warn + 1] = "video swap: " .. tostring(vmsg); vmsg = nil end
    if CHS then
      chain_report("ok", string.format("%d subtitles on the track \"%s\", style %s%s%s", res.cues, lib.TRACK,
        tostring(res.preset), vmsg and ("\t" .. vmsg) or "", #warn > 0 and (" ; warning: " .. table.concat(warn, " ; ")) or ""))
    elseif #warn > 0 then
      msg(res.cues .. " subtitles placed on the track \"" .. lib.TRACK .. "\", but:\n\n" .. table.concat(warn, "\n"))
    end
  end

  -- Apres fermeture de la fenetre, la transcription continue en fond. Si elle
  -- echoue, on previent (sinon on attendrait un .srt qui n'arrive jamais).
  -- En cas de succes : pose sur la piste, des que le projet d'origine est actif.
  local function watch_done()
    if CHS and r.GetExtState("AutoSync_chain", "cancel") == "1" then   -- 15/12 : Stop de la chaine
      chain_report("error", "subtitles: stopped by the user"); return
    end
    if not file_exists(done) then
      if os.time() - t0 > 3600 then chain_report("error", "no subtitles after 1 hour (see subtitles_log.txt)"); return end
      r.defer(watch_done); return
    end
    if not file_exists(out) then
      local lf = io.open(log, "r")
      local tail = lf and (lf:read("*a") or ""):sub(-400) or ""
      if lf then lf:close() end
      msg("Subtitles could not be generated.\n\n" .. tail .. "\n\nLog: " .. log)
      return
    end
    if not r.ValidatePtr(proj, "ReaProject*") then chain_report("error", "project closed before the subtitles arrived"); return end
    if r.EnumProjects(-1, "") ~= proj then r.defer(watch_done); return end
    place_on_track()
  end

  local function loop()
    if CHS and r.GetExtState("AutoSync_chain", "cancel") == "1" then   -- 15/12 : Stop de la chaine
      gfx.quit(); chain_report("error", "subtitles: stopped by the user"); return
    end
    local ch = gfx.getchar()
    if ch == -1 then                              -- fenetre fermee a la main
      gfx.quit()
      if phase ~= "fail" then r.defer(watch_done) else chain_report("error", "subtitle preparation failed (see subtitles_log.txt)") end
      return
    end

    if phase == "export" then
      if file_exists(mp3) or file_exists(wav) then
        phase = "ready"; ready_at = os.time()
      elseif file_exists(done) and not file_exists(out) then
        phase = "fail"                            -- echec avant meme l'audio
      elseif os.time() - t0 > 600 then
        phase = "fail"
      end
    end

    if phase == "export" then
      local dots = string.rep(".", (math.floor(os.clock() * 2) % 4))
      draw({ "Exporting subtitles" .. dots,
             "",
             "REAPER stays usable:",
             "you can keep working." })
    elseif phase == "ready" then
      draw({ "Audio exported.",
             "",
             "Subtitles will appear in a few minutes",
             "on the track \"Subtitles\"." }, 0.6, 0.85, 0.6)
      if os.time() - ready_at >= 3 then                          -- auto-close
        gfx.quit(); r.defer(watch_done); return
      end
    else -- fail
      if CHS then
        local lf = io.open(log, "r")
        local tail = lf and (lf:read("*a") or ""):sub(-300) or ""
        if lf then lf:close() end
        chain_report("error", "subtitle preparation failed: " .. tail)
        gfx.quit(); return
      end
      local lf = io.open(log, "r")
      local tail = lf and (lf:read("*a") or ""):sub(-200) or ""
      if lf then lf:close() end
      draw({ "Preparation failed.",
             "",
             "See the log:",
             "AutoSync/subtitles/subtitles_log.txt" }, 0.95, 0.55, 0.5)
      if gfx.getchar() == -1 then gfx.quit(); return end
    end
    r.defer(loop)
  end
  r.defer(loop)
end

do
  local ok, err = pcall(main)
  if not ok then msg("Subtitles error: " .. tostring(err)) end
end
