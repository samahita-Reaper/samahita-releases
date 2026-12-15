-- @description Samahita — R8: refine the sync (Ctrl+Shift+B), between the sync and the mix
-- @about
--   Recalage R8 de reaper-mcp (Episode.realign, regles de l'auteur 31/10-18/11/2026), a lancer apres la synchro
--   (Shift+Ctrl+E) et avant le mix (Shift+Ctrl+M). Reprend UNIQUEMENT les zones : blocs non cales, blocs
--   colles bout a bout, anglais sans doublage en face. Alignement mot a mot par le LLM des Settings, coupe
--   d'un bloc si ses mots traduisent des phrases anglaises differentes, blocs suivants realignes, blocs trop
--   longs acceleres (x1,10 au plus, hauteur gardee).
--   Un seul code source : le calcul est fait par le moteur AutoSync (--mode realign), qui embarque les regles
--   de reaper-mcp (server/calage). Ce script ne fait que :
--     1. debut anglais bruite (meme regle que le mix, etape 1) ;
--     2. ecrire les items des pistes Dub et Unmatched (AutoSync/r8/r8_in.json) et lancer le moteur ;
--     3. appliquer les corrections (comme calage_block / set_item_rate du pont reaper-mcp) :
--        couleurs des items Dub : deplace = bleu, accelere = orange, deplace et accelere = vert ;
--        marqueur seulement pour un bloc trop long ("QA: too long").
--   Un seul Cmd+Z annule tout R8. Rapport : AutoSync/r8/r8_report.json.
--   Chaine Shift+Ctrl+G : demande "id|voice" dans AutoSync_chain/r8_request, compte rendu dans r8_report.

local r = reaper
local TITLE = "Samahita — R8 refine sync"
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
local function script_dir()
  local src = debug.getinfo(1, "S").source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end
local function file_exists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end
local function read_file(p) local f = io.open(p, "rb"); if not f then return nil end local c = f:read("*a"); f:close(); return c end
local DATA = r.GetResourcePath() .. SEP .. "AutoSync"

local DUB_TRACK, UNMATCHED_TRACK, VIDEO_TRACK = "Dub", "Unmatched", "Video"
local COLORS = { unmoved = "#FF3030", moved = "#3070FF", sped = "#FF8800", moved_sped = "#30B040" }   -- reaper-mcp DUB_COLORS
local SPLIT_XFADE = "_SWS_AWSPLITXFADELEFT"
local XFADE_S = 0.10   -- fondu aux coupes de R8, partout (22/11 : 100 ms ; borne par le silence disponible)
local DUB_WORDS = nil  -- mots du doublage (temps source) pour borner les fondus au silence autour d'une coupe
local RATE_MIN, RATE_MAX = 0.90, 1.10

-- ── mode chaine ─────────────────────────────────────────────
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
      if #txt > 0 then reaper.SetExtState("AutoSync_chain", "progress", "R8: " .. table.concat(txt, " - "), false) end
      txt = {}
    end,
  }, { __index = function() return function() end end })
end
local CHR = nil
do
  local v = r.GetExtState("AutoSync_chain", "r8_request")
  if v ~= "" then
    r.DeleteExtState("AutoSync_chain", "r8_request", false)
    local id, voice = v:match("^([^|]*)|?([^|]*)")
    CHR = { id = id, voice = voice }
    chain_quiet()
  end
end
local function done_msg(status, text)
  if CHR then
    local t = tostring(text or ""):gsub("|", "/"):gsub("\r", ""):gsub("\n+", "\t")
    r.SetExtState("AutoSync_chain", "r8_report", CHR.id .. "|" .. status .. "|" .. t, false)
    CHR = nil
  else
    r.ShowMessageBox(text, TITLE, 0)
  end
end

local function color_native(hex)
  local rr, gg, bb = hex:match("^#(%x%x)(%x%x)(%x%x)$")
  return r.ColorToNative(tonumber(rr, 16), tonumber(gg, 16), tonumber(bb, 16)) | 0x1000000
end
local function same_color(native, hex) return (native | 0x1000000) == color_native(hex) end

local function find_track(name)
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n == name then return t end
  end
end

local function jstr(x) return '"' .. tostring(x):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("\n", "\\n") .. '"' end
local function to_json(v)
  local t = type(v)
  if t == "table" then
    if #v > 0 or next(v) == nil then
      local o = {}
      for _, x in ipairs(v) do o[#o + 1] = to_json(x) end
      return "[" .. table.concat(o, ",") .. "]"
    end
    local o = {}
    for k, x in pairs(v) do o[#o + 1] = jstr(k) .. ":" .. to_json(x) end
    return "{" .. table.concat(o, ",") .. "}"
  elseif t == "string" then return jstr(v)
  elseif t == "number" then return string.format("%.6f", v)
  elseif t == "boolean" then return tostring(v)
  end
  return "null"
end

-- ── cles et LLM (memes sources que la synchro) ──────────────
local function keychain_get(account) return PLAT.secret_get(account) end   -- Trousseau / DPAPI
local function llm_env()
  local c = read_file(DATA .. SEP .. "autosync_config.json") or ""
  local function jv(k) local x = c:match('"' .. k .. '"%s*:%s*"([^"]*)"'); return x and x:gsub("[\r\n]", "") or nil end
  local base = jv("llm_base_url") or ""
  local env = { SYNC_LLM_BASE_URL = base, SYNC_LLM_MODEL = jv("llm_model") or "",
                SYNC_LLM_REASONING = (jv("llm_reasoning") ~= "" and jv("llm_reasoning")) or "none",
                SYNC_LLM_API_KEY = keychain_get("llm_api_key") }
  local g = keychain_get("gemini_api_key")
  if g == "" and base == "" then g = env.SYNC_LLM_API_KEY end
  env.SYNC_GEMINI_KEY = g
  return env
end

local function find_engine() return PLAT.find_engine() end

-- ── items ───────────────────────────────────────────────────
local function guid_of(it) local _, g = r.GetSetMediaItemInfo_String(it, "GUID", "", false); return g end
local function items_info()
  local out, by_guid = {}, {}
  for _, name in ipairs({ DUB_TRACK, UNMATCHED_TRACK }) do
    local tr = find_track(name)
    if tr then
      for i = 0, r.CountTrackMediaItems(tr) - 1 do
        local it = r.GetTrackMediaItem(tr, i)
        local tk = r.GetActiveTake(it)
        local src = tk and r.GetMediaItemTake_Source(tk)
        local fn = src and r.GetMediaSourceFileName(src, "") or ""
        local g = guid_of(it)
        by_guid[g] = it
        out[#out + 1] = { guid = g, track = name, pos = r.GetMediaItemInfo_Value(it, "D_POSITION"),
                          len = r.GetMediaItemInfo_Value(it, "D_LENGTH"), src = fn,
                          offs = tk and r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS") or 0,
                          rate = tk and r.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE") or 1,
                          color = r.GetMediaItemInfo_Value(it, "I_CUSTOMCOLOR") }
      end
    end
  end
  return out, by_guid
end

-- ── Coupes recalees sur le vrai silence (05/12) ──
-- Les temps des mots d'ElevenLabs sont trop imprecis pour couper (mesure sur 2 projets : ecart median ~100 ms,
-- plus de 340 ms pour 1 mot sur 10 ; une coupe au milieu d'une "pause" annoncee n'etait dans un vrai silence que
-- 3 a 43 % du temps). Chaque coupe de R8 est donc recalee sur le silence le plus proche dans le son du Dub,
-- a +-SNAP_WIN_S, silence = au moins SNAP_SIL_DB sous la voix (90e centile de l'item), 20 ms d'affilee (meme
-- critere que les coupes du de-ess). La partie garde sa place face a l'anglais (seul le point de coupe bouge).
-- Pas de silence : coupe gardee, fondu minimal, marqueur QA. Les fondus et le garde-fou anti-chevauchement
-- utilisent ce silence mesure, plus les temps des mots.
local SNAP_WIN_S, SNAP_SIL_DB, SNAP_HOP, SNAP_MIN_PIECE = 0.30, 20.0, 0.005, 0.05
local R8STATS = { snap_n = 0, snap_sum = 0, snap_max = 0, nosil = 0, push_n = 0, push_sum = 0, push_max = 0, moves = {} }

local function item_env(item)
  local take = r.GetActiveTake(item)
  if not take or r.TakeIsMIDI(take) then return nil end
  local prate = r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  if not prate or prate <= 0 then prate = 1 end
  local src = r.GetMediaItemTake_Source(take)
  local nch = math.max(1, math.min(2, src and r.GetMediaSourceNumChannels(src) or 1))
  local aa = r.CreateTakeAudioAccessor(take)
  if not aa then return nil end
  local a0, a1 = r.GetAudioAccessorStartTime(aa), r.GetAudioAccessorEndTime(aa)
  local sr = 24000
  local hop = math.floor(SNAP_HOP * sr + 0.5)
  local nfr = math.floor((a1 - a0) * sr / hop)
  local env = { t0 = a0, hop = hop / sr, rate = prate }    -- hop en temps de prise ; item = prise / vitesse
  local chunk = 2000
  local buf = r.new_array(chunk * hop * nch)
  local f = 0
  while f < nfr do
    local nf = math.min(chunk, nfr - f)
    buf.clear()
    r.GetAudioAccessorSamples(aa, sr, nch, a0 + f * hop / sr, nf * hop, buf)
    for i = 0, nf - 1 do
      local s, base = 0, i * hop * nch
      for j = 1, hop * nch do local v = buf[base + j]; s = s + v * v end
      env[f + i + 1] = 10 * math.log(s / (hop * nch) + 1e-12, 10)
    end
    f = f + nf
  end
  r.DestroyAudioAccessor(aa)
  local act = {}
  for i = 1, #env do if env[i] > -60 then act[#act + 1] = env[i] end end
  if #act < 20 then return nil end
  table.sort(act)
  env.sil = act[math.max(1, math.floor(#act * 0.9))] - SNAP_SIL_DB
  return env
end
local function env_frame(env, u) return math.floor(u * env.rate / env.hop) + 1 end
local function env_silent(env, i)
  for j = i - 2, i + 1 do local v = env[j]; if not v or v >= env.sil then return false end end
  return true
end
-- milieu de la plage silencieuse qui contient la tranche i (temps de l'item), borne a [umin, umax]
local function env_mid(env, i, umin, umax)
  local a, b = i, i
  while env[a - 1] and env[a - 1] < env.sil do a = a - 1 end
  while env[b + 1] and env[b + 1] < env.sil do b = b + 1 end
  local um = ((a - 1) + b) / 2 * env.hop / env.rate
  return math.max(umin, math.min(umax, um))
end
-- silence le plus proche de u (temps de l'item), dans [umin, umax] ; coupe au milieu de ce silence.
-- Renvoie u recale, trouve ?
local function snap_cut(env, u, umin, umax)
  local i0 = env_frame(env, u)
  if u >= umin and u <= umax and env_silent(env, i0) then return env_mid(env, i0, umin, umax), true end
  for d = 1, math.floor(SNAP_WIN_S * env.rate / env.hop) do
    for _, i in ipairs({ i0 - d, i0 + d }) do
      local ui = (i - 0.5) * env.hop / env.rate
      if ui >= umin and ui <= umax and env_silent(env, i) then return env_mid(env, i, umin, umax), true end
    end
  end
  return u, false
end
-- silence mesure avant et apres u (jusqu'a XFADE_S)
local function env_extent(env, u)
  local i, n = env_frame(env, u), math.floor(XFADE_S * env.rate / env.hop)
  local b, a = 0, 0
  for d = 1, n do local v = env[i - d]; if not v or v >= env.sil then break end; b = d end
  for d = 0, n - 1 do local v = env[i + d]; if not v or v >= env.sil then break end; a = d + 1 end
  return b * env.hop / env.rate, a * env.hop / env.rate
end

local function split_xfade(item, at)
  local cmd = r.NamedCommandLookup(SPLIT_XFADE)
  if not cmd or cmd == 0 then error("SWS action " .. SPLIT_XFADE .. " not found: is SWS installed?") end
  local track = r.GetMediaItem_Track(item)
  local before = {}
  for i = 0, r.CountTrackMediaItems(track) - 1 do before[r.GetTrackMediaItem(track, i)] = true end
  r.SelectAllMediaItems(0, false)
  r.SetMediaItemSelected(item, true)
  r.SetEditCurPos(at, false, false)
  r.Main_OnCommand(cmd, 0)
  local right
  for i = 0, r.CountTrackMediaItems(track) - 1 do
    local it = r.GetTrackMediaItem(track, i)
    if not before[it] then right = it end
  end
  r.SelectAllMediaItems(0, false)
  if not right then error(string.format("split at %.3f s: no item created", at)) end
  return right
end

local function sped(it)
  local tk = r.GetActiveTake(it)
  return tk and math.abs(r.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE") - 1) > 1e-6
end

-- calage_block du pont : coupe aux debuts des parties (temps source), place chaque partie sur la piste Dub
local function calage_block(item, parts, dub_tr)
  local take = r.GetActiveTake(item)
  local pos0, len0 = r.GetMediaItemInfo_Value(item, "D_POSITION"), r.GetMediaItemInfo_Value(item, "D_LENGTH")
  local offs, rate = r.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS"), r.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE")
  -- coupes recalees sur le vrai silence du son (05/12), avant de couper
  local env = item_env(item)
  if env then
    for k = 2, #parts do
      local u = (parts[k].src_start - offs) / rate
      local umin = ((parts[k - 1].src_start - offs) / rate) + SNAP_MIN_PIECE
      if k == 2 then umin = SNAP_MIN_PIECE end
      local umax = (k < #parts) and (((parts[k + 1].src_start - offs) / rate) - SNAP_MIN_PIECE) or (len0 - SNAP_MIN_PIECE)
      local nu, found = snap_cut(env, u, umin, umax)
      if found then
        local dt = nu - u
        if math.abs(dt) > 1e-4 then
          R8STATS.moves[#R8STATS.moves + 1] = { s0 = parts[k].src_start, s1 = parts[k].src_start + dt * rate, dp = dt }
          parts[k].src_start = parts[k].src_start + dt * rate
          parts[k].pos = parts[k].pos + dt
          R8STATS.snap_n = R8STATS.snap_n + 1
          R8STATS.snap_sum = R8STATS.snap_sum + math.abs(dt)
          R8STATS.snap_max = math.max(R8STATS.snap_max, math.abs(dt))
        end
        parts[k].sb, parts[k].sa = env_extent(env, nu)
      else
        parts[k].sb, parts[k].sa = 0, 0
        R8STATS.nosil = R8STATS.nosil + 1
        r.AddProjectMarker2(0, false, pos0 + u, 0, "QA: R8 cut without silence nearby (listen)", -1, 0)
      end
    end
  end
  local cuts = {}
  for k = 2, #parts do
    local t = pos0 + (parts[k].src_start - offs) / rate
    if t <= pos0 + 1e-6 or t >= pos0 + len0 - 1e-6 then
      error(string.format("cut %.3f outside the item (%.3f-%.3f)", t, pos0, pos0 + len0))
    end
    cuts[#cuts + 1] = t
  end
  local pieces = { item }
  for k = #cuts, 1, -1 do table.insert(pieces, 2, split_xfade(item, cuts[k])) end
  for k, it in ipairs(pieces) do
    if r.GetMediaItem_Track(it) ~= dub_tr then r.MoveMediaItemToTrack(it, dub_tr) end
    r.SetMediaItemInfo_Value(it, "D_POSITION", math.max(0, parts[k].pos))
    r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", color_native(sped(it) and COLORS.moved_sped or COLORS.moved))
  end
  -- Fondus aux coupes (22/11) : 100 ms partout, bornes par le silence du doubleur de chaque cote de la
  -- coupe (la coupe est au milieu de la pause ; exceptions de R8 a 150 / 100 / 50 ms de pause -> fondu plus court,
  -- jamais sur un mot). Partie avancee qui chevauche la fin de la precedente : fin raccourcie jusqu'au debut de
  -- la suivante + fondu enchaine (plus de superposition). Sinon : fondu de sortie / d'entree de chaque cote.
  local src_name = ""
  do local s = take and r.GetMediaItemTake_Source(take); src_name = s and r.GetMediaSourceFileName(s, "") or "" end
  src_name = (src_name:gsub("\\", "/"):match("([^/]+)$") or ""):lower()
  local function silence_around(c)
    local before, after = XFADE_S, XFADE_S
    for _, w in ipairs(DUB_WORDS or {}) do
      if w.file == "" or w.file == src_name then
        if w.e <= c + 1e-6 then before = math.min(before, c - w.e) end
        if w.s >= c - 1e-6 then after = math.min(after, w.s - c) end
        if w.s < c and w.e > c then before, after = 0, 0 end      -- coupe dans un mot : pas de fondu
      end
    end
    return math.max(0, before), math.max(0, after)
  end
  for k = 1, #pieces - 1 do
    local A, B = pieces[k], pieces[k + 1]
    local before, after
    if parts[k + 1].sb then before, after = parts[k + 1].sb, parts[k + 1].sa      -- silence mesure sur le son (05/12)
    else before, after = silence_around(parts[k + 1].src_start) end
    local apos = r.GetMediaItemInfo_Value(A, "D_POSITION")
    local aend = apos + r.GetMediaItemInfo_Value(A, "D_LENGTH")
    local bpos = r.GetMediaItemInfo_Value(B, "D_POSITION")
    local overlap = aend - bpos
    -- garde-fou (05/12) : la fin parlee de A depasserait le debut parle de B -> B repousse juste assez
    if bpos > apos and overlap > before + after + 1e-4 then
      local push = overlap - (before + after)
      r.SetMediaItemInfo_Value(B, "D_POSITION", bpos + push)
      bpos = bpos + push; overlap = aend - bpos
      R8STATS.push_n = R8STATS.push_n + 1
      R8STATS.push_sum = R8STATS.push_sum + push
      R8STATS.push_max = math.max(R8STATS.push_max, push)
      r.AddProjectMarker2(0, false, bpos, 0, string.format("QA: R8 guard +%.0f ms (words would overlap)", push * 1000), -1, 0)
    end
    if bpos > apos and overlap > 1e-4 and overlap <= before + 1e-4 then
      -- le bout qui chevauche est du silence (chevauchement <= silence avant la coupe) : on peut raccourcir
      local xf = math.max(math.min(XFADE_S, overlap, after), 0.005)
      r.SetMediaItemInfo_Value(A, "D_LENGTH", bpos + xf - apos)
      r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN", 0); r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN_AUTO", xf)
      r.SetMediaItemInfo_Value(B, "D_FADEINLEN", 0);  r.SetMediaItemInfo_Value(B, "D_FADEINLEN_AUTO", xf)
    elseif bpos > apos and overlap > before + 1e-4 then
      -- la parole de A finit dans le silence de tete de B : A s'arrete apres sa parole, fondus dans ce silence
      local wend = aend - before
      local fa = math.max(math.min(XFADE_S, bpos + after - wend), 0.005)
      r.SetMediaItemInfo_Value(A, "D_LENGTH", wend + fa - apos)
      r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN_AUTO", 0); r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN", fa)
      r.SetMediaItemInfo_Value(B, "D_FADEINLEN_AUTO", 0);  r.SetMediaItemInfo_Value(B, "D_FADEINLEN", math.max(math.min(XFADE_S, after), 0.005))
    elseif overlap <= 1e-4 then                      -- bout a bout ou separees : fondu de chaque cote
      r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN_AUTO", 0); r.SetMediaItemInfo_Value(A, "D_FADEOUTLEN", math.max(before, 0.005))
      r.SetMediaItemInfo_Value(B, "D_FADEINLEN_AUTO", 0);  r.SetMediaItemInfo_Value(B, "D_FADEINLEN", math.max(after, 0.005))
    end
  end
  return #pieces
end

-- set_item_rate du pont : hauteur gardee, debut fixe, meme duree de source lue
local function set_rate(it, rate)
  if rate < RATE_MIN - 1e-9 or rate > RATE_MAX + 1e-9 then error(string.format("rate %.3f out of bounds", rate)) end
  local tk = r.GetActiveTake(it)
  local old = r.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE")
  local len = r.GetMediaItemInfo_Value(it, "D_LENGTH")
  r.SetMediaItemTakeInfo_Value(tk, "B_PPITCH", 1)
  r.SetMediaItemTakeInfo_Value(tk, "D_PLAYRATE", rate)
  r.SetMediaItemInfo_Value(it, "D_LENGTH", len * old / rate)
end

local function nfc_base(p) return ((p or ""):gsub("\\", "/"):match("([^/]+)$") or "") end

-- ── debut anglais bruite (etape 1 du mix, meme code) ────────
local function en_lead(lib, adir)
  AUTOSYNC_MIX_TEST = true
  local ok, MX = pcall(dofile, script_dir() .. SEP .. "autosync_mix_V4.lua")
  AUTOSYNC_MIX_TEST = nil
  if not ok or type(MX) ~= "table" then return "English lead noise: skipped (mix script not loaded)" end
  local res = lib.read_json(adir .. "sync_results.json")
  local tw = lib.read_json(adir .. "transcript_words.json")
  local dub_tr = find_track(DUB_TRACK)
  if not (res and tw and tw.en and dub_tr) then return "English lead noise: skipped" end
  local items = {}
  for i = 0, r.CountTrackMediaItems(dub_tr) - 1 do
    local it = r.GetTrackMediaItem(dub_tr, i)
    local p, l = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemInfo_Value(it, "D_LENGTH")
    items[#items + 1] = { id = it, position = p, length = l, ["end"] = p + l }
  end
  local moved, flagged = 0, 0
  for _, f in ipairs(MX.en_lead_fixes(res.results, tw.en.clips, items)) do
    if f.skipped then
      r.AddProjectMarker2(0, false, f.from, 0, string.format("QA: noisy English start (%.1f s) — not moved: would overlap the next block", f.noise_s), -1, 0)
      flagged = flagged + 1
    else
      r.SetMediaItemInfo_Value(f.item.id, "D_POSITION", f.to)
      r.AddProjectMarker2(0, false, f.to, 0, string.format("QA: noisy English start — block moved by %+.2f s", f.to - f.from), -1, 0)
      moved = moved + 1
    end
  end
  return string.format("English lead noise: %d block(s) moved, %d to check", moved, flagged)
end

-- ── application des corrections ─────────────────────────────
local function apply(out, lines)
  R8STATS = { snap_n = 0, snap_sum = 0, snap_max = 0, nosil = 0, push_n = 0, push_sum = 0, push_max = 0, moves = {} }
  local dub_tr = find_track(DUB_TRACK)
  local _, by_guid = items_info()
  local n_cal, n_move, errs = 0, 0, {}
  for _, a in ipairs(out.actions or {}) do
    local ok, err = pcall(function()
      if a.kind == "calage" then
        local it = by_guid[a.guid]
        if not it then error("item not found") end
        calage_block(it, a.split, dub_tr)
        n_cal = n_cal + 1
      elseif a.kind == "move" then
        for _, m in ipairs(a.moves or {}) do
          local it = by_guid[m.guid]
          if it then
            r.SetMediaItemInfo_Value(it, "D_POSITION", m.pos)
            r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", color_native(sped(it) and COLORS.moved_sped or COLORS.moved))
          end
        end
        n_move = n_move + 1
      end
    end)
    if not ok then errs[#errs + 1] = string.format("FR%s: %s", tostring(a.fr), tostring(err)) end
  end
  -- vitesses : piece retrouvee sur Dub (meme source, meme debut, meme position)
  local live = {}
  for i = 0, r.CountTrackMediaItems(dub_tr) - 1 do
    local it = r.GetTrackMediaItem(dub_tr, i)
    local tk = r.GetActiveTake(it)
    if tk then
      live[#live + 1] = { it = it, src = nfc_base(r.GetMediaSourceFileName(r.GetMediaItemTake_Source(tk), "")),
                          offs = r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"), pos = r.GetMediaItemInfo_Value(it, "D_POSITION") }
    end
  end
  local n_rate, n_long, missing = 0, 0, 0
  for _, p in ipairs(out.rates or {}) do
    if p.too_long then
      local need = p.too_long.need
      r.AddProjectMarker2(0, false, p.pos, 0, string.format("QA: too long — FR%d: x%s needed (> x%.2f)", p.fr,
        need and string.format("%.3f", need) or "inf", out.rate_max or RATE_MAX), -1, 0)
      n_long = n_long + 1
    end
    if p.rate then
      local hit
      local ps, ppos = p.s, p.pos
      for _, mv in ipairs(R8STATS.moves) do                -- coupe recalee sur le silence (05/12)
        if math.abs(mv.s0 - p.s) < 0.02 then ps, ppos = mv.s1, p.pos + mv.dp; break end
      end
      for _, x in ipairs(live) do
        -- meme debut dans la source et meme position (le nom de fichier n'est pas compare : NFC cote Python,
        -- NFD possible cote macOS pour les noms accentues)
        if math.abs(x.offs - ps) < 0.02 and math.abs(x.pos - ppos) < 0.05 then hit = x.it; break end
      end
      if hit then
        local okr, err = pcall(set_rate, hit, p.rate)
        if okr then
          local c = r.GetMediaItemInfo_Value(hit, "I_CUSTOMCOLOR")
          local was_moved = same_color(c, COLORS.moved) or same_color(c, COLORS.moved_sped)
          r.SetMediaItemInfo_Value(hit, "I_CUSTOMCOLOR", color_native(was_moved and COLORS.moved_sped or COLORS.sped))
          n_rate = n_rate + 1
        else errs[#errs + 1] = string.format("FR%d speed: %s", p.fr, tostring(err)) end
      else missing = missing + 1 end
    end
  end
  lines[#lines + 1] = string.format("R8: %d block(s) realigned or split, %d already-split block(s) moved", n_cal, n_move)
  local S8 = R8STATS
  lines[#lines + 1] = string.format("R8 cuts on the real silence (+-%d ms, %d dB under the voice): %d moved%s, %d without silence nearby (marker)",
    SNAP_WIN_S * 1000, SNAP_SIL_DB, S8.snap_n,
    S8.snap_n > 0 and string.format(" (mean %.0f ms, max %.0f ms)", S8.snap_sum / S8.snap_n * 1000, S8.snap_max * 1000) or "", S8.nosil)
  lines[#lines + 1] = S8.push_n > 0 and string.format("R8 overlap guard: %d block(s) pushed later so that words do not overlap (mean %.0f ms, max %.0f ms, marker)",
    S8.push_n, S8.push_sum / S8.push_n * 1000, S8.push_max * 1000) or "R8 overlap guard: no word overlap"
  lines[#lines + 1] = string.format("Speed-up: %d block(s) sped up (max x%.2f), %d too long (marker)%s", n_rate,
    out.rate_max or RATE_MAX, n_long, missing > 0 and (", " .. missing .. " not found") or "")
  if #(out.failed or {}) > 0 then
    local t = {}
    for _, f in ipairs(out.failed) do t[#t + 1] = string.format("FR%d (%s)", f.fr, f.error) end
    lines[#lines + 1] = "Left as is (fix by hand): " .. table.concat(t, "; ")
  end
  if #errs > 0 then lines[#lines + 1] = "Errors: " .. table.concat(errs, "; ") end
  if (out.past_video or 0) > 0 then lines[#lines + 1] = string.format("Past the end of the video: %.2f s", out.past_video) end
  local q = 0
  for _, x in ipairs(out.questions or {}) do if x.answer then q = q + 1 end end
  lines[#lines + 1] = string.format("Zones reworked: %d ; targeted LLM questions: %d (%d answered)",
    (function() local n = 0 for _ in pairs(out.zones or {}) do n = n + 1 end return n end)(), #(out.questions or {}), q)
  return #errs
end

-- ── principal ───────────────────────────────────────────────
local function main()
  local _, projfn = r.EnumProjects(-1, "")
  local pdir = projfn and projfn:match("(.+)[/\\]")
  if not pdir then return done_msg("error", "Save the project first: R8 reads Samahita's results in its folder.") end
  local adir = pdir .. SEP .. "AutoSync" .. SEP
  for _, f in ipairs({ "sync_config.json", "sync_results.json", "transcript_words.json" }) do
    if not file_exists(adir .. f) then return done_msg("error", "AutoSync/" .. f .. " missing: run the sync (Shift+Ctrl+E) first.") end
  end
  if not find_track(DUB_TRACK) then return done_msg("error", "No \"Dub\" track found.") end
  local okl, lib = pcall(dofile, script_dir() .. SEP .. "autosync_subtitles_lib.lua")
  if not okl then return done_msg("error", "autosync_subtitles_lib.lua missing: " .. tostring(lib)) end
  local engine = find_engine()
  if not engine then return done_msg("error", "Samahita engine not found in " .. DATA) end
  local tw = lib.read_json(adir .. "transcript_words.json") or {}
  DUB_WORDS = {}
  for _, c in ipairs((tw.dub and tw.dub.clips) or {}) do
    local f = (tostring(c.source or ""):gsub("\\", "/"):match("([^/]+)$") or ""):lower()
    for _, w in ipairs(type(c.words) == "table" and c.words or {}) do
      if w.src_s and w.src_e then DUB_WORDS[#DUB_WORDS + 1] = { file = f, s = w.src_s, e = w.src_e } end
    end
  end
  local language = tw.language or "fr"
  local voice
  if CHR and CHR.voice ~= "" then voice = CHR.voice else
    local _, v = r.GetProjExtState(0, "AutoSync", "ai_voice")
    voice = (v == "1") and "ai" or "human"
  end
  local env = llm_env()
  if env.SYNC_LLM_API_KEY == "" and env.SYNC_GEMINI_KEY == "" then
    return done_msg("error", "No LLM key: set the LLM in Samahita Settings.")
  end

  local _, r8_done = r.GetProjExtState(0, "AutoSync", "r8_done")
  if r8_done == "1" and not CHR then
    if r.ShowMessageBox("R8 was already applied since the last sync.\n\nRun it again on the current positions?",
                        TITLE, 4) ~= 6 then return end
  end
  local lines = {}
  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  local _, lead_done = r.GetProjExtState(0, "AutoSync", "r8_lead")
  if lead_done == "1" then lines[#lines + 1] = "English lead noise: already done since the last sync"
  else
    lines[#lines + 1] = en_lead(lib, adir)
    r.SetProjExtState(0, "AutoSync", "r8_lead", "1")
  end
  r.PreventUIRefresh(-1)
  r.Undo_EndBlock("Samahita: R8 noisy English start", -1)

  local video_end
  local vtr = find_track(VIDEO_TRACK)
  if vtr then
    for i = 0, r.CountTrackMediaItems(vtr) - 1 do
      local it = r.GetTrackMediaItem(vtr, i)
      local e = r.GetMediaItemInfo_Value(it, "D_POSITION") + r.GetMediaItemInfo_Value(it, "D_LENGTH")
      video_end = math.max(video_end or 0, e)
    end
  end
  local items = items_info()
  local wdir = adir .. "r8"
  r.RecursiveCreateDirectory(wdir, 0)
  local fin, fout, flog, fdone = wdir .. SEP .. "r8_in.json", wdir .. SEP .. "r8_out.json", wdir .. SEP .. "r8_log.txt", wdir .. SEP .. "r8_done.txt"
  os.remove(fout); os.remove(fdone)
  local f = io.open(fin, "wb")
  f:write(to_json({ autosync_dir = adir:gsub("[/\\]$", ""), dub_track = DUB_TRACK, language = language, voice = voice,
                    video_end = video_end, min_cut_pause_s = 0.20, items = items }))
  f:close()

  PLAT.run_engine_bg(string.format('"%s" --mode realign --r8-in "%s" --r8-out "%s"', engine, fin, fout), env, flog, fdone)

  local proj = r.EnumProjects(-1, "")
  local t0 = os.time()
  gfx.init(TITLE, 460, 120, 0, 200, 200)
  local function draw(l1, l2)
    gfx.set(0.12, 0.12, 0.14, 1); gfx.rect(0, 0, gfx.w, gfx.h, true)
    gfx.setfont(1, "Arial", 18); gfx.set(0.9, 0.9, 0.92, 1)
    gfx.x, gfx.y = 20, 24; gfx.drawstr(l1); gfx.x, gfx.y = 20, 56; gfx.drawstr(l2 or "")
    gfx.update()
  end
  local function finish_apply()
    gfx.quit()
    local out = lib.read_json(fout)
    if not out or not out.ok then
      local log = (read_file(flog) or ""):sub(-400)
      return done_msg("error", "R8 failed: " .. tostring(out and out.error or "no result") .. "\n\n" .. log)
    end
    if r.EnumProjects(-1, "") ~= proj then return done_msg("error", "Another project tab became active: R8 not applied.") end
    r.Undo_BeginBlock(); r.PreventUIRefresh(1)
    local cursor = r.GetCursorPosition()
    local okA, nerr = pcall(apply, out, lines)
    r.SetEditCurPos(cursor, false, false)
    r.PreventUIRefresh(-1); r.UpdateArrange()
    r.Undo_EndBlock("Samahita: R8 refine sync", -1)
    if not okA then return done_msg("error", "R8 could not apply the corrections: " .. tostring(nerr)) end
    r.SetProjExtState(0, "AutoSync", "r8_done", "1")
    r.Main_SaveProject(0, false)
    local rf = io.open(wdir .. SEP .. "r8_report.txt", "wb")
    if rf then rf:write(os.date("%Y-%m-%d %H:%M") .. "\n" .. table.concat(lines, "\n") .. "\n"); rf:close() end
    lines[#lines + 1] = "Colors: blue = moved, orange = sped up, green = both. Cmd+Z undoes R8."
    done_msg("ok", table.concat(lines, "\n"))
  end
  local function loop()
    if CHR and r.GetExtState("AutoSync_chain", "cancel") == "1" then   -- 15/12 : Stop de la chaine
      return done_msg("error", "R8: stopped by the user")
    end
    if gfx.getchar() == -1 and not file_exists(fdone) then
      -- fenetre fermee : le calcul continue, application a la fin
    end
    if file_exists(fdone) then return finish_apply() end
    if os.time() - t0 > 1800 then gfx.quit(); return done_msg("error", "R8: no answer after 30 min (see AutoSync/r8/r8_log.txt)") end
    local dots = string.rep(".", math.floor(os.clock() * 2) % 4)
    draw("R8: aligning the dub with the English (LLM)" .. dots, string.format("%d s — REAPER stays usable", os.time() - t0))
    r.defer(loop)
  end
  r.defer(loop)
end

local ok, err = pcall(main)
if not ok then pcall(r.PreventUIRefresh, -1); done_msg("error", "R8 error: " .. tostring(err)) end
