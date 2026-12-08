-- @description Samahita - Subtitles edit (move text to the previous / next subtitle, retimed on the dub)
-- @version 1.0
-- @author (AutoSync)
-- @about
--   Shortcut: Shift+T (21/11 ; before: Ctrl+Option+E). Run it again to close the window.
--   Shows the selected subtitle of the "Subtitles" track (or the one under the edit cursor).
--   In the text, place the cursor or select words, then:
--     Shift+Left  : the text BEFORE the selection / cursor goes to the end of the previous subtitle;
--     Shift+Right : the text AFTER the selection / cursor goes to the start of the next subtitle;
--     Shift+Down  : the subtitle is cut in two at the cursor (text before -> part 1, after -> part 2).
--   Both subtitles are then retimed on the dub words (AssemblyAI transcription of the dub):
--   start 2 frames before the first word's sound, end 0.6 s after the last word, never overlapping.
--   The video shows the change at once (Video processor text updated). One Cmd+Z per action.
--   Typing in the box changes the text (saved when you leave the box). Requires ReaImGui 0.9+.
--   Position / size / colour: in the style window (Option+T, section "Position", XY pad) since 21/11.
--   "Titles": a second track with its own style, drawn above the subtitles; "Add a title at the edit cursor".
--   Titles are not retimed on the dub and are not in the subtitle .srt.

local r = reaper
local TITLE = "Samahita - Subtitles edit"
if not r.ImGui_GetBuiltinPath then
  r.MB("This tool needs ReaImGui 0.9 or newer (Extensions > ReaPack > ReaTeam Extensions).", TITLE, 0)
  return
end
package.path = r.ImGui_GetBuiltinPath() .. "/?.lua"
local ImGui = require "imgui" "0.9"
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
local DIR = (debug.getinfo(1, "S").source:match("^@(.*[/\\])") or "")
local SL = dofile(DIR .. "autosync_subtitles_lib.lua")
local E = dofile(DIR .. "autosync_subtitle_edit_lib.lua")

if r.set_action_options then r.set_action_options(1) end   -- relancer l'action = fermer la fenetre

local ctx = ImGui.CreateContext(TITLE)
-- Texte des sous-titres en grand (19/11) : polices attachees au depart (ReaImGui 0.9), taille choisie par A- / A+.
local TEXT_SIZES = { 16, 20, 24, 28, 34 }
local FONTS = {}
for i, sz in ipairs(TEXT_SIZES) do FONTS[i] = ImGui.CreateFont("sans-serif", sz); ImGui.Attach(ctx, FONTS[i]) end
local font_i = tonumber(r.GetExtState("AutoSync_subedit", "font")) or 3
-- Sous-titres precedent / suivant (21/11) : libelle en jaune, texte en blanc un peu plus grand.
local function neighbour(label, cue)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, 0xF2C14EFF, label)
  ImGui.SameLine(ctx, 80)
  ImGui.PushFont(ctx, FONTS[1])
  ImGui.TextColored(ctx, 0xFFFFFFFF, cue and (cue.text:gsub("\n", " / ")) or "-")
  ImGui.PopFont(ctx)
end
if not FONTS[font_i] then font_i = 3 end
local caret = ImGui.CreateFunctionFromEEL("pos = CursorPos; s0 = SelectionStart; s1 = SelectionEnd;")
ImGui.Attach(ctx, caret)   -- (23/11) sinon detruite par ReaImGui quand la zone de texte n'est pas affichee (piste Titles vide)
local IS_MAC = (r.GetOS() or ""):find("OSX") or (r.GetOS() or ""):find("mac")
local st = { which = 1, scope = 1, item = nil, buf = "", gen = 0, msg = "", msg_ok = true, data = nil, data_key = nil, style = nil, focus = false }

-- ── piste et items ────────────────────────────────────────────
local function items(tr)
  local out = {}
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
      local _, notes = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      local p = r.GetMediaItemInfo_Value(it, "D_POSITION")
      out[#out + 1] = { it = it, start = p, ["end"] = p + r.GetMediaItemInfo_Value(it, "D_LENGTH"),
                        text = (notes or ""):gsub("\r", "") }
    end
  end
  table.sort(out, function(a, b) return a.start < b.start end)
  return out
end

local function index_of(list, it)
  for k, x in ipairs(list) do if x.it == it then return k end end
end

-- Sous-titre suivi : item selectionne sur la piste, sinon celui sous le curseur d'edition.
local function wanted(list)
  for k, x in ipairs(list) do if r.IsMediaItemSelected(x.it) then return k end end
  local cur = r.GetCursorPosition()
  for k, x in ipairs(list) do if cur < x["end"] then return k end end
  return #list > 0 and #list or nil
end

local function load(list, k, select)
  st.item = list[k].it
  st.buf = list[k].text
  st.last = st.buf           -- texte de l'item tel que la fenetre le connait (fix annulation 19/11)
  st.gen = st.gen + 1
  ImGui.Function_SetValue(caret, "pos", 0); ImGui.Function_SetValue(caret, "s0", 0); ImGui.Function_SetValue(caret, "s1", 0)
  if select then
    r.SelectAllMediaItems(0, false)
    r.SetMediaItemSelected(st.item, true)
    r.SetEditCurPos(list[k].start, true, true)   -- la video montre ce sous-titre
    r.UpdateArrange()
  end
end

-- ── donnees du recalage (mises en cache par projet) ───────────
local function project_dirs()
  local _, fn = r.EnumProjects(-1, "")
  local d = fn and fn:match("(.+)[/\\]")
  if not d then return nil end
  local base = d .. sep() .. "AutoSync"
  return base, base .. sep() .. "subtitles"
end

local function data()
  local base, subs = project_dirs()
  if not base then return nil, "project not saved" end
  local tf = subs .. sep() .. "transcription.json"
  local f = io.open(tf, "rb")
  local stamp = f and f:seek("end") or 0
  if f then f:close() end
  local key = tf .. "|" .. stamp
  if st.data_key == key then return st.data, st.data_err end
  st.data_key, st.data, st.data_err = key, nil, nil
  local tr = SL.read_json(tf)
  if not tr or not tr.words then
    st.data_err = "no dub transcription (AutoSync/subtitles/transcription.json): text moved, times kept"
    return nil, st.data_err
  end
  local words = {}
  for _, w in ipairs(tr.words) do
    if w.start and w["end"] then words[#words + 1] = { w.start / 1000, w["end"] / 1000, SL.norm(w.text or "") } end
  end
  local lvl = SL.wav_levels(subs .. sep() .. "dub_mix.wav", SL.HOP)
  local tw = SL.read_json(base .. sep() .. "transcript_words.json")
  local dub_items = SL.read_json(subs .. sep() .. "dub_items.json") or {}
  local blocks = (tw and tw.dub and tw.dub.clips) and SL.block_onsets(tw.dub.clips, dub_items, SL.BLOCK_LEAD) or {}
  local fps = SL.video_fps(0, SL.find_ffmpeg())
  st.data = { words = words, lvl = lvl, blocks = blocks, fps = fps or 25 }
  return st.data
end

local function sync_video(tr)
  if not st.style then
    local lib = SL.load_style(DIR:gsub("[/\\]$", ""))
    st.style = lib or false
  end
  if st.style then pcall(st.style.sync_cues, tr) end
end

local function max_chars(tr, list)
  local _, c = r.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_chars", "", false)
  if tonumber(c) then return tonumber(c) end
  local t = {}
  for _, x in ipairs(list) do t[#t + 1] = x.text end
  return E.max_chars(t, 29)
end

local function say(ok, s) st.msg_ok, st.msg = ok, s end

-- ── actions ───────────────────────────────────────────────────
local function save_text(tr, list)
  local k = index_of(list, st.item)
  if not k or st.buf == st.last then return end      -- rien tape : ne jamais reecrire l'item
  r.Undo_BeginBlock2(0)
  r.GetSetMediaItemInfo_String(st.item, "P_NOTES", st.buf, true)
  sync_video(tr)
  r.Undo_EndBlock2(0, "Samahita: subtitle text edited", -1)
  r.UpdateArrange()
  list[k].text = st.buf
  st.last = st.buf
end

local function move(tr, list, dir)
  local k = index_of(list, st.item)
  if not k then return end
  local pos = math.floor(ImGui.Function_GetValue(caret, "pos") + 0.5)
  local s0 = math.floor(ImGui.Function_GetValue(caret, "s0") + 0.5)
  local s1 = math.floor(ImGui.Function_GetValue(caret, "s1") + 0.5)
  if s0 ~= s1 then pos = (dir < 0) and math.min(s0, s1) or math.max(s0, s1) end
  local mc = max_chars(tr, list)
  local a, b, why
  if dir < 0 then a, b = E.move_before(st.buf, pos, list[k - 1] and list[k - 1].text, mc)
  else a, b = E.move_after(st.buf, pos, list[k + 1] and list[k + 1].text, mc) end
  if not a then say(false, b); return end
  local cues = {}
  for i, x in ipairs(list) do cues[i] = { start = x.start, ["end"] = x["end"], text = x.text } end
  local idx = dir < 0 and { k - 1, k } or { k, k + 1 }
  cues[idx[1]].text, cues[idx[2]].text = a, b
  local d, derr
  if st.which ~= 2 then d, derr = data() end      -- piste Titles : pas de recalage sur le doublage
  local changed, warn = {}, {}
  if d then
    local lvl = d.lvl
    local function onset(s)
      if lvl and #lvl > 0 then return SL.sound_onsets({ s }, lvl, SL.HOP)[1] end
      return s
    end
    changed, warn = E.retime(cues, idx, d.words, onset, d.blocks, d.fps, SL.norm)
  else
    warn = { derr }
  end
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  for _, i in ipairs(idx) do r.GetSetMediaItemInfo_String(list[i].it, "P_NOTES", cues[i].text, true) end
  for _, i in ipairs(changed) do
    r.SetMediaItemInfo_Value(list[i].it, "D_POSITION", cues[i].start)
    r.SetMediaItemInfo_Value(list[i].it, "D_LENGTH", cues[i]["end"] - cues[i].start)
  end
  sync_video(tr)
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
  r.Undo_EndBlock2(0, dir < 0 and "Samahita: subtitle text to the previous one + retime"
                               or "Samahita: subtitle text to the next one + retime", -1)
  st.buf = cues[k].text
  st.last = st.buf
  st.gen = st.gen + 1
  st.focus = true
  local n = 0
  for _ in pairs(changed) do n = n + 1 end
  say(#warn == 0, (dir < 0 and "Sent to the previous subtitle" or "Sent to the next subtitle") ..
      (d and string.format("; %d subtitle(s) retimed on the dub", n) or "") ..
      (#warn > 0 and (". " .. table.concat(warn, ". ")) or "."))
  r.SetEditCurPos(cues[idx[1]].start, true, true)
end

-- Shift+Bas : coupe le sous-titre en deux items au curseur, puis recale les deux parties.
local function new_item_like(tr, src)
  local _, chunk = r.GetItemStateChunk(src, "", false)
  chunk = chunk:gsub("\n%s*IGUID [^\n]*", ""):gsub("\n%s*GUID [^\n]*", "")
  local it = r.AddMediaItemToTrack(tr)
  r.SetItemStateChunk(it, chunk, false)
  return it
end

local function cut(tr, list)
  local k = index_of(list, st.item)
  if not k then return end
  local pos = math.floor(ImGui.Function_GetValue(caret, "pos") + 0.5)
  local s0 = math.floor(ImGui.Function_GetValue(caret, "s0") + 0.5)
  local s1 = math.floor(ImGui.Function_GetValue(caret, "s1") + 0.5)
  if s0 ~= s1 then pos = math.min(s0, s1) end
  local one, two, frac = E.split(st.buf, pos, max_chars(tr, list))
  if not one then say(false, two); return end
  local x = list[k]
  -- partie 2 inseree juste apres ; temps provisoires a la part de caracteres
  local mid = x.start + (x["end"] - x.start) * frac
  local cues = {}
  for i, y in ipairs(list) do
    if i < k then cues[#cues + 1] = { start = y.start, ["end"] = y["end"], text = y.text } end
  end
  cues[#cues + 1] = { start = x.start, ["end"] = mid, text = one }
  cues[#cues + 1] = { start = mid, ["end"] = x["end"], text = two }
  for i = k + 1, #list do cues[#cues + 1] = { start = list[i].start, ["end"] = list[i]["end"], text = list[i].text } end
  local d, derr
  if st.which ~= 2 then d, derr = data() end
  local warn = {}
  if d then
    local lvl = d.lvl
    local function onset(s)
      if lvl and #lvl > 0 then return SL.sound_onsets({ s }, lvl, SL.HOP)[1] end
      return s
    end
    local _
    _, warn = E.retime(cues, { k, k + 1 }, d.words, onset, d.blocks, d.fps, SL.norm)
  else
    warn = { derr }
  end
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  local it2 = new_item_like(tr, x.it)
  r.GetSetMediaItemInfo_String(x.it, "P_NOTES", one, true)
  r.GetSetMediaItemInfo_String(it2, "P_NOTES", two, true)
  r.SetMediaItemInfo_Value(x.it, "D_POSITION", cues[k].start)
  r.SetMediaItemInfo_Value(x.it, "D_LENGTH", cues[k]["end"] - cues[k].start)
  r.SetMediaItemInfo_Value(it2, "D_POSITION", cues[k + 1].start)
  r.SetMediaItemInfo_Value(it2, "D_LENGTH", cues[k + 1]["end"] - cues[k + 1].start)
  if cues[k - 1] and math.abs(cues[k - 1]["end"] - list[k - 1]["end"]) > 1e-4 then   -- precedent rallonge (< 4 images)
    r.SetMediaItemInfo_Value(list[k - 1].it, "D_LENGTH", cues[k - 1]["end"] - list[k - 1].start)
  end
  r.SetMediaItemSelected(it2, false)
  sync_video(tr)
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
  r.Undo_EndBlock2(0, "Samahita: subtitle cut in two + retime", -1)
  st.buf = one
  st.last = one
  st.gen = st.gen + 1
  st.focus = true
  say(#warn == 0, "Cut in two" .. (d and "; both parts retimed on the dub" or "") ..
      (#warn > 0 and (". " .. table.concat(warn, ". ")) or "."))
  r.SetEditCurPos(cues[k].start, true, true)
end

-- ── Titles : split vers une piste AU-DESSUS (29/11) ──
-- Coupe au curseur comme les sous-titres ; le DEBUT de la phrase part sur une piste Titles juste au-dessus et
-- la suite reste sur la piste (29/11)
-- (creee si besoin : copie de la piste sans ses items, donc meme style), item de meme position et meme longueur.
local function is_titles_name(n) return (n or ""):lower():match("^titles") ~= nil end
local function strip_items(chunk)
  local out, depth = {}, 0
  for line in (chunk .. "\n"):gmatch("(.-)\n") do
    local l = line:match("^%s*(.-)%s*$")
    if depth > 0 then
      if l:sub(1, 1) == "<" then depth = depth + 1 elseif l == ">" then depth = depth - 1 end
    elseif l:match("^<ITEM") then depth = 1
    elseif not l:match("^TRACKID ") and not l:match("^FXID ") then out[#out + 1] = line end
  end
  return table.concat(out, "\n")
end
local function titles_above(tr)
  local idx = math.floor(r.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")) - 1
  if idx > 0 then
    local up = r.GetTrack(0, idx - 1)
    local _, n = r.GetTrackName(up)
    if is_titles_name(n) then return up, false end
  end
  local used = {}
  for i = 0, r.CountTracks(0) - 1 do local _, n = r.GetTrackName(r.GetTrack(0, i)); used[n] = true end
  local num = 2
  while used["Titles " .. num] do num = num + 1 end
  local _, chunk = r.GetTrackStateChunk(tr, "", false)
  r.InsertTrackAtIndex(idx, false)
  local up = r.GetTrack(0, idx)
  r.SetTrackStateChunk(up, strip_items(chunk), false)
  r.GetSetMediaTrackInfo_String(up, "P_NAME", "Titles " .. num, true)
  return up, true
end
local function split_title_above(tr, list)
  local k = index_of(list, st.item)
  if not k then return end
  local pos = math.floor(ImGui.Function_GetValue(caret, "pos") + 0.5)
  local s0 = math.floor(ImGui.Function_GetValue(caret, "s0") + 0.5)
  local s1 = math.floor(ImGui.Function_GetValue(caret, "s1") + 0.5)
  if s0 ~= s1 then pos = math.min(s0, s1) end
  local one, two = E.split(st.buf, pos, max_chars(tr, list))
  if not one then say(false, two); return end
  local x = list[k]
  r.Undo_BeginBlock2(0)
  r.PreventUIRefresh(1)
  local up, created = titles_above(tr)
  local it2 = new_item_like(up, x.it)            -- meme position, meme longueur, meme reglage d'item
  r.GetSetMediaItemInfo_String(it2, "P_NOTES", one, true)     -- debut : piste du dessus
  r.GetSetMediaItemInfo_String(x.it, "P_NOTES", two, true)     -- suite : reste ici
  r.SetMediaItemSelected(it2, false)
  sync_video(tr); sync_video(up)
  r.PreventUIRefresh(-1)
  r.TrackList_AdjustWindows(false)
  r.UpdateArrange()
  r.Undo_EndBlock2(0, (TITLE:match("^(%S+)") or "AutoSync") .. ": title split to the track above", -1)
  st.buf, st.last = two, two
  st.gen = st.gen + 1
  st.focus = true
  local _, un = r.GetTrackName(up)
  say(true, string.format("Split: the start of the sentence is on the track \"%s\" above%s, the rest stays here.", un, created and " (created)" or ""))
end

-- ── apparence : position / taille / couleur (pave XY 18/11 ; par sous-titre et piste Titles 19/11) ──
-- "All" : parametres du Video processor de la piste (Position X = centre du bloc, Position Y = bas du bloc,
-- Text size, Text RGB). "This one only" : reglage de l'item seul (P_EXT:AutoSync_ov, repris dans la table
-- du code par le script de style) ; l'item est colore pour le reperer. Une annulation par geste.
local OV_COLOR = r.ColorToNative(255, 150, 0) | 0x1000000

local function style_fx(tr)
  if not st.style then
    local lib = SL.load_style((DIR:gsub("[/\\]$", "")))
    st.style = lib or false
  end
  if not st.style then return -1 end
  return st.style.find_fx(tr)
end

local function param_index(tr, fx, label)
  for i = 0, r.TrackFX_GetNumParams(tr, fx) - 1 do
    local _, n = r.TrackFX_GetParamName(tr, fx, i)
    if n == label then return i end
  end
end

local function get_ov(it)
  local o = st.style and st.style.item_ov(it)
  return o
end

local function set_ov(it, o)
  local txt = (o and st.style.ov_text(o)) or ""
  r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", txt, true)
  r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", txt ~= "" and OV_COLOR or 0)
end

local function aspect(tr)
  local sub = SL.find_track(0)
  local _, preset = r.GetSetMediaTrackInfo_String(sub or tr, "P_EXT:AutoSync_subtitle_preset", "", false)
  return (preset or ""):find("9:16") and (9 / 16) or (16 / 9)
end

local function sync_soon(tr, now)
  if now or (r.time_precise() - (st.last_sync or 0)) > 0.12 then
    sync_video(tr); st.last_sync = r.time_precise()
  else
    st.sync_pending = tr
  end
end

-- ── fenetre ───────────────────────────────────────────────────
-- Piste suivie : celle de l'item selectionne (Subtitles ou Titles), sinon le choix de la fenetre.
local function current_track()
  local sel = r.GetSelectedMediaItem(0, 0)
  if sel and not st.active then
    local _, n = r.GetTrackName(r.GetMediaItem_Track(sel))
    if is_titles_name(n) then st.which = 2; st.ttrack = r.GetMediaItem_Track(sel)       -- Titles, Titles 2... (29/11)
    elseif n == SL.TRACK or n == SL.OLD_TRACK then st.which = 1 end
  end
  if st.which == 2 then
    if st.ttrack and r.ValidatePtr2(0, st.ttrack, "MediaTrack*") then return st.ttrack end
    return SL.titles_track(0, (DIR:gsub("[/\\]$", "")), false)
  end
  return SL.find_track(0)
end

-- Nouveau titre au curseur d'edition (item vide, 4 s, texte en note).
local function add_title(tr)
  local pos = r.GetCursorPosition()
  r.Undo_BeginBlock2(0)
  local it = r.AddMediaItemToTrack(tr)
  r.SetMediaItemInfo_Value(it, "D_POSITION", pos)
  r.SetMediaItemInfo_Value(it, "D_LENGTH", 4)
  r.GetSetMediaItemInfo_String(it, "P_NOTES", "Title", true)
  r.SelectAllMediaItems(0, false)
  r.SetMediaItemSelected(it, true)
  sync_video(tr)
  r.Undo_EndBlock2(0, "Samahita: title added", -1)
  r.UpdateArrange()
  st.item = nil
  say(true, "Title added at the edit cursor (4 s): type its text, then move / resize the item.")
end

local function frame()
  if st.sync_pending and r.time_precise() - (st.last_sync or 0) > 0.12 then
    sync_video(st.sync_pending); st.sync_pending = nil; st.last_sync = r.time_precise()
  end
  local tr = current_track()
  if ImGui.RadioButton(ctx, "Subtitles", st.which ~= 2) then st.which = 1; st.item = nil; tr = current_track() end
  ImGui.SameLine(ctx, 0, 14)
  if ImGui.RadioButton(ctx, "Titles", st.which == 2) then st.which = 2; st.item = nil; tr = current_track() end
  if st.which == 2 then
    ImGui.SameLine(ctx, 0, 24)
    if not tr then
      if ImGui.Button(ctx, "Create the Titles track") then
        local t, err = SL.titles_track(0, (DIR:gsub("[/\\]$", "")), true)
        if t then say(not err, err or "Titles track created at the top, with its own style.") else say(false, err) end
        tr = t
      end
    elseif ImGui.Button(ctx, "Add a title at the edit cursor") then
      add_title(tr)
    end
  end
  ImGui.Separator(ctx)
  if not tr then
    ImGui.Text(ctx, st.which == 2 and "No \"Titles\" track yet." or "No \"Subtitles\" track in this project (Shift+Ctrl+T creates it).")
    if st.msg ~= "" then ImGui.Text(ctx, st.msg) end
    return
  end
  local list = items(tr)
  if #list == 0 then
    ImGui.Text(ctx, st.which == 2 and "The \"Titles\" track is empty: add a title." or "The \"Subtitles\" track is empty.")
    if st.msg ~= "" then ImGui.Text(ctx, st.msg) end
    return
  end
  local k = st.item and index_of(list, st.item)
  local w = wanted(list)
  if not k or (w and w ~= k and not st.active) then
    if k and st.buf ~= st.last then save_text(tr, list) end
    load(list, w or 1, false); k = index_of(list, st.item)
  end
  local x = list[k]
  -- Texte change hors de la fenetre (Cmd+Z, autre outil) : on reprend celui de l'item, sinon
  -- l'ancien texte de la fenetre serait reecrit dessus (perte de la 2e ligne apres annulation d'une coupe, 19/11).
  if (x.text ~= st.last or st.reload) and not st.active then
    st.buf, st.last = x.text, x.text
    st.gen = st.gen + 1
    st.reload = nil
  end

  -- 08/12 : Cmd+Z / Cmd+Shift+Z (Ctrl sur PC) dans la fenetre = annuler / refaire de REAPER, sans cliquer
  -- d'abord dans REAPER. Exception : frappe en cours pas encore enregistree -> l'annulation de la zone de
  -- texte (ImGui) garde la main. Apres l'annulation, le texte est relu sur l'item (rien n'est reecrit dessus).
  if ImGui.IsWindowFocused(ctx, ImGui.FocusedFlags_RootAndChildWindows) and ImGui.IsKeyPressed(ctx, ImGui.Key_Z, false)
     and not ImGui.IsKeyDown(ctx, ImGui.Mod_Alt) and not (st.active and st.buf ~= st.last) then
    local cmd = ImGui.IsKeyDown(ctx, ImGui.Mod_Ctrl) or (IS_MAC and ImGui.IsKeyDown(ctx, ImGui.Mod_Super))
    if cmd then
      local redo = ImGui.IsKeyDown(ctx, ImGui.Mod_Shift)
      local what = redo and r.Undo_CanRedo2(0) or r.Undo_CanUndo2(0)
      if what then
        if redo then r.Undo_DoRedo2(0) else r.Undo_DoUndo2(0) end
        say(true, (redo and "Redo: " or "Undo: ") .. what)
      else
        say(false, redo and "Nothing to redo." or "Nothing to undo.")
      end
      st.active, st.reload = false, true
      st.last = st.buf                 -- jamais d'enregistrement du texte de la fenetre par-dessus l'annulation
      st.gen = st.gen + 1              -- la zone de texte perd le focus et sera relue
      r.UpdateArrange()
      return
    end
  end

  -- Shift+Gauche / Shift+Droite (lus avant la zone de texte : selection de l'image precedente)
  if ImGui.IsWindowFocused(ctx, ImGui.FocusedFlags_RootAndChildWindows) and ImGui.IsKeyDown(ctx, ImGui.Mod_Shift)
     and not ImGui.IsKeyDown(ctx, ImGui.Mod_Ctrl) and not ImGui.IsKeyDown(ctx, ImGui.Mod_Alt) then
    if ImGui.IsKeyPressed(ctx, ImGui.Key_LeftArrow, false) then move(tr, list, -1); list = items(tr); k = index_of(list, st.item); x = list[k]
    elseif ImGui.IsKeyPressed(ctx, ImGui.Key_RightArrow, false) then move(tr, list, 1); list = items(tr); k = index_of(list, st.item); x = list[k]
    elseif ImGui.IsKeyPressed(ctx, ImGui.Key_DownArrow, false) then
      if st.which == 2 then split_title_above(tr, list) else cut(tr, list) end
      list = items(tr); k = index_of(list, st.item); x = list[k] end
  end

  local prev, nxt = list[k - 1], list[k + 1]
  -- nombre de caracteres du sous-titre en cours (23/11), lu sur le texte de la fenetre (suit la frappe)
  local per, total = {}, 0
  for ln in ((st.buf or "") .. "\n"):gmatch("(.-)\r?\n") do
    local n = utf8.len(ln) or #ln
    per[#per + 1] = tostring(n); total = total + n
  end
  while #per > 1 and per[#per] == "0" do per[#per] = nil end
  local chars = #per > 1 and string.format("%d chars (%s)", total, table.concat(per, " + ")) or string.format("%d chars", total)
  ImGui.TextColored(ctx, 0x7FD27FFF, string.format("Subtitle %d / %d    %.2f -> %.2f s    %s", k, #list, x.start, x["end"], chars))   -- vert (21/11)
  ImGui.SameLine(ctx)
  local ax = ImGui.GetContentRegionAvail(ctx)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + math.max(0, ax - 64))
  if ImGui.SmallButton(ctx, "A-") and font_i > 1 then font_i = font_i - 1; r.SetExtState("AutoSync_subedit", "font", tostring(font_i), true) end
  ImGui.SameLine(ctx)
  if ImGui.SmallButton(ctx, "A+") and font_i < #FONTS then font_i = font_i + 1; r.SetExtState("AutoSync_subedit", "font", tostring(font_i), true) end
  neighbour("Previous", prev)
  if st.focus then ImGui.SetKeyboardFocusHere(ctx); st.focus = false end
  local changed
  ImGui.PushFont(ctx, FONTS[font_i])          -- seul le sous-titre en cours est en grand (21/11)
  changed, st.buf = ImGui.InputTextMultiline(ctx, "##txt" .. st.gen, st.buf, -1, ImGui.GetTextLineHeight(ctx) * 2.6 + 12,
                                             ImGui.InputTextFlags_CallbackAlways, caret)
  ImGui.PopFont(ctx)
  st.active = ImGui.IsItemActive(ctx)
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then save_text(tr, list); say(true, "Text saved.") end
  neighbour("Next", nxt)
  ImGui.Separator(ctx)
  -- actions sur le texte en rouge (21/11)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0xB83A3AFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0xD04A4AFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, 0x962E2EFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xFFFFFFFF)
  if ImGui.Button(ctx, "<< Move previous") then move(tr, list, -1) end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Move next >>") then move(tr, list, 1) end
  ImGui.SameLine(ctx)
  if st.which == 2 then
    if ImGui.Button(ctx, "Split to the track above") then split_title_above(tr, list) end
  elseif ImGui.Button(ctx, "Cut in two") then cut(tr, list) end
  ImGui.PopStyleColor(ctx, 4)
  ImGui.SameLine(ctx); ImGui.TextDisabled(ctx, "|"); ImGui.SameLine(ctx)
  -- boutons Prev / Next en jaune, comme les libelles (21/11)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0xF2C14EFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0xF7D272FF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, 0xD9A82FFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0x1A1A1AFF)
  if ImGui.Button(ctx, "< Prev") and prev then save_text(tr, list); load(list, k - 1, true) end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Next >") and nxt then save_text(tr, list); load(list, k + 1, true) end
  ImGui.PopStyleColor(ctx, 4)
  -- rappel des raccourcis : touche en vert, explication en blanc (21/11)
  local keys = { { "Shift+Left", "text before the cursor -> previous" }, { "Shift+Right", "text after -> next" },
                 { "Shift+Down", st.which == 2 and "split: the start goes to the Titles track above" or "cut in two" } }
  for i, kv in ipairs(keys) do
    if i > 1 then ImGui.SameLine(ctx, 0, 18) end
    ImGui.TextColored(ctx, 0x7FD27FFF, kv[1])
    ImGui.SameLine(ctx, 0, 6)
    ImGui.TextColored(ctx, 0xFFFFFFFF, kv[2])
  end
  if st.msg ~= "" then
    if st.msg_ok then ImGui.Text(ctx, st.msg) else ImGui.TextColored(ctx, 0xFF9050FF, st.msg) end
  end
end

local function loop()
  ImGui.SetNextWindowSize(ctx, 660, 540, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, TITLE, true)
  if visible then
    local ok, err = pcall(frame)
    if not ok then ImGui.TextColored(ctx, 0xFF5050FF, "Error: " .. tostring(err)) end
    ImGui.End(ctx)
  end
  if open then r.defer(loop) end
end
r.defer(loop)
