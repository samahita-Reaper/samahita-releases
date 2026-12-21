-- @noindex
-- AutoSync — bibliotheque des sous-titres V4 (chargee par autosync_srt_V4.lua et
-- autosync_subtitles_update.lua ; ce n'est pas une action).
--
-- Reprend la chaine reaper-mcp (server/subtitles_overlay.py, commandes
-- subtitles_track / subtitle_items_set / subtitles_export ; regles de l'auteur du
-- 28/10/2026) :
--   1. piste "Sous-titres" en haut : un item vide par sous-titre, texte en note ;
--      SRT a 01:00:00 recale a 0 ; balises <b>/<i>/<u> et "Speaker N:" retires ;
--      un sous-titre qui reunit deux prises de parole separees d'au moins 1 s de
--      silence est coupe en deux (horaires ElevenLabs de transcript_words.json) ;
--   2. debut des sous-titres : sans sous-titre colle avant (ecart >= 2 images),
--      debut 2 images avant le debut du son : debut du bloc AutoSync + 70 ms s'il
--      ouvre un bloc, sinon son mesure dans le Dub sec (dub_mix.wav) autour du mot
--      AssemblyAI ; jamais sur le precedent ; ecart < 4 images -> le precedent est
--      rallonge ; images = frequence de la video ;
--   3. style : Video processor de l'auteur ("Sous-titres - Reglages de style.lua",
--      charge en bibliotheque, sans ReaImGui), preset selon les caracteres/ligne ;
--   4. SRT depuis la piste, toujours 1 ms entre deux sous-titres.
-- Les fonctions de calcul n'appellent pas REAPER (testables hors REAPER).

local M = {}
M.TRACK = "Subtitles"
M.OLD_TRACK = "Sous-titres"   -- sessions made before 07/11/2026: still found
M.STYLE_SCRIPT = "Subtitles - Style settings.lua"
M.BLOCK_LEAD = 0.070   -- chaque bloc AutoSync commence 70 ms avant la voix
M.SPLIT_GAP = 1.0      -- silence qui coupe un sous-titre en deux
M.HOP = 0.005          -- tranche de mesure du niveau du Dub

local function round3(x) return math.floor(x * 1000 + 0.5) / 1000 end
local function basename(p) return (tostring(p or ""):match("([^/\\]+)$")) or "" end

-- ── JSON (lecture seule) ─────────────────────────────────────
function M.json_decode(s)
  local pos = 1
  local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
  local val
  local function str()
    pos = pos + 1
    local parts = {}
    while true do
      local a, b = s:find('["\\]', pos)
      if not a then error("JSON : chaine non terminee") end
      parts[#parts + 1] = s:sub(pos, a - 1)
      if s:sub(a, a) == '"' then pos = b + 1; break end
      local c = s:sub(a + 1, a + 1)
      if c == "u" then
        local cp = tonumber(s:sub(a + 2, a + 5), 16)
        pos = a + 6
        if cp >= 0xD800 and cp <= 0xDBFF and s:sub(pos, pos + 1) == "\\u" then
          local lo = tonumber(s:sub(pos + 2, pos + 5), 16)
          cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
          pos = pos + 6
        end
        parts[#parts + 1] = utf8.char(cp)
      else
        parts[#parts + 1] = ({ b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" })[c] or c
        pos = a + 2
      end
    end
    return table.concat(parts)
  end
  function val()
    ws()
    local c = s:sub(pos, pos)
    if c == "{" then
      local t = {}; pos = pos + 1; ws()
      if s:sub(pos, pos) == "}" then pos = pos + 1; return t end
      while true do
        ws(); local k = str(); ws(); pos = pos + 1   -- ":"
        t[k] = val(); ws()
        local d = s:sub(pos, pos); pos = pos + 1
        if d == "}" then return t end
      end
    elseif c == "[" then
      local t = {}; pos = pos + 1; ws()
      if s:sub(pos, pos) == "]" then pos = pos + 1; return t end
      while true do
        t[#t + 1] = val(); ws()
        local d = s:sub(pos, pos); pos = pos + 1
        if d == "]" then return t end
      end
    elseif c == '"' then return str()
    elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
    elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
    elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
    else
      local a, b = s:find("^-?[%d%.eE+%-]+", pos)
      if not a then error("JSON : valeur illisible a la position " .. pos) end
      pos = b + 1
      return tonumber(s:sub(a, b))
    end
  end
  return val()
end

function M.read_file(p)
  local f = io.open(p, "rb"); if not f then return nil end
  local s = f:read("*a"); f:close(); return s
end

function M.read_json(p)
  local s = M.read_file(p); if not s then return nil end
  local ok, v = pcall(M.json_decode, s)
  return ok and v or nil
end

-- ── texte UTF-8 ──────────────────────────────────────────────
-- Minuscule (ASCII, Latin-1/etendu, grec, cyrillique) et lettres d'un mot,
-- comme w.lower() et [^\w'] de Python pour les langues du doublage.
local function ulower_cp(cp)
  if cp >= 65 and cp <= 90 then return cp + 32 end
  if cp >= 0xC0 and cp <= 0xDE and cp ~= 0xD7 then return cp + 32 end
  if cp >= 0x100 and cp <= 0x17F and cp % 2 == 0 then return cp + 1 end
  if cp >= 0x391 and cp <= 0x3A9 then return cp + 32 end
  if cp >= 0x410 and cp <= 0x42F then return cp + 32 end
  if cp >= 0x400 and cp <= 0x40F then return cp + 80 end
  return cp
end

local function is_word_cp(cp)
  if cp < 128 then
    return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) or cp == 95 or cp == 39
  end
  if cp < 0xC0 or cp == 0xD7 or cp == 0xF7 then return false end
  if cp >= 0x2000 and cp <= 0x206F then return false end   -- ponctuation generale (’ … – —)
  if cp >= 0x3000 and cp <= 0x303F then return false end
  return true
end

function M.norm(w)
  local out = {}
  for _, cp in utf8.codes(w) do
    if cp == 0x2019 then cp = 39 end   -- ’ -> '
    cp = ulower_cp(cp)
    if is_word_cp(cp) then out[#out + 1] = utf8.char(cp) end
  end
  return table.concat(out)
end

local function ulen(s) return utf8.len(s) or #s end

local function wrap(words, max_chars)
  local text = table.concat(words, " ")
  if ulen(text) <= max_chars or #words < 2 then return { text } end
  local best, best_v
  for k = 1, #words - 1 do
    local a = ulen(table.concat(words, " ", 1, k))
    local b = ulen(table.concat(words, " ", k + 1))
    local v = math.max(a, b)
    if not best_v or v < best_v then best, best_v = k, v end
  end
  return { table.concat(words, " ", 1, best), table.concat(words, " ", best + 1) }
end

-- ── SRT ──────────────────────────────────────────────────────
local function ts(s)
  local h, m, sec, ms = s:match("(%d+):(%d+):(%d+)[,%.](%d+)")
  return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(sec) + tonumber(ms) / 1000
end

-- Sous-titres {start, end, lines}. Balises <b>/<i>/<u> et "Speaker N:" retires.
function M.parse_srt(text, offset)
  offset = offset or 0
  text = text:gsub("^\239\187\191", ""):gsub("\r", "")
  local out = {}
  for block in (text:gsub("^%s+", ""):gsub("%s+$", "") .. "\n\n"):gmatch("(.-)\n[ \t]*\n") do
    local lines = {}
    for l in (block .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
    if #lines >= 3 and lines[2]:find("-->", 1, true) then
      local a, b = lines[2]:match("^(.-)%-%->(.*)$")
      local txt = {}
      for i = 3, #lines do
        local l = lines[i]:gsub("</?[biu]>", ""):gsub("^Speaker %d+:%s*", ""):match("^%s*(.-)%s*$")
        if l ~= "" then txt[#txt + 1] = l end
      end
      if #txt > 0 then
        out[#out + 1] = { start = round3(ts(a) - offset), ["end"] = round3(ts(b) - offset), lines = txt }
      end
    end
  end
  return out
end

local function tc(t)
  local ms = math.floor(t * 1000 + 0.5)
  return string.format("%02d:%02d:%02d,%03d", ms // 3600000, ms % 3600000 // 60000, ms % 60000 // 1000, ms % 1000)
end

-- Texte SRT : toujours 1 ms entre deux sous-titres, meme s'ils se touchent.
function M.srt_text(cues)
  table.sort(cues, function(a, b) return a.start < b.start end)
  for i = 2, #cues do
    if cues[i].start - cues[i - 1]["end"] < 0.001 then
      cues[i - 1]["end"] = math.max(cues[i - 1].start, cues[i].start - 0.001)
    end
  end
  local out = {}
  for i, c in ipairs(cues) do
    out[#out + 1] = tostring(i)
    out[#out + 1] = tc(c.start) .. " --> " .. tc(c["end"])
    for _, l in ipairs(c.lines) do out[#out + 1] = l end
    out[#out + 1] = ""
  end
  return table.concat(out, "\r\n")
end

-- ── mots du doublage et coupe sur les silences ───────────────
-- items : items Dub {position, length, source, start_offset, playrate}.
-- Mots ElevenLabs (transcript_words.json) places sur la timeline actuelle.
function M.dub_words(clips, items)
  local by_src = {}
  for _, c in ipairs(clips or {}) do
    local k = basename(c.source)
    by_src[k] = by_src[k] or {}
    for _, w in ipairs(c.words or {}) do
      by_src[k][#by_src[k] + 1] = { w.src_s, w.src_e, w.w or "" }
    end
  end
  local out = {}
  for _, it in ipairs(items or {}) do
    local off, rate = it.start_offset, it.playrate or 1.0
    if rate == 0 then rate = 1.0 end
    if off then
      for _, w in ipairs(by_src[basename(it.source)] or {}) do
        local s, e = w[1], w[2]
        if off - 0.02 <= s and s < off + it.length * rate then
          local t = it.position + (s - off) / rate
          out[#out + 1] = { round3(t), round3(t + (e - s) / rate), w[3] }
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    if a[2] ~= b[2] then return a[2] < b[2] end
    return a[3] < b[3]
  end)
  return out
end

function M.split_on_gaps(cues, words, gap_s, max_chars, tail_s)
  gap_s, max_chars, tail_s = gap_s or 1.0, max_chars or 29, tail_s or 0.3
  local out, k = {}, 1
  for _, c in ipairs(cues) do
    local toks = {}
    for t in table.concat(c.lines, " "):gmatch("%S+") do toks[#toks + 1] = t end
    local times = {}
    for i, t in ipairs(toks) do
      local n = M.norm(t)
      local hit
      if n ~= "" then
        for j = k, math.min(k + 5, #words) do
          if M.norm(words[j][3]) == n and words[j][1] <= c["end"] then hit = j; break end
        end
      end
      if hit then times[i] = { words[hit][1], words[hit][2] }; k = hit + 1 else times[i] = false end
    end
    local cut
    for i = 2, #toks do
      local a, b = times[i - 1], times[i]
      if a and b and b[1] - a[2] >= gap_s then cut = i; break end
    end
    if not cut or not times[1] or not (c.start - 0.5 <= times[cut][1] and times[cut][1] < c["end"]) then
      out[#out + 1] = { start = c.start, ["end"] = c["end"], lines = c.lines }
    else
      local first, second = {}, {}
      for i = 1, cut - 1 do first[#first + 1] = toks[i] end
      for i = cut, #toks do second[#second + 1] = toks[i] end
      out[#out + 1] = { start = round3(times[1][1]),
                        ["end"] = round3(math.min(times[cut - 1][2] + tail_s, times[cut][1] - 0.001)),
                        lines = wrap(first, max_chars) }
      out[#out + 1] = { start = round3(times[cut][1]), ["end"] = c["end"], lines = wrap(second, max_chars) }
    end
  end
  return out
end

-- ── debut du son ─────────────────────────────────────────────
-- Niveau (dB) du WAV par tranche de hop_s, fenetre de 2 tranches (comme la chaine).
-- Renvoie lvl (lvl[k + 1] = tranche k) ou nil si le fichier est illisible.
function M.wav_levels(path, hop_s)
  local f = io.open(path, "rb"); if not f then return nil end
  local hdr = f:read(12)
  if not hdr or #hdr < 12 or hdr:sub(1, 4) ~= "RIFF" or hdr:sub(9, 12) ~= "WAVE" then f:close(); return nil end
  local fmt, ch, sr, bits, data_len
  while true do
    local h = f:read(8)
    if not h or #h < 8 then break end
    local id, size = h:sub(1, 4), string.unpack("<I4", h, 5)
    if id == "fmt " then
      local b = f:read(size)
      fmt, ch, sr = string.unpack("<I2I2I4", b)
      bits = string.unpack("<I2", b, 15)
      if fmt == 0xFFFE and size >= 26 then fmt = string.unpack("<I2", b, 25) end
      if size % 2 == 1 then f:read(1) end
    elseif id == "data" then
      data_len = size; break
    else
      f:seek("cur", size + size % 2)
    end
  end
  local code = (fmt == 1 and (bits == 16 and "i2" or bits == 24 and "i3" or bits == 32 and "i4"))
            or (fmt == 3 and bits == 32 and "f") or nil
  if not data_len or not code or not ch or ch < 1 then f:close(); return nil end
  local scale = (fmt == 3) and 1 or 2 ^ (bits - 1)
  local hop = math.floor(hop_s * sr + 1e-9)
  local bpf = ch * bits // 8                       -- octets par image
  local total = data_len // bpf
  local fmt_hop = "<" .. string.rep(code, hop * ch)
  local E, nh = {}, total // hop                   -- E[j + 1] = somme des carres de la tranche j
  local j = 0
  while j < nh do
    local cnt = math.min(512, nh - j)
    local buf = f:read(cnt * hop * bpf)
    if not buf or #buf < cnt * hop * bpf then break end
    local pos = 1
    for _ = 1, cnt do
      local v = { string.unpack(fmt_hop, buf, pos) }
      pos = v[#v]
      local sum = 0
      if ch == 1 then
        for i = 1, hop do local x = v[i] / scale; sum = sum + x * x end
      else
        for i = 0, hop - 1 do
          local m = 0
          for c = 1, ch do m = m + v[i * ch + c] end
          m = m / ch / scale
          sum = sum + m * m
        end
      end
      j = j + 1
      E[j] = sum
    end
  end
  f:close()
  local n = math.max(0, (total - 2 * hop) // hop)
  local lvl = {}
  for k = 1, math.min(n, #E - 1) do
    lvl[k] = 10 * math.log((E[k] + E[k + 1]) / (2 * hop) + 1e-12, 10)
  end
  return lvl
end

-- Debut reel du son pour chaque mot (les horaires d'AssemblyAI peuvent avoir
-- 200 ms de retard) : debut de la plage sonore continue (au-dessus de
-- voix - 30 dB) qui contient le mot ou commence juste apres, en remontant au
-- plus de 0,5 s et en franchissant les coupures de moins de 80 ms.
function M.sound_onsets(word_starts, lvl, hop_s)
  local active = {}
  for _, v in ipairs(lvl) do if v > -60 then active[#active + 1] = v end end
  table.sort(active)
  local p90 = -20.0
  if #active > 0 then
    local x = 0.9 * (#active - 1)
    local lo = math.floor(x)
    local hi = math.min(lo + 1, #active - 1)
    p90 = active[lo + 1] + (active[hi + 1] - active[lo + 1]) * (x - lo)
  end
  local thr = p90 - 30.0
  local L = function(k) return lvl[k + 1] end
  local N = #lvl
  local ahead = math.floor(0.1 / hop_s + 1e-9)
  local back = math.floor(0.5 / hop_s + 1e-9)
  local gap = math.floor(0.08 / hop_s + 1e-9)
  local out = {}
  for _, w in ipairs(word_starts) do
    local i = math.floor(w / hop_s + 0.5)
    local j
    for k = i, math.min(N, i + ahead + 1) - 1 do
      if L(k) > thr then j = k; break end
    end
    if not j then
      out[#out + 1] = w
    else
      local lo = math.max(0, j - back)
      local k = j
      while k > lo do
        local prev
        for m = k - 1, math.max(lo, k - 1 - gap), -1 do
          if L(m) > thr then prev = m; break end
        end
        if not prev then break end
        k = prev
        while k > lo and L(k - 1) > thr do k = k - 1 end
      end
      out[#out + 1] = round3(k * hop_s)
    end
  end
  return out
end

-- Debut du son des blocs AutoSync d'origine : un item Dub est un bloc d'origine
-- si sa prise commence au meme point de la meme source qu'un clip.
function M.block_onsets(clips, items, lead_s)
  lead_s = lead_s or M.BLOCK_LEAD
  local out = {}
  for _, it in ipairs(items or {}) do
    local src, off = basename(it.source), it.start_offset
    if off then
      for _, c in ipairs(clips or {}) do
        if basename(c.source) == src and math.abs((c.take_offset or -1) - off) < 0.003 then
          out[#out + 1] = round3(it.position + lead_s); break
        end
      end
    end
  end
  table.sort(out)
  return out
end

-- Regle de debut (28/10). cues tries ; modifies sur place. Renvoie le
-- nombre de sous-titres modifies.
function M.timing_rule(cues, word_starts, fps, lead_frames, glued_frames, join_frames)
  fps = fps or 25.0
  lead_frames, glued_frames, join_frames = lead_frames or 2, glued_frames or 2, join_frames or 4
  local f = 1.0 / fps
  local changed = {}
  for i, c in ipairs(cues) do
    local prev = cues[i - 1]
    if not (prev and c.start - prev["end"] < glued_frames * f - 1e-6) then   -- colle au precedent : on n'y touche pas
      local lo = math.max(prev and prev["end"] or 0.0, c.start - 0.3)   -- le son peut preceder le sous-titre
      local w
      for _, s in ipairs(word_starts) do
        if lo <= s and s < c["end"] then w = s; break end
      end
      if w then
        local new = round3(math.floor(w * fps + 1e-6) / fps - lead_frames * f)
        if prev then new = math.max(new, prev["end"]) end   -- jamais sur le precedent
        new = math.max(new, 0.0)
        if math.abs(new - c.start) > 1e-4 and new < c["end"] then
          changed[i] = true
          c.start = new
        end
        if prev and 0 < c.start - prev["end"] and c.start - prev["end"] < join_frames * f - 1e-6 then
          changed[i - 1] = true
          prev["end"] = c.start   -- ecart trop court : le precedent rejoint celui-ci
        end
      end
    end
  end
  local n = 0
  for _ in pairs(changed) do n = n + 1 end
  return n
end

-- Styles AutoSync, appliques automatiquement selon le preset (voir preset_for_chars).
-- Repris des presets DaVinci Resolve de l'auteur (MOM / Reels / youtube.preset,
-- 04/11/2026) pour ce qui se lit sans etalonnage : graisse, casse, contour
-- (couleur), ombre (oui/non, noire, opacite 78 %), pas de fond.
-- PROVISOIRE (a etalonner sur des images Resolve) : size, xpos, ypos, ol_w,
-- sh_dx, sh_dy, sh_soft = valeurs des presets de la fenetre de style.
local BASE_STYLE = {
  font = "Open Sans", txt_rgb = 0xFFFFFF, lsp = 0, kern = 0, align = 1, ol_rgb = 0x000000,
  sh_rgb = 0x000000, bg_on = false, bg_mode = 2, bg_rgb = 0x000000, bg_orgb = 0x000000, bg_ow = 0,
  bg_rad = 0.1, bg_a = 0.5, bg_px = 0.3, bg_py = 0.1, bg_ovr = false, bg_w = 0.8, bg_h = 0.15,
}
local function style(over)
  local t = {}
  for k, v in pairs(BASE_STYLE) do t[k] = v end
  for k, v in pairs(over) do t[k] = v end
  return t
end
M.STYLES = {
  -- Resolve : Semibold, casse normale (Mixed), contour blanc fin, sans ombre
  ["YouTube 16:9"] = style({ face = "Semibold", fcase = 0, ol_rgb = 0xFFFFFF, ol_w = 0.04,
                             sh_on = false, sh_a = 0.75, sh_dx = 0, sh_dy = 0, sh_soft = 0.15,
                             size = 0.0537037, xpos = 0.5, ypos = 0.92 }),
  -- Resolve : Extrabold, All Caps, contour noir exterieur, ombre noire 78 %
  -- MoM etalonne le 04/11 sur une capture REAPER / Resolve (meme sous-titre, rapports au cadre video) :
  -- taille REAPER = taille Resolve x 0,001333 (captures cote a cote, preset MoM taille 30 : 0,0434 -> 13 % trop
  -- grand, 0,0384 -> 2 a 6 % trop petit ; 0,0400 entre les deux, dans la marge de mesure).
  -- Bas du bloc : 0,80 dans Resolve -> ypos 0,83. Contour plus epais (estime a l'oeil).
  ["MoM"]          = style({ face = "Extrabold", fcase = 1, ol_w = 0.08,
                             sh_on = true, sh_a = 0.78, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05,
                             size = 30 * 0.001333, xpos = 0.5, ypos = 0.83 }),
  ["Reels 9:16"]   = style({ face = "Extrabold", fcase = 1, ol_w = 0.06,
                             sh_on = true, sh_a = 0.78, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05,
                             size = 30 * 0.001333, xpos = 0.5, ypos = 0.74 }),   -- Resolve 30 (06/11), meme conversion que MoM
}

-- Piste des titres (19/11) : son propre style de depart, en haut de l'image, plus grand.
-- PROVISOIRE : a regler a l'oeil avec la fenetre de style (Option+T, bouton "Selected track").
M.TITLES_TRACK = "Titles"
M.STYLES["Titles"] = style({ face = "Extrabold", fcase = 1, ol_w = 0.06,
                             sh_on = true, sh_a = 0.78, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05,
                             size = 0.06, xpos = 0.5, ypos = 0.22, wrap = 30 })
-- Titres de la video (21/11) : petits, en haut, ligne du haut fixe (vanc 2), un par format.
-- Enregistres aussi dans les presets de la fenetre de style (chacun peut les adapter et les sauver).
local function title_style(size, ypos, wrap)
  return style({ face = "Extrabold", fcase = 1, ol_w = 0.05, ol_rgb = 0x000000,
                 sh_on = true, sh_a = 0.7, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05,
                 size = size, xpos = 0.5, ypos = ypos, vanc = 2, wrap = wrap })
end
M.STYLES["Titles YouTube"] = title_style(0.042, 0.08, 40)
M.STYLES["Titles MoM"]     = title_style(0.040, 0.08, 36)
M.STYLES["Titles Reels"]   = title_style(0.030, 0.14, 22)
M.TITLE_PRESETS = { "Titles YouTube", "Titles MoM", "Titles Reels" }

-- Preset de style d'apres les caracteres par ligne (MOM 29, Reels 23, YouTube 36).
-- 26 = ancien reglage Reels (avant 06/11/2026) : garde pour les sessions deja faites.
function M.preset_for_chars(n)
  n = tonumber(n)
  if n == 29 then return "MoM" end
  if n == 23 or n == 26 then return "Reels 9:16" end
  return "YouTube 16:9"
end

-- Mots AssemblyAI (transcription.json) : debuts en secondes, tries.
function M.assemblyai_starts(tr)
  local out = {}
  for _, w in ipairs((tr and tr.words) or {}) do
    if w.start then out[#out + 1] = w.start / 1000 end
  end
  table.sort(out)
  return out
end

local function union_sorted(a, b)
  local seen, out = {}, {}
  for _, t in ipairs({ a, b }) do
    for _, v in ipairs(t) do
      if not seen[v] then seen[v] = true; out[#out + 1] = v end
    end
  end
  table.sort(out)
  return out
end

-- Calcul complet (sans REAPER) : srt brut -> sous-titres coupes et recales.
-- d = { srt_text, items, clips, assembly, levels, fps, max_chars }
function M.compute(d)
  local cues = M.parse_srt(d.srt_text)
  if cues[1] and cues[1].start >= 3600 then cues = M.parse_srt(d.srt_text, 3600.0) end
  if d.clips and #d.clips > 0 then
    cues = M.split_on_gaps(cues, M.dub_words(d.clips, d.items), M.SPLIT_GAP, d.max_chars)
  end
  local starts = M.assemblyai_starts(d.assembly)
  if d.levels and #d.levels > 0 then starts = M.sound_onsets(starts, d.levels, M.HOP) end
  if d.clips and #d.clips > 0 then starts = union_sorted(starts, M.block_onsets(d.clips, d.items, M.BLOCK_LEAD)) end
  table.sort(cues, function(a, b) return a.start < b.start end)
  local changed = M.timing_rule(cues, starts, d.fps or 25.0)
  return cues, changed
end

-- ════════════════════ partie REAPER ════════════════════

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

-- Commande courte (ffprobe) : sortie texte (stderr jeté).
local function run_capture(cmd) return PLAT.run(cmd, 15000, true) end

-- ffmpeg (pour ffprobe) : premier present sur le disque (autosync_platform.lua), "" si aucun.
function M.find_ffmpeg() return PLAT.ffmpeg_path("prep_normalize_split") end

local VIDEO_EXT = { mp4 = true, mov = true, m4v = true, mkv = true, avi = true, mxf = true, webm = true }

-- Frequence d'images de la video du projet (ffprobe a cote de ffmpeg), sinon
-- celle du projet, sinon 25.
function M.video_fps(proj, ffmpeg)
  local video
  for i = 0, reaper.CountMediaItems(proj) - 1 do
    local tk = reaper.GetActiveTake(reaper.GetMediaItem(proj, i))
    local src = tk and reaper.GetMediaItemTake_Source(tk)
    local fn = src and reaper.GetMediaSourceFileName(src, "") or ""
    if VIDEO_EXT[(fn:match("%.(%w+)$") or ""):lower()] then video = fn; break end
  end
  if video and ffmpeg and ffmpeg ~= "" then
    local probe = PLAT.ffprobe_for(ffmpeg)
    local f = io.open(probe, "rb")
    if f then
      f:close()
      local out = run_capture(string.format('"%s" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "%s"', probe, video))
      local a, b = (out or ""):match("(%d+)/(%d+)")
      if a and tonumber(b) > 0 then return tonumber(a) / tonumber(b), "video" end
    end
  end
  local fr = reaper.TimeMap_curFrameRate(proj)
  if fr and fr > 0 then return fr, "project" end
  return 25.0, "default"
end

function M.find_track(proj)
  for i = 0, reaper.CountTracks(proj) - 1 do
    local t = reaper.GetTrack(proj, i)
    local _, n = reaper.GetTrackName(t)
    if n == M.TRACK or n == M.OLD_TRACK then return t end
  end
end

-- Script de style de l'auteur, charge sans fenetre.
-- Presets de la fenetre de style (21/11) : un preset ENREGISTRE du meme nom passe avant le style
-- d'AutoSync. Mise a jour unique (STYLES_VERSION) : les presets YouTube / MoM / Reels enregistres
-- prennent les styles AutoSync actuels (les anciens dataient du 15/11), le fichier est sauvegarde avant.
M.STYLES_VERSION = "20261121"
local function presets_file() return reaper.GetResourcePath() .. sep() .. "Data" .. sep() .. "subtitle_styles_v2.lua" end

local function ser_value(v)
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) == "number" then
    if v == math.floor(v) and math.abs(v) < 2^53 then return string.format("%d", v) end
    return string.format("%.17g", v)
  end
  if type(v) == "boolean" then return tostring(v) end
  if type(v) == "table" then
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = {}
    for _, k in ipairs(keys) do
      local kk = type(k) == "string" and k:match("^[%a_][%w_]*$") and k or ("[" .. ser_value(k) .. "]")
      out[#out + 1] = kk .. " = " .. ser_value(v[k])
    end
    return "{ " .. table.concat(out, ", ") .. " }"
  end
  return "nil"
end

function M.update_saved_presets_once()
  if reaper.GetExtState("AutoSync", "styles_version") == M.STYLES_VERSION then return end
  local path = presets_file()
  local ok, data = pcall(dofile, path)
  if ok and type(data) == "table" then
    local f = io.open(path, "rb"); local old = f and f:read("*a"); if f then f:close() end
    if old then local b = io.open(path .. ".avant_" .. M.STYLES_VERSION, "wb"); if b then b:write(old); b:close() end end
    local seen = {}
    for _, p in ipairs(data) do
      if type(p) == "table" and M.STYLES[p.name] and p.name ~= "Titles" then p.style = M.STYLES[p.name]; seen[p.name] = true end
    end
    for _, n in ipairs({ "YouTube 16:9", "MoM", "Reels 9:16" }) do
      if not seen[n] and M.STYLES[n] then data[#data + 1] = { name = n, style = M.STYLES[n] } end
    end
    local items = {}
    for _, p in ipairs(data) do items[#items + 1] = "  { name = " .. string.format("%q", p.name) .. ", style = " .. ser_value(p.style) .. " }" end
    local w = io.open(path, "wb")
    if not w then return end
    w:write("-- Subtitle style presets (Samahita styles " .. M.STYLES_VERSION .. ", then edited in the style window)\nreturn {\n" .. table.concat(items, ",\n") .. "\n}\n")
    w:close()
  end
  reaper.SetExtState("AutoSync", "styles_version", M.STYLES_VERSION, true)
end

-- Presets de titres absents du fichier : ajoutes (jamais remplaces). Fichier absent : cree avec les
-- styles AutoSync (sous-titres + titres), comme le ferait la fenetre de style.
function M.ensure_title_presets()
  local path = presets_file()
  local ok, data = pcall(dofile, path)
  if not ok or type(data) ~= "table" then data = {} end
  local have, added = {}, false
  for _, p in ipairs(data) do if type(p) == "table" then have[p.name] = true end end
  local want = {}
  if #data == 0 then want = { "YouTube 16:9", "MoM", "Reels 9:16" } end
  for _, n in ipairs(M.TITLE_PRESETS) do want[#want + 1] = n end
  for _, n in ipairs(want) do
    if not have[n] and M.STYLES[n] then data[#data + 1] = { name = n, style = M.STYLES[n] }; added = true end
  end
  if not added then return end
  reaper.RecursiveCreateDirectory(reaper.GetResourcePath() .. sep() .. "Data", 0)
  local items = {}
  for _, p in ipairs(data) do items[#items + 1] = "  { name = " .. string.format("%q", p.name) .. ", style = " .. ser_value(p.style) .. " }" end
  local w = io.open(path, "wb")
  if not w then return end
  w:write("-- Subtitle style presets (Samahita, then edited in the style window)\nreturn {\n" .. table.concat(items, ",\n") .. "\n}\n")
  w:close()
end

-- Preset de titres d'apres le format des sous-titres (piste Subtitles) ou le format donne.
function M.titles_preset_for(proj, format)
  local f = format
  if not f then
    local sub = M.find_track(proj or 0)
    f = ""
    if sub then local _, p = reaper.GetSetMediaTrackInfo_String(sub, "P_EXT:AutoSync_subtitle_preset", "", false); f = p or "" end
  end
  f = f:lower()
  if f:find("reel") or f:find("9:16") then return "Titles Reels" end
  if f:find("mom") then return "Titles MoM" end
  return "Titles YouTube"
end

-- Style a poser pour un nom de preset : le preset enregistre s'il existe, sinon le style AutoSync.
function M.style_for(style, name)
  if style and style.preset_names then
    for _, n in ipairs(style.preset_names()) do if n == name then return name end end
  end
  return M.STYLES[name] or name
end

function M.load_style(script_dir)
  pcall(M.update_saved_presets_once)
  pcall(M.ensure_title_presets)
  local path = script_dir .. sep() .. M.STYLE_SCRIPT
  local f = io.open(path, "rb"); if not f then return nil, "style script missing: " .. path end
  f:close()
  SUBSTYLE_AS_LIBRARY = true
  local ok, lib = pcall(dofile, path)
  SUBSTYLE_AS_LIBRARY = nil
  if not ok or type(lib) ~= "table" then return nil, "style script failed: " .. tostring(lib) end
  return lib
end

-- Sous-titres de la piste (items non muets, texte en note), tries.
function M.track_cues(tr)
  local cues = {}
  for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local it = reaper.GetTrackMediaItem(tr, i)
    if reaper.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
      local _, notes = reaper.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      local lines = {}
      for raw in ((notes or ""):gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
        local l = raw:match("^%s*(.-)%s*$")
        if l ~= "" then lines[#lines + 1] = l end
      end
      if #lines > 0 then
        local s = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
        cues[#cues + 1] = { start = s, ["end"] = s + reaper.GetMediaItemInfo_Value(it, "D_LENGTH"), lines = lines }
      end
    end
  end
  return cues
end

function M.write_srt(tr, path)
  local cues = M.track_cues(tr)
  local f = io.open(path, "wb"); if not f then return nil, "cannot write " .. path end
  f:write(M.srt_text(cues)); f:close()
  return #cues
end

-- Etapes 1 a 4. o = { proj, subs_dir, autosync_dir, script_dir, max_chars, ffmpeg }.
-- Renvoie un resume, ou nil et l'erreur. Un seul point d'annulation.
function M.place(o)
  local proj, S = o.proj or 0, sep()
  local srt_path = o.subs_dir .. S .. "subtitles.srt"
  local srt = M.read_file(srt_path)
  if not srt then return nil, "subtitles.srt not found" end
  local tw = M.read_json(o.autosync_dir .. S .. "transcript_words.json")
  local fps, fps_from = M.video_fps(proj, o.ffmpeg)
  local cues, changed = M.compute({
    srt_text = srt,
    items = M.read_json(o.subs_dir .. S .. "dub_items.json") or {},
    clips = tw and tw.dub and tw.dub.clips or nil,
    assembly = M.read_json(o.subs_dir .. S .. "transcription.json"),
    levels = M.wav_levels(o.subs_dir .. S .. "dub_mix.wav", M.HOP),
    fps = fps, max_chars = o.max_chars,
  })
  if #cues == 0 then return nil, "no subtitle in subtitles.srt" end
  local preset = M.preset_for_chars(o.max_chars)

  reaper.Undo_BeginBlock2(proj)
  reaper.PreventUIRefresh(1)
  local tr = M.find_track(proj)
  if not tr then
    reaper.InsertTrackAtIndex(0, false)
    tr = reaper.GetTrack(proj, 0)
    reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", M.TRACK, true)
  end
  for i = reaper.CountTrackMediaItems(tr) - 1, 0, -1 do
    reaper.DeleteTrackMediaItem(tr, reaper.GetTrackMediaItem(tr, i))
  end
  for _, c in ipairs(cues) do
    local it = reaper.AddMediaItemToTrack(tr)
    reaper.SetMediaItemInfo_Value(it, "D_POSITION", c.start)
    reaper.SetMediaItemInfo_Value(it, "D_LENGTH", c["end"] - c.start)
    reaper.GetSetMediaItemInfo_String(it, "P_NOTES", table.concat(c.lines, "\n"), true)
  end
  reaper.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", preset, true)
  reaper.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_chars", tostring(o.max_chars or ""), true)
  local style_err
  local style, err = M.load_style(o.script_dir)
  if style then
    local ok, m = style.apply_on_track(tr, M.style_for(style, preset))
    if not ok then style_err = "style \"" .. preset .. "\" not applied: " .. tostring(m) end
  else
    style_err = err
  end
  reaper.PreventUIRefresh(-1)
  reaper.TrackList_AdjustWindows(false)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(proj, "Samahita: subtitles on track \"" .. M.TRACK .. "\"", -1)

  local n, werr = M.write_srt(tr, srt_path)
  return { cues = #cues, changed = changed, fps = fps, fps_from = fps_from, preset = preset,
           srt = srt_path, written = n, style_error = style_err, write_error = werr }
end

-- Fin de chaine (Shift+Ctrl+G) et fin des sous-titres (Shift+Ctrl+T) 18/11 : la video anglaise
-- ("OCD-...") de la piste Video est remplacee par le plan video ("All video..." / "Plan...", image seule)
-- s'il est dans le dossier du projet ou un sous-dossier. Position, debut de lecture et reglages de
-- l'item gardes ; seule la source change. Renvoie un texte de compte rendu (ou nil si rien a faire).
local SILENT = function(name) name = name:lower():gsub("[%s_%-%.]+", " "); if name:find("%f[%a]all ?titles?%f[%A]") then return false end; return name:find("%f[%a]all ?videos?%f[%A]") ~= nil or name:find("%f[%a]plan") ~= nil end   -- 28/11 : "Plan" n'importe ou, "All titles" jamais   -- 27/11 : "All Video" n'importe ou   -- "All_video" (25/11)
function M.find_plan_video(dir)
  -- video de montage choisie dans la fenetre de la chaine (27/11), si le fichier existe
  local okp, pv = reaper.GetProjExtState(0, "AutoSync_chain", "plan_video")
  if okp == 1 and pv ~= "" then local f = io.open(pv, "rb"); if f then f:close(); return pv end end
  if not dir or dir == "" then return nil end
  local S = sep()
  local skip = { autosync = true, backups = true, peaks = true, autosaves = true, analysis = true, exports = true }
  local cands = {}
  local function scan(d)
    local i = 0
    while true do
      local f = reaper.EnumerateFiles(d, i); if not f then break end
      local ext = (f:match("%.(%w+)$") or ""):lower()
      if VIDEO_EXT[ext] and SILENT(f) then cands[#cands + 1] = { name = f, path = d .. S .. f } end
      i = i + 1
    end
  end
  scan(dir)
  local i = 0
  while true do
    local sd = reaper.EnumerateSubdirectories(dir, i); if not sd then break end
    if not skip[sd:lower()] and sd:sub(1, 1) ~= "." then scan(dir .. S .. sd) end
    i = i + 1
  end
  table.sort(cands, function(x, y)
    local ax = x.name:lower():gsub("[%s_%-%.]+", " "):find("%f[%a]all ?videos?%f[%A]") ~= nil
    local ay = y.name:lower():gsub("[%s_%-%.]+", " "):find("%f[%a]all ?videos?%f[%A]") ~= nil
    if ax ~= ay then return ax end
    return x.name:lower() < y.name:lower()
  end)
  return cands[1] and cands[1].path or nil
end

M.PLAN_TRACK = "Video plan"
-- Fin de chaine (29/11) : la video anglaise RESTE sur la piste Video ; la video de montage est posee
-- sur une piste a part, blanche, volume a zero, juste AU-DESSUS (REAPER affiche la piste du haut), au meme
-- endroit et avec le meme debut de lecture que la video anglaise. Rien a faire si c'est deja fait.
function M.plan_track(proj)
  proj = proj or 0
  for i = 0, reaper.CountTracks(proj) - 1 do
    local t = reaper.GetTrack(proj, i)
    local _, n = reaper.GetTrackName(t)
    if n == M.PLAN_TRACK then return t end
  end
end
function M.video_to_plan(proj)
  proj = proj or 0
  -- chaine : "je n'en ai pas" choisi dans la fenetre -> la video anglaise reste seule (15/12 : plus lie au No stems)
  local okn, ns = reaper.GetProjExtState(proj, "AutoSync_chain", "no_plan_swap")
  if okn == 1 and ns == "1" then return "Video: no editing video chosen, the English video stays on the Video track" end
  local _, fn = reaper.EnumProjects(-1, "")
  local dir = fn and fn:match("(.+)[/\\]")
  local tr
  for i = 0, reaper.CountTracks(proj) - 1 do
    local t = reaper.GetTrack(proj, i)
    local _, n = reaper.GetTrackName(t)
    if n:lower() == "video" then tr = t; break end
  end
  if not tr or reaper.CountTrackMediaItems(tr) == 0 then return nil end
  local pt = M.plan_track(proj)
  if pt and reaper.CountTrackMediaItems(pt) > 0 then return nil end      -- deja fait
  local todo = {}
  for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local it = reaper.GetTrackMediaItem(tr, i)
    local tk = reaper.GetActiveTake(it)
    local src = tk and reaper.GetMediaItemTake_Source(tk)
    local f = src and reaper.GetMediaSourceFileName(src, "") or ""
    local name = basename(f)
    if name ~= "" and not SILENT(name) then todo[#todo + 1] = { it = it, tk = tk, name = name } end
  end
  if #todo == 0 then return nil end
  local plan = M.find_plan_video(dir)
  if not plan then return "Video: no editing video (\"All video\" / \"Plan\") in the folder, " .. todo[1].name .. " kept" end
  reaper.Undo_BeginBlock2(proj)
  if not pt then
    local idx = math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")) - 1
    reaper.InsertTrackAtIndex(idx, true)
    pt = reaper.GetTrack(proj, idx)
    reaper.GetSetMediaTrackInfo_String(pt, "P_NAME", M.PLAN_TRACK, true)
    reaper.SetMediaTrackInfo_Value(pt, "I_CUSTOMCOLOR", reaper.ColorToNative(255, 255, 255) | 0x1000000)
    reaper.SetMediaTrackInfo_Value(pt, "D_VOL", 0)
  end
  for _, x in ipairs(todo) do
    local src = reaper.PCM_Source_CreateFromFile(plan)
    if src then
      local it = reaper.AddMediaItemToTrack(pt)
      local tk = reaper.AddTakeToMediaItem(it)
      reaper.SetMediaItemTake_Source(tk, src)
      reaper.GetSetMediaItemTakeInfo_String(tk, "P_NAME", basename(plan), true)
      local off = reaper.GetMediaItemTakeInfo_Value(x.tk, "D_STARTOFFS")
      reaper.SetMediaItemTakeInfo_Value(tk, "D_STARTOFFS", off)
      reaper.SetMediaItemInfo_Value(it, "D_POSITION", reaper.GetMediaItemInfo_Value(x.it, "D_POSITION"))
      local len = reaper.GetMediaSourceLength(src)
      reaper.SetMediaItemInfo_Value(it, "D_LENGTH", (len and len > off) and (len - off) or reaper.GetMediaItemInfo_Value(x.it, "D_LENGTH"))
    end
  end
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(proj, "Samahita: editing video on a track above the English video", -1)
  return "Video: editing video " .. basename(plan) .. " on the \"" .. M.PLAN_TRACK .. "\" track above " .. todo[1].name
end

-- Piste "Titles" : creee tout en haut (dessinee par-dessus les sous-titres), style "Titles" pose.
-- Renvoie la piste, ou nil et l'erreur. Une piste existante est reprise telle quelle.
function M.titles_track(proj, script_dir, create, preset)
  proj = proj or 0
  for i = 0, reaper.CountTracks(proj) - 1 do
    local t = reaper.GetTrack(proj, i)
    local _, n = reaper.GetTrackName(t)
    if n == M.TITLES_TRACK then return t end
  end
  if not create then return nil end
  local style, err = M.load_style(script_dir)
  if not style then return nil, err end
  reaper.Undo_BeginBlock2(proj)
  reaper.InsertTrackAtIndex(0, false)
  local tr = reaper.GetTrack(proj, 0)
  reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", M.TITLES_TRACK, true)
  preset = preset or M.titles_preset_for(proj)
  reaper.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", preset, true)
  local ok, m = style.apply_on_track(tr, M.style_for(style, preset))
  reaper.TrackList_AdjustWindows(false)
  reaper.Undo_EndBlock2(proj, "Samahita: Titles track", -1)
  if not ok then return tr, "style not applied: " .. tostring(m) end
  return tr
end

-- Nouvelle piste Titles avec un titre VIDE au curseur (29/11, bouton de la fenetre de style Alt+T).
-- Pas encore de piste Titles : "Titles" en haut, avec son style. Sinon copie (sans items, donc meme style) de la
-- piste Titles la plus haute, placee juste au-dessus : "Titles 2", "Titles 3"... Renvoie la piste et l'item.
function M.new_titles_track(proj, script_dir, pos, len)
  proj = proj or 0
  local top, top_i
  for i = 0, reaper.CountTracks(proj) - 1 do
    local t = reaper.GetTrack(proj, i)
    local _, n = reaper.GetTrackName(t)
    if n:lower():match("^titles") then top, top_i = t, i; break end
  end
  reaper.Undo_BeginBlock2(proj)
  local tr, err
  if not top then
    tr, err = M.titles_track(proj, script_dir, true)
    if not tr then reaper.Undo_EndBlock2(proj, "Titles track", -1); return nil, err end
  else
    local used = {}
    for i = 0, reaper.CountTracks(proj) - 1 do local _, n = reaper.GetTrackName(reaper.GetTrack(proj, i)); used[n] = true end
    local num = 2
    while used["Titles " .. num] do num = num + 1 end
    local _, chunk = reaper.GetTrackStateChunk(top, "", false)
    local out, depth = {}, 0
    for line in (chunk .. "\n"):gmatch("(.-)\n") do
      local l = line:match("^%s*(.-)%s*$")
      if depth > 0 then
        if l:sub(1, 1) == "<" then depth = depth + 1 elseif l == ">" then depth = depth - 1 end
      elseif l:match("^<ITEM") then depth = 1
      elseif not l:match("^TRACKID ") and not l:match("^FXID ") then out[#out + 1] = line end
    end
    reaper.InsertTrackAtIndex(top_i, false)
    tr = reaper.GetTrack(proj, top_i)
    reaper.SetTrackStateChunk(tr, table.concat(out, "\n"), false)
    reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "Titles " .. num, true)
  end
  local it = reaper.AddMediaItemToTrack(tr)
  reaper.SetMediaItemInfo_Value(it, "D_POSITION", pos or reaper.GetCursorPosition())
  reaper.SetMediaItemInfo_Value(it, "D_LENGTH", len or 4)
  reaper.GetSetMediaItemInfo_String(it, "P_NOTES", "", true)
  reaper.SelectAllMediaItems(proj, false)
  reaper.SetMediaItemSelected(it, true)
  local style = M.load_style(script_dir)
  if style and style.sync_cues then pcall(style.sync_cues, tr) end
  reaper.TrackList_AdjustWindows(false)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(proj, "New Titles track with an empty title", -1)
  return tr, it, err
end

-- Titre de la video depuis la fenetre AutoSync (21/11) : piste Titles creee si besoin, un item
-- de quelques secondes au debut avec le texte, style du preset de titres du format.
function M.add_title(proj, script_dir, text, preset, pos, len)
  proj = proj or 0
  local tr, err = M.titles_track(proj, script_dir, true, preset)
  if not tr then return nil, err end
  -- relance de la chaine : meme titre deja au debut -> rien a ajouter
  for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local x = reaper.GetTrackMediaItem(tr, i)
    local _, n = reaper.GetSetMediaItemInfo_String(x, "P_NOTES", "", false)
    if n == text and reaper.GetMediaItemInfo_Value(x, "D_POSITION") < 1 then return tr, "already there" end
  end
  reaper.Undo_BeginBlock2(proj)
  local it = reaper.AddMediaItemToTrack(tr)
  reaper.SetMediaItemInfo_Value(it, "D_POSITION", pos or 0)
  reaper.SetMediaItemInfo_Value(it, "D_LENGTH", len or 4)
  reaper.GetSetMediaItemInfo_String(it, "P_NOTES", text, true)
  local style = M.load_style(script_dir)
  if style then pcall(style.sync_cues, tr) end
  reaper.Undo_EndBlock2(proj, "Samahita: video title", -1)
  reaper.UpdateArrange()
  return tr, err
end

-- Action "mettre a jour" : style (texte de secours du Video processor) et SRT
-- depuis la piste, apres des corrections a la main.
function M.refresh(o)
  local proj = o.proj or 0
  local tr = M.find_track(proj)
  if not tr then return nil, "no track \"" .. M.TRACK .. "\"" end
  local _, preset = reaper.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", "", false)
  if not preset or preset == "" then preset = "YouTube 16:9" end
  local style_err
  local style, err = M.load_style(o.script_dir)
  if style then
    reaper.Undo_BeginBlock2(proj)
    local ok, m
    if style.find_fx(tr) < 0 then ok, m = style.apply_on_track(tr, M.style_for(style, preset)) else ok = true; style.sync_cues(tr) end
    reaper.Undo_EndBlock2(proj, "Samahita: update subtitles style", -1)
    if not ok then style_err = "style \"" .. preset .. "\" not applied: " .. tostring(m) end
  else
    style_err = err
  end
  local path = o.subs_dir .. sep() .. "subtitles.srt"
  local n, werr = M.write_srt(tr, path)
  return { srt = path, written = n, style_error = style_err, write_error = werr }
end

-- ════════════════════ recalage apres deplacement du Dub (19/12) ════════════════════
-- Shift+Ctrl+Option+T : les sous-titres suivent les blocs du Dub deplaces / recoupes apres leur
-- creation. Reference = AutoSync/subtitles/dub_items.json (blocs du Dub au moment des sous-titres,
-- reecrit apres chaque recalage). Chaque debut / fin de sous-titre est rattache a un instant du
-- FICHIER audio (source + point de depart du bloc), puis replace la ou cet instant se trouve
-- maintenant. Ensuite, entre deux sous-titres qui n'ont pas bouge du meme ecart : trou de 0 a
-- 2 images -> celui qui a le plus bouge est rallonge jusqu'a l'autre ; chevauchement -> il est
-- raccourci jusqu'a l'autre.
M.REALIGN_NEAR = 1.0        -- s : instant hors de tout bloc (ancienne reference) -> bloc le plus proche a moins de 1 s
M.REALIGN_TRIM = 3.0        -- s : partie du fichier coupee depuis (bloc raccourci) -> bloc le plus proche a moins de 3 s
M.REALIGN_GAP_FRAMES = 2
M.REALIGN_TAIL = 0.25       -- s : parole minimale d'un sous-titre dans un bloc pour que ce bloc le tire

local function src_key(p) return basename(p):lower() end

-- t (timeline, ancienne reference) -> {source, instant dans le fichier}
local function to_source(t, items)
  local best, bd = nil, math.huge
  for _, it in ipairs(items) do
    local a, b = it.position, it.position + it.length
    local d = (t < a) and (a - t) or (t > b) and (t - b) or 0
    if d < bd then best, bd = it, d end
    if d == 0 then break end
  end
  if not best or bd > M.REALIGN_NEAR then return nil end
  local rate = (best.playrate and best.playrate ~= 0) and best.playrate or 1.0
  return src_key(best.source), best.start_offset + (t - best.position) * rate
end

-- {source, instant} -> t dans la timeline actuelle
local function to_timeline(key, s, items)
  local best, bd = nil, math.huge
  for _, it in ipairs(items) do
    if src_key(it.source) == key then
      local rate = (it.playrate and it.playrate ~= 0) and it.playrate or 1.0
      local a, b = it.start_offset, it.start_offset + it.length * rate
      local d = (s < a) and (a - s) or (s > b) and (s - b) or 0
      if d < bd then best, bd = it, d end
      if d == 0 then break end
    end
  end
  if not best or bd > M.REALIGN_TRIM then return nil end
  local rate = (best.playrate and best.playrate ~= 0) and best.playrate or 1.0
  return best.position + (s - best.start_offset) / rate
end

-- Bloc actuel qui est le meme morceau du fichier que l'ancien bloc ob (meme source, plus grand
-- recouvrement dans le fichier ; a defaut le plus proche a moins de REALIGN_TRIM). Les blocs qui se
-- chevauchent (fondus) ne sont donc jamais confondus avec leur voisin.
local function match_block(ob, cur)
  local key = src_key(ob.source)
  local ro = (ob.playrate and ob.playrate ~= 0) and ob.playrate or 1.0
  local a0, b0 = ob.start_offset, ob.start_offset + ob.length * ro
  local best, bo, near, nd = nil, 0, nil, math.huge
  for _, it in ipairs(cur) do
    if src_key(it.source) == key then
      local r = (it.playrate and it.playrate ~= 0) and it.playrate or 1.0
      local a, b = it.start_offset, it.start_offset + it.length * r
      local ov = math.min(b, b0) - math.max(a, a0)
      if ov > bo then best, bo = it, ov end
      local d = (b < a0) and (a0 - b) or (a > b0) and (a - b0) or 0
      if d < nd then near, nd = it, d end
    end
  end
  if best then return best end
  if near and nd <= M.REALIGN_TRIM then return near end
end
-- instant du fichier s (source de cb) -> timeline actuelle, par le bloc actuel cb
local function on_block(cb, s)
  local r = (cb.playrate and cb.playrate ~= 0) and cb.playrate or 1.0
  return cb.position + (s - cb.start_offset) / r
end

-- cues : { {start=, ["end"]=, ...}, ... } (modifies en place). old / cur : blocs du Dub (meme forme que
-- dub_items.json). Renvoie les comptes : moved, lost (audio introuvable), extended, trimmed.
function M.realign_cues(cues, old, cur, fps)
  local st = { moved = 0, lost = 0, extended = 0, trimmed = 0 }
  local EPS = 0.0005
  for _, c in ipairs(cues) do
    local s0, e0 = c.start, c["end"]
    c.delta = 0
    -- Blocs ou le sous-titre a vraiment de la parole (>= REALIGN_TAIL, sinon le plus couvert) : le
    -- debut suit le premier, la fin suit le dernier. Un bout de quelques ms dans le bloc voisin
    -- (sous-titre colle au suivant) ne decide donc pas ou va la fin.
    local first, last, bestA, bestO = nil, nil, nil, 0
    for _, it in ipairs(old) do
      local ov = math.min(e0, it.position + it.length) - math.max(s0, it.position)
      if ov > bestO then bestA, bestO = it, ov end
      if ov >= M.REALIGN_TAIL then
        if not first or it.position < first.position then first = it end
        if not last or it.position + it.length > last.position + last.length then last = it end
      end
    end
    first, last = first or bestA, last or bestA
    local ns, ne, cs, ce
    if first then
      local fb, lb = match_block(first, cur), match_block(last, cur)
      if fb then
        local p = on_block(fb, first.start_offset)                    -- debut de la voix du 1er bloc
        ns = p - (first.position - s0); cs = math.max(ns, p)
      end
      if lb then
        local rl = (last.playrate and last.playrate ~= 0) and last.playrate or 1.0
        local q = on_block(lb, last.start_offset + last.length * rl)  -- fin de la voix du dernier bloc
        ne = q + (e0 - (last.position + last.length)); ce = q
      end
    else
      local k1, x1 = to_source(s0, old)
      ns = k1 and to_timeline(k1, x1, cur)
      local k2, x2 = to_source(e0, old)
      ne = k2 and to_timeline(k2, x2, cur)
    end
    if not ns then
      st.lost = st.lost + 1
    else
      if not ne or ne <= ns then ne = ns + (e0 - s0) end
      c.start, c["end"], c.delta = ns, ne, ns - s0
      c.cs = math.min(cs or ns, ne)                      -- partie avec voix : jamais coupee si on peut
      c.ce = math.max(math.min(ce or ne, ne), c.cs)
      if math.abs(ns - s0) > EPS or math.abs(ne - e0) > EPS then st.moved = st.moved + 1 end
    end
  end
  table.sort(cues, function(a, b) return a.start < b.start end)
  local frame = 1 / ((fps and fps > 0) and fps or 25.0)
  for i = 1, #cues - 1 do
    local a, b = cues[i], cues[i + 1]
    if math.abs(a.delta - b.delta) > EPS then
      local gap = b.start - a["end"]
      if gap > EPS and gap <= M.REALIGN_GAP_FRAMES * frame + EPS then
        -- micro-trou : celui qui a bouge est rallonge jusqu'a l'autre
        if math.abs(b.delta) >= math.abs(a.delta) then b.start = a["end"] else a["end"] = b.start end
        st.extended = st.extended + 1
      elseif gap < -EPS then
        -- chevauchement : on coupe d'abord la marge sans voix (de l'un ou de l'autre), jamais la voix
        local cut
        local ace = a.ce or a["end"]
        local bcs = b.cs or b.start
        if ace <= b.start then cut = b.start                -- la marge de a deborde : a s'arrete ou b commence
        elseif bcs >= a["end"] then cut = a["end"]          -- la marge de b deborde : b commence ou a finit
        elseif ace <= bcs then cut = math.max(b.start, math.min(a["end"], ace))
        else cut = (ace + bcs) / 2 end                       -- les voix se chevauchent : on partage
        a["end"], b.start = cut, cut
        st.trimmed = st.trimmed + 1
      end
    end
  end
  return st
end

-- Blocs actuels de la piste Dub (meme forme que dub_items.json).
function M.dub_track(proj)
  local found = {}
  for i = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, i)
    local _, name = reaper.GetTrackName(tr)
    local l = (name or ""):lower()
    if l == "dub" then return tr end
    if l:find("dub", 1, true) then found[#found + 1] = tr end
  end
  if #found == 1 then return found[1] end
end
function M.dub_rows(tr)
  local rows = {}
  for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local it = reaper.GetTrackMediaItem(tr, i)
    local take = reaper.GetActiveTake(it)
    if take and not reaper.TakeIsMIDI(take) then
      local src = reaper.GetMediaItemTake_Source(take)
      if reaper.GetMediaSourceType(src, "") == "SECTION" then
        local par = reaper.GetMediaSourceParent(src); if par then src = par end
      end
      local fn = reaper.GetMediaSourceFileName(src, "")
      if fn and fn ~= "" then
        rows[#rows + 1] = { position = reaper.GetMediaItemInfo_Value(it, "D_POSITION"),
          length = reaper.GetMediaItemInfo_Value(it, "D_LENGTH"), source = fn,
          start_offset = reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS"),
          take_vol = reaper.GetMediaItemTakeInfo_Value(take, "D_VOL"),
          playrate = reaper.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE") }
      end
    end
  end
  return rows
end
function M.write_dub_rows(rows, path)
  local out = {}
  for _, x in ipairs(rows) do
    out[#out + 1] = string.format('  {"position": %.6f, "length": %.6f, "source": "%s", ' ..
      '"start_offset": %.6f, "take_vol": %.6f, "playrate": %.6f}', x.position, x.length,
      (x.source:gsub("\\", "\\\\"):gsub('"', '\\"')), x.start_offset, x.take_vol or 1, x.playrate or 1)
  end
  local f = io.open(path, "w"); if not f then return nil, "cannot write " .. path end
  f:write("[\n" .. table.concat(out, ",\n") .. "\n]\n"); f:close()
  return true
end

-- Recalage dans REAPER. o = { proj, subs_dir, ffmpeg }. Renvoie les comptes, ou nil et l'erreur.
function M.realign(o)
  local proj, S = o.proj or 0, sep()
  local ref = o.subs_dir .. S .. "dub_items.json"
  local old = M.read_json(ref)
  if not old or #old == 0 then return nil, "no reference of the Dub blocks (" .. ref .. ")" end
  local str = M.find_track(proj)
  if not str or reaper.CountTrackMediaItems(str) == 0 then return nil, "no subtitle on track \"" .. M.TRACK .. "\"" end
  local dtr = M.dub_track(proj)
  if not dtr then return nil, "Dub track not found" end
  local cur = M.dub_rows(dtr)
  if #cur == 0 then return nil, "the Dub track is empty" end
  local cues = {}
  for i = 0, reaper.CountTrackMediaItems(str) - 1 do
    local it = reaper.GetTrackMediaItem(str, i)
    local p = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
    cues[#cues + 1] = { item = it, start = p, ["end"] = p + reaper.GetMediaItemInfo_Value(it, "D_LENGTH") }
  end
  local fps = M.video_fps(proj, o.ffmpeg)
  local st = M.realign_cues(cues, old, cur, fps)
  st.fps, st.total = fps, #cues
  reaper.Undo_BeginBlock2(proj)
  reaper.PreventUIRefresh(1)
  for _, c in ipairs(cues) do
    reaper.SetMediaItemInfo_Value(c.item, "D_POSITION", c.start)
    reaper.SetMediaItemInfo_Value(c.item, "D_LENGTH", math.max(0.01, c["end"] - c.start))
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(proj, "Samahita: subtitles realigned on the Dub", -1)
  M.write_dub_rows(cur, ref)       -- nouvelle reference : un 2e recalage ne decale pas deux fois
  return st
end

return M
