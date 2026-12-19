-- ============================================================
-- AutoSync - Full chain  (Shift+Ctrl+G)
-- 16/11/2026 : une fenetre de depart, puis toute la chaine comme reaper-mcp :
--   import -> synchro -> mix -> de-ess -> sous-titres -> rapport (arret avant l'export).
-- Les fichiers sont dans le dossier de la session REAPER (ou ses sous-dossiers),
-- avec les memes regles que l'import (Shift+Ctrl+I).
--
-- Regles de synchro (16/11) :
--   Humain      : Fluctuating, puis Chaotic si pas assez de blocs cales.
--   IA Dubbing  : premier son anglais cale sur le premier son du Dub, puis comme Humain.
--   IA TTS      : phrase technique du debut retiree s'il y en a une, puis Chaotic directement.
--
-- Etat (16/11) : A = fenetre + inventaire ; B = import + synchro (avec repli Chaotic) ;
-- C = mix + de-ess (Shift+Ctrl+M) puis sous-titres (Shift+Ctrl+T, caracteres du format), rapport QA.
-- D (16/11) : IA TTS = Chaotic, phrase technique du debut retiree si trouvee (autosync_dub_intro.lua), Chaotic a nouveau.
-- Les actions sont lancees comme des actions REAPER ordinaires : la chaine depose une
-- demande dans l'ExtState "AutoSync_chain" (import_request / sync_request) et attend le
-- compte rendu (import_report / sync_report). Seules, ces actions ne changent pas.
-- ============================================================
local r = reaper
local TITLE = "Samahita - Full chain"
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
local SEP = PLAT.SEP
local SCRIPT_DIR = ({ r.get_action_context() })[2]:match("^(.*[\\/])") or ""

if not r.ImGui_GetBuiltinPath then
  r.MB("This window needs ReaImGui 0.9 or newer (installed with Samahita).", TITLE, 0)
  return
end
package.path = r.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local ImGui = require "imgui" "0.9"

-- ── projet ───────────────────────────────────────────────────
local _, PROJ_FILE = r.EnumProjects(-1, "")
if not PROJ_FILE or PROJ_FILE == "" then
  r.MB("Save the REAPER session first, in the folder that holds the files\n" ..
       "(English video, Dialogue, Music, FX, Dub...).", TITLE, 0)
  return
end
local FOLDER = PROJ_FILE:match("^(.*)[/\\][^/\\]+$") or ""

-- Import charge en bibliotheque : memes regles de reconnaissance des fichiers.
AUTOSYNC_IMPORT_AS_LIBRARY = true
local ok_imp, IMP = pcall(dofile, SCRIPT_DIR .. "Import Audio Reaper.lua")
AUTOSYNC_IMPORT_AS_LIBRARY = nil
if not ok_imp or type(IMP) ~= "table" then
  r.MB("Could not load \"Import Audio Reaper.lua\":\n" .. tostring(IMP), TITLE, 0)
  return
end

-- ── taille de la video (en-tete MP4/MOV, sans ffmpeg ; repris de reaper-mcp video_format.py) ──
local function mp4_size(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local len = f:seek("end")
  local CONT = { moov = true, trak = true, mdia = true, edts = true }
  local function walk(a, b, depth)
    local pos = a
    while pos + 8 <= b do
      f:seek("set", pos)
      local head = f:read(8)
      if not head or #head < 8 then return nil end
      local size, kind = string.unpack(">I4c4", head)
      local hdr = 8
      if size == 1 then
        local ext = f:read(8); if not ext or #ext < 8 then return nil end
        size = string.unpack(">I8", ext); hdr = 16
      elseif size == 0 then size = b - pos end
      if size < hdr then return nil end
      if kind == "tkhd" then
        f:seek("set", pos + hdr)
        local body = f:read(size - hdr)
        if body and #body >= 84 then
          local n = #body
          local m0 = string.unpack(">i4", body, n - 43)          -- matrice : rotation de 90 degres ?
          local m4 = string.unpack(">i4", body, n - 27)
          local w = string.unpack(">I4", body, n - 7) / 65536
          local h = string.unpack(">I4", body, n - 3) / 65536
          if w > 0 and h > 0 then
            if m0 == 0 and m4 == 0 then return math.floor(h), math.floor(w) end
            return math.floor(w), math.floor(h)
          end
        end
      elseif CONT[kind] and depth < 8 then
        local w, h = walk(pos + hdr, pos + size, depth + 1)
        if w then return w, h end
      end
      pos = pos + size
    end
    return nil
  end
  local ok, w, h = pcall(walk, 0, len, 0)
  f:close()
  if ok then return w, h end
  return nil
end

-- ── reglages memorises ───────────────────────────────────────
local function last_language()
  local f = io.open(r.GetResourcePath() .. SEP .. "AutoSync" .. SEP .. "sync_pipeline_settings.json", "r")
  if f then
    local c = f:read("*a"); f:close()
    local v = c:match('"language"%s*:%s*"([^"]*)"')
    if v and v ~= "" then return v end
  end
  return "fr"
end

local FORMATS = { "MoM", "Reels", "YouTube" }
local CHARS = { MoM = 29, Reels = 23, YouTube = 36 }
local function idx_of(list, v) for i, x in ipairs(list) do if x == v then return i end end return 1 end

-- ── inventaire (lecture seule) ───────────────────────────────
local function track_has_audio(name)
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, n = r.GetTrackName(tr)
    if n == name and r.CountTrackMediaItems(tr) > 0 then return true end
  end
  return false
end

local function inventory()
  local buckets, unknown, eleven, silent, voices, own = IMP.collect_files(FOLDER)
  local ref_len, ref_src = IMP.reference_length(FOLDER, buckets)
  local inv = { buckets = buckets, unknown = unknown, eleven = eleven, silent = silent, voices = voices,
                own = own, ref_len = ref_len, ref_src = ref_src, in_project = {} }
  for key, name in pairs(IMP.TRACK_NAMES) do inv.in_project[key] = track_has_audio(name) end
  inv.sessions = IMP.list_rpp_files_recursive(FOLDER, PROJ_FILE)
  -- Dub audio : fichiers "dub" dans la plage 95-120 % de la reference (meme regle que l'import)
  inv.dub_ok, inv.dub_out = {}, {}
  for _, f in ipairs(buckets.dub) do
    local l = IMP.media_file_length(IMP.join_path(FOLDER, f))
    if ref_len and l and IMP.within_tolerance(l, ref_len) then inv.dub_ok[#inv.dub_ok + 1] = f
    else inv.dub_out[#inv.dub_out + 1] = f end
  end
  -- video anglaise (27/11) : parmi les videos avec son (les "All titles" sont ignorees) :
  -- une seule -> elle ; sinon "OCD" / "VP" dans le nom, SEULEMENT si ca les distingue (pas quand toutes
  -- le portent, ex. "... Vp-24857 - All Video") ; sinon "ref" ; sinon pas evident -> question au Start.
  local function nm(f) return IMP.basename(f):lower():gsub("[%s_%-%.]+", " ") end
  local sound = {}
  for _, f in ipairs(buckets.video) do if not nm(f):find("%f[%a]all ?titles?%f[%A]") then sound[#sound + 1] = f end end
  inv.sound = sound
  local named, ref = {}, nil
  for _, f in ipairs(sound) do
    local b = IMP.basename(f):lower()
    if b:find("%f[%a]ocd") or b:find("%f[%a]vp%f[%A]") then named[#named + 1] = f end
    if not ref and b:find("%f[%a]ref") then ref = f end
  end
  local en
  if #sound == 1 then en = sound[1]
  elseif #named >= 1 and #named < #sound then en = named[1]
  elseif ref then en = ref end
  inv.en_video, inv.ref_video = en, ref
  inv.en_named = en ~= nil                        -- video anglaise evidente
  local vid = en or sound[1]
  inv.video = vid
  -- toutes les videos du dossier (avec son ou "All video" / "Plan"), pour les questions du Start (26-27/11)
  inv.all_videos = {}
  for _, f in ipairs(sound) do inv.all_videos[#inv.all_videos + 1] = f end
  for _, f in ipairs(silent or {}) do inv.all_videos[#inv.all_videos + 1] = f end
  table.sort(inv.all_videos, function(x, y) return x:lower() < y:lower() end)
  -- No stems : la video anglaise evidente, sinon le seul MP4 du dossier ; sinon on demande
  if en then inv.nostems_video = en
  elseif #sound == 0 and #inv.all_videos == 1 then inv.nostems_video = inv.all_videos[1] end
  -- plan video : remplace la video anglaise a la toute fin de la chaine (18/11)
  local plans = {}
  for _, f in ipairs(silent or {}) do plans[#plans + 1] = f end
  table.sort(plans, function(x, y)
    local ax, ay = nm(x):find("%f[%a]all ?videos?%f[%A]") ~= nil, nm(y):find("%f[%a]all ?videos?%f[%A]") ~= nil
    if ax ~= ay then return ax end
    return x:lower() < y:lower()
  end)
  inv.plan = plans[1]
  if vid then inv.vw, inv.vh = mp4_size(IMP.join_path(FOLDER, vid)) end
  return inv
end

-- Format devine : 9:16 -> Reels ; 16:9 -> MoM si "mom" dans le chemin, sinon YouTube.
local function guess_format(inv)
  local w, h = inv.vw, inv.vh
  if w and h then
    if h >= 1.2 * w then return "Reels", string.format("video %dx%d (vertical)", w, h) end
    if w >= 1.2 * h then
      if PROJ_FILE:lower():find("mom", 1, true) then return "MoM", string.format("video %dx%d + \"MoM\" in the path", w, h) end
      return "YouTube", string.format("video %dx%d (horizontal)", w, h)
    end
  end
  return "MoM", "video size unknown"
end

-- ── etat de la fenetre ───────────────────────────────────────
local INV = inventory()
local fmt_guess, fmt_why = guess_format(INV)
local S = {
  format = idx_of(FORMATS, fmt_guess),
  dub = (#INV.sessions > 0) and 1 or 2,          -- 1 = session REAPER, 2 = fichier audio, 3 = fichiers audio (moment dans le nom), 4 = manuel, 5 = session + fichiers audio, 6 = session + manuel (28/11)
  stems = (#INV.buckets.dialogue > 0 or INV.in_project.dialogue) and 1 or 2,   -- 1 = Stems, 2 = No stems
  voice = 1,                                      -- 1 = humain, 2 = IA
  ai_kind = 1,                                    -- 1 = Dubbing, 2 = TTS
  language = last_language(),
  tech = false,                                   -- IA TTS : phrase technique au debut du Dub (Yes / No, No par defaut ; toutes langues)
  r8 = true,                                      -- R8 (recalage fin) toujours entre la synchro et le mix (18/11)
  title = "",                                     -- titre de la video (optionnel) : piste Titles + item au debut (21/11)
  supers = true,                                  -- Titles detection : supers de la video anglaise -> piste Titles (22/11)
  sup_range = 3,                                  -- plage lue (23/11) : 1 No, 2 30 s, 3 2 min (defaut), 4 All video
  clean_lvl = 0,                                  -- anglais nettoye avant les coupes seulement : 0 No, 1 Yes, 2 Strong (23-24/11)
  keep_en = true,                                 -- voix anglaise gardee sous le doublage ; non = piste Dialogue mutee a la fin (21/11)
  msg = "",
}
-- derniers choix, tous projets (21/11) : un nouveau projet repart de la derniere fenetre validee ;
-- ce qui est detecte dans les fichiers reste prioritaire (session REAPER / stems, format si la video est lue).
do
  local v = r.GetExtState("AutoSync_chain_last", "choices")
  local f, d, vo, ai, lang, stm = v:match("^(%d+)|(%d+)|(%d+)|(%d+)|([^|]*)|?(%d*)$")
  if f then
    if fmt_why == "video size unknown" and FORMATS[tonumber(f)] then
      S.format = tonumber(f); fmt_why = "last choice (video size unknown)"
    end
    S.voice, S.ai_kind = tonumber(vo) or S.voice, tonumber(ai) or S.ai_kind
    if lang ~= "" then S.language = lang end
  end
  local tv = r.GetExtState("AutoSync_chain_last", "tech"); if tv ~= "" then S.tech = (tv == "1") end
  local kv = r.GetExtState("AutoSync_chain_last", "keep_en"); if kv ~= "" then S.keep_en = (kv == "1") end
  local cv = tonumber(r.GetExtState("AutoSync_chain_last", "clean_en")); if cv and cv >= 0 and cv <= 2 then S.clean_lvl = cv end
  local sv2 = tonumber(r.GetExtState("AutoSync_chain_last", "sup_range")); if sv2 then S.sup_range = sv2 end
end
-- choix deja faits pour ce projet (relance de la fenetre) : passent avant les derniers choix
do
  local ok, v = r.GetProjExtState(0, "AutoSync_chain", "choices")
  if ok == 1 and v ~= "" then
    local f, d, vo, ai, lang, stm = v:match("^(%d+)|(%d+)|(%d+)|(%d+)|([^|]*)|?(%d*)$")
    if f then
      S.format, S.dub, S.voice, S.ai_kind = tonumber(f), tonumber(d), tonumber(vo), tonumber(ai)
      if lang ~= "" then S.language = lang end
      if stm ~= "" then S.stems = tonumber(stm) end
      fmt_why = "choice saved for this project"
    end
  end
  local okp, tv = r.GetProjExtState(0, "AutoSync_chain", "tech")
  if okp == 1 and tv ~= "" then S.tech = (tv == "1") end
  local oks, sv = r.GetProjExtState(0, "AutoSync_chain", "sup_range")
  if oks == 1 and tonumber(sv) then S.sup_range = tonumber(sv) end
  local okt, tt = r.GetProjExtState(0, "AutoSync_chain", "title")
  if okt == 1 then S.title = tt end
  local okk, kv = r.GetProjExtState(0, "AutoSync_chain", "keep_en")
  if okk == 1 and kv ~= "" then S.keep_en = (kv == "1") end
  local okc, cv = r.GetProjExtState(0, "AutoSync_chain", "clean_en")
  cv = tonumber(cv); if okc == 1 and cv and cv >= 0 and cv <= 2 then S.clean_lvl = cv end
  -- R8 toujours dans la chaine (18/11 : plus de case dans la fenetre de depart)
end

local ctx = ImGui.CreateContext(TITLE)
local GREEN, ORANGE, GREY = 0x7FD27FFF, 0xE0B050FF, 0x9A9A9AFF
local YELLOW = 0xF2C14EFF   -- titres des parties de la fenetre (21/11)
local RED = 0xF06A5AFF      -- problemes possibles dans "Files found" (21/11)

local function line(color, text) ImGui.TextColored(ctx, color, text) end

local function show_files(label, list, key, required)
  if INV.in_project[key] then line(GREEN, label .. " : already in the project"); return end
  if #list == 0 then
    line(required and RED or GREY, label .. " : none")
  elseif #list == 1 then
    line(GREEN, label .. " : " .. list[1])
  else
    line(RED, label .. " : " .. #list .. " files (you will pick one)")
    for _, f in ipairs(list) do line(RED, "     " .. f) end
  end
end

-- Ce qui peut poser probleme (choix a faire, fichier manquant, a placer a la main) est en rouge (21/11).
local function inventory_view()
  local b = INV.buckets
  local unclear = not INV.in_project.video and #INV.all_videos > 0 and not S.video_rel and
                  ((S.stems == 2 and INV.nostems_video == nil) or (S.stems ~= 2 and not INV.en_named and #INV.sound >= 2))
  if INV.in_project.video then line(GREEN, "Video : already in the project")
  elseif S.video_rel then
    line(GREEN, "Video : " .. S.video_rel .. " (chosen: English sound)")
    if S.videos_chosen then
      line(GREEN, "Editing video : " .. (S.plan_rel and (S.plan_rel .. " (chosen, replaces the English video at the end)")
                                                     or "none (the English video stays)"))
    end
  elseif S.stems == 2 and INV.nostems_video then
    line(GREEN, "Video : " .. INV.nostems_video .. " (English video, No stems)")
  elseif unclear then
    line(RED, "Video : " .. #INV.all_videos .. " video(s), not obvious which has the English sound (you will pick it)")
    for _, f in ipairs(INV.all_videos) do line(RED, "     " .. f) end
  elseif INV.video then
    line(GREEN, "Video : " .. INV.video .. (INV.vw and string.format("  (%dx%d)", INV.vw, INV.vh) or ""))
  elseif INV.plan then line(GREEN, "Video : " .. INV.plan .. " (editing video: no English \"OCD\" / \"VP\" video)")
  else line(RED, "Video : none") end
  if S.videos_chosen then
    -- deja affiche avec la video choisie (27/11)
  elseif INV.plan and (INV.video or INV.in_project.video) then
    line(GREEN, "Editing video : " .. INV.plan .. " (replaces the English video at the end)")
  end
  if S.stems == 2 and not INV.in_project.dialogue then
    if INV.video then line(GREEN, "Dialogue + Music : from the video (voice / background separation)")
    else line(RED, "No English video to split: choose Stems (Dialogue / Music files), the editing video is silent") end
  elseif not INV.in_project.dialogue and #b.dialogue == 0 then
    line(RED, "Dialogue : no stem -> the chain will stop and ask whether to split the video")
  else show_files("Dialogue (English)", b.dialogue, "dialogue", true) end
  if S.stems == 1 then
    show_files("Music", b.music, "music", false)
    show_files("FX", b.fx, "fx", false)
  end
  -- Dub
  if INV.in_project.dub then line(GREEN, "Dub : already in the project")
  elseif S.dub == 1 or S.dub == 5 or S.dub == 6 then
    if #INV.sessions == 0 then line(RED, "Dub : no other REAPER session in the folder")
    elseif #INV.sessions == 1 then line(GREEN, "Dub : session " .. INV.sessions[1].rel)
    else
      line(RED, "Dub : " .. #INV.sessions .. " sessions (you will pick one)")
      for _, s in ipairs(INV.sessions) do line(RED, "     " .. s.rel) end
    end
  end
  if INV.in_project.dub then
  elseif S.dub == 6 then
    line(ORANGE, "     then the chain pauses: add the other voice(s) on the Dub track, then Continue (each added block -> -20 LUFS)")
  elseif S.dub == 4 then
    line(ORANGE, "Dub : manual -> the other tracks are imported, then the chain pauses: place the Dub, then Continue")
  end
  if INV.in_project.dub then
  elseif S.dub == 3 or S.dub == 5 then
    -- fichiers Dub places au moment ecrit dans leur nom ("2m10", "01-23"...)
    local c, seen, untimed = {}, {}, 0
    for _, list in ipairs({ INV.buckets.dub, INV.eleven, INV.unknown, INV.voices }) do
      for _, f in ipairs(list) do if not seen[f] then seen[f] = true; c[#c + 1] = f end end
    end
    table.sort(c, function(x, y) return x:lower() < y:lower() end)
    if #c == 0 then line(RED, S.dub == 5 and "Audio files : none (only the session will be imported)" or "Dub : no audio file for the Dub")
    else
      for _, f in ipairs(c) do if not IMP.time_in_name(IMP.basename(f)) then untimed = untimed + 1 end end
      if untimed == 0 then line(GREEN, (S.dub == 5 and "Audio files : " or "Dub : ") .. #c .. " file(s), each placed at the time in its name, normalized on its own, then moved to Dub (no overlap)")
      else line(RED, "Dub : " .. untimed .. " file(s) without a time in the name -> you place them on Dub, then Shift+Ctrl+G again") end
      for _, f in ipairs(c) do
        local t = IMP.time_in_name(IMP.basename(f))
        if t then ImGui.Text(ctx, string.format("     %s   -> %d:%02d", f, math.floor(t / 60), math.floor(t % 60)))
        else line(RED, "     " .. f .. "   -> no time") end
      end
    end
  elseif S.dub == 2 then
    if #INV.dub_ok == 1 then line(GREEN, "Dub : " .. INV.dub_ok[1])
    elseif #INV.dub_ok > 1 then
      line(RED, "Dub : " .. #INV.dub_ok .. " files (you will pick one)")
      for _, f in ipairs(INV.dub_ok) do line(RED, "     " .. f) end
    elseif #INV.eleven + #INV.unknown > 0 then
      line(RED, "Dub : no \"dub\" file ; " .. (#INV.eleven + #INV.unknown) .. " other audio file(s) will be offered")
    else line(RED, "Dub : none") end
    for _, f in ipairs(INV.dub_out) do line(GREY, "     ignored (duration out of 95-120 %) : " .. f) end
  end
  if #INV.voices > 0 and S.dub ~= 3 and S.dub ~= 5 then line(RED, #INV.voices .. " second voice / intervention file(s) : placed by hand") end
  if #INV.silent > 0 then line(GREY, #INV.silent .. " silent editing video(s) ignored") end
  if #INV.own > 0 then line(GREY, #INV.own .. " render(s) of this project ignored") end
end

local function save_choices()
  r.SetProjExtState(0, "AutoSync_chain", "r8", S.r8 and "1" or "0")
  r.SetProjExtState(0, "AutoSync_chain", "tech", S.tech and "1" or "0")
  r.SetProjExtState(0, "AutoSync_chain", "keep_en", S.keep_en and "1" or "0")
  r.SetProjExtState(0, "AutoSync_chain", "clean_en", tostring(S.clean_lvl))
  r.SetProjExtState(0, "AutoSync_chain", "title", S.title or "")
  r.SetProjExtState(0, "AutoSync_chain", "sup_range", tostring(S.sup_range))
  r.SetExtState("AutoSync_chain_last", "sup_range", tostring(S.sup_range), true)
  local choices = string.format("%d|%d|%d|%d|%s|%d", S.format, S.dub, S.voice, S.ai_kind, S.language, S.stems)
  r.SetProjExtState(0, "AutoSync_chain", "choices", choices)
  -- aussi pour les projets suivants
  r.SetExtState("AutoSync_chain_last", "choices", choices, true)
  r.SetExtState("AutoSync_chain_last", "tech", S.tech and "1" or "0", true)
  r.SetExtState("AutoSync_chain_last", "keep_en", S.keep_en and "1" or "0", true)
  r.SetExtState("AutoSync_chain_last", "clean_en", tostring(S.clean_lvl), true)
end


-- ══ ENCHAINEMENT (etape B : import + synchro) ══════════════════
-- Identifiant d'action d'un script du MEME dossier, retrouve d'apres son chemin : marche quel que soit
-- l'emplacement (Scripts/AutoSync de l'installateur, ou dossier de ReaPack). Le script est inscrit dans
-- REAPER s'il ne l'est pas encore (meme identifiant s'il l'est deja). Repli : identifiant historique.
local function script_action(file, fallback)
  local path = SCRIPT_DIR .. file
  if r.AddRemoveReaScript and r.file_exists(path) then
    local cmd = r.AddRemoveReaScript(true, 0, path, true)
    local name = cmd and cmd ~= 0 and r.ReverseNamedCommandLookup(cmd)
    if name and name ~= "" then return "_" .. name end
  end
  return fallback
end
local ID_IMPORT = script_action("Import Audio Reaper.lua",   "_RS0ca6c997c8576789849c918df0e99f8d412afbc5")
local ID_SYNC   = script_action("auto_sync_pipeline_V2.lua", "_RS15e500630428c63f58d593a574ff33146fac528b")
local ID_MIX    = script_action("autosync_mix_V4.lua",       "_RSbb064c334c9b4b032add24f5f75590463b015e5a")  -- Shift+Ctrl+M
local ID_R8     = script_action("autosync_r8.lua",           "_RS64d5fc268ef2730a2a9bab29ee12631c73224e70")  -- Ctrl+Shift+B
local ID_SUBS   = script_action("autosync_srt_V4.lua",       "_RSa31396cc79808fc0bacc89eb3bd15cd1b0cdd007")  -- Shift+Ctrl+T
local ID_SUPERS = script_action("autosync_supers.lua",       "_RS66b46b132a81b15fe797c4a345a8e7dcea630cfa")  -- Titles detection
local SUP_MAX_S = { 0, 30, 120, 0 }               -- Titles detection : secondes lues (0 = toute la video) ; 1 = non (23/11)
local FALLBACK_BELOW = 0.85         -- Fluctuating : moins de 85 % de blocs cales -> Chaotic (reaper-mcp)
local SYNC_TIMEOUT_S = 4 * 3600          -- 15/12 : 4 h (avant 60 min, trop court pour les longues videos) ; le bouton Stop arrete avant si besoin
local RUN = nil                     -- { steps = {...}, ... } pendant l'enchainement

local function step(name)
  local st = { name = name, state = "waiting", detail = "" }
  RUN.steps[#RUN.steps + 1] = st
  return st
end
local function set(st, state, detail)
  st.state = state; st.detail = detail or st.detail
  r.DeleteExtState("AutoSync_chain", "progress", false)     -- 05/12 : avancement detaille, remis a zero a chaque etape
end

local function count_items(name)
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, n = r.GetTrackName(tr)
    if n == name then return r.CountTrackMediaItems(tr) end
  end
  return 0
end

local function project_ok()
  local _, f = r.EnumProjects(-1, "")
  return f == PROJ_FILE
end

local function chain_dir()
  local d = FOLDER .. SEP .. "AutoSync" .. SEP .. "chain"
  r.RecursiveCreateDirectory(d, 0)
  return d
end
local STEM = (PROJ_FILE:match("([^/\\]+)$") or "project"):gsub("%.[Rr][Pp][Pp]$", "")

local function run_action(id)
  local cmd = r.NamedCommandLookup(id)
  if not cmd or cmd == 0 then return false end
  r.Main_OnCommand(cmd, 0)
  return true
end

-- Attend un compte rendu "id|..." dans l'ExtState ; then_fn(champs) quand il arrive.
local function wait_report(key, id, timeout, then_fn, on_timeout)
  local t0 = r.time_precise()
  local function poll()
    if not RUN or RUN.stopped then return end
    local v = r.GetExtState("AutoSync_chain", key)
    if v ~= "" and v:sub(1, #id + 1) == id .. "|" then
      r.DeleteExtState("AutoSync_chain", key, false)
      local f = {}
      for x in (v .. "|"):gmatch("([^|]*)|") do f[#f + 1] = x end
      return then_fn(f)
    end
    if r.time_precise() - t0 > timeout then return on_timeout() end
    r.defer(poll)
  end
  r.defer(poll)
end

-- Texte de la progression (bouton "Copy text" et AutoSync/chain/chain_log.txt).
local function run_text()
  local t = { os.date("%Y-%m-%d %H:%M") .. "  " .. PROJ_FILE }
  for _, st in ipairs(RUN.steps) do
    t[#t + 1] = string.format("%s: %s", st.name, st.state)
    if st.detail ~= "" then t[#t + 1] = "    " .. st.detail:gsub("\t", "\n    ") end
  end
  if RUN.finished then t[#t + 1] = RUN.text end
  return table.concat(t, "\n")
end

local function finish(ok, text)
  RUN.finished, RUN.ok, RUN.text = true, ok, text
  -- chaine reussie : la fenetre se ferme seule apres 5 s (21/11) ; erreur : elle reste ouverte
  if ok then RUN.close_at = r.time_precise() + 5 end
  local f = io.open(FOLDER .. SEP .. "AutoSync" .. SEP .. "chain_log.txt", "ab")
  if f then f:write(run_text() .. "\n\n"); f:close() end
end

-- ── synchro ──
local function sync_once(st, mode, then_fn)
  local id = tostring(math.floor(r.time_precise() * 1000))
  set(st, "running", mode .. " running (transcription + AI matching, several minutes)...")
  r.DeleteExtState("AutoSync_chain", "sync_report", false)
  r.SetExtState("AutoSync_chain", "sync_request",
    table.concat({ id, mode, S.language, (S.voice == 2) and "1" or "0", tostring(S.clean_lvl),
      (S.voice == 2) and (S.ai_kind == 2 and "tts" or "dubbing") or "" }, "|"), false)
  if not run_action(ID_SYNC) then
    r.DeleteExtState("AutoSync_chain", "sync_request", false)
    set(st, "error", "Samahita action not registered (auto_sync_pipeline_V2.lua)")
    return finish(false, "Sync could not start.")
  end
  wait_report("sync_report", id, SYNC_TIMEOUT_S, function(f)
    if f[2] ~= "ok" then
      set(st, "error", mode .. ": " .. (f[4] or "?"))
      return finish(false, "Sync failed: see the Samahita log in the project's AutoSync folder.")
    end
    then_fn(tonumber(f[3]))
  end, function()
    set(st, "error", mode .. ": no answer after " .. math.floor(SYNC_TIMEOUT_S / 60) .. " min")
    finish(false, "Sync timed out.")
  end)
end

local function pct(x) return x and string.format("%.0f %%", x * 100) or "?" end

-- Lance une action en mode chaine : demande "id|payload" dans req_key, compte rendu dans rep_key.
local function chain_action(st, action_id, script, req_key, rep_key, payload, timeout, running, then_fn)
  if not project_ok() then set(st, "error", "another project tab is active"); return finish(false, "Stopped.") end
  local id = tostring(math.floor(r.time_precise() * 1000))
  set(st, "running", running)
  r.DeleteExtState("AutoSync_chain", rep_key, false)
  r.SetExtState("AutoSync_chain", req_key, id .. (payload ~= "" and ("|" .. payload) or ""), false)
  if not run_action(action_id) then
    r.DeleteExtState("AutoSync_chain", req_key, false)
    set(st, "error", "action not registered (" .. script .. ")")
    return finish(false, st.name .. " could not start.")
  end
  wait_report(rep_key, id, timeout, function(f)
    local text = table.concat(f, "|", 3):gsub("|+$", "")
    if f[2] ~= "ok" then
      set(st, "error", text)
      return finish(false, st.name .. " failed: the project is kept as it is (Cmd+Z undoes the last step).")
    end
    if project_ok() then r.Main_SaveProject(0, false) end
    set(st, "done", text)
    then_fn(text)
  end, function()
    set(st, "error", "no answer after " .. math.floor(timeout / 60) .. " min")
    finish(false, st.name .. " timed out.")
  end)
end

-- Titles detection (22/11) : supers de la video anglaise -> piste Titles. Une erreur ici n'arrete pas la chaine.
-- Script inscrit dans REAPER au premier usage s'il ne l'est pas encore (AddRemoveReaScript).
local function run_supers(then_fn)
  if not S.supers or not RUN.st_supers then return then_fn() end
  local st = RUN.st_supers
  local cmd = r.NamedCommandLookup(ID_SUPERS)
  if (not cmd or cmd == 0) and r.AddRemoveReaScript then
    cmd = r.AddRemoveReaScript(true, 0, SCRIPT_DIR .. "autosync_supers.lua", true)
  end
  if not cmd or cmd == 0 then set(st, "error", "action not registered (autosync_supers.lua)"); return then_fn() end
  local id = tostring(math.floor(r.time_precise() * 1000))
  set(st, "running", "reading the English video (OCR), then translating the titles (about a minute)...")
  r.DeleteExtState("AutoSync_chain", "supers_report", false)
  r.SetExtState("AutoSync_chain", "supers_request", id .. "|" .. S.language .. "|" .. FORMATS[S.format] .. "|" .. SUP_MAX_S[S.sup_range], false)
  r.Main_OnCommand(cmd, 0)
  wait_report("supers_report", id, 1800, function(f)
    local text = table.concat(f, "|", 3):gsub("|+$", "")
    set(st, f[2] == "ok" and "done" or "error", text)
    if project_ok() then r.Main_SaveProject(0, false) end
    then_fn()
  end, function()
    set(st, "error", "no answer after 30 min")
    then_fn()
  end)
end

-- Apres la synchro : mix + de-ess, puis sous-titres, puis fin (arret avant l'export).
local function after_sync()
  local f = FORMATS[S.format]
  local function mix_and_subs()
  chain_action(RUN.st_mix, ID_MIX, "autosync_mix_V4.lua", "mix_request", "mix_report", "", 1800,
    "mix: compressors, Dialogue volume, de-ess, QA report (a few minutes)...", function()
    chain_action(RUN.st_subs, ID_SUBS, "autosync_srt_V4.lua", "subs_request", "subs_report",
      string.format("%d|%s", CHARS[f], S.language), 3600,
      string.format("%s, %d characters per line: export, transcription, placing (several minutes)...", f, CHARS[f]),
      function()
      -- Titles detection APRES les sous-titres (22/11 : les sous-titres passent avant)
      run_supers(function()
        -- toute fin (18/11) : la video anglaise "OCD-..." laisse la place au plan video s'il existe
        -- (deja fait par les sous-titres ; refait ici sans effet si c'est le cas)
        local vnote = ""
        local okl, L = pcall(dofile, SCRIPT_DIR .. "autosync_subtitles_lib.lua")
        if okl then
          local okv, m = pcall(L.video_to_plan, 0)
          if okv and m then vnote = " " .. m .. "." elseif not okv then vnote = " Video swap error: " .. tostring(m) .. "." end
        end
        -- (titre manuel "Titles (optional)" retire de la fenetre le 23/11 : la detection des titres le remplace)
        -- voix anglaise : gardee sous le doublage, ou piste Dialogue mutee (choix de la fenetre, 21/11)
        if not S.keep_en then
          local muted = false
          for i = 0, r.CountTracks(0) - 1 do
            local tr = r.GetTrack(0, i)
            local _, n = r.GetTrackName(tr)
            if n:lower() == "dialogue" then r.SetMediaTrackInfo_Value(tr, "B_MUTE", 1); muted = true end
          end
          vnote = vnote .. (muted and " English voice removed: Dialogue track muted." or " No \"Dialogue\" track to mute.")
        end
        if project_ok() then r.Main_SaveProject(0, false) end
        finish(true, "Chain done." .. vnote .. " Listen, check the \"QA:\" markers and AutoSync/rapport_qa.md, then export.")
      end)
      end)
  end)
  end
  if not S.r8 then return mix_and_subs() end
  chain_action(RUN.st_r8, ID_R8, "autosync_r8.lua", "r8_request", "r8_report", S.voice == 2 and "ai" or "human", 7200,   -- 15/12 : 2 h (avant 30 min)
    "R8: aligning the dub with the English (LLM), then cuts / moves / speed-ups...", mix_and_subs)
end

-- ── intro technique (IA TTS) ──
local DI = dofile(SCRIPT_DIR .. "autosync_dub_intro.lua")
local CYRILLIC = { ru = true, uk = true, be = true, bg = true, sr = true, mk = true, kk = true, ky = true, tg = true, mn = true }

local function find_tr(name)
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, n = r.GetTrackName(tr)
    if n == name then return tr end
  end
end

local function detect_intro()
  local okl, L = pcall(dofile, SCRIPT_DIR .. "autosync_subtitles_lib.lua")
  if not okl then return { found = false, reason = "autosync_subtitles_lib.lua: " .. tostring(L) } end
  local words = L.read_json(FOLDER .. SEP .. "AutoSync" .. SEP .. "transcript_words.json")
  if not words then return { found = false, reason = "AutoSync/transcript_words.json not readable" } end
  local names = { FOLDER:match("([^/\\]+)$"), STEM }
  local tr = find_tr(IMP.TRACK_NAMES.dub)
  local it = tr and r.GetTrackMediaItem(tr, 0)
  local tk = it and r.GetActiveTake(it)
  if tk then names[#names + 1] = (r.GetMediaSourceFileName(r.GetMediaItemTake_Source(tk), "") or ""):match("([^/\\]+)$") end
  return DI.detect(words, DI.titles_from(names), CYRILLIC[S.language] or false, nil, true)
end

-- Dub rogne juste avant le premier vrai mot (fichier source intact), puis place sur le premier mot anglais.
local function trim_dub(d)
  local tr = find_tr(IMP.TRACK_NAMES.dub)
  if not tr then return nil, "no Dub track" end
  local n = r.CountTrackMediaItems(tr)
  if n ~= 1 then return nil, n .. " items on the Dub track (1 expected)" end
  local it = r.GetTrackMediaItem(tr, 0)
  local tk = r.GetActiveTake(it)
  if not tk then return nil, "Dub item without take" end
  local pos, len = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemInfo_Value(it, "D_LENGTH")
  local offs, rate = r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"), r.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE")
  local t, err = DI.plan_trim({ position = pos, length = len, start_offset = offs, playrate = rate }, d)
  if not t then return nil, err end
  local delta = t.start - pos
  r.Undo_BeginBlock()
  r.SetMediaItemTakeInfo_Value(tk, "D_STARTOFFS", offs + delta * rate)
  r.SetMediaItemInfo_Value(it, "D_LENGTH", len - delta)
  r.SetMediaItemInfo_Value(it, "D_POSITION", t.position)
  r.Undo_EndBlock("Samahita: technical intro removed from the Dub", -1)
  r.UpdateArrange()
  t.offs = offs
  return t
end

local function run_sync(st)
  if not project_ok() then set(st, "error", "another project tab is active"); return finish(false, "Stopped.") end
  if S.voice == 2 and S.ai_kind == 2 and not S.tech then
    -- IA TTS sans phrase technique (No) : Chaotic seulement
    return sync_once(st, "Chaotic", function(r1)
      r.Main_SaveProject(0, false)
      set(st, "done", "Chaotic: " .. pct(r1) .. " of the Dub blocks matched")
      after_sync()
    end)
  end
  if S.voice == 2 and S.ai_kind == 2 then
    -- IA TTS, phrase technique (Yes) : Chaotic directement, puis phrase technique du debut retiree
    -- (detection sur la transcription de cette synchro, comme reaper-mcp), puis Chaotic a nouveau.
    return sync_once(st, "Chaotic", function(r1)
      local st_i = RUN.st_intro
      local d = detect_intro()
      if not d.found then
        r.Main_SaveProject(0, false)
        set(st_i, "done", "nothing removed: " .. (d.reason or "?") ..
          (d.intro and #d.intro > 0 and ("\tstart of the Dub: " .. table.concat(d.intro, " / ")) or ""))
        set(st, "done", "Chaotic: " .. pct(r1) .. " of the Dub blocks matched")
        return after_sync()
      end
      -- copie du resultat, projet recharge tel qu'avant la synchro, Dub rogne
      local copy = chain_dir() .. SEP .. STEM .. "__before_intro_cut.rpp"
      r.Main_SaveProjectEx(0, copy, 0)
      r.Main_openProject("noprompt:" .. PROJ_FILE)
      if not project_ok() then set(st, "error", "could not reload the project"); return finish(false, "Stopped.") end
      local t, err = trim_dub(d)
      if not t then
        r.Main_openProject("noprompt:" .. copy)          -- coupe impossible : on garde la 1re synchro
        r.Main_SaveProjectEx(0, PROJ_FILE, 0)
        r.Main_openProject("noprompt:" .. PROJ_FILE)
        set(st_i, "done", "found but not cut: " .. tostring(err) .. "\tintro: " .. table.concat(d.intro, " / "))
        set(st, "done", "Chaotic: " .. pct(r1) .. " of the Dub blocks matched")
        return after_sync()
      end
      r.Main_SaveProject(0, false)
      set(st_i, "done", string.format("removed %.1f s: %s\tDub now starts with: %s", d.cut_src_s - (t.offs or 0),
        table.concat(d.intro, " / "), d.first_text or "?"))
      set(st, "running", "intro removed: Chaotic again...")
      sync_once(st, "Chaotic", function(r2)
        r.Main_SaveProject(0, false)
        set(st, "done", string.format("Chaotic after the intro cut: %s matched (before the cut: %s)", pct(r2), pct(r1)))
        after_sync()
      end)
    end)
  end
  sync_once(st, "Fluctuating", function(r1)
    if r1 and r1 >= FALLBACK_BELOW then
      r.Main_SaveProject(0, false)
      set(st, "done", "Fluctuating: " .. pct(r1) .. " matched")
      return after_sync()
    end
    -- repli : copie du resultat Fluctuating, projet recharge tel qu'apres l'import, puis Chaotic
    local copy = chain_dir() .. SEP .. STEM .. "__fluctuating.rpp"
    r.Main_SaveProjectEx(0, copy, 0)
    r.Main_openProject("noprompt:" .. PROJ_FILE)
    if not project_ok() then set(st, "error", "could not reload the project"); return finish(false, "Stopped.") end
    set(st, "running", "Fluctuating " .. pct(r1) .. " < " .. pct(FALLBACK_BELOW) .. ": Chaotic...")
    sync_once(st, "Chaotic", function(r2)
      if r1 and (not r2 or r1 > r2) then
        -- Fluctuating meilleur : on reprend sa copie comme projet
        r.Main_openProject("noprompt:" .. copy)
        r.Main_SaveProjectEx(0, PROJ_FILE, 0)
        r.Main_openProject("noprompt:" .. PROJ_FILE)
        set(st, "done", string.format("kept Fluctuating %s (Chaotic %s)", pct(r1), pct(r2)))
      else
        r.Main_SaveProject(0, false)
        set(st, "done", string.format("kept Chaotic %s (Fluctuating %s)", pct(r2), pct(r1)))
      end
      after_sync()
    end)
  end)
end

-- ── Dub pose a la main (15/12) ──
-- RP + Manual / Manual : la chaine se met en pause apres l'import ; on pose le Dub manquant,
-- puis "Continue" : chaque bloc AJOUTE sur Dub est normalise a -20 LUFS, puis la chaine reprend.
-- Les blocs deja sur Dub a la pause (session REAPER, deja normalisee) sont reperes par leur GUID ;
-- si on ne peut pas les distinguer (bloc de session coupe, colle ou supprime, ou rien d'ajoute),
-- tous les blocs du Dub sont normalises un par un.
local function dub_items()
  local items = {}
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, n = r.GetTrackName(tr)
    if n == IMP.TRACK_NAMES.dub then
      for j = 0, r.CountTrackMediaItems(tr) - 1 do items[#items + 1] = r.GetTrackMediaItem(tr, j) end
    end
  end
  return items
end
local function item_guid(it) return select(2, r.GetSetMediaItemInfo_String(it, "GUID", "", false)) end
local function remember_dub_before()
  local g = {}
  for _, it in ipairs(dub_items()) do g[#g + 1] = item_guid(it) end
  r.SetProjExtState(0, "AutoSync_chain", "dub_before", table.concat(g, ","))
end
local function normalize_placed_dub()
  local items = dub_items()
  local _, before = r.GetProjExtState(0, "AutoSync_chain", "dub_before")
  r.SetProjExtState(0, "AutoSync_chain", "dub_before", "")
  r.SetProjExtState(0, "AutoSync_chain", "dub_pending", "")
  local known, nknown = {}, 0
  for g in (before or ""):gmatch("[^,]+") do known[g] = true; nknown = nknown + 1 end
  local new, found = {}, 0
  for _, it in ipairs(items) do
    if known[item_guid(it)] then found = found + 1 else new[#new + 1] = it end
  end
  local only_new = nknown > 0 and found == nknown and #new > 0
  local list = only_new and new or items
  r.Undo_BeginBlock2(0)
  local w = IMP.normalize_items_each(list, "Dub (placed by hand)")
  r.Undo_EndBlock2(0, "Samahita: Dub normalized", -1)
  if w then return " " .. w end
  return string.format(" Dub: %d block(s) normalized to %d LUFS one by one (%s).", #list, IMP.LUFS_TARGET or -20,
    only_new and (found .. " block(s) from the REAPER session left as they were")
    or nknown > 0 and "the blocks from the session could not be told apart: all blocks" or "all blocks")
end

-- ── import ──
local function start_chain()
  RUN = RUN or { steps = {}, finished = false }
  r.DeleteExtState("AutoSync_chain", "cancel", false)     -- 15/12 : drapeau du bouton Stop
  local st_imp = step("Import")
  local st_sync = step(S.voice == 2 and S.ai_kind == 2 and "Sync (Chaotic)" or "Sync")
  RUN.st_imp, RUN.st_sync = st_imp, st_sync
  if S.voice == 2 and S.ai_kind == 2 and S.tech then RUN.st_intro = step("Technical intro") end
  if S.r8 then RUN.st_r8 = step("Refine sync (R8)") end
  RUN.st_mix = step("Mix + de-ess")
  RUN.st_subs = step("Subtitles")
  S.supers = S.sup_range ~= 1
  if S.supers then RUN.st_supers = step("Titles detection") end
  if INV.in_project.dub and INV.in_project.dialogue then
    local note = ""
    -- Audio files places a la main (relance de Shift+Ctrl+G, 21/11) : la piste Dub est normalisee
    -- d'un bloc a -20 LUFS (comme a l'import), puis la chaine continue.
    -- (23/11) : aussi apres un arret volontaire (Dub manuel, session a plusieurs pistes) : drapeau dub_pending
    local _, pend = r.GetProjExtState(0, "AutoSync_chain", "dub_pending")
    if pend == "1" and S.dub ~= 1 and IMP and IMP.normalize_items_each then
      note = normalize_placed_dub()        -- 15/12 : les blocs ajoutes a la main, sinon tous, un par un
    elseif (S.dub == 3 or pend == "1") and IMP and IMP.normalize_items_as_one then
      -- Audio files sans moment (S.dub 3) ou session seule a plusieurs pistes : un gain commun, comme avant
      r.SetProjExtState(0, "AutoSync_chain", "dub_pending", "")
      r.SetProjExtState(0, "AutoSync_chain", "dub_before", "")
      local items = dub_items()
      r.Undo_BeginBlock2(0)
      local w = IMP.normalize_items_as_one(items, "Dub (placed by hand)")
      r.Undo_EndBlock2(0, "Samahita: Dub normalized", -1)
      note = w and (" " .. w) or string.format(" Dub (%d item(s)) normalized to %d LUFS.", #items, IMP.LUFS_TARGET or -20)
    end
    set(st_imp, "done", "Dialogue and Dub already in the project: import skipped." .. note)
    r.Main_SaveProject(0, false)                    -- etat d'avant synchro (rechargement apres la coupe de l'intro TTS)
    return run_sync(st_sync)
  end
  local id = tostring(math.floor(r.time_precise() * 1000))
  set(st_imp, "running", "importing...")
  r.DeleteExtState("AutoSync_chain", "import_report", false)
  r.SetExtState("AutoSync_chain", "import_request",
    id .. "|" .. (S.dub == 1 and "session" or S.dub == 5 and "session_files" or S.dub == 6 and "session_manual" or S.dub == 3 and "files" or S.dub == 4 and "manual" or "audio") .. "|" .. (S.stems == 1 and "stems" or "nostems")
       .. "|" .. (S.session_rel or "") .. "|" .. (S.video_rel or ""), false)   -- session (21/11) et video anglaise (26/11) choisies dans la fenetre
  if not run_action(ID_IMPORT) then
    r.DeleteExtState("AutoSync_chain", "import_request", false)
    set(st_imp, "error", "Import action not registered (Import Audio Reaper.lua)")
    return finish(false, "Import could not start.")
  end
  wait_report("import_report", id, 3600, function(f)
    local note = f[3] or ""
    if f[2] ~= "ok" then set(st_imp, "error", note); return finish(false, "Import failed.") end
    if not project_ok() then set(st_imp, "error", "another project tab is active"); return finish(false, "Stopped.") end
    local nd, nb = count_items(IMP.TRACK_NAMES.dialogue), count_items(IMP.TRACK_NAMES.dub)
    -- arret volontaire (23/11) : Dub manuel, fichiers sans moment, ou session a plusieurs pistes ;
    -- la relance de Shift+Ctrl+G voit les pistes remplies, normalise le Dub et continue
    local multi = (S.dub == 1 or S.dub == 5 or S.dub == 6) and note:find("imported from session", 1, true)
    local unplaced = (S.dub == 2 or S.dub == 3 or S.dub == 5) and note:find("Nothing placed on Dub", 1, true)
    -- (28/11) session + fichiers : la session peut etre deja sur Dub (nb > 0) et les fichiers non places
    if nd > 0 and (S.dub == 4 or S.dub == 6 or unplaced or multi or (S.dub == 3 and nb == 0)) then
      r.SetProjExtState(0, "AutoSync_chain", "dub_pending", "1")
      remember_dub_before()                -- 15/12 : blocs deja sur Dub (session), pour ne normaliser que les ajouts
      if project_ok() then r.Main_SaveProject(0, false) end
      set(st_imp, "done", note)
      if (S.dub == 4 or S.dub == 6) and not multi then
        -- 15/12 : pause au lieu d'un arret ; "Continue" dans cette fenetre reprend la chaine
        RUN.paused = { text = (S.dub == 4 and "Dub: manual." or "REAPER session imported on Dub (RP + Manual).") ..
          " Put the missing Dub audio on the Dub track, at the right places, then click Continue:" ..
          " each block you added is normalized to -20 LUFS, then the chain carries on." }
        set(st_sync, "waiting", "paused: place the Dub, then Continue")
        return
      end
      local why = S.dub == 4 and "Dub: manual."
               or S.dub == 6 and not multi and "REAPER session imported on Dub (RP + Manual): add the other voice(s) by hand."
               or unplaced and "Several Dub files without a time or an order number (Dub01, Dub02...) in their name."
               or S.dub == 3 and "Dub files without a time or an order number in their name."
               or "Several tracks were imported from the REAPER session (below the other tracks)."
      return finish(false, why .. " Put the Dub on the Dub track yourself (at the right times), then run Shift+Ctrl+G again: it will see the filled tracks, normalize the Dub to -20 LUFS" .. (S.dub ~= 1 and " block by block" or "") .. " and carry on.")
    end
    if nd == 0 or nb == 0 then
      set(st_imp, "error", (nd == 0 and "no Dialogue" or "no Dub") .. " after the import. " .. note)
      return finish(false, "Import incomplete: fix the files, then run Shift+Ctrl+G again.")
    end
    r.Main_SaveProject(0, false)                    -- etat d'apres l'import (repli Chaotic)
    set(st_imp, "done", string.format("Dialogue %d item(s), Dub %d item(s). %s", nd, nb, note))
    run_sync(st_sync)
  end, function()
    set(st_imp, "error", "no answer from the import")
    finish(false, "Import timed out.")
  end)
end

-- 15/12 : "Continue" apres la pause (Dub pose a la main) : normalisation, puis la synchro.
local function continue_after_pause()
  if not RUN or not RUN.paused or RUN.finished then return end
  if not project_ok() then RUN.paused.err = "Go back to the project tab of this chain first."; return end
  if #dub_items() == 0 then RUN.paused.err = "The Dub track is empty: put the Dub on it first."; return end
  RUN.paused = nil
  local note = normalize_placed_dub()
  RUN.st_imp.detail = RUN.st_imp.detail .. note
  r.Main_SaveProject(0, false)                      -- etat d'avant synchro (repli Chaotic, coupe de l'intro TTS)
  run_sync(RUN.st_sync)
end

-- "What will run" : 5 etapes simples (21/11) ; le detail reste dans la progression et le rapport.
-- Edit = synchro + R8 ; Finalisation = video de montage, voix anglaise, rapport QA, sauvegarde.
local function plan_text()
  if S.sup_range ~= 1 then return { "Import", "Edit", "Mix", "Subtitles", "Titles detection", "Finalisation" } end
  return { "Import", "Edit", "Mix", "Subtitles", "Finalisation" }
end

local function frame()
  ImGui.TextColored(ctx, YELLOW, "Folder :"); ImGui.SameLine(ctx); ImGui.Text(ctx, FOLDER)
  ImGui.Separator(ctx)

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Format")
  for i, f in ipairs(FORMATS) do
    ImGui.SameLine(ctx, i == 1 and 110 or 0, i == 1 and -1 or 14)
    if ImGui.RadioButton(ctx, f, S.format == i) then S.format = i end
  end
  line(GREY, "     " .. fmt_why)

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "English")
  ImGui.SameLine(ctx, 110)
  if ImGui.RadioButton(ctx, "Stems", S.stems == 1) then S.stems = 1 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "No stems (split the video)", S.stems == 2) then S.stems = 2 end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Dub")
  ImGui.SameLine(ctx, 110)
  if ImGui.RadioButton(ctx, "REAPER session", S.dub == 1) then S.dub = 1 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "RP + Audio Files with Timing (T00:00:00.000)", S.dub == 5) then S.dub = 5 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "RP + Manual", S.dub == 6) then S.dub = 6 end
  ImGui.Dummy(ctx, 1, 1); ImGui.SameLine(ctx, 110)
  if ImGui.RadioButton(ctx, "Audio file", S.dub == 2) then S.dub = 2 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "Audio files (timing in the name)", S.dub == 3) then S.dub = 3 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "Manual", S.dub == 4) then S.dub = 4 end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Voice")
  ImGui.SameLine(ctx, 110)
  if ImGui.RadioButton(ctx, "Human", S.voice == 1) then S.voice = 1 end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "AI", S.voice == 2) then S.voice = 2 end
  if S.voice == 2 then
    ImGui.SameLine(ctx, 0, 24)
    if ImGui.RadioButton(ctx, "Dubbing", S.ai_kind == 1) then S.ai_kind = 1 end
    ImGui.SameLine(ctx, 0, 14)
    if ImGui.RadioButton(ctx, "TTS", S.ai_kind == 2) then S.ai_kind = 2 end
  end
  if S.voice == 2 and S.ai_kind == 2 then
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.Text(ctx, "Tech. sentence")
    ImGui.SameLine(ctx, 110)
    if ImGui.RadioButton(ctx, "Yes##tech", S.tech) then S.tech = true end
    ImGui.SameLine(ctx, 0, 14)
    if ImGui.RadioButton(ctx, "No##tech", not S.tech) then S.tech = false end
    if S.tech then line(GREY, "     The technical sentence at the start of the Dub is removed after the first sync.") end
  end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "English voice")
  ImGui.SameLine(ctx, 110)
  if ImGui.RadioButton(ctx, "Kept under the dub", S.keep_en) then S.keep_en = true end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "Removed (Dialogue muted at the end)", not S.keep_en) then S.keep_en = false end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Dialogue clean for cuts only")
  ImGui.SameLine(ctx, 0, 14)
  for i, lab in ipairs({ "No", "Yes", "Strong" }) do
    if i > 1 then ImGui.SameLine(ctx, 0, 14) end
    if ImGui.RadioButton(ctx, lab .. "##cln", S.clean_lvl == i - 1) then S.clean_lvl = i - 1 end
  end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Titles detection")
  for i, lab in ipairs({ "No", "30 s", "2 min", "All video" }) do
    ImGui.SameLine(ctx, i == 1 and 110 or 0, i == 1 and -1 or 14)
    if ImGui.RadioButton(ctx, lab .. "##sup", S.sup_range == i) then S.sup_range = i end
  end
  if S.sup_range ~= 1 then
    line(GREY, "     Supers (titles) of the English video, from the start (whole video if shorter), translated on the Titles track.")
  end

  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Language")
  ImGui.SameLine(ctx, 110)
  ImGui.SetNextItemWidth(ctx, 80)
  local rv, v = ImGui.InputText(ctx, "##lang", S.language)
  if rv then S.language = (v or ""):gsub("%s", ""):lower() end
  ImGui.SameLine(ctx, 0, 10)
  line(GREY, "dub language code (fr, es, ru, it...)")

  ImGui.Spacing(ctx); ImGui.Separator(ctx)
  ImGui.TextColored(ctx, YELLOW, "Files found :")
  inventory_view()
  if ImGui.SmallButton(ctx, "Refresh") then INV = inventory(); fmt_guess, fmt_why = guess_format(INV) end

  ImGui.Spacing(ctx); ImGui.Separator(ctx)
  ImGui.TextColored(ctx, YELLOW, "What will run")
  for i, s in ipairs(plan_text()) do ImGui.Text(ctx, string.format("  %d. %s", i, s)) end

  ImGui.Spacing(ctx)
  local keep = true
  if RUN then
    ImGui.Separator(ctx)
    ImGui.Text(ctx, "Progress")
    for _, st in ipairs(RUN.steps) do
      local col = (st.state == "done") and GREEN or (st.state == "error") and 0xE06060FF or
                  (st.state == "running") and ORANGE or GREY
      line(col, string.format("  %-14s %s", st.name, st.state))
      if st.detail ~= "" then ImGui.TextWrapped(ctx, "      " .. st.detail:gsub("\t", "\n      ")) end
      if st.state == "running" then                         -- 05/12 : ce que fait l'etape (sans fenetre a elle)
        local pg = r.GetExtState("AutoSync_chain", "progress")
        if pg ~= "" then ImGui.TextColored(ctx, ORANGE, "      " .. pg) end
      end
    end
    if RUN.finished then line(RUN.ok and GREEN or 0xE06060FF, RUN.text) end
    if ImGui.SmallButton(ctx, "Copy text") then ImGui.SetClipboardText(ctx, run_text()) end
    if RUN.finished then
      if ImGui.Button(ctx, "Close", 90) then keep = false end
      if RUN.close_at then
        local left = math.ceil(RUN.close_at - r.time_precise())
        if left <= 0 then keep = false
        else
          ImGui.SameLine(ctx, 0, 10)
          if ImGui.Button(ctx, "Keep open", 100) then RUN.close_at = nil end
          ImGui.SameLine(ctx, 0, 10)
          line(GREY, string.format("closing in %d s (report in AutoSync/chain_log.txt)", left))
        end
      end
    else
      if RUN.paused then                                  -- 15/12 : pause, Dub a poser a la main
        ImGui.Spacing(ctx)
        ImGui.PushTextWrapPos(ctx, 0)
        ImGui.TextColored(ctx, ORANGE, RUN.paused.text)
        if RUN.paused.err then ImGui.TextColored(ctx, 0xE06060FF, RUN.paused.err) end
        ImGui.PopTextWrapPos(ctx)
        if ImGui.Button(ctx, "Continue", 120) then RUN.paused.err = nil; r.defer(continue_after_pause) end
        ImGui.SameLine(ctx, 0, 10)
      end
      if ImGui.Button(ctx, RUN.paused and "Stop" or "Stop waiting", 120) then
        -- 15/12 : arret reel : les etapes en cours s'arretent (drapeau lu par la synchro, la separation,
        -- R8, les sous-titres, les titres) et les moteurs en cours sont fermes.
        RUN.stopped = true
        r.SetExtState("AutoSync_chain", "cancel", "1", false)
        local killed = PLAT.kill_engines and PLAT.kill_engines()
        finish(false, RUN.paused and "Stopped. Place the Dub, then run Shift+Ctrl+G again: it will normalize the Dub and carry on."
          or ("Stopped" .. (killed and " (running engine closed)" or "") ..
              ". The project keeps what was done before the stop; the sync is undone if it was running."))
      end
    end
  else
    -- Video anglaise pas evidente (26/11) : No stems = une seule video anglaise, prise telle quelle ;
    -- sans nom "OCD-" / "VP-" et plusieurs videos (ou aucune video avec son en No stems) -> on demande.
    local function video_unclear()
      if INV.in_project.video or #INV.all_videos == 0 or S.video_rel then return false end
      local nsound = #INV.sound
      if S.stems == 2 then return INV.nostems_video == nil end
      return not INV.en_named and nsound >= 2
    end
    local function go()
      -- fin de chaine : video de montage choisie dans la fenetre (27/11), sinon regle des noms ;
      -- "je n'en ai pas" ou No stems sans choix -> la video anglaise reste
      -- 15/12 : plus d'exception No stems : la video de montage, si elle existe, est posee au-dessus comme en Stems
      local no_swap = false
      if S.videos_chosen then no_swap = (S.plan_rel == nil) end
      r.SetProjExtState(0, "AutoSync_chain", "no_plan_swap", no_swap and "1" or "0")
      -- 15/12 : sans choix dans la fenetre, la video de montage reperee a son son (muette) ; plus la regle des noms
      local plan = S.videos_chosen and S.plan_rel or (not S.videos_chosen and INV.plan) or nil
      r.SetProjExtState(0, "AutoSync_chain", "plan_video", plan and IMP.join_path(FOLDER, plan) or "")
      if S.stems == 2 and not S.video_rel and not INV.in_project.video then S.video_rel = INV.nostems_video end
      -- video anglaise evidente : passee a l'import telle quelle (27/11 : l'import ne la redevine pas)
      if not S.video_rel and not INV.in_project.video and INV.en_video then S.video_rel = INV.en_video end
      local en = S.video_rel or (S.stems == 2 and INV.video) or (INV.en_named and INV.video) or ""
      r.SetProjExtState(0, "AutoSync_chain", "en_video", en ~= "" and IMP.join_path(FOLDER, en) or "")
      save_choices()
      S.msg = ""
      r.defer(start_chain)          -- hors de la fenetre : l'import peut poser ses questions
      RUN = { steps = {}, finished = false }
    end
    local start_clicked = ImGui.Button(ctx, "Start", 120)
    if S.restart then S.restart = nil; start_clicked = true end
    if start_clicked then
      if S.language == "" then S.msg = "Enter the dub language first."
      elseif video_unclear() then
        S.vstep, S.plan_i = 1, nil
        ImGui.OpenPopup(ctx, "English video")
      elseif S.stems == 2 and not INV.video and not INV.nostems_video and not S.video_rel
             and not INV.in_project.dialogue and not INV.in_project.video then
        -- pas de video anglaise : rien a separer (la video de montage est muette) -> on n'enchaine pas (21/11)
        S.msg = "No English \"OCD\" / \"VP\" video to split into voice / background: use the stems (choose Stems), or add the English video."
      elseif (S.dub == 5 or S.dub == 6) and not INV.in_project.dub and #INV.sessions == 0 then
        S.msg = "No other REAPER session in the folder: choose \"Audio files (timing in the name)\"."
      elseif (S.dub == 1 or S.dub == 5 or S.dub == 6) and not INV.in_project.dub and #INV.sessions > 1 then
        S.session_i = S.session_i or 1          -- plusieurs sessions : fenetre de choix d'abord (21/11)
        ImGui.OpenPopup(ctx, "Dub session")
      else
        S.session_rel = nil
        go()
      end
    end
    -- Videos pas evidentes (27/11) : 2 questions dans la meme fenetre.
    --   1. la video de montage (sans son ni titres), ou "je n'en ai pas" (une seule video) ;
    --   2. la video anglaise (son / titres / sous-titres) parmi les autres (choisie d'office s'il n'en reste qu'une).
    if ImGui.BeginPopupModal(ctx, "English video", nil, ImGui.WindowFlags_AlwaysAutoResize) then
      if (S.vstep or 1) == 1 then
        ImGui.TextColored(ctx, YELLOW, "1/2  Which video is the editing video (no sound, no titles)?")
        ImGui.Text(ctx, "It replaces the English video on the Video track at the end of the chain.")
        ImGui.Spacing(ctx)
        for i, f in ipairs(INV.all_videos) do
          if ImGui.RadioButton(ctx, f .. "##plan" .. i, S.plan_i == i) then S.plan_i = i end
        end
        if ImGui.RadioButton(ctx, "I don't have one: use a single video##plan0", S.plan_i == 0) then S.plan_i = 0 end
        ImGui.Spacing(ctx); ImGui.Separator(ctx)
        if ImGui.Button(ctx, "Next", 150) and S.plan_i then
          S.plan_rel = (S.plan_i > 0) and INV.all_videos[S.plan_i] or nil
          S.en_cands = {}
          for _, f in ipairs(INV.all_videos) do if f ~= S.plan_rel then S.en_cands[#S.en_cands + 1] = f end end
          if #S.en_cands == 1 then                       -- une seule autre video : c'est l'anglaise
            S.video_rel = S.en_cands[1]; S.vstep = nil
            INV.video = S.video_rel; S.videos_chosen = true
            ImGui.CloseCurrentPopup(ctx); S.restart = true
          else S.vstep = 2; S.video_i = 1 end
        end
      else
        ImGui.TextColored(ctx, YELLOW, "2/2  Which video is the English one (sound, titles, subtitles)?")
        ImGui.Text(ctx, S.stems == 2 and "No stems: its sound gives Dialogue + Music."
                                     or "It is the English reference (titles, Music / FX levels).")
        ImGui.Spacing(ctx)
        for i, f in ipairs(S.en_cands or {}) do
          if ImGui.RadioButton(ctx, f .. "##vid" .. i, S.video_i == i) then S.video_i = i end
        end
        ImGui.Spacing(ctx); ImGui.Separator(ctx)
        if ImGui.Button(ctx, "Back", 90) then S.vstep = 1 end
        ImGui.SameLine(ctx, 0, 10)
        if ImGui.Button(ctx, "Use this video", 150) and S.en_cands and S.en_cands[S.video_i] then
          S.video_rel = S.en_cands[S.video_i]; S.vstep = nil
          INV.video = S.video_rel; S.videos_chosen = true
          ImGui.CloseCurrentPopup(ctx)
          S.restart = true                      -- les autres controles du bouton Start, au tour suivant
        end
      end
      ImGui.SameLine(ctx, 0, 10)
      if ImGui.Button(ctx, "Cancel", 90) then S.vstep = nil; ImGui.CloseCurrentPopup(ctx) end
      ImGui.EndPopup(ctx)
    end
    -- fenetre de choix de la session REAPER du doublage
    if ImGui.BeginPopupModal(ctx, "Dub session", nil, ImGui.WindowFlags_AlwaysAutoResize) then
      ImGui.TextColored(ctx, YELLOW, "Several REAPER sessions were found.")
      ImGui.Text(ctx, "Which one has the dub?")
      ImGui.Spacing(ctx)
      for i, x in ipairs(INV.sessions) do
        if ImGui.RadioButton(ctx, x.rel .. "##ses" .. i, S.session_i == i) then S.session_i = i end
      end
      ImGui.Spacing(ctx); ImGui.Separator(ctx)
      if ImGui.Button(ctx, "Use this session", 150) then
        S.session_rel = INV.sessions[S.session_i].rel
        ImGui.CloseCurrentPopup(ctx)
        go()
      end
      ImGui.SameLine(ctx, 0, 10)
      if ImGui.Button(ctx, "Cancel", 90) then ImGui.CloseCurrentPopup(ctx) end
      ImGui.EndPopup(ctx)
    end
    ImGui.SameLine(ctx, 0, 10)
    if ImGui.Button(ctx, "Close", 90) then keep = false end
  end
  if S.msg ~= "" then line(RED, S.msg) end
  return keep
end

local function loop()
  ImGui.SetNextWindowSize(ctx, 640, 640, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, TITLE, true)
  local keep = true
  if visible then
    keep = frame()
    ImGui.End(ctx)
  end
  if open and keep then r.defer(loop) end
end

r.defer(loop)
