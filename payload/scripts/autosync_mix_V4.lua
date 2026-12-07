-- @description Samahita — Mix / QA after sync (Shift+Ctrl+M)
-- @about
--   A lancer apres la synchro AutoSync. Reprend les etapes sans IA de la chaine
--   reaper-mcp (server/episode.py fix_en_lead, server/sync_review.py, qa,
--   cleanup ; regles de l'auteur du 28 au 31/10/2026), en un seul point d'annulation :
--   1. debut anglais bruite : AutoSync cale chaque bloc FR sur le DEBUT de l'item
--      anglais (piste "Dialogue split") - 70 ms. Quand cet item commence par du
--      bruit (premier mot transcrit > 0,4 s apres son debut), le bloc est deplace
--      sur le premier mot - 70 ms, s'il ne chevauche pas le bloc suivant (sinon :
--      marqueur seulement) ;
--   2. revue de synchro : segment anglais (>= 0,5 s) sans aucun doublage en face,
--      ou groupe du doublage sans aucun anglais en face -> marqueur
--      "QA: synchro ? ..." ;
--   3. blocs non cales (piste "Unmatched") : en rouge + marqueur "QA: non cale" ;
--   4. piste "Unmatched" supprimee si elle est vide ;
--   5. rapport QA (AutoSync/rapport_qa.md, comme rapport_qa.md de reaper-mcp) :
--      calage, corrections ci-dessus, niveaux mesures sur un rendu des pistes Dub,
--      Dialogue, Music (stems post-fader, code de rendu repris de reaper-mcp
--      render_stems / render_util ; mesure par CalculateNormalization de REAPER,
--      sans ffmpeg), anglais pendant / hors des blocs FR, points a ecouter.
--   Mixage (reaper-mcp Episode.mix, server/mix.py, config.yaml "mix") :
--   6. seuils ReaComp : lecture de 20 s (master coupe) la ou il y a le plus de
--      doublage, releve de la reduction de gain pendant que le doubleur parle ;
--      Dialogue en pointe (99e centile) 12,5-13,5 dB, Music en moyenne 4 +- 0,7 dB,
--      Dub en pointe 6-7 dB (21/11 ; avant : seuil du modele garde) ; correction a ratio 4, 3 fois
--      au plus, chaque fois re-mesuree ;
--   7. volume du Dialogue : ecart EN sous FR vise = -1,86 x reduction en pointe du
--      Dialogue + 4,1 (sinon -18,5 dB), mesure sur un rendu pendant les blocs FR ;
--      correction bornee a +-12 dB ; le Dub n'est jamais modifie.
--   8. de-ess maison de l'auteur (reaper-mcp server/deess_rules.py) avec De-esser
--      Delta en effet de prise sur le Dub : pose sur les parties sifflantes,
--      paliers (-2,5 / -3,5 Slow / -4,5 Fast selon sifflante - voyelles), plafond
--      (aucune sifflante au-dessus de -1,2 dB, seuil jusqu'a -5), puis marqueurs
--      "QA: sifflante a ecouter". L'analyse (FFT, identique a reaper-mcp) est faite
--      par le moteur AutoSync (--mode sibilance) sur un rendu de la piste Dub.
--   Le rapport QA est fait apres. Mixage et de-ess annulables chacun en un Cmd+Z.
--   A venir : volume de la Music (video de reference).

local r = reaper
local M = {}

M.LEAD = -0.07          -- attaque FR = attaque EN - 70 ms (calage AutoSync)
M.MIN_LEAD_S = 0.4      -- bruit en tete d'item anglais au-dela duquel on recale
M.MIN_ITEM_S = 0.15     -- restes de coupes ignores
M.MIN_EN_S = 0.5        -- interjection anglaise ("Hmm") pas toujours doublee
M.GROUP_GAP_S = 0.15    -- items du doublage separes de moins : un meme groupe
local RED = { 255, 48, 48 }
-- Cibles de mixage (reaper-mcp config.yaml "mix" / "targets")
M.EXCERPT_S = 20.0          -- extrait lu pour relever les compresseurs
M.SPEAKING_GR = 0.3         -- le compresseur du Dub reduit : le doubleur parle
M.DLG_PEAK_GR = 13.5        -- Dialogue : reduction en pointe visee (finals 10,6-14,6)
M.DLG_TOL = 1.0             -- ... jamais au-dessus : 12,5-13,5
M.DUB_PEAK_GR = 7.0         -- Dub : reduction en pointe entre 6 et 7 dB, jamais au-dessus (21/11 : trop compresse ;
M.DUB_TOL = 1.0             -- ... meme regle que le Dialogue ; avant : seuil du modele garde, mesure seule)
-- Compresseur de pointes du Dub (21/11 : le limiteur s'entendait sur les syllabes fortes depuis que le
-- compresseur principal travaille moins) : ReaComp "Dub peak compressor" juste avant le Loudness Limiter,
-- seuil haut, ne retire que 2-3 dB sur les pointes les plus fortes ; le gain du limiteur ne change pas.
M.PEAK_NAME = "Dub peak compressor"
M.PEAK_GR = 3.0             -- reduction en pointe visee, jamais au-dessus (2-3 dB)
M.PEAK_TOL = 1.0
M.PEAK_SET = { Ratio = 4.0, Attack = 3.0, Release = 80.0, Knee = 6.0, ["RMS size"] = 0.0 }   -- ms / dB
-- 07/12 : nouvelle chaine du Dub (script "Dub compressors A+B") : deux ReaComp en serie, sans make-up.
--   A (pointes) : fixe, jamais regle, seulement mesure (rapport) ;
--   B (nivellement) : SEUL reglage, reduction MOYENNE visee 2,5 dB (2-3) pendant la parole.
-- La parole est reperee au niveau de la piste Dub (trames a moins de SPEECH_GATE_DB sous le 95e centile),
-- pas a la reduction du compresseur (avec un B doux, la moyenne aurait ete faussee vers le haut).
-- Seuil de B borne -26 / -16 dB : en butee = voix atypique, a ecouter. Les anciens projets (Compresor +
-- Dub peak compressor) gardent l'ancienne regle.
M.COMP_A_NAME, M.COMP_B_NAME = "Comp A - Peaks", "Comp B - Leveling"
M.B_GR, M.B_TOL = 2.5, 0.5
M.B_THR_MIN, M.B_THR_MAX = -26.0, -16.0
M.SPEECH_GATE_DB = 20.0
-- 23/11 : gain du limiteur FIXE (modele), le mix mesure et alerte seulement (voir limiter_level).
-- Ancienne regle, Limiteur du Dub (22/11) : son Gain etait regle pour que la piste Dub sorte a -15 LUFS-I (rendu mesure,
-- 3 passes au plus) ; le fader du Dub n'est jamais touche. Le niveau ne varie plus d'un episode a l'autre
-- (make-up auto du ReaComp et compresseur de pointes changeaient la sortie : -14,2 / -16,1 sur le meme Dub).
M.DUB_LUFS = -15.0
M.LIM_TOL = 0.3
M.DUB_LUFS_WARN = 1.0      -- 23/11 : gain du limiteur fixe ; alerte si le Dub sort de -15 +- 1 LUFS-I
M.MUS_GR = 2.0              -- Music : reduction moyenne visee 2 dB (09/11/2026 ; avant 4, trop fort)
M.MUS_TOL = 0.5
M.EN_UNDER_FR = -16.5       -- ecart EN sous FR (23/11 : -16,5, l'anglais etait trop peu present ; 21/11 : retour a -18, comme reaper-mcp ; 18/11 : -17 ; avant -18,5)
M.EN_SLOPE, M.EN_INTERCEPT = -1.86, 4.1   -- ecart = pente x reduction en pointe + origine
-- De-ess (reaper-mcp config.yaml "sibilance" / "deess_delta" 03/11)
M.DEESS = {
  fx = "JS: De-esser Delta/deesser_delta.jsfx", fx_match = "De-esser Delta", preset = "De-ess Items",
  thr_param = "Seuil (dB)", speed_param = "Vitesse",          -- Vitesse : 0 Fast, 1 Slow
  band_hz = { 4000, 10000 }, zone_threshold_db = 1.0, min_part_s = 0.4,
  base = { -2.5, 1.0 },                                         -- seuil de depart, Slow (reaper-mcp 11/11 ; 07/11 : -3)
  levels = { { -1.0, -4.5, 0 }, { -2.0, -3.5, 1 } },            -- au-dessus de (dB face aux voyelles), seuil, vitesse (11/11)
  cap_db = -1.2, floor_db = -5.0, cap_passes = 4, listen_db = -3.0,
  -- palier "faible" (21/11, TEST AS01) : partie dont la sifflante la plus forte est deja sous
  -- -3 dB face aux voyelles (mesure apres le De-esser de la piste) -> pas de De-esser en plus.
  -- Ex. 0:05.12 a -11,6 dB descendait a -13,4 (zozotement) ; -3 = seuil "a ecouter" du controle.
  skip_below_db = -3.0,
  -- jamais de morceau de moins de 150 ms : une coupe plus pres d'un bord d'item est sautee et le De-esser
  -- couvre jusqu'au bord (ce bout n'est que du silence) (22/11 : miettes de 50-97 ms a 1:27.8)
  min_piece_s = 0.15,
  -- "ch" (22/11, OCD-15695 V2) : energie vers 2,3-3,2 kHz, sous la bande des "s" et sous les 4 kHz du
  -- De-esser -> rien n'etait fait. Detection moteur (bande 2-4,5 kHz >= graves + 6 dB et >= "s" + 3 dB) ;
  -- traites seulement a partir de -3 dB face aux voyelles, par un 2e De-esser Delta regle a 2,8 kHz.
  ch = { min_low_db = 6.0, min_over_s_db = 3.0 }, ch_freq_hz = 2800, ch_name = "De-ess ch",
  -- REGLE (22/11, essai valide a l'ecoute sur OCD-15695 V2) : coupes au point le plus bas a 150 ms au plus
  -- de chaque "s" / "ch", fondu enchaine de 20 ms : le De-esser couvre le moins de voix possible.
  tight = { search_s = 0.15 }, tight_xfade_s = 0.02, tight_ch_offset_db = 0.0,   -- -1 dB essaye le 22/11 : trop fort
  ch_floor_db = -5.5,   -- "ch" encore au-dessus du plafond : seuil baisse d'1 dB par passe, jamais sous -5,5 (22/11)
}
local function deess_tight() return true end
local SPLIT_XFADE = "_SWS_AWSPLITXFADELEFT"   -- SWS : coupe avec fondu enchaine
local en_target_used   -- cible EN sous FR retenue par le volume du Dialogue (affichee dans le rapport)
local TRACK_SPLIT, TRACK_UNSYNC = "Dialogue split", "Unmatched"

local function round3(x) return math.floor(x * 1000 + 0.5) / 1000 end

-- ── calculs (sans REAPER) ────────────────────────────────────
local function spans(items, min_len)
  local out = {}
  for _, i in ipairs(items) do
    if i["end"] - i.position >= min_len then out[#out + 1] = { i.position, i["end"] } end
  end
  table.sort(out, function(a, b) if a[1] ~= b[1] then return a[1] < b[1] end return a[2] < b[2] end)
  return out
end

local function groups(sp, gap)
  local out = {}
  for _, s in ipairs(sp) do
    local last = out[#out]
    if last and s[1] - last[2] <= gap then last[2] = math.max(last[2], s[2])
    else out[#out + 1] = { s[1], s[2] } end
  end
  return out
end

local function overlap(s, e, sp)
  local t = 0
  for _, x in ipairs(sp) do t = t + math.max(0, math.min(e, x[2]) - math.max(s, x[1])) end
  return t
end

-- Revue de synchro : items {position, end}.
function M.review(en_items, dub_items)
  local en, dub = spans(en_items, M.MIN_EN_S), groups(spans(dub_items, M.MIN_ITEM_S), M.GROUP_GAP_S)
  local en_alone, dub_alone = {}, {}
  for _, x in ipairs(en) do
    if overlap(x[1], x[2], dub) <= 0 then en_alone[#en_alone + 1] = { start = round3(x[1]), ["end"] = round3(x[2]) } end
  end
  for _, x in ipairs(dub) do
    if overlap(x[1], x[2], en) <= 0 then dub_alone[#dub_alone + 1] = { start = round3(x[1]), ["end"] = round3(x[2]) } end
  end
  return { en_without_dub = en_alone, dub_without_en = dub_alone }
end

-- Debut anglais bruite. results : sync_results.json "results" ; clips : en.clips
-- de transcript_words.json ; items : items Dub {id, position, length}.
-- Renvoie [{item, from, to, noise_s, fr, en, skipped}].
function M.en_lead_fixes(results, clips, items)
  local by_id = {}
  for _, c in ipairs(clips or {}) do by_id[c.clip_id] = c end
  local starts = {}
  for _, it in ipairs(items) do if it.length >= M.MIN_ITEM_S then starts[#starts + 1] = it.position end end
  table.sort(starts)
  local out = {}
  for _, b in ipairs(results or {}) do
    local c = by_id[b.en_id]
    if b.status == "matched" and c and c.words and c.words[1] and b.new_position then
      -- item Dub de ce bloc : le plus proche de la position donnee par AutoSync, meme duree
      local it, best
      for _, x in ipairs(items) do
        local d = math.abs(x.position - b.new_position)
        if d < 0.2 and math.abs(x.length - (b.dub_duration or x.length)) < 0.05 and (not best or d < best) then
          it, best = x, d
        end
      end
      local first = c.position_at_export + c.words[1].s
      if it and first - c.position_at_export >= M.MIN_LEAD_S
         and math.abs(it.position - (c.position_at_export + M.LEAD)) <= 0.15 then
        local target = round3(first + M.LEAD)
        local nxt
        for _, s in ipairs(starts) do if s > it.position + 0.01 then nxt = s; break end end
        local row = { item = it, fr = b.dub_id, en = b.en_id, from = round3(it.position), to = target,
                      noise_s = round3(first - c.position_at_export) }
        if nxt and target + it.length > nxt + 0.02 then row.skipped = true end
        out[#out + 1] = row
      end
    end
  end
  return out
end

-- Centile a interpolation lineaire (numpy.percentile).
function M.percentile(v, q)
  local t = {}
  for i, x in ipairs(v) do t[i] = x end
  table.sort(t)
  if #t == 0 then return nil end
  local x = q / 100 * (#t - 1)
  local lo = math.floor(x)
  local hi = math.min(lo + 1, #t - 1)
  return t[lo + 1] + (t[hi + 1] - t[lo + 1]) * (x - lo)
end

-- Debut de la fenetre de `length` s qui contient le plus de doublage (mix.best_window).
function M.best_window(spans, length)
  local best, best_cov = 0.0, -1.0
  for _, a in ipairs(spans) do
    local s0, cov = a[1], 0
    for _, b in ipairs(spans) do cov = cov + math.max(0, math.min(b[2], s0 + length) - math.max(b[1], s0)) end
    if cov > best_cov then best, best_cov = s0, cov end
  end
  return math.max(0.0, best - 0.5)
end

-- Reduction de gain moyenne ("mean") ou en pointe ("peak", 99e centile), mesuree
-- pendant que le doubleur parle (mix.live_metrics). samples = { {[piste] = dB}, ... }.
function M.live_metrics(samples, dub, kinds, gate_db)
  local rows = {}
  if gate_db then
    -- 07/12 (chaine A+B) : parole = niveau de la piste Dub a moins de gate_db sous son 95e centile
    local lv = {}
    for _, s in ipairs(samples) do if s.__lvl then lv[#lv + 1] = s.__lvl end end
    if #lv > 0 then
      local thr = M.percentile(lv, 95) - gate_db
      for _, s in ipairs(samples) do if s.__lvl and s.__lvl >= thr then rows[#rows + 1] = s end end
    end
  else
    for _, s in ipairs(samples) do if math.abs(s[dub] or 0) > M.SPEAKING_GR then rows[#rows + 1] = s end end
  end
  if #rows == 0 then rows = samples end
  local out = {}
  for track, kind in pairs(kinds) do
    local v = {}
    for _, s in ipairs(rows) do if s[track] then v[#v + 1] = math.abs(s[track]) end end
    if #v == 0 then out[track] = 0.0
    elseif kind == "peak" then out[track] = M.percentile(v, 99)
    else local t = 0; for _, x in ipairs(v) do t = t + x end; out[track] = t / #v end
  end
  return out
end

-- Variation du seuil (dB) pour passer de gr_now a gr_target : dGR ~ -dseuil x (1 - 1/ratio).
function M.threshold_step(gr_now, gr_target, ratio)
  return (gr_now - gr_target) / (1 - 1 / (ratio or 4.0))
end

-- Moyenne energetique ponderee par la duree (approximation du LUFS integre sur
-- des fenetres ; reaper-mcp _power_mean). values = { {lufs, duree}, ... }.
function M.power_mean(values)
  local p, d = 0, 0
  for _, v in ipairs(values) do
    if v[1] and v[1] > -70 then p = p + 10 ^ (v[1] / 10) * v[2]; d = d + v[2] end
  end
  if d == 0 then return nil end
  return math.floor(10 * math.log(p / d, 10) * 10 + 0.5) / 10
end

-- Blocs du doublage : items fusionnes a moins de gap s (reaper-mcp _merge).
function M.merge(spans, gap)
  table.sort(spans, function(a, b) return a[1] < b[1] end)
  local out = {}
  for _, s in ipairs(spans) do
    local last = out[#out]
    if last and s[1] <= last[2] + gap then last[2] = math.max(last[2], s[2])
    else out[#out + 1] = { s[1], s[2] } end
  end
  return out
end

local function tc(t)
  if not t then return "?" end
  return string.format("%d:%05.2f", math.floor(t / 60), t % 60)
end

-- ── REAPER ───────────────────────────────────────────────────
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

-- ── Niveaux Music / FX d'apres la video de reference (08/11/2026) ──
-- Tranches de 100 ms (dB). La video anglaise est recalee sur les stems par
-- correlation des enveloppes (decalage cherche a +-5 s sur la premiere minute).
M.REF_HOP = 0.1
M.REF_LAG_MAX_S = 5.0
M.REF_MIN_MATCH = 0.6         -- correspondance minimale video / stems (sinon pas de reglage)
M.MUSIC_SOLO_MIN_S = 3.0      -- moins de musique seule : niveau garde et signale
M.LEVEL_MAX_ADJ = 12.0        -- correction maximale d'un fader (dB)
M.FX_WIN_S = 0.5              -- fenetre ou les effets sont les plus forts

local function pw(db) return 10 ^ (db / 10) end
local function todb(p) return 10 * math.log(math.max(p, 1e-12), 10) end

function M.median(t)
  if #t == 0 then return nil end
  local c = {}; for i, x in ipairs(t) do c[i] = x end
  table.sort(c)
  local n = #c
  return n % 2 == 1 and c[(n + 1) // 2] or (c[n // 2] + c[n // 2 + 1]) / 2
end

-- Decalage (tranches) a appliquer a ref pour coller a mix : ref[k + lag] ~ mix[k].
function M.best_lag(ref, mix, max_lag, span)
  local n = math.min(#mix, span or 600)
  local best, best_c = 0, -math.huge
  for lag = -max_lag, max_lag do
    local sx, sy, sxx, syy, sxy, cnt = 0, 0, 0, 0, 0, 0
    for k = 1, n do
      local y = ref[k + lag]
      if y then
        local x = math.max(mix[k], -80); y = math.max(y, -80)
        sx, sy, sxx, syy, sxy, cnt = sx + x, sy + y, sxx + x * x, syy + y * y, sxy + x * y, cnt + 1
      end
    end
    if cnt > n / 2 then
      local cov = sxy - sx * sy / cnt
      local den = math.sqrt(math.max((sxx - sx * sx / cnt) * (syy - sy * sy / cnt), 1e-12))
      local c = cov / den
      if c > best_c then best, best_c = lag, c end
    end
  end
  return best, best_c
end

-- Tranches de musique seule (reaper-mcp music_solo_mask) : pas de voix EN
-- (< 95e centile - 40 dB), musique presente (> 95e centile - 20 dB), hors blocs
-- FR (+- 0,3 s) ; et, si fx est fourni, pas d'effets (< 95e centile - 30 dB).
function M.music_solo_mask(v, m, fx, fr_spans, hop, margin)
  local n = math.min(#v, #m)
  local tv, tm = M.percentile(v, 95) - 40, M.percentile(m, 95) - 20
  local tf = fx and #fx > 0 and (M.percentile(fx, 95) - 30) or nil
  local mask = {}
  for k = 1, n do
    mask[k] = v[k] < tv and m[k] > tm and (not tf or (fx[k] or -200) < tf)
  end
  for _, sp in ipairs(fr_spans or {}) do
    for k = math.max(1, math.floor((sp[1] - (margin or 0.3)) / hop) + 1),
             math.min(n, math.ceil((sp[2] + (margin or 0.3)) / hop) + 1) do mask[k] = false end
  end
  return mask
end

-- Moindres carres non negatifs : y ~ sum(g[j] * X[j]) (puissances par tranche).
-- Petit nombre de variables : toutes les combinaisons sont essayees.
function M.nnls(X, y)
  local nv, n = #X, #y
  local best, best_res
  for mask = 1, (1 << nv) - 1 do
    local idx = {}
    for j = 1, nv do if mask & (1 << (j - 1)) ~= 0 then idx[#idx + 1] = j end end
    local m = #idx
    local A, b = {}, {}
    for i = 1, m do
      A[i] = {}; b[i] = 0
      for k = 1, n do b[i] = b[i] + X[idx[i]][k] * y[k] end
      for j = 1, m do
        local sum = 0
        for k = 1, n do sum = sum + X[idx[i]][k] * X[idx[j]][k] end
        A[i][j] = sum
      end
    end
    for c = 1, m do                                   -- Gauss avec pivot
      local pv = c
      for i = c + 1, m do if math.abs(A[i][c]) > math.abs(A[pv][c]) then pv = i end end
      A[c], A[pv], b[c], b[pv] = A[pv], A[c], b[pv], b[c]
      if math.abs(A[c][c]) < 1e-30 then goto next_mask end
      for i = c + 1, m do
        local f = A[i][c] / A[c][c]
        for j = c, m do A[i][j] = A[i][j] - f * A[c][j] end
        b[i] = b[i] - f * b[c]
      end
    end
    do
      local g = {}
      for i = m, 1, -1 do
        local sum = b[i]
        for j = i + 1, m do sum = sum - A[i][j] * g[j] end
        g[i] = sum / A[i][i]
      end
      local okp = true
      for i = 1, m do if g[i] < 0 then okp = false end end
      if okp then
        local full = {}
        for j = 1, nv do full[j] = 0 end
        for i = 1, m do full[idx[i]] = g[i] end
        local res = 0
        for k = 1, n do
          local e = y[k]
          for j = 1, nv do e = e - full[j] * X[j][k] end
          res = res + e * e
        end
        if not best_res or res < best_res then best, best_res = full, res end
      end
    end
    ::next_mask::
  end
  return best
end

-- Niveau "actif" (dB) : puissance moyenne des tranches a moins de 30 dB du 95e centile.
function M.active_db(lv)
  if not lv or #lv == 0 then return nil end
  local t = M.percentile(lv, 95) - 30
  local p, n = 0, 0
  for _, x in ipairs(lv) do if x > t then p = p + 10 ^ (x / 10); n = n + 1 end end
  return n > 0 and 10 * math.log(p / n, 10) or nil
end

-- Trous entre items (debut, fin) de "Dialogue split", jusqu'a fin ; bords retires (reaper-mcp gap_zones).
function M.gap_zones(items, fin)
  table.sort(items, function(a, b) return a[1] < b[1] end)
  local out, prev = {}, 0.0
  local list = {}
  for _, it in ipairs(items) do list[#list + 1] = it end
  if fin then list[#list + 1] = { fin, fin } end
  for _, it in ipairs(list) do
    if it[1] - prev >= 2 * M.GAP_EDGE_S + M.GAP_MIN_S then out[#out + 1] = { prev + M.GAP_EDGE_S, it[1] - M.GAP_EDGE_S } end
    prev = math.max(prev, it[2])
  end
  return out
end

-- Elargit les pauses (le niveau du son tranche ensuite) et fusionne celles qui se touchent (reaper-mcp widen).
function M.widen(zones, by, fin)
  local z = {}
  for _, x in ipairs(zones) do z[#z + 1] = { x[1], x[2] } end
  table.sort(z, function(a, b) return a[1] < b[1] end)
  local out = {}
  for _, x in ipairs(z) do
    local a, b = math.max(0, x[1] - by), fin and math.min(fin, x[2] + by) or (x[2] + by)
    if #out > 0 and a <= out[#out][2] then out[#out][2] = math.max(out[#out][2], b)
    else out[#out + 1] = { a, b } end
  end
  return out
end

local function find_track(name)
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n == name then return t end
  end
end

-- Piste Dub : nom exact "Dub", sinon la seule qui contient "dub" (comme Shift+Ctrl+T).
local function find_dub_track()
  local found = {}
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    local l = (n or ""):lower()
    if l == "dub" then return t end
    if l:find("dub", 1, true) then found[#found + 1] = t end
  end
  if #found == 1 then return found[1] end
end

local function track_items(tr)
  local out = {}
  if not tr then return out end
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    local p, l = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemInfo_Value(it, "D_LENGTH")
    out[#out + 1] = { id = it, position = p, length = l, ["end"] = p + l }
  end
  return out
end

-- Retire les marqueurs dont le nom commence par prefix (relance sans doublons).
local function clear_markers(prefix)
  local i = r.CountProjectMarkers(0) - 1
  while i >= 0 do
    local _, isrgn, _, _, name, idx = r.EnumProjectMarkers(i)
    if not isrgn and name:sub(1, #prefix) == prefix then r.DeleteProjectMarker(0, idx, false) end
    i = i - 1
  end
end

local function marker(pos, note) r.AddProjectMarker2(0, false, pos, 0, "QA: " .. note, -1, 0) end

-- ── rendu des stems (repris de reaper-mcp render_stems.lua / render_util.lua) ──
-- Minutage du mix (05/12) : duree de chaque etape, nombre et duree des rendus et des lancements du moteur.
local TM = { t0 = 0, mark = 0, render_s = 0, render_n = 0, engine_s = 0, engine_n = 0, steps = {} }
local function tm_reset()
  local now = reaper.time_precise()
  TM = { t0 = now, mark = now, render_s = 0, render_n = 0, engine_s = 0, engine_n = 0, steps = {} }
end
local function tm_step(name)
  local now = reaper.time_precise()
  TM.steps[#TM.steps + 1] = string.format("%s %.0f s", name, now - TM.mark)
  TM.mark = now
end
local function tm_line()
  return string.format("Timing: %s ; total %.0f s ; %d render(s) %.0f s, %d engine run(s) %.0f s",
    table.concat(TM.steps, ", "), reaper.time_precise() - TM.t0, TM.render_n, TM.render_s, TM.engine_n, TM.engine_s)
end

-- KEPT (05/12) : stems Dub + Dialogue + Music du dernier rendu d'analyse qui les a demandes ; repris par le
-- rapport QA quand ils montrent l'etat final (KEPT.final), au lieu d'un nouveau rendu.
local KEPT = nil
local function drop_kept()
  if KEPT then for _, f in pairs(KEPT.files) do os.remove(f) end end
  KEPT = nil
end

local RENDER_MOST_RECENT = 42230   -- File: Render project, using the most recent render settings, auto-close
local SET_ALL_MEDIA_ONLINE = 40101
local RENDER_NUM = { "RENDER_SETTINGS", "RENDER_BOUNDSFLAG", "RENDER_CHANNELS", "RENDER_SRATE",
  "RENDER_STARTPOS", "RENDER_ENDPOS", "RENDER_TAILFLAG", "RENDER_TAILMS", "RENDER_ADDTOPROJ",
  "RENDER_DITHER", "RENDER_NORMALIZE", "RENDER_NORMALIZE_TARGET", "RENDER_BRICKWALL" }
local RENDER_STR = { "RENDER_FORMAT", "RENDER_FORMAT2", "RENDER_FILE", "RENDER_PATTERN" }

local function list_prefixed(dir, prefix)
  r.EnumerateFiles(dir, -1)
  local out, i = {}, 0
  while true do
    local f = r.EnumerateFiles(dir, i)
    if not f then break end
    if f:sub(1, #prefix + 1) == prefix .. "_" then out[#out + 1] = f end
    i = i + 1
  end
  return out
end

-- Rend les pistes (WAV, post-fader) dans dir ; renvoie { [nom de piste] = chemin } ou nil, erreur.
-- Reglages de rendu et selection de pistes de l'utilisateur restaures dans tous les cas.
local function render_stems(tracks, dir, prefix, srate, master)
  local t_render = r.time_precise()
  local saved = { num = {}, str = {} }
  for _, k in ipairs(RENDER_NUM) do saved.num[k] = r.GetSetProjectInfo(0, k, 0, false) end
  for _, k in ipairs(RENDER_STR) do saved.str[k] = select(2, r.GetSetProjectInfo_String(0, k, "", false)) end
  local sel = {}
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i); sel[#sel + 1] = { t, r.IsTrackSelected(t) }
  end
  local ok, err = pcall(function()
    local want = {}
    for _, t in ipairs(tracks) do want[t] = true end
    for _, x in ipairs(sel) do r.SetTrackSelected(x[1], want[x[1]] == true) end
    local num = { RENDER_SETTINGS = (master == "both") and 1 or (master and 0 or 3), RENDER_BOUNDSFLAG = 1, RENDER_ADDTOPROJ = 0, RENDER_NORMALIZE = 0,
                  RENDER_TAILFLAG = 0, RENDER_SRATE = srate or 0, RENDER_CHANNELS = 2, RENDER_DITHER = 16 }
    for k, v in pairs(num) do r.GetSetProjectInfo(0, k, v, true) end   -- 3 = pistes selectionnees en stems
    r.GetSetProjectInfo_String(0, "RENDER_FORMAT", "evaw", true)
    r.GetSetProjectInfo_String(0, "RENDER_FORMAT2", "", true)
    r.GetSetProjectInfo_String(0, "RENDER_FILE", dir, true)
    r.GetSetProjectInfo_String(0, "RENDER_PATTERN", (master and master ~= "both") and (prefix .. "_master") or (prefix .. "_$track"), true)
    -- REAPER en arriere-plan : audio ferme ou medias hors ligne -> rendu silencieux
    if r.Audio_IsRunning() == 0 then r.Audio_Init() end
    if r.Audio_IsRunning() == 0 then error("REAPER's audio engine does not start: render cancelled") end
    if (r.kbd_getTextFromCmd(SET_ALL_MEDIA_ONLINE, 0) or ""):lower():find("set all media online", 1, true) then
      r.Main_OnCommand(SET_ALL_MEDIA_ONLINE, 0)
    end
    r.Main_OnCommand(RENDER_MOST_RECENT, 0)
  end)
  for k, v in pairs(saved.num) do r.GetSetProjectInfo(0, k, v, true) end
  for k, v in pairs(saved.str) do r.GetSetProjectInfo_String(0, k, v, true) end
  for _, x in ipairs(sel) do r.SetTrackSelected(x[1], x[2]) end
  TM.render_n = TM.render_n + 1; TM.render_s = TM.render_s + (r.time_precise() - t_render)
  if not ok then return nil, err end
  local files = {}
  for _, f in ipairs(list_prefixed(dir, prefix)) do
    local name = f:sub(#prefix + 2):gsub("%.[^.]*$", "")
    files[name] = dir .. sep() .. f
  end
  return files
end

-- LUFS integre (normalizeTo 0) ou crete vraie (3) d'un fichier, sur [s, e] (0, 0 = tout).
local function measure(path, kind, s, e)
  local src = r.PCM_Source_CreateFromFile(path)
  if not src then return nil end
  local g = r.CalculateNormalization(src, kind, 0, s or 0, e or 0)
  r.PCM_Source_Destroy(src)
  if not g or g <= 0 or g > 1e6 then return nil end   -- silence
  if math.abs(g - 1) < 1e-9 then return nil end        -- fichier muet : REAPER renvoie 1 (0 dB), pas une mesure
  return math.floor(-20 * math.log(g, 10) * 10 + 0.5) / 10
end

-- Niveaux pendant les blocs FR (Dub, Dialogue) et hors blocs (Dialogue), sur des stems rendus.
local function block_levels(fdub, fdlg, dub_tr)
  local spans = {}
  for _, it in ipairs(track_items(dub_tr)) do spans[#spans + 1] = { it.position, it["end"] } end
  local blocks = M.merge(spans, 0.3)
  local vin, vfr, vout = {}, {}, {}
  for i, b in ipairs(blocks) do
    if b[2] - b[1] >= 0.4 then
      if fdub then vfr[#vfr + 1] = { measure(fdub, 0, b[1], b[2]), b[2] - b[1] } end
      if fdlg then vin[#vin + 1] = { measure(fdlg, 0, b[1], b[2]), b[2] - b[1] } end
    end
    local n = blocks[i + 1]
    if n and fdlg and n[1] - b[2] >= 0.4 then vout[#vout + 1] = { measure(fdlg, 0, b[2], n[1]), n[1] - b[2] } end
  end
  return M.power_mean(vfr), M.power_mean(vin), M.power_mean(vout)
end

local function qa_report(adir, dub_tr, res, steps, mix_lines)
  local dlg_tr, mus_tr = find_track("Dialogue"), find_track("Music")
  local tracks, names = { dub_tr }, {}
  if dlg_tr then tracks[#tracks + 1] = dlg_tr end
  if mus_tr then tracks[#tracks + 1] = mus_tr end
  for _, t in ipairs(tracks) do local _, n = r.GetTrackName(t); names[t] = n end
  local qdir = adir .. "qa"
  r.RecursiveCreateDirectory(qdir, 0)
  local prefix = "qa-" .. os.date("%H%M%S")
  local files, err
  local have = KEPT and KEPT.final
  if have then for _, t in ipairs(tracks) do if not KEPT.files[names[t]] then have = false end end end
  if have then files = KEPT.files; KEPT = nil                -- rendu de la derniere analyse du de-ess (05/12)
  else drop_kept(); files, err = render_stems(tracks, qdir, prefix) end

  local L = {}
  local function add(x) L[#L + 1] = x end
  local _, projfn = r.EnumProjects(-1, "")
  add("# QA report — " .. ((projfn or ""):match("([^/\\]+)$") or "project"))
  add(""); add("_Generated " .. os.date("%Y-%m-%d %H:%M") .. " by Samahita (Shift+Ctrl+M)._"); add("")
  add("## Sync (Samahita)"); add("")
  local s = res and res.summary
  if s then
    add(string.format("- %s / %s dub blocks matched, %s unmatched (model %s, %s)",
      tostring(s.matched), tostring(s.total_dub), tostring(s.unmatched), tostring(s.model), tostring(s.language)))
  else
    add("- no Samahita results found in this project")
  end
  for _, l in ipairs(steps) do add("- " .. l) end
  if mix_lines and #mix_lines > 0 then
    add(""); add("## Mix (applied, one Cmd+Z undoes it)"); add("")
    for _, l in ipairs(mix_lines) do add("- " .. l) end
  end

  add(""); add("## Levels"); add("")
  local fr_in, en_in, en_out
  if not files then
    add("Measurement skipped: " .. tostring(err))
  else
    add("| Track | LUFS-I | True peak |"); add("|---|---|---|")
    for _, t in ipairs(tracks) do
      local f = files[names[t]]
      add(string.format("| %s | %s | %s dBTP |", names[t], tostring(f and measure(f, 0) or "?"),
        tostring(f and measure(f, 3) or "?")))
    end
    fr_in, en_in, en_out = block_levels(files[names[dub_tr]], dlg_tr and files[names[dlg_tr]], dub_tr)
    add("")
    add(string.format("- English **during** the French blocks: %s LUFS ; **outside**: %s LUFS", tostring(en_in), tostring(en_out)))
    add("  _(\"outside\" = mostly pauses between French sentences: indicative.)_")
    add(string.format("- English under French (during the blocks): %s dB (target %.1f dB%s)",
      (en_in and fr_in) and string.format("%.1f", en_in - fr_in) or "?", en_target_used or M.EN_UNDER_FR,
      " ± 2"))
    for _, f in pairs(files) do os.remove(f) end   -- stems temporaires
  end

  add(""); add("## To listen to first"); add("")
  local marks = {}
  for i = 0, r.CountProjectMarkers(0) - 1 do
    local _, isrgn, pos, _, name = r.EnumProjectMarkers(i)
    if not isrgn and name:sub(1, 4) == "QA: " then marks[#marks + 1] = { pos, name:sub(5) } end
  end
  table.sort(marks, function(a, b) return a[1] < b[1] end)
  if #marks == 0 then add("- nothing flagged") end
  for _, m in ipairs(marks) do add("- " .. tc(m[1]) .. " — " .. m[2]) end
  add("")

  local path = adir .. "rapport_qa.md"
  local f = io.open(path, "wb")
  if f then f:write(table.concat(L, "\n")); f:close() end
  return path, files ~= nil
end

-- ── de-ess (reaper-mcp server/deess_rules.py) ──
local function file_exists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end

-- Moteur AutoSync : fige d'abord, sinon Python d'AutoSync + sync_matcher_V2.py (meme ordre que Shift+Ctrl+T).
local function engine_cmd()
  local eng = PLAT.find_engine({ script_dir() })
  if eng then return '"' .. eng .. '"' end
  local py = "python3"
  local f = io.open(PLAT.join(PLAT.autosync_dir(), "autosync_config.json"), "r")
  if f then
    local v = f:read("*a"):match('"python_cmd"%s*:%s*"([^"]*)"'); f:close()
    if v and v ~= "" then py = v end
  end
  local m = script_dir() .. sep() .. "sync_matcher_V2.py"
  if file_exists(m) then return string.format('"%s" "%s"', py, m) end
end

local function run_wait(cmd) return PLAT.run(cmd, 600000) or "" end

local function jstr(x) return '"' .. tostring(x):gsub('\\', '\\\\'):gsub('"', '\\"') .. '"' end
local function to_json(v)
  if type(v) == "table" then
    if #v > 0 or next(v) == nil then
      local t = {}; for i, x in ipairs(v) do t[i] = to_json(x) end
      return "[" .. table.concat(t, ",") .. "]"
    end
    local t = {}
    for k, x in pairs(v) do t[#t + 1] = jstr(k) .. ":" .. to_json(x) end
    return "{" .. table.concat(t, ",") .. "}"
  elseif type(v) == "string" then return jstr(v)
  elseif type(v) == "boolean" then return tostring(v)
  else return string.format("%.6f", v) end
end

local function take_delta(it)
  local tk = r.GetActiveTake(it)
  if not tk then return nil end
  for i = 0, r.TakeFX_GetCount(tk) - 1 do
    local _, n = r.TakeFX_GetFXName(tk, i, "")
    local _, rn = r.TakeFX_GetNamedConfigParm(tk, i, "renamed_name")
    if n:find(M.DEESS.fx_match, 1, true) and rn ~= M.DEESS.ch_name then return tk, i end   -- l'instance "ch" a part
  end
end

local function delta_param(tk, fx, name)
  for i = 0, r.TakeFX_GetNumParams(tk, fx) - 1 do
    local _, n = r.TakeFX_GetParamName(tk, fx, i, "")
    if n == name then return i end
  end
end

local function get_setting(it)
  local tk, fx = take_delta(it)
  if not tk then return nil end
  local pt, ps = delta_param(tk, fx, M.DEESS.thr_param), delta_param(tk, fx, M.DEESS.speed_param)
  return pt and r.TakeFX_GetParam(tk, fx, pt) or M.DEESS.base[1], ps and r.TakeFX_GetParam(tk, fx, ps) or M.DEESS.base[2]
end

local function apply_setting(it, thr, speed)
  local tk, fx = take_delta(it)
  if not tk then return end
  local pt, ps = delta_param(tk, fx, M.DEESS.thr_param), delta_param(tk, fx, M.DEESS.speed_param)
  if pt then r.TakeFX_SetParam(tk, fx, pt, thr) end
  if ps then r.TakeFX_SetParam(tk, fx, ps, speed) end
end

-- Coupe avec fondu enchaine (SWS) ; renvoie l'item de droite (reaper-mcp util.split_xfade).
-- Renvoie nil (sans erreur) si la coupe tombe au bord de l'item ou ne cree rien (21/11 :
-- "split with crossfade at 29.667 s: no item created" arretait tout le de-ess sur un item de 42 ms).
local function split_xfade(item, at)
  local ipos = r.GetMediaItemInfo_Value(item, "D_POSITION")
  local iend = ipos + r.GetMediaItemInfo_Value(item, "D_LENGTH")
  if at <= ipos + M.DEESS.min_piece_s or at >= iend - M.DEESS.min_piece_s then return nil end
  local cmd = r.NamedCommandLookup(SPLIT_XFADE)
  if not cmd or cmd == 0 then error("SWS action " .. SPLIT_XFADE .. " not found: is SWS installed?") end
  local track = r.GetMediaItem_Track(item)
  local before = {}
  for i = 0, r.CountTrackMediaItems(track) - 1 do before[r.GetTrackMediaItem(track, i)] = true end
  local cursor = r.GetCursorPosition()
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
  r.SetEditCurPos(cursor, false, false)
  if not right then right = r.SplitMediaItem(item, at) end   -- repli : coupe simple de REAPER
  if right and deess_tight() then                              -- essai : fondu enchaine de 20 ms
    local xf = M.DEESS.tight_xfade_s
    local lpos = r.GetMediaItemInfo_Value(item, "D_POSITION")
    local rpos = r.GetMediaItemInfo_Value(right, "D_POSITION")
    r.SetMediaItemInfo_Value(item, "D_LENGTH", rpos + xf - lpos)
    r.SetMediaItemInfo_Value(item, "D_FADEOUTLEN", 0); r.SetMediaItemInfo_Value(item, "D_FADEOUTLEN_AUTO", xf)
    r.SetMediaItemInfo_Value(right, "D_FADEINLEN", 0); r.SetMediaItemInfo_Value(right, "D_FADEINLEN_AUTO", xf)
  end
  return right
end

-- Pose De-esser Delta ("De-ess Items") sur la partie [s, e] de l'item (reaper-mcp deess_part).
local function deess_part(item, s, e)
  local pos, len = r.GetMediaItemInfo_Value(item, "D_POSITION"), r.GetMediaItemInfo_Value(item, "D_LENGTH")
  if s >= e or e <= pos or s >= pos + len or take_delta(item) then return false end
  local EDGE = M.DEESS.min_piece_s
  local mid = item
  if s > pos + EDGE then mid = split_xfade(item, s) or item end   -- coupe impossible : tout l'item
  if e < pos + len - EDGE then split_xfade(mid, e) end
  local tk = r.GetActiveTake(mid)
  local fxi = r.TakeFX_AddByName(tk, M.DEESS.fx, -1)
  if fxi < 0 then error("REAPER does not find the plug-in " .. M.DEESS.fx) end
  r.TakeFX_SetPreset(tk, fxi, M.DEESS.preset)
  return true
end

-- Dernieres analyses de sifflantes par etape (place, levels, cap, check), resumees dans sibilance.txt.
local SIB = {}
local function mmss(t) return string.format("%d:%06.3f", math.floor(t / 60), t % 60) end
local function write_sib_summary(qdir)
  local f = io.open(qdir .. sep() .. "sibilance.txt", "wb")
  if not f then return end
  f:write("Sibilants of the Dub track: level of each sibilant (4-10 kHz peak) minus the vowels, in dB.\n",
          "0 = as loud as the vowels. Times = project timeline.\n")
  local names = { place = "1. Before de-ess (items without De-esser yet)", levels = "2. With De-esser at the start setting (-2.5 dB Slow)",
                  cap = "3. After the levels (last cap pass)", check = "4. Final (after the whole de-ess)" }
  for _, st in ipairs({ "ch", "check" }) do              -- "ch" (2-4,5 kHz) : avant / apres traitement (22/11)
    local o = SIB[st]
    if o then
      f:write("\n", st == "ch" and "\"ch\" sounds (2-4.5 kHz), before their De-esser (treated from -3 dB)" or "\"ch\" sounds, final",
              string.format("   (vowels %.1f dBFS)\n", o.vowels_dbfs or 0))
      local zs = {}
      for _, it in ipairs(o.items or {}) do for _, z in ipairs(it.ch_zones or {}) do zs[#zs + 1] = z end end
      table.sort(zs, function(a, b) return a[1] < b[1] end)
      for _, z in ipairs(zs) do f:write(string.format("  %s - %s   %5.1f dB%s\n", mmss(z[1]), mmss(z[2]), z[3], z[3] >= M.DEESS.skip_below_db and "" or "   (left alone)")) end
      if #zs == 0 then f:write("  (none)\n") end
    end
  end
  for _, st in ipairs({ "place", "levels", "cap", "check" }) do
    local o = SIB[st]
    if o then
      f:write("\n", names[st], string.format("   (vowels %.1f dBFS)\n", o.vowels_dbfs or 0))
      local zs = {}
      for _, it in ipairs(o.items or {}) do for _, z in ipairs(it.zones or {}) do zs[#zs + 1] = z end end
      table.sort(zs, function(a, b) return a[1] < b[1] end)
      for _, z in ipairs(zs) do f:write(string.format("  %s - %s   %5.1f dB\n", mmss(z[1]), mmss(z[2]), z[3])) end
      if #zs == 0 then f:write("  (none)\n") end
    end
  end
  f:close()
end

-- Rendu du Dub (48 kHz) + analyse par le moteur. Renvoie la table des items analyses (memes indices).
local function analyse(dub_tr, qdir, stage, items, keep)
  local tracks = { dub_tr }
  for _, t in ipairs(keep or {}) do tracks[#tracks + 1] = t end
  local files, err = render_stems(tracks, qdir, "sib-" .. stage .. "-" .. os.date("%H%M%S"), 48000)
  if not files then error("render: " .. tostring(err)) end
  local _, dub_name = r.GetTrackName(dub_tr)
  local stem = files[dub_name]
  if not stem then error("render: Dub stem missing") end
  local rows = {}
  for i, it in ipairs(items) do rows[i] = { id = i, position = it.position, ["end"] = it["end"] } end
  local base = qdir .. sep() .. "sib-" .. stage
  local fi = io.open(base .. "-items.json", "wb"); fi:write(to_json(rows)); fi:close()
  local cfg = { stage = stage, band_hz = M.DEESS.band_hz, zone_threshold_db = M.DEESS.zone_threshold_db,
                min_part_s = M.DEESS.min_part_s, base = M.DEESS.base, levels = M.DEESS.levels, ch = M.DEESS.ch,
                tight = deess_tight() and M.DEESS.tight or nil }
  local fc = io.open(base .. "-config.json", "wb"); fc:write(to_json(cfg)); fc:close()
  local eng = engine_cmd()
  if not eng then os.remove(stem); error("Samahita engine not found") end
  local t_eng = r.time_precise()
  local log = run_wait(string.format('%s --mode sibilance --sib-stem "%s" --sib-items "%s" --sib-config "%s" --sib-out "%s"',
    eng, stem, base .. "-items.json", base .. "-config.json", base .. "-out.json"))
  TM.engine_n = TM.engine_n + 1; TM.engine_s = TM.engine_s + (r.time_precise() - t_eng)
  if keep then drop_kept(); KEPT = { files = files, final = false }
  else for _, f in pairs(files) do os.remove(f) end end
  local lib = dofile(script_dir() .. sep() .. "autosync_subtitles_lib.lua")
  local out = lib.read_json(base .. "-out.json")
  for _, x in ipairs({ "-items.json", "-config.json" }) do os.remove(base .. x) end
  -- analyse gardee (21/11) : AutoSync/qa/sibilance_<etape>.json + resume sibilance.txt
  local keep = qdir .. sep() .. "sibilance_" .. stage .. ".json"
  os.remove(keep); os.rename(base .. "-out.json", keep)
  if not out then error("analysis failed: " .. log:sub(-300)) end
  SIB[stage] = out
  return out
end

-- Analyse reprise (05/12) : quand une passe n'a rien change, le son et les items sont ceux de l'etape suivante.
local function same_items(a, b)
  if not a or not b or #a ~= #b then return false end
  for i = 1, #a do
    if math.abs(a[i].position - b[i].position) > 1e-6 or math.abs(a[i]["end"] - b[i]["end"]) > 1e-6 then return false end
  end
  return true
end
local function reuse(qdir, from, to, out)
  SIB[to] = out
  local fi = io.open(qdir .. sep() .. "sibilance_" .. from .. ".json", "rb")
  if fi then
    local data = fi:read("*a"); fi:close()
    local fo = io.open(qdir .. sep() .. "sibilance_" .. to .. ".json", "wb")
    if fo then fo:write(data); fo:close() end
  end
  return out
end

-- 07/12 : relance du mix : De-esser Delta de prise d'un mix precedent retires et coupes recollees.
-- Appele AVANT la mesure des compresseurs (avant : au debut du de-ess, les compresseurs etaient
-- donc mesures avec les anciens De-esser encore en place), puis encore au de-ess (ne trouve plus rien).
local function deess_reset(dub_tr)
  local D = M.DEESS
  local lines = {}
  -- 0. relance : les De-esser Delta de prise (parties d'items) d'un mix precedent sont retires, tout est
  --    redecide (22/11). Le De-esser de la PISTE n'est pas touche (c'est un FX de piste).
  local removed = 0
  for _, it in ipairs(track_items(dub_tr)) do
    for t = 0, r.CountTakes(it.id) - 1 do
      local tk = r.GetTake(it.id, t)
      if tk then
        for i = r.TakeFX_GetCount(tk) - 1, 0, -1 do
          local _, n = r.TakeFX_GetFXName(tk, i, "")
          if n:find(D.fx_match, 1, true) then r.TakeFX_Delete(tk, i); removed = removed + 1 end
        end
      end
    end
  end
  if removed > 0 then lines[#lines + 1] = string.format("De-ess: %d De-esser(s) from a previous mix removed, all decided again", removed) end
  -- coupes d'un de-ess precedent recollees (22/11) : deux items voisins du meme fichier, meme vitesse,
  -- meme gain, bout a bout dans le fichier source (meme ecart position / source) et qui se touchent ou se
  -- chevauchent -> un seul item. Les parties deplacees ou accelerees par R8 ne sont jamais recollees.
  local healed = 0
  local its = track_items(dub_tr)
  table.sort(its, function(a, b) return a.position < b.position end)
  local function info(it)
    local tk = r.GetActiveTake(it); if not tk then return nil end
    local src = r.GetMediaItemTake_Source(tk)
    return { tk = tk, file = src and r.GetMediaSourceFileName(src, "") or "",
             rate = r.GetMediaItemTakeInfo_Value(tk, "D_PLAYRATE"), so = r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"),
             tvol = r.GetMediaItemTakeInfo_Value(tk, "D_VOL"), ivol = r.GetMediaItemInfo_Value(it, "D_VOL"),
             pos = r.GetMediaItemInfo_Value(it, "D_POSITION"), len = r.GetMediaItemInfo_Value(it, "D_LENGTH") }
  end
  local function same(A, B)
    return A and B and A.file ~= "" and A.file == B.file and math.abs(A.rate - B.rate) < 1e-6
      and math.abs(A.tvol - B.tvol) < 1e-4 and math.abs(A.ivol - B.ivol) < 1e-4
      and math.abs((A.pos - A.so / A.rate) - (B.pos - B.so / B.rate)) < 0.001
  end
  local again = true
  while again do                                    -- les morceaux d'une partie peuvent etre intercales
    again = false
    for i = 1, #its do
      local A = info(its[i].id)
      for j = 1, #its do
        if i ~= j then
          local B = info(its[j].id)
          if same(A, B) and B.pos >= A.pos - 1e-6 and B.pos <= A.pos + A.len + 0.001 then
            local a, b2 = its[i].id, its[j].id
            if B.pos + B.len > A.pos + A.len then
              r.SetMediaItemInfo_Value(a, "D_LENGTH", B.pos + B.len - A.pos)
              for _, key in ipairs({ "D_FADEOUTLEN", "D_FADEOUTLEN_AUTO", "C_FADEOUTSHAPE", "D_FADEOUTDIR" }) do
                r.SetMediaItemInfo_Value(a, key, r.GetMediaItemInfo_Value(b2, key))
              end
            end
            r.DeleteTrackMediaItem(dub_tr, b2)
            table.remove(its, j)
            healed = healed + 1
            again = true
            break
          end
        end
      end
      if again then break end
    end
  end
  if healed > 0 then lines[#lines + 1] = string.format("De-ess: %d cut(s) from a previous de-ess healed (pieces glued back)", healed) end
  return lines
end
-- Etape 8 complete (synchrone), dans un seul bloc d'annulation. Renvoie des lignes de rapport.
local function run_deess(dub_tr, qdir)
  local D = M.DEESS
  local lines = {}
  SIB = {}
  local placed, isolated, set_items, capped, skipped = 0, 0, 0, 0, 0
  local qa_keep = {}                                   -- pistes du rapport QA, rendues avec la derniere analyse
  for _, nm in ipairs({ "Dialogue", "Music" }) do local t = find_track(nm); if t then qa_keep[#qa_keep + 1] = t end end
  local reused = 0
  KEPT = nil
  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  local ok, err = pcall(function()
    for _, l in ipairs(deess_reset(dub_tr)) do lines[#lines + 1] = l end
    lines[#lines + 1] = "De-ess: tight cuts at the lowest point within 150 ms of each \"s\" / \"ch\", 20 ms crossfades"
    -- 1. pose sur les parties sifflantes des items sans De-esser Delta
    local todo = {}
    for _, it in ipairs(track_items(dub_tr)) do
      if not take_delta(it.id) and it.length >= 0.3 then todo[#todo + 1] = it end
    end
    if #todo > 0 then
      local res = analyse(dub_tr, qdir, "place", todo)
      for i, it in ipairs(todo) do
        local parts, zones = res.items[i].parts, res.items[i].zones or {}
        for k = #parts, 1, -1 do                       -- de droite a gauche
          local lo, hi, top = parts[k][1], parts[k][2], nil
          for _, z in ipairs(zones) do
            if z[2] >= lo and z[1] <= hi and (not top or z[3] > top) then top = z[3] end
          end
          if top and top < D.skip_below_db then
            skipped = skipped + 1                      -- sifflante deja faible : rien en plus
          elseif deess_part(it.id, lo, hi) then placed = placed + 1 end
        end
      end
    end
    -- 2. paliers : tout au reglage de depart, mesure, puis isolement des sifflantes fortes
    for _, it in ipairs(track_items(dub_tr)) do
      if take_delta(it.id) then apply_setting(it.id, D.base[1], D.base[2]) end
    end
    local items = track_items(dub_tr)
    local res = analyse(dub_tr, qdir, "levels", items)
    for i, it in ipairs(items) do
      local row = res.items[i]
      if take_delta(it.id) and row.isolate then
        for _, x in ipairs(row.isolate) do             -- deja dans l'ordre (droite a gauche)
          local part = it.id
          if x.split_hi then split_xfade(it.id, x.hi) end
          if x.split_lo then part = split_xfade(it.id, x.lo) or it.id end
          apply_setting(part, x.thr, x.speed)
          isolated = isolated + 1
        end
        if row.item_setting then
          apply_setting(it.id, row.item_setting.thr, row.item_setting.speed)
          set_items = set_items + 1
        end
      end
    end
    -- 3. plafond COMMUN "s" + "ch" (05/12 : une seule analyse par passe au lieu de passes "cap" puis
    --    "chcap") ; chaque analyse mesure deja les "s" (4-10 kHz) et les "ch" (2-4,5 kHz). Dans une passe :
    --    a) "s" encore au-dessus de cap_db : De-esser pose ou seuil -1 dB (jamais sur une partie qui a un "ch") ;
    --    b) 1re passe : De-esser "ch" a 2,8 kHz (renomme "De-ess ch") sur les parties "ch" a partir de -3 dB face
    --       aux voyelles ; un "ch" l'emporte sur un "s" (un seul De-esser par son 22/11) ;
    --       passes suivantes : "ch" encore au-dessus de cap_db -> seuil -1 dB, jamais sous ch_floor_db, 2 fois au plus.
    --    On s'arrete des qu'une passe ne change rien (son et items identiques : repris pour le controle).
    local function ch_fx(it)
      local tk = r.GetActiveTake(it); if not tk then return nil end
      for i = 0, r.TakeFX_GetCount(tk) - 1 do
        local _, rn = r.TakeFX_GetNamedConfigParm(tk, i, "renamed_name")
        if rn == D.ch_name then return tk, i end
      end
    end
    local cap_last, cap_items
    local ch_placed, ch_rounds = false, 0
    local ch_done, ch_weak, ch_only, ch_capped = 0, 0, 0, 0
    for pass = 1, D.cap_passes do
      local its = track_items(dub_tr)
      local rc = analyse(dub_tr, qdir, "cap", its, qa_keep)
      if pass == 1 then reuse(qdir, "cap", "ch", rc) end              -- "ch" avant leur De-esser (sibilance.txt)
      local changed = false
      -- a) "s"
      for i, it in ipairs(its) do
        local zs = rc.items[i].zones
        local best
        for _, z in ipairs(zs) do
          if not best or z[3] > best[3] or (z[3] == best[3] and z[1] > best[1]) then best = z end
        end
        if best and best[3] > D.cap_db and not ch_fx(it.id) then
          if not take_delta(it.id) then
            local lo, hi = it.position, it["end"]
            for _, q in ipairs(rc.items[i].parts) do
              if q[1] <= best[1] and best[2] <= q[2] then lo, hi = q[1], q[2]; break end
            end
            if deess_part(it.id, lo, hi) then placed = placed + 1; capped = capped + 1; changed = true end
          else
            local thr, speed = get_setting(it.id)
            if thr > D.floor_db + 1e-6 then
              local new = math.max(thr - 1.0, D.floor_db)
              apply_setting(it.id, new, new <= D.levels[1][2] and 0 or speed)   -- Fast des le seuil du palier Fast (-5)
              capped = capped + 1; changed = true
            end
          end
        end
      end
      -- b) "ch"
      if not ch_placed then
        ch_placed = true
        local parts = {}
        for i in ipairs(its) do
          for _, q in ipairs(rc.items[i].ch_parts or {}) do parts[#parts + 1] = q end
        end
        table.sort(parts, function(a, b) return a[1] > b[1] end)          -- de droite a gauche
        local last_lo = math.huge
        for _, q in ipairs(parts) do
          local lo, hi, d = q[1], q[2], q[3]
          if d < D.skip_below_db then ch_weak = ch_weak + 1
          elseif hi <= last_lo + 1e-3 then                                 -- parties fusionnees : une seule fois
            local mid, host = (lo + hi) / 2, nil
            for _, it in ipairs(track_items(dub_tr)) do
              if it.position <= mid and mid < it["end"] then host = it.id end
            end
            if host then
              local ipos = r.GetMediaItemInfo_Value(host, "D_POSITION")
              local iend = ipos + r.GetMediaItemInfo_Value(host, "D_LENGTH")
              local part = host
              if hi < iend - D.min_piece_s then split_xfade(host, hi) end
              if lo > ipos + D.min_piece_s then part = split_xfade(host, lo) or host end
              local tk = r.GetActiveTake(part)
              -- partie "ch" qui avait deja un De-esser "s" : seul le "ch" reste (22/11 : deux De-esser sur
              -- un meme son, c'est trop - 2:34.6 "fragmentation", debut de l'episode)
              local had_s = false
              if tk then
                for i = r.TakeFX_GetCount(tk) - 1, 0, -1 do
                  local _, n = r.TakeFX_GetFXName(tk, i, "")
                  local _, rn = r.TakeFX_GetNamedConfigParm(tk, i, "renamed_name")
                  if n:find(D.fx_match, 1, true) and rn ~= D.ch_name then r.TakeFX_Delete(tk, i); had_s = true end
                end
              end
              if had_s then ch_only = ch_only + 1 end
              local fxi = tk and r.TakeFX_AddByName(tk, D.fx, -1) or -1
              if fxi >= 0 then
                r.TakeFX_SetPreset(tk, fxi, D.preset)
                r.TakeFX_SetNamedConfigParm(tk, fxi, "renamed_name", D.ch_name)
                local thr, speed = D.base[1], D.base[2]
                for _, lv in ipairs(D.levels) do if d > lv[1] then thr, speed = lv[2], lv[3]; break end end
                if deess_tight() then thr = thr + D.tight_ch_offset_db end   -- essai : "ch" 1 dB plus bas
                for pi = 0, r.TakeFX_GetNumParams(tk, fxi) - 1 do
                  local _, pn = r.TakeFX_GetParamName(tk, fxi, pi, "")
                  if pn == D.thr_param then r.TakeFX_SetParam(tk, fxi, pi, thr)
                  elseif pn == D.speed_param then r.TakeFX_SetParam(tk, fxi, pi, speed)
                  elseif pn:find("Hz", 1, true) then r.TakeFX_SetParam(tk, fxi, pi, D.ch_freq_hz) end
                end
                ch_done = ch_done + 1
                last_lo = lo
                changed = true
              end
            end
          end
        end
      elseif ch_rounds < 2 then
        local ch_changed = false
        for i, it in ipairs(its) do
          local top
          for _, z in ipairs(rc.items[i].ch_zones or {}) do if not top or z[3] > top then top = z[3] end end
          local tk, fxi = ch_fx(it.id)
          if top and top > D.cap_db and tk then
            local pt, ps
            for pi = 0, r.TakeFX_GetNumParams(tk, fxi) - 1 do
              local _, pn = r.TakeFX_GetParamName(tk, fxi, pi, "")
              if pn == D.thr_param then pt = pi elseif pn == D.speed_param then ps = pi end
            end
            local thr = pt and r.TakeFX_GetParam(tk, fxi, pt)
            if thr and thr > D.ch_floor_db + 1e-6 then
              local new = math.max(thr - 1.0, D.ch_floor_db)
              r.TakeFX_SetParam(tk, fxi, pt, new)
              if ps and new <= D.levels[1][2] then r.TakeFX_SetParam(tk, fxi, ps, 0) end   -- Fast des -4,5
              ch_capped = ch_capped + 1; changed = true; ch_changed = true
            end
          end
        end
        if ch_changed then ch_rounds = ch_rounds + 1 end
      end
      if not changed then cap_last, cap_items = rc, its; break end
    end
    lines[#lines + 1] = string.format("De-ess ch: De-esser at %.1f kHz placed on %d \"ch\" part(s) (%d had an \"s\" De-esser, removed: only the \"ch\" one), %d weak \"ch\" left alone (below %.1f dB), %d cap correction(s) (floor %.1f dB)",
      D.ch_freq_hz / 1000, ch_done, ch_only, ch_weak, D.skip_below_db, ch_capped, D.ch_floor_db)
    -- 4. controle : marqueurs sur les sifflantes encore proches des voyelles
    clear_markers("QA: sifflante")   -- anciens marqueurs (avant 07/11)
    clear_markers("QA: low-sibilance"); clear_markers("QA: mid-sibilance"); clear_markers("QA: high-sibilance")
    local its = track_items(dub_tr)
    local rk
    if cap_last and same_items(cap_items, its) and KEPT then rk = reuse(qdir, "cap", "check", cap_last); reused = reused + 1
    else rk = analyse(dub_tr, qdir, "check", its, qa_keep) end
    if KEPT then KEPT.final = true end
    local n, above, ds = 0, 0, {}
    for i in ipairs(its) do
      for _, z in ipairs(rk.items[i].zones) do
        n = n + 1; ds[#ds + 1] = z[3]
        if z[3] > D.listen_db then
          above = above + 1
          -- niveau face aux voyelles : -2..-1 mid, au-dessus de -1 high ; plus de marqueur "low" (-3..-2 28/11)
          if z[3] > -2.0 then marker(z[1], (z[3] > -1.0 and "high" or "mid") .. "-sibilance") end
        end
      end
    end
    local med = M.percentile(ds, 50)
    lines[#lines + 1] = string.format("De-ess: De-esser Delta placed on %d part(s), %d weak part(s) left alone (below %.1f dB), %d strong sibilant(s) isolated, %d item(s) set, %d cap correction(s)",
      placed, skipped, D.skip_below_db, isolated, set_items, capped)
    lines[#lines + 1] = string.format("De-ess check: %d sibilant(s), median %s dB vs vowels, %d marked to listen (above %.1f dB)",
      n, med and string.format("%.1f", med) or "?", above, D.listen_db)
  end)
  r.PreventUIRefresh(-1); r.UpdateArrange()
  r.Undo_EndBlock("Samahita: de-ess (De-esser Delta)", -1)
  if not ok then lines[#lines + 1] = "De-ess stopped: " .. tostring(err) end
  if not ok then drop_kept() end
  pcall(write_sib_summary, qdir)
  if reused > 0 then lines[#lines + 1] = string.format("De-ess: %d analysis(es) reused (pass without change, same sound)", reused) end
  lines[#lines + 1] = "De-ess analysis kept: AutoSync/qa/sibilance.txt (level of each sibilant vs vowels)"
  return lines
end

-- ── mixage (asynchrone : lectures pour relever les compresseurs) ──
local function find_comp(tr)
  if not tr then return nil end
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local _, n = r.TrackFX_GetNamedConfigParm(tr, i, "fx_name")
    if tostring(n):find("ReaComp", 1, true) then
      local _, pname = r.TrackFX_GetParamName(tr, i, 0)
      if pname == "Threshold" then return i end
    end
  end
end
-- Compresseur de pointes : trouve par son nom, sinon pose (ReaComp) juste avant le Loudness Limiter.
local function fx_label(tr, i)
  local _, rn = r.TrackFX_GetNamedConfigParm(tr, i, "renamed_name")
  if rn and rn ~= "" then return rn end
  local _, n = r.TrackFX_GetNamedConfigParm(tr, i, "fx_name")
  return n or ""
end
local function set_by_display(tr, fx, pname, want)
  local idx
  for i = 0, r.TrackFX_GetNumParams(tr, fx) - 1 do
    local _, n = r.TrackFX_GetParamName(tr, fx, i, "")
    if n == pname then idx = i; break end
  end
  if not idx then return false end
  local function val(x)
    r.TrackFX_SetParamNormalized(tr, fx, idx, x)
    local _, f = r.TrackFX_GetFormattedParamValue(tr, fx, idx, "")
    return tonumber((f or ""):match("%-?[%d%.]+"))
  end
  local orig = r.TrackFX_GetParamNormalized(tr, fx, idx)
  local lo, hi = 0.0, 1.0
  local vlo, vhi = val(lo), val(hi)
  -- 23/11 : ReaComp affiche "inf" pour le ratio des 0,995 ; l'ancien code abandonnait en laissant
  -- le parametre a 0,995 (= ratio infini, un limiteur). On descend jusqu'a une valeur lisible.
  for _, h in ipairs({ 0.99, 0.98, 0.95, 0.9, 0.8, 0.5 }) do
    if vhi then break end
    hi = h; vhi = val(hi)
  end
  if not vlo or not vhi then r.TrackFX_SetParamNormalized(tr, fx, idx, orig); return false end
  local up = vhi >= vlo
  for _ = 1, 40 do                                    -- recherche dichotomique sur la valeur affichee
    local mid = (lo + hi) / 2
    local v = val(mid)
    if not v then break end
    if (v < want) == up then lo = mid else hi = mid end
  end
  local got = val((lo + hi) / 2)
  if not got or math.abs(got - want) > math.max(0.05 * math.abs(want), 0.2) then
    r.TrackFX_SetParamNormalized(tr, fx, idx, orig); return false
  end
  return true
end
-- Detection (22/11 : un compresseur renomme a la main n'etait pas reconnu -> doublon) : le compresseur de
-- pointes = tout ReaComp de la piste Dub APRES le compresseur principal (le premier ReaComp), quel que soit
-- son nom ; il est renomme au nom standard. Sinon il est pose juste avant le Loudness Limiter.
local function is_reacomp(tr, i)
  local _, n = r.TrackFX_GetNamedConfigParm(tr, i, "fx_name")
  if not tostring(n):find("ReaComp", 1, true) then
    local _, n2 = r.TrackFX_GetFXName(tr, i, "")
    if not tostring(n2):find("ReaComp", 1, true) then return false end
  end
  local _, pname = r.TrackFX_GetParamName(tr, i, 0, "")
  return pname == "Threshold"
end
local function peak_comp(dub_tr)
  local lim, main
  for i = 0, r.TrackFX_GetCount(dub_tr) - 1 do
    local l = fx_label(dub_tr, i)
    if l:lower():find("peak", 1, true) and is_reacomp(dub_tr, i) then return i, false end
    if is_reacomp(dub_tr, i) then
      if not main then main = i
      else
        r.TrackFX_SetNamedConfigParm(dub_tr, i, "renamed_name", M.PEAK_NAME)
        return i, false
      end
    end
    if not lim and l:find("Loudness Limiter", 1, true) then lim = i end
  end
  -- 23/11  : le compresseur de pointes est dans le modele GLP2026 ; le mix ne l'ajoute plus,
  -- il regle seulement son seuil (ratio / attaque / release / knee = ceux du modele).
  return nil
end

local function find_named(tr, name)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local _, rn = r.TrackFX_GetNamedConfigParm(tr, i, "renamed_name")
    if rn == name then return i end
  end
end

local function get_thr(tr, fx)
  local v = r.TrackFX_GetParam(tr, fx, 0)
  return 20 * math.log(math.max(v, 1e-6), 10)
end
local function set_thr(tr, fx, db) r.TrackFX_SetParam(tr, fx, 0, 10 ^ (db / 20)) end
-- 07/12 : ratio reel du compresseur (affiche "4.0:1") pour le pas de seuil ; "inf" = limiteur ;
-- illisible ou 1:1 -> nil (threshold_step prend alors 4, le ratio de tous les ReaComp du modele GLP2026).
local function comp_ratio(tr, fx)
  for i = 0, r.TrackFX_GetNumParams(tr, fx) - 1 do
    local _, n = r.TrackFX_GetParamName(tr, fx, i, "")
    if n == "Ratio" then
      local _, d = r.TrackFX_GetFormattedParamValue(tr, fx, i, "")
      local v = tonumber((d or ""):match("%-?[%d%.]+"))
      if v and v > 1.05 then return v end
      if not v and tostring(d):lower():find("inf", 1, true) then return 1000 end
      return nil
    end
  end
end
local function vol_db(tr)
  local v = r.GetMediaTrackInfo_Value(tr, "D_VOL")
  return v > 0 and 20 * math.log(v, 10) or -150
end
local function set_vol_db(tr, db) r.SetMediaTrackInfo_Value(tr, "D_VOL", 10 ^ (db / 20)) end
local function r2(x) return math.floor(x * 100 + 0.5) / 100 end

-- Video de reference : mp4/mov du dossier (ou d'un sous-dossier) dont le nom
-- contient "OCD" (prioritaire), sinon "ref", sinon une video qui n'est ni
-- "All video..." ni "Plan...".
local function find_reference(dir)
  -- video anglaise choisie dans la fenetre de la chaine (26/11), si le fichier existe
  local oke, ev = r.GetProjExtState(0, "AutoSync_chain", "en_video")
  if oke == 1 and ev ~= "" then local f = io.open(ev, "rb"); if f then f:close(); return ev end end
  local cands = {}
  local skip = { autosync = true, backups = true, peaks = true, autosaves = true }
  local function scan(d, depth)
    local i = 0
    while true do
      local f = r.EnumerateFiles(d, i); if not f then break end
      local l = f:lower()
      if l:match("%.mp4$") or l:match("%.mov$") then cands[#cands + 1] = { path = d .. sep() .. f, name = l } end
      i = i + 1
    end
    if depth >= 1 then return end
    local j = 0
    while true do
      local sd = r.EnumerateSubdirectories(d, j); if not sd then break end
      if not skip[sd:lower()] and sd:sub(1, 1) ~= "." then scan(d .. sep() .. sd, depth + 1) end
      j = j + 1
    end
  end
  scan(dir, 0)
  -- 28/11 : "All titles" ignoree, et les videos de montage ("All Video", "Plan") ecartees AVANT la
  -- recherche "OCD" / "VP" (sinon "Copy of Reel ... Vp-24857 - All Video" etait prise comme reference)
  do
    local keep = {}
    for _, c in ipairs(cands) do
      local nn = c.name:gsub("[%s_%-%.]+", " ")
      if not nn:find("%f[%a]all ?titles?%f[%A]") and not nn:find("%f[%a]all ?videos?%f[%A]") and not nn:find("%f[%a]plan") then
        keep[#keep + 1] = c
      end
    end
    cands = keep
  end
  table.sort(cands, function(a, b) return a.name < b.name end)
  -- priorite : "OCD..." (video anglaise livree), puis "ref", puis toute video hors "All video" / "Plan"
  for _, c in ipairs(cands) do if c.name:find("%f[%a]ocd") or c.name:find("%f[%a]vp%f[%A]") then return c.path end end   -- OCD- / VP- (25/11)
  for _, c in ipairs(cands) do if c.name:match("^ref") or c.name:find("%f[%a]ref%f[%A]") then return c.path end end
  return cands[1] and cands[1].path or nil
end

-- Volumes Music / FX d'apres la video anglaise (09/11/2026), sur le mix FINAL
-- (apres compresseurs et volume Dialogue ; le fader etant apres les effets, il ne
-- change pas le travail des compresseurs) :
--   - video anglaise et mix rendu (master, comme l'export) ramenes tous deux a -15 LUFS-I ;
--   - zones : parole = piste Dialogue (anglais) et Dub, musique = Music, effets = FX ;
--   - Music : dans la ou les plus grandes zones sans voix (et si possible sans
--     effets) ou la musique joue, l'audio final = l'audio anglais ;
--   - FX : dans la zone ou les effets sont les plus forts, l'audio final = l'audio anglais ;
--   - sans zone utilisable : niveau lu dans la decomposition de l'audio anglais
--     (anglais ~ a.Dialogue + b.Music + c.FX).
-- Trois passes au plus (changer un fader change la normalisation du mix).
M.NORM_LUFS = -15.0
M.ZONE_MIN_S = 1.0          -- zone retenue : au moins 1 s
M.ZONE_TARGET_S = 10.0      -- on prend les plus grandes zones jusqu'a 10 s
M.ZONE_EDGE = 2             -- tranches retirees a chaque bord (0,2 s)
M.LEVEL_PASSES = 3
M.LEVEL_DONE_DB = 0.3
M.MUSIC_OFFSET_DB = 0.0     -- Music finale = anglais + decalage (essai -4 dB retire le 09/11/2026)
M.FX_OFFSET_DB = 0.0        -- FX finaux = anglais + decalage
M.FX_UNDER_VOICE_0DB = true -- regle temporaire : effets seulement sous la voix -> fader FX a 0 dB
M.FX_SILENT_DB = -55.0      -- piste FX sous ce niveau (tranches de 100 ms) : vide, pas reglee (reaper-mcp 14/11)
-- Music d'apres les pauses de l'anglais (reaper-mcp 14/11, methode validee par) :
-- zones = trous de "Dialogue split" (bords -50 ms, >= 100 ms), elargis de 0,1 s ; tranches de
-- 100 ms ou la musique est seule (Dialogue + FX >= 20 dB dessous) et presente (<= 30 dB sous
-- son niveau fort) ; Dialogue + Music + FX (sans le Dub) = video anglaise a -15 LUFS-I (meme niveau, decalage M.MUSIC_GAP_OFFSET_DB).
M.MUSIC_METHOD = "gaps"     -- "gaps" (pauses de l'anglais) ; "reference" = methode du 09/11
M.MUSIC_GAP_OFFSET_DB = 0.0   -- meme niveau que l anglais (16/11/2026 ; avant -2)
M.GAP_EDGE_S, M.GAP_MIN_S, M.GAP_WIDEN_S, M.GAP_MIN_TOTAL_S = 0.05, 0.10, 0.10, 0.30
M.GAP_CLEAN_DB, M.GAP_MUSIC_FLOOR_DB = 20.0, 30.0
M.SPLIT_TRACK = "Dialogue split"
-- 05/12  : mesure sur la PLUS LONGUE pause de l'anglais d'au moins 1,5 s, bords retires de 0,3 s
-- (les micro-pauses entre les mots gardent la fin des mots et la reverb de la voix d'origine : musique poussee trop
-- haut). Pause la plus longue sans musique seule : la suivante par longueur. Aucune pause >= 1,5 s : fader garde.
M.GAP_LONG_MIN_S, M.GAP_LONG_EDGE_S = 1.5, 0.3
-- Verification sur la piste Dialogue NON splitee ET la piste FX (07/12 : des effets dans la pause fausseraient aussi la mesure) (05/12 : le split passe par un de-noise) : sur toute la
-- pause, le son Dialogue + FX doit etre au moins GAP_DLG_UNDER_DB sous la musique ; sinon pause suivante.
M.GAP_DLG_UNDER_DB = 20.0

local function runs(mask, n)
  local out, k = {}, 1
  while k <= n do
    if mask[k] then
      local s0 = k
      while k <= n and mask[k] do k = k + 1 end
      local a, b = s0 + M.ZONE_EDGE, k - 1 - M.ZONE_EDGE
      if b - a + 1 >= math.floor(M.ZONE_MIN_S / M.REF_HOP + 0.5) then out[#out + 1] = { a, b } end
    else
      k = k + 1
    end
  end
  table.sort(out, function(x, y) return (x[2] - x[1]) > (y[2] - y[1]) end)
  local keep, tot = {}, 0
  for _, z in ipairs(out) do
    if tot >= M.ZONE_TARGET_S / M.REF_HOP then break end
    keep[#keep + 1] = z; tot = tot + (z[2] - z[1] + 1)
  end
  return keep, tot * M.REF_HOP
end

local function reference_levels(dub_tr, dlg, mus, fx_tr, qdir, pdir)
  local out = {}
  local ref = find_reference(pdir)
  if not ref then return { "Music / FX levels: skipped (no reference video: OCD..., ref... or another video)" } end
  if not mus then return { "Music / FX levels: skipped (no \"Music\" track)" } end
  local ok_lib, lib = pcall(dofile, script_dir() .. sep() .. "autosync_subtitles_lib.lua")
  if not ok_lib then return { "Music / FX levels: skipped (autosync_subtitles_lib.lua missing)" } end
  local refname = ref:match("([^/\\]+)$")
  -- piste temporaire : video de reference, au debut du Dialogue, hors du master
  local pos0 = math.huge
  for _, it in ipairs(track_items(dlg or dub_tr)) do pos0 = math.min(pos0, it.position) end
  if pos0 == math.huge then pos0 = 0 end
  local idx = r.CountTracks(0)
  r.InsertTrackAtIndex(idx, false)
  local rt = r.GetTrack(0, idx)
  local REFNAME = "Samahita reference"
  r.GetSetMediaTrackInfo_String(rt, "P_NAME", REFNAME, true)
  r.SetMediaTrackInfo_Value(rt, "B_MAINSEND", 0)
  local src = r.PCM_Source_CreateFromFile(ref)
  local item = r.AddMediaItemToTrack(rt)
  local tk = r.AddTakeToMediaItem(item)
  r.SetMediaItemTake_Source(tk, src)
  r.SetMediaItemInfo_Value(item, "D_POSITION", pos0)
  r.SetMediaItemInfo_Value(item, "D_LENGTH", (r.GetMediaSourceLength(src)))

  local mus_total, fx_total = 0, 0
  local gap_note, fx_empty                                  -- pourquoi la Music n'est pas reglee ; piste FX vide
  local gzones
  local gap_lock                -- 07/12 : pause et tranches choisies a la 1re passe, gardees aux passes suivantes
  if M.MUSIC_METHOD == "gaps" then
    local split = find_track(M.SPLIT_TRACK)
    if not split then
      gap_note = "no \"" .. M.SPLIT_TRACK .. "\" track: music to set by ear"
    else
      local its = {}
      for _, it in ipairs(track_items(split)) do its[#its + 1] = { it.position, it["end"] } end
      local fin
      for _, it in ipairs(track_items(find_track("Video"))) do fin = math.max(fin or 0, it["end"]) end
      if not fin then for _, it in ipairs(track_items(dlg or dub_tr)) do fin = math.max(fin or 0, it["end"]) end end
      local raw = M.gap_zones(its, fin)
      -- pauses entieres (gap_zones retire GAP_EDGE_S a chaque bord) d'au moins GAP_LONG_MIN_S, plus longue d'abord
      local cand = {}
      for _, z in ipairs(raw) do
        local a, b = z[1] - M.GAP_EDGE_S, z[2] + M.GAP_EDGE_S
        if b - a >= M.GAP_LONG_MIN_S then cand[#cand + 1] = { a + M.GAP_LONG_EDGE_S, b - M.GAP_LONG_EDGE_S, b - a, a } end
      end
      table.sort(cand, function(x, y) return x[3] > y[3] end)
      if #cand == 0 then gap_note = string.format("no English pause of %.1f s or more: Music fader kept", M.GAP_LONG_MIN_S)
      else gzones = cand end
    end
  end
  local fx_zero = false
  local lag, note_lag
  local ok, perr = pcall(function()
    for pass = 1, M.LEVEL_PASSES do
      local stamp = "reflvl" .. pass .. "-" .. os.date("%H%M%S")
      local tracks = { dub_tr, mus, rt }
      if dlg then tracks[#tracks + 1] = dlg end
      if fx_tr then tracks[#tracks + 1] = fx_tr end
      -- 05/12 : pistes ET master dans le meme rendu (REAPER "Master mix + stems") ; le master est le seul fichier
      -- qui ne porte le nom d'aucune piste. Sinon (ancien REAPER...) : rendu du master a part, comme avant.
      local files, err = render_stems(tracks, qdir, stamp, 8000, "both")
      if not files then error("render: " .. tostring(err)) end
      local tnames = {}
      for _, t in ipairs(tracks) do local _, n = r.GetTrackName(t); tnames[n] = true end
      local all = true
      for n in pairs(tnames) do if not files[n] then all = false end end
      if not all then                                  -- rendu combine inattendu : pistes puis master a part, comme avant
        for _, f in pairs(files) do os.remove(f) end
        files, err = render_stems(tracks, qdir, stamp, 8000)
        if not files then error("render: " .. tostring(err)) end
      end
      local mfiles, mixf, nunk = {}, nil, 0
      for n, f in pairs(files) do
        if not tnames[n] then nunk = nunk + 1; mfiles[n] = f; mixf = f end
      end
      for n in pairs(mfiles) do files[n] = nil end
      if nunk ~= 1 then                                -- pas de master reconnaissable : rendu du master a part
        for _, f in pairs(mfiles) do os.remove(f) end
        mixf = nil
        local merr
        mfiles, merr = render_stems({}, qdir, stamp .. "m", 8000, true)
        if not mfiles then for _, f in pairs(files) do os.remove(f) end; error("master render: " .. tostring(merr)) end
        mixf = mfiles.master
      end
      local function nm(tr) local _, n = r.GetTrackName(tr); return n end
      local function lvf(f) return f and lib.wav_levels(f, M.REF_HOP) end
      local Dv, Mu, Rf = lvf(files[nm(dub_tr)]), lvf(files[nm(mus)]), lvf(files[REFNAME])
      local V = dlg and lvf(files[nm(dlg)]) or nil
      local F = fx_tr and lvf(files[nm(fx_tr)]) or nil
      if F then                                              -- piste FX vide (residu) : ignoree (reaper-mcp 14/11)
        local mx = -math.huge
        for _, x in ipairs(F) do if x > mx then mx = x end end
        if #F == 0 or mx < M.FX_SILENT_DB then F, fx_empty = nil, true end
      end
      local X = lvf(mixf)
      local Lref, Lmix = measure(files[REFNAME], 0), measure(mixf, 0)
      for _, f in pairs(files) do os.remove(f) end
      for _, f in pairs(mfiles) do os.remove(f) end
      if not (Dv and Mu and Rf and X and Lref and Lmix) then error("rendered audio unreadable or silent") end
      local gr, gm = M.NORM_LUFS - Lref, M.NORM_LUFS - Lmix            -- normalisation a -15 LUFS-I
      if pass == 1 then
        out[#out + 1] = string.format("Reference video: %s, %.1f LUFS-I ; mix %.1f LUFS-I ; both brought to %.0f LUFS-I",
          refname, Lref, Lmix, M.NORM_LUFS)
        -- recalage de la video sur la somme des stems anglais, faders retires (un fader
        -- deregle - Music poussee, Dialogue baisse - changeait la forme de la somme :
        -- mauvais decalage, 09/11/2026) ; essai aussi sur le Dialogue seul, le meilleur gagne.
        local gv, gmu, gf = dlg and vol_db(dlg) or 0, vol_db(mus), fx_tr and vol_db(fx_tr) or 0
        local sum = {}
        for k = 1, #Mu do
          sum[k] = todb(pw(Mu[k] - gmu) + (V and V[k] and pw(V[k] - gv) or 0) + (F and F[k] and pw(F[k] - gf) or 0))
        end
        local maxlag = math.floor(M.REF_LAG_MAX_S / M.REF_HOP + 0.5)
        local c
        lag, c = M.best_lag(Rf, sum, maxlag)
        if V then
          local l2, c2 = M.best_lag(Rf, V, maxlag)
          if c2 > c then lag, c = l2, c2 end
        end
        note_lag = string.format("video offset %+.1f s (match %.2f)", lag * M.REF_HOP, c)
        if c < M.REF_MIN_MATCH then
          error(string.format("the reference video does not match the stems (match %.2f < %.2f): faders kept",
            c, M.REF_MIN_MATCH))
        end
      end
      local n = math.min(#Mu, #X, #Dv)
      local function ref_p(k) local y = Rf[k + lag]; return y and pw(y + gr) end
      local function mix_p(k) return pw(X[k] + gm) end
      -- Gain du master (limiteur du template...) : mix rendu - somme des stems avant
      -- master, mediane sur les tranches fortes. Les stems sont rendus AVANT le master :
      -- sans ce gain, les faders etaient regles trop haut de ce que le master ajoute (09/11/2026).
      local gmast
      do
        local d, tx = {}, M.percentile(X, 95) - 20
        for k = 1, n do
          local sp = pw(Dv[k]) + pw(Mu[k]) + (V and V[k] and pw(V[k]) or 0) + (F and F[k] and pw(F[k]) or 0)
          if X[k] > tx and sp > 1e-10 then d[#d + 1] = X[k] - todb(sp) end
        end
        gmast = M.median(d) or 0
      end
      if pass == 1 then out[#out + 1] = string.format("Master gain (limiter etc.): %+.1f dB", gmast) end
      -- zones : parole = Dialogue (anglais) ou Dub ; musique = Music ; effets = FX
      local tv = V and (M.percentile(V, 95) - 40)
      local td = M.percentile(Dv, 95) - 40
      local tm = M.percentile(Mu, 95) - 20
      local tf = F and (M.percentile(F, 95) - 30)
      local function voice(k) return (V and V[k] and V[k] >= tv) or (Dv[k] and Dv[k] >= td) end
      local function fx_on(k) return tf and F[k] and F[k] >= tf end
      local zm, zm2 = {}, {}
      for k = 1, n do
        local base = not voice(k) and Mu[k] >= tm and ref_p(k) ~= nil
        zm[k] = base and not fx_on(k); zm2[k] = base
      end
      local zones, zs = runs(zm, n)
      local zone_note = "no voice, no effects"
      if zs < M.ZONE_MIN_S * 3 then zones, zs = runs(zm2, n); zone_note = "no voice, with effects" end

      -- decomposition (repli) : anglais normalise ~ a.Dialogue + b.Music + c.FX (stems normalises comme le mix)
      local decomp
      local function decomposition()
        if decomp ~= nil then return decomp end
        local XV, XM, XF, Y = {}, {}, {}, {}
        for k = 1, n do
          local y = ref_p(k)
          if y then
            XV[#XV + 1] = V and V[k] and pw(V[k] + gm + gmast) or 0
            XM[#XM + 1] = pw(Mu[k] + gm + gmast)
            XF[#XF + 1] = F and F[k] and pw(F[k] + gm + gmast) or 0
            Y[#Y + 1] = y
          end
        end
        decomp = M.nnls({ XV, XM, XF }, Y) or false
        return decomp
      end

      -- Music
      local mus_step, mus_line = 0, nil
      if M.MUSIC_METHOD == "gaps" then
        -- Dialogue + Music + FX (sans le Dub) = video anglaise a -15 LUFS-I dans les pauses, + M.MUSIC_GAP_OFFSET_DB
        if gzones then
          local live = {}
          for k = 1, n do if Mu[k] > -100 then live[#live + 1] = Mu[k] end end
          local floor_db = #live > 0 and (M.percentile(live, 95) - M.GAP_MUSIC_FLOOR_DB) or math.huge
          local R, P, O, cnt, used, skipped_d = 0, 0, 0, 0, nil, nil
          if gap_lock then
            -- 07/12 : passes suivantes : MEME pause et memes tranches que la 1re passe (le fader Music a bouge,
            -- une autre pause aurait pu passer devant et la 2e passe aurait mesure ailleurs)
            for _, k in ipairs(gap_lock.ks) do
              local rp = ref_p(k)
              if rp and k <= n then
                R, P, O, cnt = R + rp, P + pw(Mu[k]), O + (V and V[k] and pw(V[k]) or 0) + (F and F[k] and pw(F[k]) or 0), cnt + 1
              end
            end
            used, skipped_d = gap_lock.z, gap_lock.skipped
          else
          for _, z in ipairs(gzones) do                         -- plus longue pause d'abord ; muette : la suivante
            local r1, p1, o1, c1, dl, ml, ks = 0, 0, 0, 0, 0, 0, {}
            for k = math.floor(z[1] / M.REF_HOP) + 1, math.min(n, math.floor(z[2] / M.REF_HOP)) do
              local pm = pw(Mu[k])
              local po = (V and V[k] and pw(V[k]) or 0) + (F and F[k] and pw(F[k]) or 0)
              local rp = ref_p(k)
              dl, ml = dl + po, ml + pm                                  -- Dialogue + FX / musique sur toute la pause
              if rp and Mu[k] > floor_db and po < pm * pw(-M.GAP_CLEAN_DB) then
                r1, p1, o1, c1 = r1 + rp, p1 + pm, o1 + po, c1 + 1
                ks[#ks + 1] = k
              end
            end
            local under = (dl > 0 and ml > 0) and (todb(ml) - todb(dl)) or 99    -- Dialogue + FX sous la musique (dB)
            if under < M.GAP_DLG_UNDER_DB then
              skipped_d = (skipped_d or 0) + 1                          -- son sur Dialogue / FX : pause suivante
            elseif c1 * M.REF_HOP >= M.GAP_MIN_TOTAL_S then
              R, P, O, cnt, used = r1, p1, o1, c1, z; used.under = under
              gap_lock = { z = z, ks = ks, skipped = skipped_d }
              break
            end
          end
          end
          local secs = cnt * M.REF_HOP
          if secs < M.GAP_MIN_TOTAL_S then
            gap_note = string.format("no English pause of %.1f s or more with music alone%s: Music fader kept", M.GAP_LONG_MIN_S,
              skipped_d and string.format(" (%d pause(s) left out: Dialogue + FX less than %.0f dB under the music)", skipped_d, M.GAP_DLG_UNDER_DB) or "")
          else
            local Rt = R * pw(M.MUSIC_GAP_OFFSET_DB)
            if Rt - O > 0.1 * Rt and P > 0 then
              mus_step = todb((Rt - O) / P); gap_note = nil
              mus_line = string.format("longest English pause at %s (%.1f s, %.1f s of music alone measured, Dialogue + FX %s dB under the music%s): English video %.1f dB, Dialogue+Music+FX %.1f dB, target English %+.0f dB",
                tc(used[4]), used[3], secs, (used.under or 99) >= 99 and "silent," or string.format("%.0f", used.under),
                skipped_d and string.format(" ; %d longer pause(s) left out: Dialogue + FX less than %.0f dB under the music", skipped_d, M.GAP_DLG_UNDER_DB) or "",
                todb(R / cnt), todb((P + O) / cnt), M.MUSIC_GAP_OFFSET_DB)
            else
              gap_note = "music muted or already covered by the other tracks in the pauses: kept"
            end
          end
        end
      elseif zs >= M.ZONE_MIN_S then
        local R, Xs, P = 0, 0, 0
        for _, z in ipairs(zones) do
          for k = z[1], z[2] do R = R + ref_p(k); Xs = Xs + mix_p(k); P = P + pw(Mu[k] + gm + gmast) end
        end
        local rest = math.max(0, Xs - P)                      -- ce qui n'est pas la musique dans le mix
        local Rt = R * pw(M.MUSIC_OFFSET_DB)                   -- cible : anglais - 4 dB
        if Rt - rest > 0.1 * Rt and P > 0 then
          mus_step = todb((Rt - rest) / P)
          mus_line = string.format("largest zone(s) %s, %.1f s: English %.1f dB, final %.1f dB",
            zone_note, zs, todb(R / (zs / M.REF_HOP)), todb(Xs / (zs / M.REF_HOP)))
        end
      end
      if not mus_line and M.MUSIC_METHOD ~= "gaps" then
        local g = decomposition()
        if g and g[2] > 0 then
          mus_step = todb(g[2]) + M.MUSIC_OFFSET_DB
          mus_line = string.format("no music-only zone (%.1f s): level read from the English mix", zs)
        end
      end

      -- FX : zone ou les effets sont les plus forts (sans voix si possible)
      local fx_step, fx_line = 0, nil
      if F then
        local W = math.max(1, math.floor(M.FX_WIN_S / M.REF_HOP + 0.5))
        local function best_window(no_voice)
          local bk, bp
          for k = 1, n - W + 1 do
            local p, okw = 0, true
            for j = k, k + W - 1 do
              if (no_voice and voice(j)) or not ref_p(j) or not F[j] then okw = false; break end
              p = p + pw(F[j])
            end
            if okw and (not bp or p > bp) then bk, bp = k, p end
          end
          return bk
        end
        local k0, where = best_window(true), "no voice"
        if not k0 then k0, where = best_window(false), "with voice" end
        if k0 and where == "no voice" then
          -- sans voix : l'audio final = l'audio anglais (musique + effets des deux cotes)
          local R, Xs, P = 0, 0, 0
          for j = k0, k0 + W - 1 do R = R + ref_p(j); Xs = Xs + mix_p(j); P = P + pw(F[j] + gm + gmast) end
          local rest = math.max(0, Xs - P)
          local Rt = R * pw(M.FX_OFFSET_DB)
          if Rt - rest > 0.1 * Rt and P > 0 then
            fx_step = todb((Rt - rest) / P)
            fx_line = string.format("loudest effects at %s (no voice): English %.1f dB, final %.1f dB",
              tc((k0 - 1) * M.REF_HOP), todb(R / W), todb(Xs / W))
          end
        elseif k0 and M.FX_UNDER_VOICE_0DB then
          -- REGLE TEMPORAIRE (09/11/2026) : effets seulement sous la voix -> fader FX a 0 dB
          fx_zero = true
          fx_line = string.format("effects only under the voice (loudest at %s): fader set to 0 dB (temporary rule)",
            tc((k0 - 1) * M.REF_HOP))
        elseif k0 then
          -- avec voix : les voix different (anglais / francais), on ne compare que la part
          -- des effets : anglais - sa voix - sa musique (decomposition) contre la piste FX seule
          -- (09/11/2026 : comparer l'audio total poussait les FX pour combler l'ecart de voix).
          local g = decomposition()
          if g then
            local R, Pv, Pm, P = 0, 0, 0, 0
            for j = k0, k0 + W - 1 do
              R = R + ref_p(j); P = P + pw(F[j] + gm + gmast)
              Pv = Pv + (V and V[j] and pw(V[j] + gm + gmast) or 0); Pm = Pm + pw(Mu[j] + gm + gmast)
            end
            local Rfx = (R - g[1] * Pv - g[2] * Pm) * pw(M.FX_OFFSET_DB)
            if Rfx > 0.1 * R and P > 0 then
              fx_step = todb(Rfx / P)
              fx_line = string.format("loudest effects at %s (with voice): English effects %.1f dB (voice and music removed), FX track %.1f dB",
                tc((k0 - 1) * M.REF_HOP), todb(Rfx / W), todb(P / W))
            end
          end
        end
        if not fx_line then
          local g = decomposition()
          if g and g[3] > 0 then
            fx_step = todb(g[3]) + M.FX_OFFSET_DB; fx_line = "effects masked at their loudest point: level read from the English mix"
          end
        end
      end

      local function apply(tr, step, total)
        local cap = M.LEVEL_MAX_ADJ - math.abs(total)
        local st = math.max(-cap, math.min(cap, step))
        set_vol_db(tr, vol_db(tr) + st)
        return st
      end
      local ms = mus_line and apply(mus, mus_step, mus_total) or 0
      local fs = 0   -- 28/11  : le fader FX n'est plus regle par le mix (celui du modele, 0 dB)
      mus_total, fx_total = mus_total + ms, fx_total + fs
      out.mus_line, out.fx_line, out.passes = mus_line or out.mus_line, fx_line or out.fx_line, pass
      if math.abs(ms) < M.LEVEL_DONE_DB and math.abs(fs) < M.LEVEL_DONE_DB then break end
    end
  end)
  r.DeleteTrack(rt)
  if not ok then
    out[#out + 1] = "Music / FX levels stopped: " .. tostring(perr)
    return out
  end
  if note_lag then out[1] = out[1] .. " (" .. note_lag .. ")" end
  if M.MUSIC_METHOD == "gaps" then
    out[#out + 1] = out.mus_line and string.format("Music volume: %+.2f dB (%s ; %d pass(es))", mus_total, out.mus_line, out.passes)
                    or ("Music volume: kept (" .. (gap_note or "no music found") .. ")")
  else
    out[#out + 1] = out.mus_line and string.format("Music volume: %+.2f dB (target English %+.0f dB ; %s ; %d pass(es))", mus_total, M.MUSIC_OFFSET_DB, out.mus_line, out.passes)
                    or "Music volume: kept (no music found)"
  end
  if fx_tr then
    out[#out + 1] = string.format("FX volume: not set by the mix (fader kept at %+.1f dB)", vol_db(fx_tr))
  elseif false then
    out[#out + 1] = (out.fx_line and fx_zero) and string.format("FX volume: %+.2f dB (%s)", fx_total, out.fx_line)
                    or out.fx_line and string.format("FX volume: %+.2f dB (target English %+.0f dB ; %s)", fx_total, M.FX_OFFSET_DB, out.fx_line)
                    or (fx_empty and "FX volume: kept (FX track empty)")
                    or "FX volume: kept (effects not measurable in the English audio)"
  else
    out[#out + 1] = "FX volume: skipped (no \"FX\" track)"
  end
  out.mus_line, out.fx_line, out.passes = nil, nil, nil
  return out
end

-- Fenetre d'avancement (fermer la fenetre n'arrete pas le mixage).
local ui = { open = false }
local function ui_draw(lines)
  if not ui.open then gfx.init("Samahita — Mix", 480, 110, 0, 200, 200); ui.open = true end
  if gfx.getchar() < 0 then return end
  gfx.set(0.12, 0.12, 0.14, 1); gfx.rect(0, 0, gfx.w, gfx.h, 1)
  gfx.setfont(1, "Arial", 17); gfx.set(0.9, 0.9, 0.92, 1)
  local y = 18
  for i, l in ipairs(lines) do if not (CHM and i == 1) then gfx.x = 18; gfx.y = y; gfx.drawstr(l) end; y = y + 26 end
  gfx.update()
end
local function ui_close() if ui.open then gfx.quit(); ui.open = false end end

-- Etapes 6 et 7, puis on_done(mix_lines). Lectures en arriere-plan (defer).
local function run_mix(dub_tr, qdir, on_done)
  tm_reset()
  -- 07/12 : anciens De-esser de prise retires AVANT la mesure des compresseurs (relance du mix)
  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  local okr, pre_lines = pcall(deess_reset, dub_tr)
  r.PreventUIRefresh(-1); r.UpdateArrange()
  r.Undo_EndBlock("Samahita: mix (previous de-ess removed)", -1)
  if not okr then pre_lines = { "De-ess: previous De-esser(s) not removed before the compressors (" .. tostring(pre_lines) .. ")" } end
  local dlg, mus = find_track("Dialogue"), find_track("Music")
  local comps = {}
  local comps_bypassed = {}
  local function add_comp(tr, kind, target, tol, not_above, fx_given, label)
    local fx = fx_given or find_comp(tr)
    if not fx then return end
    if not r.TrackFX_GetEnabled(tr, fx) then               -- en bypass dans le modele (Music, 14/11) : pas regle
      local _, n = r.GetTrackName(tr); comps_bypassed[#comps_bypassed + 1] = n; return
    end
    local _, n = r.GetTrackName(tr)
    if label then n = label end
    local thr = get_thr(tr, fx)
    comps[#comps + 1] = { name = n, tr = tr, fx = fx, thr = thr, before = thr, kind = kind,
                          target = target, tol = tol, not_above = not_above, ratio = comp_ratio(tr, fx) }
  end
  local peak_note
  local fx_a, fx_b = find_named(dub_tr, M.COMP_A_NAME), find_named(dub_tr, M.COMP_B_NAME)
  local chain_ab = fx_b ~= nil
  local pfx
  if chain_ab then
    -- 07/12 : chaine A+B : A mesure seulement (target nil), B regle (reduction moyenne pendant la parole)
    if fx_a then add_comp(dub_tr, "peak", nil, nil, nil, fx_a, "Dub A (peaks)") end
    local nb = #comps
    add_comp(dub_tr, "mean", M.B_GR, M.B_TOL, false, fx_b, "Dub B (leveling)")
    if #comps > nb then comps[#comps].lo, comps[#comps].hi = M.B_THR_MIN, M.B_THR_MAX end
    peak_note = "Dub compressors: chain A+B (A fixed, measured only ; B set for a mean reduction of "
      .. string.format("%.1f dB while the dubber speaks)", M.B_GR)
  end
  local n0 = #comps
  if not chain_ab then
  add_comp(dub_tr, "peak", M.DUB_PEAK_GR, M.DUB_TOL, true)    -- Dub : pointe 6-7 dB, jamais au-dessus (21/11)
  end
  local main_c = #comps > n0 and comps[#comps] or nil
  -- compresseur de pointes (21/11) : reglages fixes, seuil regle par la mesure (2-3 dB en pointe)
  if not chain_ab then pfx = peak_comp(dub_tr) end
  if chain_ab then
  elseif pfx then
    -- reglages du modele gardes ; seule exception : un ratio "inf" (bug du mix avant le 23/11) est remis a 4
    local ri
    for i = 0, r.TrackFX_GetNumParams(dub_tr, pfx) - 1 do
      local _, n = r.TrackFX_GetParamName(dub_tr, pfx, i, ""); if n == "Ratio" then ri = i; break end
    end
    local fixed = ""
    if ri then
      local _, d = r.TrackFX_GetFormattedParamValue(dub_tr, pfx, ri, "")
      if not tonumber((d or ""):match("%-?[%d%.]+")) then
        fixed = set_by_display(dub_tr, pfx, "Ratio", M.PEAK_SET.Ratio) and " ; ratio inf -> 4" or " ; ratio inf, not corrected"
      end
    end
    local n1 = #comps
    add_comp(dub_tr, "peak", M.PEAK_GR, M.PEAK_TOL, true, pfx, "Dub peak")
    if main_c and #comps > n1 then comps[#comps].after = main_c end   -- en serie, apres le compresseur principal
    peak_note = (r.TrackFX_GetEnabled(dub_tr, pfx) and "Dub peak compressor (template): threshold set"
                 or "Dub peak compressor (template): bypassed, not set") .. fixed
  else
    peak_note = "Dub peak compressor: not in this session (project made from an older GLP2026 template), skipped"
  end
  if dlg then add_comp(dlg, "peak", M.DLG_PEAK_GR, M.DLG_TOL, true) end
  if mus then add_comp(mus, "mean", M.MUS_GR, M.MUS_TOL, false) end
  local _, dub_name = r.GetTrackName(dub_tr)
  local kinds = {}
  for _, c in ipairs(comps) do kinds[c.name] = c.kind end
  local spans = {}
  for _, it in ipairs(track_items(dub_tr)) do spans[#spans + 1] = { it.position, it["end"] } end
  local ex = M.best_window(spans, M.EXCERPT_S)
  local dlg_vol0 = dlg and vol_db(dlg)
  local fx_tr = find_track("FX") or find_track("SFX")
  local mus_vol0, fx_vol0 = mus and vol_db(mus), fx_tr and vol_db(fx_tr)
  local lines, history, metrics = {}, {}, {}
  for _, l in ipairs(pre_lines or {}) do lines[#lines + 1] = l end
  for _, n in ipairs(comps_bypassed) do lines[#lines + 1] = n .. " compressor: bypassed in the template, not adjusted" end
  if peak_note then lines[#lines + 1] = peak_note end
  local _, projfn = r.EnumProjects(-1, "")
  local pdir = (projfn or ""):match("(.+)[/\\]")
  local master = r.GetMasterTrack(0)
  local pass, job = 0, nil

  local lim_fx, lim_g0, lim_final      -- limiteur du Dub (regle avant le volume du Dialogue)
  local function finish()
    -- un seul Cmd+Z : valeurs d'origine remises, puis valeurs finales dans un bloc d'annulation
    local final_thr, final_vol = {}, dlg and vol_db(dlg)
    local final_mus, final_fx = mus and vol_db(mus), fx_tr and vol_db(fx_tr)
    for i, c in ipairs(comps) do final_thr[i] = get_thr(c.tr, c.fx); set_thr(c.tr, c.fx, c.before) end
    if lim_fx and lim_g0 then lim_final = r.TrackFX_GetParam(dub_tr, lim_fx, 0); r.TrackFX_SetParam(dub_tr, lim_fx, 0, lim_g0) end
    if dlg then set_vol_db(dlg, dlg_vol0) end
    if mus then set_vol_db(mus, mus_vol0) end
    if fx_tr then set_vol_db(fx_tr, fx_vol0) end
    r.Undo_BeginBlock()
    for i, c in ipairs(comps) do set_thr(c.tr, c.fx, final_thr[i]) end
    if lim_fx and lim_final then r.TrackFX_SetParam(dub_tr, lim_fx, 0, lim_final) end
    if dlg then set_vol_db(dlg, final_vol) end
    if mus then set_vol_db(mus, final_mus) end
    if fx_tr then set_vol_db(fx_tr, final_fx) end
    r.Undo_EndBlock("Samahita: mix (Music/FX levels, compressors, Dub limiter, Dialogue volume)", -1)
    tm_step("Music / FX levels")
    ui_draw({ "Samahita — Mix", "De-ess: rendering and analysing the Dub track..." })
    for _, l in ipairs(run_deess(dub_tr, qdir)) do lines[#lines + 1] = l end
    tm_step("de-ess")
    ui_close()
    on_done(lines)
  end

  -- 6c. Music / FX d'apres la video anglaise, sur le mix final (apres compresseurs et Dialogue)
  local function levels_then_finish()
    tm_step("Dub level + Dialogue volume")
    ui_draw({ "Samahita — Mix", "Music / FX: comparing with the English video (-15 LUFS-I)..." })
    if pdir and mus then
      for _, l in ipairs(reference_levels(dub_tr, dlg, mus, fx_tr, qdir, pdir)) do lines[#lines + 1] = l end
    end
    finish()
  end

  local function limiter_level(dub_file)
    for i = 0, r.TrackFX_GetCount(dub_tr) - 1 do
      local _, n = r.TrackFX_GetFXName(dub_tr, i, "")
      if tostring(n):find("Loudness Limiter", 1, true) and r.TrackFX_GetEnabled(dub_tr, i) then lim_fx = i; break end
    end
    if not lim_fx then lines[#lines + 1] = "Dub limiter: no active Loudness Limiter on the Dub track, level not set"; return end
    -- 23/11  : gain du limiteur FIXE (celui du modele) ; le make-up auto du compresseur principal
    -- garde la sortie stable (test : 0,6 dB d'ecart sur 8 dB de seuil). Le mix mesure seulement le niveau.
    local g = r.TrackFX_GetParam(dub_tr, lim_fx, 0)
    local L
    if dub_file then
      L = measure(dub_file, 0)                       -- 05/12 : meme rendu que le volume du Dialogue
    else
      ui_draw({ "Samahita — Mix", "Dub limiter: measuring the Dub level..." })
      local files = render_stems({ dub_tr }, qdir, "limlvl-" .. os.date("%H%M%S"))
      local _, dn = r.GetTrackName(dub_tr)
      local f = files and files[dn]
      L = f and measure(f, 0)
      if files then for _, x in pairs(files) do os.remove(x) end end
    end
    if not L then
      lines[#lines + 1] = string.format("Dub limiter gain: %+.1f dB (fixed) ; Dub level not measured (render)", g)
    elseif math.abs(L - M.DUB_LUFS) > M.DUB_LUFS_WARN then
      lines[#lines + 1] = string.format("WARNING Dub level %.1f LUFS-I, outside %.0f +- %.0f (limiter gain %+.1f dB, fixed, not changed ; gain for %.0f: about %+.1f dB) : to check by ear",
        L, M.DUB_LUFS, M.DUB_LUFS_WARN, g, M.DUB_LUFS, g + M.DUB_LUFS - L)
    else
      lines[#lines + 1] = string.format("Dub level %.1f LUFS-I (target %.0f +- %.0f ; limiter gain %+.1f dB, fixed ; gain for %.0f: about %+.1f dB)",
        L, M.DUB_LUFS, M.DUB_LUFS_WARN, g, M.DUB_LUFS, g + M.DUB_LUFS - L)
    end
  end

  local function dialogue_volume()
    tm_step("compressors")
    ui_draw({ "Samahita — Mix", "Dub level + Dialogue volume: rendering and measuring..." })
    if not dlg then
      pcall(limiter_level)
      lines[#lines + 1] = "Dialogue volume: skipped (no \"Dialogue\" track)"; return levels_then_finish()
    end
    -- 05/12 : un seul rendu (Dub + Dialogue) pour le niveau du Dub (limiteur) et le volume du Dialogue
    local files, err = render_stems({ dub_tr, dlg }, qdir, "mixvol-" .. os.date("%H%M%S"))
    pcall(limiter_level, files and files[dub_name] or nil)
    if not files then lines[#lines + 1] = "Dialogue volume: skipped (render: " .. tostring(err) .. ")"; return levels_then_finish() end
    local _, dlg_name = r.GetTrackName(dlg)
    local fr, en = block_levels(files[dub_name], files[dlg_name], dub_tr)
    for _, f in pairs(files) do os.remove(f) end
    -- cible fixe M.EN_UNDER_FR, -16,5 dB (23/11 ; 21/11 : -18 ; 18/11 : -17 ; 08/11 : -18,5 ; la formule -1,86 x compression + 4,1 donnait ~ -20)
    local target = M.EN_UNDER_FR
    en_target_used = target
    if fr and en then
      local delta = math.max(-12, math.min(12, target - (en - fr)))
      local new = math.max(-60, math.min(6, dlg_vol0 + delta))
      set_vol_db(dlg, new)
      lines[#lines + 1] = string.format("Dialogue volume: English under French %.1f dB -> target %.1f dB ; fader %.2f -> %.2f dB",
        en - fr, target, dlg_vol0, new)
    else
      lines[#lines + 1] = "Dialogue volume: skipped (measurement impossible)"
    end
    levels_then_finish()
  end

  local function after_capture()
    metrics = M.live_metrics(job.samples, dub_name, kinds, chain_ab and M.SPEECH_GATE_DB or nil)
    -- Garde-fou (16/11, Global test copie) : toutes les reductions lues a 0,0 dB (meme le Dub,
    -- toujours compresse ~5 dB) = releve rate, pas une vraie mesure. Sans ce garde-fou, le seuil du
    -- Dialogue descendait a -60 dB (anglais ecrase, fader pousse a +6). On garde alors les seuils.
    local any = false
    for _, c in ipairs(comps) do if (metrics[c.name] or 0) > 0.05 then any = true end end
    if not any then
      for _, c in ipairs(comps) do c.thr = c.before; set_thr(c.tr, c.fx, c.before) end
      lines[#lines + 1] = string.format("Compressors: no gain reduction read (all 0.0 dB, playback not measured) - thresholds kept, check by ear" ..
        " [diag: %d readings, play %.1f -> %.1f s, %d failed reads, audio %s]", #job.samples, job.p0 or -1, job.p1 or -1,
        job.notok or 0, tostring(r.Audio_IsRunning()))
      return true
    end
    local row = {}
    for _, c in ipairs(comps) do row[c.name] = { thr = r2(c.thr), gr = r2(metrics[c.name] or 0) } end
    history[#history + 1] = row
    local done = true
    if pass < 4 then
      for _, c in ipairs(comps) do
        c.moved = 0
        if c.target then
          local g = metrics[c.name] or 0
          local ok
          if c.not_above then ok = c.target - c.tol <= g and g <= c.target   -- jamais au-dessus de la cible
          else ok = math.abs(g - c.target) <= c.tol end
          if not ok then
            done = false
            -- 07/12 : compresseur de pointes EN SERIE apres le principal : si le principal vient de bouger de plus
            -- de 1 dB, ce que le compresseur de pointes recoit a change et sa mesure ne vaut plus ; il attend la
            -- passe suivante (sauf a la 3e, la derniere qui regle encore).
            if not (c.after and math.abs(c.after.moved or 0) > 1.0 and pass < 3) then
              local aim = c.not_above and (c.target - c.tol / 2) or c.target
              local want = c.thr + M.threshold_step(g, aim, c.ratio)
              local new = math.max(c.lo or -60, math.min(c.hi or 0, want))
              c.clamped = (c.lo or c.hi) and math.abs(new - want) > 0.01 and new or nil
              c.moved = new - c.thr
              c.thr = new
              set_thr(c.tr, c.fx, c.thr)
            end
          end
        end
      end
    end
    if not done and pass < 4 then return false end
    for _, c in ipairs(comps) do
      local h = {}
      for _, x in ipairs(history) do h[#h + 1] = string.format("%.1f dB -> %.1f", x[c.name].thr, x[c.name].gr) end
      if c.target then
        lines[#lines + 1] = string.format("%s compressor (%s reduction, target %.1f): threshold %.2f -> %.2f dB [%s]",
          c.name, c.kind == "peak" and "peak" or "mean", c.target, c.before, c.thr, table.concat(h, " ; "))
      else
        lines[#lines + 1] = string.format("%s compressor: threshold kept (%.2f dB), %s reduction %.1f dB [%s]",
          c.name, c.before, c.kind == "peak" and "peak" or "mean", metrics[c.name] or 0, table.concat(h, " ; "))
      end
      if c.clamped then
        lines[#lines + 1] = string.format("WARNING %s: threshold stopped at its limit (%.0f dB, range %.0f to %.0f): atypical voice, check by ear",
          c.name, c.clamped, c.lo or -60, c.hi or 0)
      end
    end
    return true
  end

  local function start_capture()
    pass = pass + 1
    job = { samples = {}, stop_at = ex + M.EXCERPT_S, t_end = r.time_precise() + M.EXCERPT_S + 5,
            mute = r.GetMediaTrackInfo_Value(master, "B_MUTE"), cursor = r.GetCursorPosition() }
    if r.Audio_IsRunning() == 0 then r.Audio_Init() end
    r.SetMediaTrackInfo_Value(master, "B_MUTE", 1)    -- rien ne s'entend pendant le releve
    r.SetEditCurPos(ex, false, false)
    r.OnPlayButton()
  end

  local function tick()
    local playing = r.GetPlayState() & 1 == 1
    local pos = r.GetPlayPosition()
    local finished = (playing and pos >= job.stop_at) or r.time_precise() > job.t_end
    if playing and pos >= ex and not finished then
      local row = {}
      job.p0 = job.p0 or pos; job.p1 = pos
      for _, c in ipairs(comps) do
        local ok, v = r.TrackFX_GetNamedConfigParm(c.tr, c.fx, "GainReduction_dB")
        row[c.name] = ok and tonumber(v) or nil
        if not ok then job.notok = (job.notok or 0) + 1 end
      end
      if chain_ab then                                     -- 07/12 : niveau du Dub (porte de parole)
        local pk = math.max(r.Track_GetPeakInfo(dub_tr, 0), r.Track_GetPeakInfo(dub_tr, 1))
        row.__lvl = pk > 1e-6 and 20 * math.log(pk, 10) or -120
      end
      job.samples[#job.samples + 1] = row
    end
    if finished then
      r.OnStopButton()
      r.SetMediaTrackInfo_Value(master, "B_MUTE", job.mute)
      r.SetEditCurPos(job.cursor, false, false)
      if #job.samples == 0 then
        lines[#lines + 1] = "Compressors: no reading (playback blocked?)"
        return dialogue_volume()
      end
      if after_capture() then return dialogue_volume() end
      start_capture()
    end
    ui_draw({ "Samahita — Mix", string.format("Measuring compressors (pass %d/4, master muted)...", pass) })
    r.defer(tick)
  end

  if #comps == 0 or #spans == 0 then
    lines[#lines + 1] = "Compressors: skipped (no ReaComp or no Dub item)"
    return dialogue_volume()
  end
  start_capture()
  r.defer(tick)
end

-- Mode chaine (Shift+Ctrl+G) : demande "id" dans l'ExtState AutoSync_chain/mix_request.
-- Aucune fenetre de message : le texte part dans mix_report ("id|ok|lignes" ou "id|error|texte").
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
      if #txt > 0 then reaper.SetExtState("AutoSync_chain", "progress", "Mix: " .. table.concat(txt, " - "), false) end
      txt = {}
    end,
  }, { __index = function() return function() end end })
end
local CHM = nil
local function box(status, text)
  if CHM then
    local t = tostring(text or ""):gsub("|", "/"):gsub("\r", ""):gsub("\n+", "\t")
    r.SetExtState("AutoSync_chain", "mix_report", CHM .. "|" .. status .. "|" .. t, false)
    CHM = nil
  else
    r.ShowMessageBox(text, "Samahita — Mix", 0)
  end
end

local function main()
  do
    local v = r.GetExtState("AutoSync_chain", "mix_request")
    if v ~= "" then r.DeleteExtState("AutoSync_chain", "mix_request", false); CHM = v:match("^([^|]+)"); chain_quiet() end
  end
  local _, projfn = r.EnumProjects(-1, "")
  local pdir = projfn and projfn:match("(.+)[/\\]")
  if not pdir then
    box("error", "Save the project first: Samahita's results are read from its folder.")
    return
  end
  local ok, lib = pcall(dofile, script_dir() .. sep() .. "autosync_subtitles_lib.lua")   -- lecture JSON
  if not ok then box("error", "autosync_subtitles_lib.lua missing:\n" .. tostring(lib)); return end
  local adir = pdir .. sep() .. "AutoSync" .. sep()
  local res = lib.read_json(adir .. "sync_results.json")
  local tw = lib.read_json(adir .. "transcript_words.json")
  local dub_tr = find_dub_track()
  if not dub_tr then
    box("error", "No \"Dub\" track found."); return
  end

  -- Dub, Dialogue, Music, FX coupees ou en solo : mute et solo retires d'office
  -- (sinon toutes les mesures sont fausses : piste muette = compresseur sans signal,
  -- video mal recalee...). Annulable par Cmd+Z ; signale dans le rapport.
  local cleared = {}
  do
    local done = {}
    for _, nm in ipairs({ "Dub", "Dialogue", "Music", "FX", "SFX" }) do
      local t = (nm == "Dub") and dub_tr or find_track(nm)
      if t and not done[t] then
        done[t] = true
        local m = r.GetMediaTrackInfo_Value(t, "B_MUTE") > 0.5
        local so = r.GetMediaTrackInfo_Value(t, "I_SOLO") > 0
        if m or so then
          if #cleared == 0 then r.Undo_BeginBlock() end
          if m then r.SetMediaTrackInfo_Value(t, "B_MUTE", 0) end
          if so then r.SetMediaTrackInfo_Value(t, "I_SOLO", 0) end
          local _, n = r.GetTrackName(t)
          cleared[#cleared + 1] = n .. (m and so and " (mute + solo)" or m and " (mute)" or " (solo)")
        end
      end
    end
    if #cleared > 0 then r.Undo_EndBlock("Samahita: unmute / unsolo before the mix", -1) end
  end

  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  local report = {}
  if #cleared > 0 then report[#report + 1] = "Mute / solo removed: " .. table.concat(cleared, ", ") end

  -- 1. debut anglais bruite (deja fait par R8, Ctrl+Shift+B, depuis la derniere synchro : on n'y touche plus)
  local moved, flagged = 0, 0
  local _, r8_lead = r.GetProjExtState(0, "AutoSync", "r8_lead")
  if r8_lead == "1" then
    report[#report + 1] = "English lead noise: done by R8"
  elseif res and tw and tw.en then
    clear_markers("QA: début anglais"); clear_markers("QA: noisy English start")
    for _, f in ipairs(M.en_lead_fixes(res.results, tw.en.clips, track_items(dub_tr))) do
      if f.skipped then
        marker(f.from, string.format("noisy English start (%.1f s) — not moved: would overlap the next block", f.noise_s))
        flagged = flagged + 1
      else
        r.SetMediaItemInfo_Value(f.item.id, "D_POSITION", f.to)
        marker(f.to, string.format("noisy English start — block moved by %+.2f s", f.to - f.from))
        moved = moved + 1
      end
    end
    report[#report + 1] = string.format("English lead noise: %d block(s) moved, %d to check", moved, flagged)
  else
    report[#report + 1] = "English lead noise: skipped (run Samahita first)"
  end

  -- 2. revue de synchro
  clear_markers("QA: synchro ?"); clear_markers("QA: sync?")
  local split_tr = find_track(TRACK_SPLIT)
  if split_tr then
    local rv = M.review(track_items(split_tr), track_items(dub_tr))
    for _, x in ipairs(rv.en_without_dub) do marker(x.start, "sync? English with no dub opposite") end
    for _, x in ipairs(rv.dub_without_en) do marker(x.start, "sync? dub with no English opposite") end
    report[#report + 1] = string.format("Sync review: %d English without dub, %d dub without English",
      #rv.en_without_dub, #rv.dub_without_en)
  else
    report[#report + 1] = "Sync review: skipped (no \"" .. TRACK_SPLIT .. "\" track)"
  end

  -- 3. blocs non cales
  clear_markers("QA: non calé"); clear_markers("QA: unmatched")
  local un_tr = find_track(TRACK_UNSYNC)
  local un = track_items(un_tr)
  local red = r.ColorToNative(RED[1], RED[2], RED[3]) | 0x1000000
  for _, it in ipairs(un) do
    r.SetMediaItemInfo_Value(it.id, "I_CUSTOMCOLOR", red)
    marker(it.position, "unmatched (Samahita)")
  end
  report[#report + 1] = string.format("Unmatched blocks: %d (red, marked)", #un)

  -- 4. piste Unmatched vide
  if un_tr and #un == 0 then
    r.DeleteTrack(un_tr)
    report[#report + 1] = "Empty \"" .. TRACK_UNSYNC .. "\" track removed"
  end

  r.PreventUIRefresh(-1); r.UpdateArrange(); r.TrackList_AdjustWindows(false)
  r.Undo_EndBlock("Samahita: mix / QA after sync", -1)

  -- 6-7. mixage (lectures en arriere-plan), puis 5. rapport QA sur le resultat
  local qdir = adir .. "qa"
  r.RecursiveCreateDirectory(qdir, 0)
  run_mix(dub_tr, qdir, function(mix_lines)
    local qa_path, measured = qa_report(adir, dub_tr, res, report, mix_lines)
    tm_step("QA report")
    local tml = tm_line()
    mix_lines[#mix_lines + 1] = tml
    local fq = io.open(qa_path, "ab"); if fq then fq:write("\n## Timing\n\n- " .. tml .. "\n"); fq:close() end
    local out = {}
    for _, l in ipairs(report) do out[#out + 1] = l end
    for _, l in ipairs(mix_lines) do out[#out + 1] = l end
    out[#out + 1] = "QA report" .. (measured and "" or " (levels not measured)") .. ": " .. qa_path
    if CHM then box("ok", table.concat(out, "\n")) else
      box("ok", table.concat(out, "\n") .. "\n\nMarkers start with \"QA:\". One Cmd+Z undoes the mix.") end
  end)
end

if rawget(_G, "AUTOSYNC_MIX_TEST") then return M end
do
  local ok, err = pcall(main)
  if not ok then
    pcall(r.PreventUIRefresh, -1)
    box("error", "Mix error: " .. tostring(err))
  end
end
