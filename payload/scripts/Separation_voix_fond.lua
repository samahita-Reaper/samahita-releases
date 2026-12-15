-- @description Samahita — Séparation voix / fond (Demucs) : 2 pistes « Voix » et « Fond » sous la piste de l'item
-- @about Sélectionner un ou plusieurs items audio puis lancer. Modèle A = htdemucs_ft (voix), B = htdemucs ; même vitesse.
--        Voix + Fond à 0 dB = original exact. L'item original est muté. Le calcul tourne en arrière-plan.

local NS = "Samahita_SeparationVoix"
local SCRIPT_DIR = ({reaper.get_action_context()})[2]:match("^(.*[\\/])") or ""
-- Tout ce qui dépend du système (Mac ARM/Intel, Windows) : autosync_platform.lua, à côté de ce script.
local ok_p, PLAT = pcall(dofile, SCRIPT_DIR .. "autosync_platform.lua")
if not ok_p then
  reaper.ShowMessageBox("Fichier manquant à côté de ce script :\n" .. SCRIPT_DIR .. "autosync_platform.lua\n\n" ..
    "Réinstalle Samahita (ou mets à jour le clone du dépôt).", "Séparation voix / fond", 0)
  return
end
local SEP = PLAT.SEP
local ENGINE = SCRIPT_DIR .. "separer_voix.py"
local MODEL_LABEL = { A = "A — htdemucs_ft", B = "B — htdemucs" }

local function msg(t, kind) return reaper.ShowMessageBox(t, "Séparation voix / fond", kind or 0) end
local file_exists, q = PLAT.file_exists, PLAT.quote

-- ---------- exécution de commandes (autosync_platform.lua) ----------
local run_sync, run_async = PLAT.run, PLAT.run_bg

-- ---------- Python et ffmpeg d'AutoSync ----------
-- Python : même règle que auto_sync_pipeline_V2.lua. "python_cmd" est lu dans
-- sync_pipeline_settings.json puis autosync_config.json (dossier AutoSync de REAPER),
-- le dernier trouvé l'emporte ; sinon le défaut du pipeline.
local AUTOSYNC_PYTHON_DEFAULT = PLAT.python_default()   -- ~/venvs/autosync (Mac) ou %USERPROFILE%\venvs\autosync (Windows)
local function autosync_python()
  local py = AUTOSYNC_PYTHON_DEFAULT
  local rp = reaper.GetResourcePath and reaper.GetResourcePath() or ""
  for _, name in ipairs({ "sync_pipeline_settings.json", "autosync_config.json" }) do
    local f = io.open(PLAT.join(rp, "AutoSync", name), "r")
    if f then
      local v = f:read("*a"):match('"python_cmd"%s*:%s*"([^"]*)"'); f:close()
      if v and v ~= "" then py = v:gsub("\\\\", "\\") end
    end
  end
  return py
end

-- ffmpeg : chemin mémorisé par la prep, puis emplacements connus Mac ARM/Intel et
-- Windows, puis celui de l'installateur (autosync_platform.lua). nil = le moteur cherche lui-même.
local function autosync_ffmpeg() return PLAT.find_ffmpeg("prep_normalize_split") end

-- Moteur figé installé par AutoSync (comme autosync-engine) : dossier
-- <REAPER>/AutoSync/autosync-separation/, ou à côté de ce script.
local function frozen_engine()
  return PLAT.find_binary("autosync-separation",
    { PLAT.join(PLAT.autosync_dir(), "autosync-separation"), PLAT.join(SCRIPT_DIR, "autosync-separation") })
end

-- run = début de la ligne de commande du moteur (binaire figé, ou python + separer_voix.py).
local function check_engine(run)
  -- 120 s : au premier lancement, l'antivirus peut analyser les ~600 Mo du moteur figé.
  local out = run_sync(run .. " --check", 120000)
  if not out then return nil end
  if out:find("OK") then return "OK" end
  local miss = out:match("MISSING ([%w_ ]+)")
  return miss and ("MISSING " .. miss) or nil
end

-- Retourne la commande du moteur si tout est là ; sinon nil, le chemin essayé,
-- le résultat de --check, et vrai si c'était le moteur figé.
-- Ordre du pipeline : moteur figé d'abord, Python d'AutoSync ensuite (développement).
local function find_engine()
  local bin = frozen_engine()
  if bin then
    local r = check_engine(q(bin))
    if r == "OK" then return q(bin) end
    return nil, bin, r, true
  end
  local py = autosync_python()
  if not file_exists(ENGINE) then return nil, ENGINE, nil, false end
  if py:find("[\\/]") and not file_exists(py) then return nil, py, nil, false end
  local run = q(py) .. " " .. q(ENGINE)
  local r = check_engine(run)
  if r == "OK" then return run end
  return nil, py, r, false
end

local function offer_install(p)
  -- --no-deps : demucs exige torch<2.3 sur Mac Intel et réinstallerait PyTorch ; on ne touche pas au torch existant
  local cmd = q(p.py) .. " -m pip install --no-deps demucs julius && " ..
              q(p.py) .. " -m pip install einops pyyaml tqdm soundfile scipy"
  if msg("Python de Samahita :\n" .. p.py .. "\n\nModules manquants : " .. p.miss ..
      "\n\nOuvrir un terminal qui lance :\n" .. cmd .. "\n\nRelance ensuite ce script une fois l'installation terminée.", 1) ~= 1 then return end
  PLAT.open_terminal(cmd, "Installation demucs")
end

-- ---------- collecte des items ----------
local function guid_item(it) return select(2, reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)) end

-- Retourne le job d'un item, ou nil et la raison pour laquelle il est ignoré.
local function job_from_item(it, outdir, model, stamp, n)
  local tk = reaper.GetActiveTake(it)
  local why
  if not tk or reaper.TakeIsMIDI(tk) then why = "pas d'audio"
  elseif math.abs(reaper.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE") - 1) > 1e-6 then why = "vitesse de lecture ≠ 1"
  end
  local src = tk and reaper.GetMediaItemTake_Source(tk)
  if not why and reaper.GetMediaSourceParent(src) then why = "source en section ou inversée" end
  local file = (not why) and reaper.GetMediaSourceFileName(src, "") or ""
  if not why and file == "" then why = "source introuvable" end
  if why then return nil, (tk and reaper.GetTakeName(tk) or "item") .. " : " .. why end
  local tr = reaper.GetMediaItem_Track(it)
  local name = (file:match("([^\\/]+)$") or "audio"):gsub("%.[^.]*$", ""):gsub("[^%w%-_\128-\255]", "_")
  local base = string.format("%s%s%s_%s_%03d_%s", outdir, SEP, name, stamp, n, model)
  return {
    src = file, start = reaper.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"),
    length = reaper.GetMediaItemInfo_Value(it, "D_LENGTH"),
    out_voice = base .. "_voix.wav", out_bg = base .. "_fond.wav",
    -- pour reconstruire dans REAPER
    item_guid = guid_item(it), track_guid = reaper.GetTrackGUID(tr),
    pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION"),
    ivol = reaper.GetMediaItemInfo_Value(it, "D_VOL"), tvol = reaper.GetMediaItemTakeInfo_Value(tk, "D_VOL"),
    fin = reaper.GetMediaItemInfo_Value(it, "D_FADEINLEN"), fout = reaper.GetMediaItemInfo_Value(it, "D_FADEOUTLEN"),
    take_name = reaper.GetTakeName(tk),
  }
end

local function collect_jobs(outdir, model, stamp)
  local jobs, skipped = {}, {}
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
    local j, why = job_from_item(reaper.GetSelectedMediaItem(0, i), outdir, model, stamp, #jobs + 1)
    if j then jobs[#jobs + 1] = j else skipped[#skipped + 1] = why end
  end
  return jobs, skipped
end

-- ---------- JSON minimal ----------
local function jstr(s) return '"' .. s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("\n", "\\n") .. '"' end
local function jobs_json(jobs)
  local t = {}
  for _, j in ipairs(jobs) do
    t[#t + 1] = string.format('{"src":%s,"start":%.9f,"length":%.9f,"out_voice":%s,"out_bg":%s}',
      jstr(j.src), j.start, j.length, jstr(j.out_voice), jstr(j.out_bg))
  end
  return "[" .. table.concat(t, ",") .. "]"
end
local function read_status(p)
  local f = io.open(p, "r"); if not f then return nil end
  local s = f:read("*a"); f:close()
  local function field(k) local v = s:match('"' .. k .. '"%s*:%s*"(.-)"%s*[,}]'); return v and v:gsub('\\"', '"'):gsub("\\n", "\n") end
  return { state = field("state"), message = field("message"), trace = field("trace"),
    progress = tonumber(s:match('"progress"%s*:%s*([%d%.eE%-]+)')) or 0 }
end

-- ---------- création des pistes ----------
local function find_track(guid)
  for i = 0, reaper.CountTracks(0) - 1 do
    local t = reaper.GetTrack(0, i); if reaper.GetTrackGUID(t) == guid then return t end
  end
end
local function find_item(guid)
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i); if guid_item(it) == guid then return it end
  end
end

local function add_item(tr, j, path, label)
  local it = reaper.AddMediaItemToTrack(tr)
  reaper.SetMediaItemInfo_Value(it, "D_POSITION", j.pos)
  reaper.SetMediaItemInfo_Value(it, "D_LENGTH", j.length)
  reaper.SetMediaItemInfo_Value(it, "D_VOL", j.ivol)
  reaper.SetMediaItemInfo_Value(it, "D_FADEINLEN", j.fin)
  reaper.SetMediaItemInfo_Value(it, "D_FADEOUTLEN", j.fout)
  local tk = reaper.AddTakeToMediaItem(it)
  reaper.SetMediaItemTake_Source(tk, reaper.PCM_Source_CreateFromFile(path))
  reaper.SetMediaItemTakeInfo_Value(tk, "D_VOL", j.tvol)
  reaper.GetSetMediaItemTakeInfo_String(tk, "P_NAME", j.take_name .. " — " .. label, true)
  return it
end

local function build_tracks(jobs, model)
  reaper.Undo_BeginBlock(); reaper.PreventUIRefresh(1)
  local pairs_by_track, missing = {}, 0
  for _, j in ipairs(jobs) do
    local tr = find_track(j.track_guid)
    if not tr then missing = missing + 1 else
      local pr = pairs_by_track[j.track_guid]
      if not pr then
        local idx = math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER"))
        local _, tname = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
        if tname == "" then tname = "Piste " .. idx end
        reaper.InsertTrackAtIndex(idx, true); reaper.InsertTrackAtIndex(idx + 1, true)
        pr = { v = reaper.GetTrack(0, idx), f = reaper.GetTrack(0, idx + 1) }
        reaper.GetSetMediaTrackInfo_String(pr.v, "P_NAME", tname .. " · Voix (" .. model .. ")", true)
        reaper.GetSetMediaTrackInfo_String(pr.f, "P_NAME", tname .. " · Fond (" .. model .. ")", true)
        pairs_by_track[j.track_guid] = pr
      end
      add_item(pr.v, j, j.out_voice, "Voix")
      add_item(pr.f, j, j.out_bg, "Fond")
      local orig = find_item(j.item_guid)
      if orig then reaper.SetMediaItemInfo_Value(orig, "B_MUTE", 1) end
    end
  end
  reaper.PreventUIRefresh(-1); reaper.Main_OnCommand(40047, 0) -- pics manquants
  reaper.UpdateArrange(); reaper.TrackList_AdjustWindows(false)
  reaper.Undo_EndBlock("Séparation voix / fond (" .. model .. ")", -1)
  if missing > 0 then msg(missing .. " item(s) : piste d'origine supprimée entre-temps, fichiers laissés dans le dossier Separation.") end
end

-- ---------- fenêtre de progression ----------
local function progress_ui(ctx)
  local W, H = 460, 150
  gfx.ext_retina = 1
  gfx.init("Séparation voix / fond — " .. MODEL_LABEL[ctx.model], W, H)
  local open, mouse_was_down, t0 = true, false, reaper.time_precise()
  local function draw(st)
    local sc = gfx.ext_retina > 1 and gfx.ext_retina or 1
    local w = gfx.w / sc
    gfx.set(0.14, 0.15, 0.17); gfx.rect(0, 0, gfx.w, gfx.h, 1)
    gfx.setfont(1, "Arial", 15 * sc); gfx.set(0.86, 0.66, 0.30)
    gfx.x, gfx.y = 16 * sc, 14 * sc; gfx.drawstr("SÉPARATION VOIX / FOND · modèle " .. ctx.model)
    gfx.setfont(1, "Arial", 13 * sc); gfx.set(0.88, 0.85, 0.78)
    gfx.x, gfx.y = 16 * sc, 40 * sc; gfx.drawstr((st and st.message) or "Démarrage…")
    local p = math.max(0, math.min(1, (st and st.progress) or 0))
    gfx.set(0.09, 0.10, 0.11); gfx.rect(16 * sc, 66 * sc, (w - 32) * sc, 14 * sc, 1)
    gfx.set(0.45, 0.62, 0.80); gfx.rect(16 * sc, 66 * sc, (w - 32) * sc * p, 14 * sc, 1)
    local el = math.floor(reaper.time_precise() - t0)
    local eta = (p > 0.03) and string.format(" · reste ~%d min", math.ceil(el * (1 - p) / p / 60)) or ""
    gfx.set(0.52, 0.55, 0.58); gfx.x, gfx.y = 16 * sc, 88 * sc
    gfx.drawstr(string.format("%d %% · %d:%02d%s", math.floor(p * 100), el // 60, el % 60, eta))
    local bx, by, bw, bh = (w - 116) * sc, 110 * sc, 100 * sc, 26 * sc
    gfx.set(0.20, 0.22, 0.24); gfx.rect(bx, by, bw, bh, 1)
    gfx.set(0.88, 0.85, 0.78); gfx.x, gfx.y = bx + 22 * sc, by + 6 * sc; gfx.drawstr("Annuler")
    local down = math.floor(tonumber(gfx.mouse_cap) or 0) & 1 == 1   -- 11/12 : gfx remplace dans la chaine
    if down and not mouse_was_down and gfx.mouse_x >= bx and gfx.mouse_x <= bx + bw and gfx.mouse_y >= by and gfx.mouse_y <= by + bh then
      local f = io.open(ctx.cancel, "w"); if f then f:write("1"); f:close() end
    end
    mouse_was_down = down
    gfx.x, gfx.y = 16 * sc, 116 * sc; gfx.set(0.52, 0.55, 0.58)
    gfx.drawstr("Fermer la fenêtre n'arrête pas le calcul.")
    gfx.update()
  end
  local last_poll = 0
  local function loop()
    local now = reaper.time_precise()
    if now - last_poll > 0.3 then ctx.st = read_status(ctx.status) or ctx.st; last_poll = now end
    if ctx.in_chain and not ctx.cancel_sent and reaper.GetExtState("AutoSync_chain", "cancel") == "1" then
      local f = io.open(ctx.cancel, "w"); if f then f:write("1"); f:close() end   -- 15/12 : Stop de la chaine
      ctx.cancel_sent = true
    end
    local st = ctx.st
    if open then
      if gfx.getchar() < 0 then open = false; gfx.quit() else draw(st) end
    end
    if st and st.state == "done" then
      if open then gfx.quit() end
      if ctx.on_done then ctx.on_done(ctx.jobs, ctx.model) else build_tracks(ctx.jobs, ctx.model) end
      os.remove(ctx.jobsfile); os.remove(ctx.status)
      return
    elseif st and (st.state == "error" or st.state == "cancelled") then
      if open then gfx.quit() end
      os.remove(ctx.cancel); os.remove(ctx.jobsfile)
      if st.state == "cancelled" then os.remove(ctx.status) end
      if st.state == "error" then
        msg("Erreur pendant la séparation :\n\n" .. (st.message or "?") .. "\n\nDétails : " .. ctx.status)
      end
      if ctx.on_fail then ctx.on_fail(st.state, st.message) end
      return
    end
    reaper.defer(loop)
  end
  loop()
end

-- ---------- programme principal ----------
local function choose_model()
  local forced = rawget(_G, "SAMAHITA_SEP_MODEL")
  if forced == "A" or forced == "B" then return forced end
  local last = reaper.GetExtState(NS, "model"); if last ~= "A" then last = "B" end
  local mx, my = reaper.GetMousePosition()
  gfx.init("", 0, 0, 0, mx, my)
  gfx.x, gfx.y = gfx.mouse_x, gfx.mouse_y
  local menu = (last == "A" and "!" or "") .. "A — htdemucs_ft (meilleure qualité)|" ..
               (last == "B" and "!" or "") .. "B — htdemucs"
  local r = gfx.showmenu(menu); gfx.quit()
  if r == 0 then return nil end
  local m = r == 1 and "A" or "B"
  reaper.SetExtState(NS, "model", m, true)
  return m
end

-- Écrit les jobs, lance le moteur en arrière-plan, puis la fenêtre de progression.
-- on_done(jobs, model) remplace la création des pistes Voix/Fond (script d'import).
-- on_fail(etat, message) : appele en cas d'erreur ou d'annulation (chaine Shift+Ctrl+G, 16/11).
-- in_chain (15/12) : lancee par la chaine Shift+Ctrl+G -> son bouton Stop annule la separation.
local function start(jobs, model, run, outdir, stamp, on_done, on_fail, in_chain)
  local ctx = { jobs = jobs, model = model, on_done = on_done, on_fail = on_fail, in_chain = in_chain,
    jobsfile = outdir .. SEP .. "_jobs_" .. stamp .. ".json",
    status = outdir .. SEP .. "_statut_" .. stamp .. ".json",
    cancel = outdir .. SEP .. "_annuler_" .. stamp .. ".flag" }
  local f = assert(io.open(ctx.jobsfile, "w")); f:write(jobs_json(jobs)); f:close()
  local ff = autosync_ffmpeg()
  run_async(run .. " --jobs " .. q(ctx.jobsfile) .. " --status " .. q(ctx.status) ..
    " --cancel " .. q(ctx.cancel) .. " --model " .. model .. (ff and (" --ffmpeg " .. q(ff)) or ""))
  progress_ui(ctx)
end

local function main()
  if reaper.CountSelectedMediaItems(0) == 0 then return msg("Sélectionne d'abord un ou plusieurs items audio.") end
  local model = choose_model(); if not model then return end

  local run, tried, r, frozen = find_engine()
  if not run then
    if not frozen and r and not r:find("torch") then return offer_install({ py = tried, miss = r:sub(9) }) end
    return msg("Le moteur de séparation ne peut pas démarrer :\n" .. tried .. "\n\n" ..
      (r and ("Modules manquants : " .. r:sub(9)) or "Introuvable ou ne répond pas.") ..
      (frozen and "\n\nRéinstalle Samahita." or
        "\n\nRéinstalle Samahita, ou corrige \"python_cmd\" dans sync_pipeline_settings.json (dossier AutoSync de REAPER)."))
  end

  local outdir = reaper.GetProjectPathEx(0, "") .. SEP .. "Separation"
  reaper.RecursiveCreateDirectory(outdir, 0)
  local stamp = os.date("%Y%m%d-%H%M%S")
  local jobs, skipped = collect_jobs(outdir, model, stamp)
  if #skipped > 0 then
    if msg("Items ignorés :\n" .. table.concat(skipped, "\n") .. (#jobs > 0 and "\n\nContinuer avec les autres ?" or ""), #jobs > 0 and 1 or 0) ~= 1 or #jobs == 0 then return end
  end

  start(jobs, model, run, outdir, stamp)
end

-- Chargé par le script d'import (SAMAHITA_SEP_LIB = true) : renvoie les fonctions sans rien lancer.
if rawget(_G, "SAMAHITA_SEP_LIB") then
  return { ENGINE = ENGINE, find_engine = find_engine, job_from_item = job_from_item,
           add_item = add_item, find_item = find_item, start = start }
end

main()
