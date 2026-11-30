-- @noindex
-- AutoSync - edition des sous-titres (18/11/2026) : calculs sans REAPER, testables.
--   Shift+Gauche : le texte AVANT la selection (ou le curseur) part a la fin du sous-titre precedent.
--   Shift+Droite : le texte APRES la selection (ou le curseur) part au debut du sous-titre suivant.
--   Shift+Bas    : le sous-titre est coupe en deux au curseur (avant -> partie 1, apres -> partie 2).
--   Puis les sous-titres concernes sont recales sur les mots du doublage (transcription AssemblyAI) :
--     debut = son du premier mot, a l'image, moins 2 images (regle du 28/10, comme timing_rule) ;
--             un debut de bloc AutoSync (+70 ms) dans les 0,3 s avant le mot compte aussi ;
--             jamais sur le sous-titre precedent ;
--     fin   = fin du dernier mot + 0,6 s (comme le serveur), jamais sur le suivant ;
--     ecart de moins de 4 images entre deux sous-titres : le premier est rallonge jusqu'au second.
local M = {}

M.TAIL_S = 0.6        -- fin = dernier mot + 0,6 s (mesure sur les .srt du serveur, 18/11)
M.LEAD_FRAMES = 2
M.JOIN_FRAMES = 4
M.BLOCK_BACK_S = 0.3

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function flat(s) return trim((s:gsub("%s+", " "))) end
local function ulen(s) return utf8.len(s) or #s end
local function round3(x) return math.floor(x * 1000 + 0.5) / 1000 end

-- Une ou deux lignes equilibrees (meme regle que la chaine).
function M.wrap(text, max_chars)
  local t = flat(text)
  if t == "" or ulen(t) <= max_chars then return t end
  local best, best_score
  for pos in t:gmatch("() ") do
    local a, b = t:sub(1, pos - 1), t:sub(pos + 1)
    local m = math.max(ulen(a), ulen(b))
    local score = m + (m > max_chars and 1000 or 0)
    if not best_score or score < best_score then best, best_score = a .. "\n" .. b, score end
  end
  return best or t
end

-- Plus longue ligne des sous-titres (29 MoM, 23 Reels, 36 YouTube).
function M.max_chars(texts, default)
  local m = 0
  for _, t in ipairs(texts) do
    for line in (t .. "\n"):gmatch("([^\n]*)\n") do m = math.max(m, ulen(line)) end
  end
  return m > 0 and m or (default or 29)
end

-- Position (octet, 0 = debut) ramenee a une frontiere de mot : on ne coupe jamais un mot en deux.
-- toward = -1 (vers le debut du mot) ou 1 (vers la fin du mot).
local function snap(text, pos, toward)
  pos = math.max(0, math.min(pos or 0, #text))
  local function inword(p) return p > 0 and p < #text and not text:sub(p, p):match("%s") and not text:sub(p + 1, p + 1):match("%s") end
  while inword(pos) do pos = pos + toward end
  return pos
end

-- Shift+Gauche. text = sous-titre courant, pos = debut de la selection (ou curseur), en octets.
-- Renvoie (nouveau precedent, nouveau courant) ou nil, raison.
function M.move_before(text, pos, prev_text, max_chars)
  if not prev_text then return nil, "first subtitle: no previous one" end
  pos = snap(text, pos, -1)
  local moved, keep = flat(text:sub(1, pos)), flat(text:sub(pos + 1))
  if moved == "" then return nil, "put the cursor (or select) after the words to send back" end
  if keep == "" then return nil, "nothing would stay in this subtitle" end
  return M.wrap(flat(prev_text) .. " " .. moved, max_chars), M.wrap(keep, max_chars)
end

-- Shift+Droite. pos = fin de la selection (ou curseur). Renvoie (nouveau courant, nouveau suivant).
function M.move_after(text, pos, next_text, max_chars)
  if not next_text then return nil, "last subtitle: no next one" end
  pos = snap(text, pos, 1)
  local keep, moved = flat(text:sub(1, pos)), flat(text:sub(pos + 1))
  if moved == "" then return nil, "put the cursor (or select) before the words to send on" end
  if keep == "" then return nil, "nothing would stay in this subtitle" end
  return M.wrap(keep, max_chars), M.wrap(moved .. " " .. flat(next_text), max_chars)
end

-- Shift+Bas : le sous-titre est coupe en deux au curseur. Renvoie (partie 1, partie 2) ou nil, raison.
-- Sans transcription, la coupe dans le temps suit la part de caracteres (frac).
function M.split(text, pos, max_chars)
  pos = snap(text, pos, 1)
  local one, two = flat(text:sub(1, pos)), flat(text:sub(pos + 1))
  if one == "" or two == "" then return nil, "put the cursor between two words (not at the start or the end)" end
  return M.wrap(one, max_chars), M.wrap(two, max_chars), ulen(one) / (ulen(one) + ulen(two))
end

-- Alignement mots du texte <-> mots de la transcription (plus longue sous-suite commune).
-- toks : { {n = mot normalise, cue = k}, ... } ; words : { {s, e, n}, ... }.
-- Renvoie map[i_tok] = i_word.
function M.align(toks, words)
  local n, m = #toks, #words
  local L = {}
  for i = 0, n do L[i] = {}; for j = 0, m do L[i][j] = 0 end end
  for i = n - 1, 0, -1 do
    for j = m - 1, 0, -1 do
      if toks[i + 1].n ~= "" and toks[i + 1].n == words[j + 1][3] then L[i][j] = L[i + 1][j + 1] + 1
      else L[i][j] = math.max(L[i + 1][j], L[i][j + 1]) end
    end
  end
  local map, i, j = {}, 0, 0
  while i < n and j < m do
    if toks[i + 1].n ~= "" and toks[i + 1].n == words[j + 1][3] then map[i + 1] = j + 1; i = i + 1; j = j + 1
    elseif L[i + 1][j] >= L[i][j + 1] then i = i + 1
    else j = j + 1 end
  end
  return map
end

-- Recalage. cues : tous les sous-titres tries { {start, end, text}, ... } (modifies sur place) ;
-- idx : indices concernes (contigus, croissants) ; words : mots { {s, e, norm} } tries ;
-- onset(s) : debut du son pour un mot qui commence a s ; blocks : debuts de blocs AutoSync (+70 ms) ;
-- norm : normalisation des mots. Renvoie la liste des indices modifies et les avertissements.
function M.retime(cues, idx, words, onset, blocks, fps, norm)
  local f = 1 / fps
  local lo, hi = idx[1], idx[#idx]
  local a, b = math.max(1, lo - 1), math.min(#cues, hi + 1)
  local t0, t1 = cues[a].start - 1.5, cues[b]["end"] + 1.5
  local win = {}
  for _, w in ipairs(words) do if w[1] >= t0 and w[1] <= t1 then win[#win + 1] = w end end
  local toks = {}
  for k = a, b do
    for t in cues[k].text:gmatch("%S+") do toks[#toks + 1] = { n = norm(t), cue = k } end
  end
  local map = M.align(toks, win)
  local first, last = {}, {}
  for i, tk in ipairs(toks) do
    local j = map[i]
    if j then
      if not first[tk.cue] then first[tk.cue] = win[j] end
      last[tk.cue] = win[j]
    end
  end
  local warn, changed = {}, {}
  local new = {}
  for _, k in ipairs(idx) do
    if not first[k] then warn[#warn + 1] = string.format("subtitle %d: its words were not found in the dub transcription, times kept", k)
    else
      local s = onset(first[k][1])
      for _, bs in ipairs(blocks or {}) do
        if bs >= s - M.BLOCK_BACK_S and bs < s then s = bs; break end
      end
      s = math.floor(s * fps + 1e-6) / fps - M.LEAD_FRAMES * f
      new[k] = { start = math.max(0, s), last_end = last[k][2] }
    end
  end
  -- debuts : jamais sur un precedent non concerne
  for _, k in ipairs(idx) do
    if new[k] and k > 1 and not new[k - 1] then new[k].start = math.max(new[k].start, cues[k - 1]["end"]) end
  end
  -- debuts : jamais avant la fin du dernier mot du precedent concerne
  for _, k in ipairs(idx) do
    if new[k] and new[k - 1] then new[k].start = math.max(new[k].start, new[k - 1].last_end) end
  end
  -- fins
  for _, k in ipairs(idx) do
    local x = new[k]
    if x then
      local nxt = new[k + 1] and new[k + 1].start or (cues[k + 1] and cues[k + 1].start) or math.huge
      local e = math.min(x.last_end + M.TAIL_S, nxt)
      if nxt < math.huge and nxt - e > 0 and nxt - e < M.JOIN_FRAMES * f - 1e-6 then e = nxt end
      if e <= x.start + 0.05 then e = math.min(x.start + 0.5, nxt) end
      x["end"] = e
    end
  end
  for _, k in ipairs(idx) do
    local x = new[k]
    if x and x["end"] > x.start then
      if math.abs(cues[k].start - x.start) > 1e-4 or math.abs(cues[k]["end"] - x["end"]) > 1e-4 then changed[#changed + 1] = k end
      cues[k].start, cues[k]["end"] = round3(x.start), round3(x["end"])
    end
  end
  -- precedent non concerne : ecart de moins de 4 images -> rallonge jusqu'au premier concerne
  local p = cues[lo - 1]
  if p and new[lo] then
    local gap = cues[lo].start - p["end"]
    if gap > 0 and gap < M.JOIN_FRAMES * f - 1e-6 then p["end"] = cues[lo].start; changed[#changed + 1] = lo - 1 end
  end
  table.sort(changed)
  return changed, warn
end

return M
