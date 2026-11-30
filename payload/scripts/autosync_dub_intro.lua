-- AutoSync - intro technique des doublages IA (TTS), portage Lua de reaper-mcp server/dub_intro.py (11-12/11/2026).
-- Le generateur ajoute avant le vrai texte le titre lu en anglais et des phrases du type
-- « Это технический вступительный тест... Его нужно будет вырезать при монтаже » (OCD-25391 : 16 s).
-- Detection sur la transcription d'AutoSync (AutoSync/transcript_words.json) : les premiers blocs du Dub qui
-- reprennent le titre, contiennent un mot technique ou (doublage en cyrillique) sont entierement en lettres
-- latines forment l'intro ; elle s'arrete au premier bloc qui n'est ni l'un ni l'autre. Au moins un bloc technique
-- est exige, et une pause >= 200 ms avant le premier vrai mot ; sinon rien n'est coupe et le cas est signale.
-- Mots techniques connus : russe seulement (seul cas rencontre).
local M = {}
M.MAX_INTRO_S = 40.0
M.MIN_PAUSE_S = 0.20
M.LEAD_S = 0.07

-- minuscules UTF-8 (latin + cyrillique)
local function lower(s)
  local out = {}
  for _, c in utf8.codes(s) do
    if c >= 0x41 and c <= 0x5A then c = c + 32
    elseif c >= 0x410 and c <= 0x42F then c = c + 32
    elseif c >= 0x400 and c <= 0x40F then c = c + 80 end
    out[#out + 1] = utf8.char(c)
  end
  return table.concat(out)
end

-- Python _norm : minuscules, "-" -> espace, tout ce qui n'est pas lettre/chiffre/_ -> espace, espaces reduits
local function norm(s)
  local out = {}
  for _, c in utf8.codes(lower((s or ""):gsub("-", " "))) do
    local word = (c >= 0x30 and c <= 0x39) or (c >= 0x61 and c <= 0x7A) or c == 0x5F or c >= 0xC0
    out[#out + 1] = word and utf8.char(c) or " "
  end
  return (table.concat(out):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
M.norm = norm

local function words_of(s) local t = {} for w in s:gmatch("%S+") do t[#t + 1] = w end return t end

-- Python TECH : техническ|вступительн|\bтест|настройк|параметр[а-я]* звуч|вырез|монтаж (sans casse)
-- phrase = phrase technique tapee dans la fenetre de la chaine (toute langue, facultative) :
-- un bloc compte comme technique si au moins 60 % de ses mots (2 mots au moins) sont dans la phrase.
local function in_phrase(x, phrase)
  local p = norm(phrase or "")
  if p == "" then return false end
  if x ~= "" and p:find(x, 1, true) and #words_of(x) >= 2 then return true end
  local set = {}
  for _, w in ipairs(words_of(p)) do set[w] = true end
  local w, hit = words_of(x), 0
  if #w < 2 then return false end
  for _, v in ipairs(w) do if set[v] then hit = hit + 1 end end
  return hit / #w >= 0.6
end

function M.is_tech(text, phrase)
  local x = norm(text)
  if in_phrase(x, phrase) then return true end
  for _, k in ipairs({ "техническ", "вступительн", "настройк", "вырез", "монтаж" }) do
    if x:find(k, 1, true) then return true end
  end
  local w = words_of(x)
  for i, v in ipairs(w) do
    if v:sub(1, #"тест") == "тест" then return true end
    if v:sub(1, #"параметр") == "параметр" and w[i + 1] and w[i + 1]:sub(1, #"звуч") == "звуч" then return true end
  end
  -- \bтест au milieu d'un mot apres un caractere non lettre (ex. "x-тест") : deja couvert par norm
  return false
end

-- ressemblance de deux textes (difflib.SequenceMatcher.ratio approche par la plus longue sous-suite commune)
local function chars(s) local t = {} for _, c in utf8.codes(s) do t[#t + 1] = c end return t end
local function ratio(a, b)
  local x, y = chars(a), chars(b)
  if #x + #y == 0 then return 1 end
  local prev = {}
  for j = 0, #y do prev[j] = 0 end
  for i = 1, #x do
    local cur = { [0] = 0 }
    for j = 1, #y do
      cur[j] = (x[i] == y[j]) and prev[j - 1] + 1 or math.max(prev[j], cur[j - 1])
    end
    prev = cur
  end
  return 2 * prev[#y] / (#x + #y)
end

function M.is_title(text, titles)
  local x = norm(text)
  if x == "" then return false end
  for _, title in ipairs(titles) do
    local t = norm(title)
    if t ~= "" and (x:find(t, 1, true) or ratio(x, t) >= 0.8) then return true end
  end
  return false
end

-- bloc entierement en lettres latines (titre lu en anglais) : seulement pour un doublage en cyrillique
function M.latin_only(text)
  local latin, cyr = false, false
  for _, c in utf8.codes(text) do
    if (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) then latin = true end
    if c >= 0x400 and c <= 0x4FF then cyr = true end
  end
  return latin and not cyr
end

local function clips(side)
  local out = {}
  for _, c in ipairs((side or {}).clips or {}) do
    local ws = {}
    for _, w in ipairs(c.words or {}) do if w.src_s then ws[#ws + 1] = w end end
    if #ws > 0 then
      local t, s, e = {}, math.huge, -math.huge
      for _, w in ipairs(ws) do t[#t + 1] = w.w; s = math.min(s, w.src_s); e = math.max(e, w.src_e) end
      out[#out + 1] = { text = table.concat(t, " "), s = s, e = e, proj = (c.position_at_export or 0) + ws[1].s }
    end
  end
  table.sort(out, function(a, b) return a.s < b.s end)
  return out
end

local function r3(x) return math.floor(x * 1000 + 0.5) / 1000 end

-- words = contenu de transcript_words.json ; titles = titres possibles de l'episode ; cyrillic = doublage cyrillique
-- forced (18/11, case Yes de la chaine) : la personne indique qu'il y a une phrase technique ;
-- toutes langues : le premier bloc parle du Dub compte comme technique meme sans mot reconnu.
function M.detect(words, titles, cyrillic, phrase, forced)
  local dub, en = clips(words.dub), clips(words.en)
  if #dub == 0 or #en == 0 then return { found = false, reason = "empty transcription" } end
  local intro, tech = {}, 0
  for _, c in ipairs(dub) do
    if c.s > M.MAX_INTRO_S then break end
    local is_tech = M.is_tech(c.text, phrase) or (forced and #intro == 0)
    if not (is_tech or M.is_title(c.text, titles) or (cyrillic and M.latin_only(c.text))) then break end
    intro[#intro + 1] = c
    if is_tech then tech = tech + 1 end
  end
  local texts = {}
  for _, c in ipairs(intro) do texts[#texts + 1] = c.text end
  if #intro == 0 then return { found = false, reason = "no technical intro" } end
  if tech == 0 then
    return { found = false, ambiguous = true, intro = texts, reason = "the Dub starts with the title, no technical sentence: not cut" }
  end
  if #intro == #dub or intro[#intro].e >= M.MAX_INTRO_S then
    return { found = false, ambiguous = true, intro = texts, reason = "end of the intro not found: not cut" }
  end
  local first = dub[#intro + 1]
  local pause = first.s - intro[#intro].e
  if pause < M.MIN_PAUSE_S then
    return { found = false, ambiguous = true, intro = texts,
             reason = string.format("only %.0f ms of pause before the first real word: not cut", pause * 1000) }
  end
  local lead = math.max(0, math.min(M.LEAD_S, pause / 2))
  return { found = true, intro = texts, first_text = first.text, intro_end_src_s = r3(intro[#intro].e),
           first_word_src_s = r3(first.s), cut_src_s = r3(first.s - lead), en_first_s = r3(en[1].proj),
           lead_s = r3(lead), position = r3(math.max(0, en[1].proj - lead)) }
end

-- item = { position, length, start_offset, playrate } -> { start, end, position } en temps projet
function M.plan_trim(item, d)
  local rate = item.playrate or 1.0
  local start = item.position + (d.cut_src_s - (item.start_offset or 0)) / rate
  local e = item.position + item.length
  if start <= item.position or start >= e then return nil, "cut outside the Dub item" end
  return { start = start, ["end"] = e, position = d.position }
end

-- Titres possibles d'apres le dossier, le projet et le fichier Dub ("OCD-25391 Titre [ru]" -> "Titre")
function M.titles_from(names)
  local out = {}
  for _, n in ipairs(names) do
    n = (n or ""):gsub("%.[%w]+$", ""):gsub("%b[]", ""):gsub("%b()", "")
    n = n:gsub("^%s*%a+[%-_ ]?%d+[%s%-_]*", "")
    n = n:gsub("^%s+", ""):gsub("%s+$", "")
    if #n >= 6 then out[#out + 1] = n end
  end
  return out
end

return M
