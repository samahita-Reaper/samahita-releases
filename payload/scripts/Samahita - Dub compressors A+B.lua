-- @description Samahita — Dub compressors A+B (template / project update)
-- Piste "Dub" du projet ouvert (modele GLP2026 ou episode) : remplace le compresseur principal
-- ("Compresor", 1er ReaComp) et le "Dub peak compressor" par deux ReaComp en serie :
--   Comp A - Peaks    : fixe, detection crete, attrape seulement les mots forts
--   Comp B - Leveling : nivelle le corps de la voix ; SEUL reglage, fait par le mix (Shift+Ctrl+M),
--                       reduction moyenne visee 2,5 dB pendant la parole
-- Pas de make-up (auto make-up OFF) : la voix entre a -20 LUFS-I et B vise toujours la meme reduction,
-- donc la sortie est stable et le gain du Loudness Limiter reste FIXE (a caler une fois sur des mesures).
-- Place : a l'endroit de l'ancien compresseur principal (apres l'EQ, avant le De-esser de piste).
-- Relancer le script ne cree pas de doublon : A et B existants sont seulement remis aux reglages.
-- Aucune edition du .RPP a la main : tout passe par l'API REAPER, un seul Cmd+Z annule.
-- Noms A / B : les memes que dans autosync_mix_V4.lua (M.COMP_A_NAME / M.COMP_B_NAME).
local r = reaper
local A_NAME, B_NAME = "Comp A - Peaks", "Comp B - Leveling"
local OLD_PEAK_NAME = "Dub peak compressor"
-- 07/12 : gain FIXE du Loudness Limiter avec A+B sans make-up (test : Dub -15,1 LUFS-I a +9 dB, limiteur
-- surtout a 0, quelques pointes 3-4 dB inaudibles ; A garde a -10 dB). Le mix mesure et alerte seulement.
local LIM_GAIN = 9.0

-- name : nom exact du parametre ReaComp ; pat : repli (motif Lua, minuscules) ; exclude : motifs exclus
local A_SET = {
  { "Threshold (dB)", name = "Threshold", value = -10 },
  { "Ratio",          name = "Ratio",     value = 4 },
  { "Attack (ms)",    name = "Attack",    value = 2 },
  { "Release (ms)",   name = "Release",   value = 60 },
  { "Knee (dB)",      name = "Knee",      value = 3 },
  { "RMS size (ms)",  name = "RMS size",  value = 0 },
  { "Pre-comp (ms)",  pat = "pre%-?comp", value = 0 },
  { "Auto make-up",   name = "Auto Make Up Gain", pat = "make ?%-?up", bool = false },
  { "Auto release",   pat = "auto ?%-?rel", bool = false },
}
local B_SET = {
  { "Threshold (dB)", name = "Threshold", value = -21 },   -- depart ; le mix le regle
  { "Ratio",          name = "Ratio",     value = 2.5 },
  { "Attack (ms)",    name = "Attack",    value = 8 },
  { "Release (ms)",   name = "Release",   value = 200 },
  { "Knee (dB)",      name = "Knee",      value = 8 },
  { "RMS size (ms)",  name = "RMS size",  value = 40 },
  { "Pre-comp (ms)",  pat = "pre%-?comp", value = 0 },
  { "Auto make-up",   name = "Auto Make Up Gain", pat = "make ?%-?up", bool = false },
  { "Auto release",   pat = "auto ?%-?rel", bool = false },
}

local function find_track(name)
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i); local _, n = r.GetTrackName(t); if n == name then return t end
  end
end
local function label(tr, i)
  local _, rn = r.TrackFX_GetNamedConfigParm(tr, i, "renamed_name")
  if rn and rn ~= "" then return rn end
  local _, n = r.TrackFX_GetFXName(tr, i, "")
  return n or ""
end
local function is_reacomp(tr, i)
  local _, n = r.TrackFX_GetNamedConfigParm(tr, i, "fx_name")
  if not tostring(n):find("ReaComp", 1, true) then
    local _, n2 = r.TrackFX_GetFXName(tr, i, "")
    if not tostring(n2):find("ReaComp", 1, true) then return false end
  end
  local _, p0 = r.TrackFX_GetParamName(tr, i, 0, "")
  return p0 == "Threshold"
end
local function find_param(tr, fx, spec)
  local n = r.TrackFX_GetNumParams(tr, fx)
  if spec.name then
    for p = 0, n - 1 do
      local _, pn = r.TrackFX_GetParamName(tr, fx, p, ""); if pn == spec.name then return p, pn end
    end
  end
  if spec.pat then
    for p = 0, n - 1 do
      local _, pn = r.TrackFX_GetParamName(tr, fx, p, "")
      if pn:lower():find(spec.pat) then return p, pn end
    end
  end
end
local function shown(tr, fx, p) local _, s = r.TrackFX_GetFormattedParamValue(tr, fx, p, ""); return s or "" end
local function num(s)
  s = tostring(s or "")
  if s:lower():find("inf", 1, true) then return s:find("%-") and -math.huge or math.huge end
  return tonumber(s:match("%-?[%d%.]+"))
end
-- valeur normalisee qui AFFICHE "want" (dichotomie) ; meme methode que le mix
local function set_by_display(tr, fx, p, want)
  local function val(x) r.TrackFX_SetParamNormalized(tr, fx, p, x); return num(shown(tr, fx, p)) end
  local lo, hi = 0.0, 1.0
  local vlo, vhi = val(lo), val(hi)
  for _, h in ipairs({ 0.99, 0.98, 0.95, 0.9, 0.8, 0.5 }) do      -- "inf" en haut (ratio) : valeur lisible
    if vhi and vhi ~= math.huge and vhi ~= -math.huge then break end
    hi = h; vhi = val(hi)
  end
  if not vlo or not vhi then return false end
  if want <= math.min(vlo, vhi) then val(vlo <= vhi and lo or hi); return true end
  if want >= math.max(vlo, vhi) then val(vlo <= vhi and hi or lo); return true end
  local up = vhi >= vlo
  for _ = 1, 48 do
    local mid = (lo + hi) / 2
    local v = val(mid)
    if not v then break end
    if (v < want) == up then lo = mid else hi = mid end
  end
  local a, b = val(lo), val(hi)
  if a and b and math.abs(a - want) <= math.abs(b - want) then val(lo) end
  return true
end
local function apply(tr, fx, name, set, rep)
  r.TrackFX_SetNamedConfigParm(tr, fx, "renamed_name", name)
  r.TrackFX_SetEnabled(tr, fx, true)
  rep[#rep + 1] = name .. ":"
  for _, s in ipairs(set) do
    local p, pn = find_param(tr, fx, s)
    if not p then
      rep[#rep + 1] = string.format("   %-15s PARAMETER NOT FOUND", s[1])
    else
      if s.bool ~= nil then r.TrackFX_SetParamNormalized(tr, fx, p, s.bool and 1 or 0)
      else set_by_display(tr, fx, p, s.value) end
      local want = s.bool ~= nil and (s.bool and "on" or "off") or tostring(s.value)
      local got = shown(tr, fx, p)
      local bad = s.bool == nil and (not num(got) or math.abs(num(got) - s.value) > math.max(0.05 * math.abs(s.value), 0.2))
      rep[#rep + 1] = string.format("   %-15s wanted %-5s -> shows \"%s\"  [%s]%s", s[1], want, got, pn, bad and "   <-- CHECK" or "")
    end
  end
end

local function main()
  local tr = find_track("Dub")
  if not tr then r.ShowMessageBox("No \"Dub\" track in this project.", "Samahita — Dub compressors A+B", 0); return end
  local fa, fb, old_main, old_peak, deess, lim
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local l = label(tr, i)
    if is_reacomp(tr, i) then
      if l == A_NAME then fa = i
      elseif l == B_NAME then fb = i
      elseif l:lower():find("peak", 1, true) then old_peak = i
      elseif not old_main then old_main = i
      else old_peak = old_peak or i end
    elseif not deess and l:find("De-ess", 1, true) then deess = i
    elseif not lim and l:find("Loudness Limiter", 1, true) then lim = i end
  end
  r.Undo_BeginBlock(); r.PreventUIRefresh(1)
  local rep, removed = {}, {}
  if not (fa and fb) then
    -- reperage par GUID (les index changent a chaque ajout / suppression)
    local function g(i) return i and r.TrackFX_GetFXGUID(tr, i) or nil end
    local function idx(guid)
      if not guid then return nil end
      for i = 0, r.TrackFX_GetCount(tr) - 1 do if r.TrackFX_GetFXGUID(tr, i) == guid then return i end end
    end
    local g_anchor = g(old_main or deess or lim)      -- A+B a la place de l'ancien principal, sinon avant le De-esser / limiteur
    local g_main, g_peak, g_a, g_b = g(old_main), g(old_peak), g(fa), g(fb)
    for _, gg in ipairs({ g_a, g_b }) do local i = idx(gg); if i then r.TrackFX_Delete(tr, i) end end   -- A ou B seul : repose les deux
    local pos = idx(g_anchor) or r.TrackFX_GetCount(tr)
    local function add(at)
      local i = r.TrackFX_AddByName(tr, "ReaComp (Cockos)", false, -1000 - at)
      if i < 0 then i = r.TrackFX_AddByName(tr, "ReaComp", false, -1000 - at) end
      return i
    end
    local ia = add(pos)
    local ib = ia >= 0 and add(pos + 1) or -1
    if ia < 0 or ib < 0 then
      r.PreventUIRefresh(-1); r.Undo_EndBlock("Samahita: Dub compressors A+B (failed)", -1)
      r.ShowMessageBox("ReaComp could not be added (is it installed?). Undo (Cmd+Z / Ctrl+Z) if anything changed.",
        "Samahita — Dub compressors A+B", 0)
      return
    end
    g_a, g_b = g(ia), g(ib)
    for _, gg in ipairs({ g_main, g_peak }) do
      local i = idx(gg)
      if i then removed[#removed + 1] = label(tr, i); r.TrackFX_Delete(tr, i) end
    end
    fa, fb = idx(g_a), idx(g_b)
  end
  apply(tr, fa, A_NAME, A_SET, rep)
  apply(tr, fb, B_NAME, B_SET, rep)
  local lim_before                                   -- gain fixe du limiteur (dans le meme Cmd+Z)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    if label(tr, i):find("Loudness Limiter", 1, true) then
      lim_before = shown(tr, i, 0)
      r.TrackFX_SetParam(tr, i, 0, LIM_GAIN)
      break
    end
  end
  r.PreventUIRefresh(-1); r.TrackList_AdjustWindows(false)
  r.Undo_EndBlock("Samahita: Dub compressors A+B", -1)

  -- rapport : chaine finale, parametres reels, noms de tous les parametres de ReaComp (controle)
  local out = { "Samahita — Dub compressors A+B", "" }
  if #removed > 0 then out[#out + 1] = "Removed: " .. table.concat(removed, ", ") end
  out[#out + 1] = "Dub FX chain now:"
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    out[#out + 1] = string.format("   %d. %s%s", i + 1, label(tr, i), r.TrackFX_GetEnabled(tr, i) and "" or "  (bypassed)")
  end
  out[#out + 1] = ""
  for _, l in ipairs(rep) do out[#out + 1] = l end
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    if label(tr, i):find("Loudness Limiter", 1, true) then
      out[#out + 1] = string.format("Loudness Limiter: gain %s -> %s dB, ceiling %s dBTP", lim_before or "?", shown(tr, i, 0), shown(tr, i, 1))
    end
  end
  local names = {}
  for p = 0, r.TrackFX_GetNumParams(tr, fa) - 1 do local _, pn = r.TrackFX_GetParamName(tr, fa, p, ""); names[#names + 1] = pn end
  out[#out + 1] = ""
  out[#out + 1] = "ReaComp parameters (check): " .. table.concat(names, " | ")
  out[#out + 1] = ""
  out[#out + 1] = "Template: save it (File > Save) only after checking these values."
  r.ClearConsole()
  r.ShowConsoleMsg(table.concat(out, "\n") .. "\n")
end

main()
