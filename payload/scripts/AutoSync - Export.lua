-- @description Samahita - Export (Shift+Ctrl+O)
-- @version 1.0
-- @author (AutoSync, 21/11/2026)
-- @about
--   One window, choose what to export, everything goes to <session folder>/Output/ :
--     Audio WAV   48 kHz 16-bit (master mix, dithered)
--     Audio MP3   VBR V0 (best), made from the mix with ffmpeg
--     Video MP4   editing video ("All video" / "Plan") + REAPER mix, rendered by REAPER,
--                 with or without the subtitles (exactly as seen in REAPER)
--     Subtitles   .srt from the "Subtitles" track
--   Name of the files: typed at the top (project name by default). Existing files are replaced.
--   Range: from 0 to the end of the Video track (else the end of the project).
--   Render settings of the project are put back as they were after the export.
--   Requires ReaImGui 0.9+.

local r = reaper
local TITLE = "Samahita - Export"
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
local IS_WIN = PLAT.IS_WIN

if not r.ImGui_GetBuiltinPath then
  r.MB("This tool needs ReaImGui 0.9 or newer (Extensions > ReaPack > ReaTeam Extensions).", TITLE, 0)
  return
end
package.path = r.ImGui_GetBuiltinPath() .. "/?.lua"
local ImGui = require "imgui" "0.9"

local DIR = (debug.getinfo(1, "S").source:match("@(.+)") or ""):match("(.+[/\\])") or ""
local okl, SL = pcall(dofile, DIR .. "autosync_subtitles_lib.lua")
if not okl then r.MB("autosync_subtitles_lib.lua could not be loaded:\n" .. tostring(SL), TITLE, 0); return end

if r.set_action_options then r.set_action_options(1) end   -- relancer l'action = fermer la fenetre

local KEY = "AutoSync_export"
local function getb(k, d) local v = r.GetExtState(KEY, k); if v == "" then return d end; return v == "1" end
local function setb(k, v) r.SetExtState(KEY, k, v and "1" or "0", true) end

local st = {
  wav = getb("wav", true), mp3 = getb("mp3", true), video = getb("video", true),
  vsubs = getb("vsubs", true), vtitles = getb("vtitles", true),   -- titres incrustes dans la video (24/11)
  srt = getb("srt", true), tl = getb("tl", false),
  name = nil, proj_key = nil, report = nil, busy = 0,
}

-- ── projet ────────────────────────────────────────────────────
local function project()
  local _, fn = r.EnumProjects(-1, "")
  local dir, file = (fn or ""):match("(.+)[/\\]([^/\\]+)$")
  if not dir then return nil end
  return { fn = fn, dir = dir, base = file:gsub("%.[Rr][Pp][Pp]$", "") }
end

local function track_named(name)
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n:lower() == name:lower() then return t end
  end
end

local function video_items()
  -- 29/11 : la video de montage est sur la piste "Video plan" (au-dessus de la video anglaise) si elle existe
  local tr = track_named("Video plan")
  if not tr or r.CountTrackMediaItems(tr) == 0 then tr = track_named("Video") end
  local out, last = {}, 0
  if tr then
    for i = 0, r.CountTrackMediaItems(tr) - 1 do
      local it = r.GetTrackMediaItem(tr, i)
      local tk = r.GetActiveTake(it)
      local src = tk and r.GetMediaItemTake_Source(tk)
      out[#out + 1] = src and r.GetMediaSourceFileName(src, "") or ""
      last = math.max(last, r.GetMediaItemInfo_Value(it, "D_POSITION") + r.GetMediaItemInfo_Value(it, "D_LENGTH"))
    end
  end
  return out, last
end

local function clean_name(s)
  s = (s or ""):gsub('[/\\:%*%?"<>|]', "_"):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

-- fichier present ET non vide (25/11 : un WAV de 0 Ko ou reduit a son en-tete apres un rendu rate n'est pas "exporte")
local function exists(p) local f = io.open(p, "rb"); if f then local n = f:seek("end"); f:close(); return n > 1024 end; return false end

local function run(cmd) return PLAT.exec(cmd, 1800000) end
local function capture(cmd) return PLAT.run(cmd, 20000, true) or "" end

-- ── base64 (format de rendu REAPER) ────────────────────────────
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(data)
  return ((data:gsub(".", function(x)
    local bits, b = "", x:byte()
    for i = 8, 1, -1 do bits = bits .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
    return bits
  end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
    if #x < 6 then return "" end
    local c = 0
    for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
    return B64:sub(c + 1, c + 1)
  end) .. ({ "", "==", "=" })[#data % 3 + 1])
end

local FMT_WAV16 = "ZXZhdxAAAQ=="   -- "evaw", 16 bits, (identique au rendu WAV 16 bits de REAPER)

-- Video FFmpeg/LibAV de REAPER : MP4, H.264, AAC (meme structure qu'un rendu REAPER du 14/11).
local function fmt_mp4_ffmpeg(w, h, fps)
  return b64(string.pack("<c4i4i4i4i4i4i4i4fi4i4", "PMFF", 7, 0, 16000, 0, 256, w, h, fps, 1, 95) .. "\0\0")
end
-- Mac (24/11) : encodeur video integre de REAPER "Video (Mac AVFoundation encoder)", MP4 / H.264 / AAC,
-- sans bibliotheque FFmpeg (structure relevee sur un reglage de l'auteur ; debits 16000 / 256 kbps comme FFmpeg).
local function fmt_mp4_avf(w, h, fps)
  return b64(string.pack("<c4i4i4i4i4i4i4i4fi4i4", "FVAX", 0, 0, 16000, 0, 256, w, h, fps, 0, 95) .. "\0\0")
end
-- encodeur principal selon le systeme, l'autre en repli
-- Linux (16/12) : pas d'AVFoundation -> encodeur FFmpeg/libav de REAPER (bibliotheques libavformat / libavcodec
-- du systeme, paquet ffmpeg), comme sous Windows. Avant : rendu AVFoundation rate a chaque export, WAV refait
-- seul, puis repli FFmpeg (4 passes au lieu d'une).
local function fmt_mp4(w, h, fps)
  if IS_WIN or PLAT.IS_LINUX then return fmt_mp4_ffmpeg(w, h, fps), nil, "FFmpeg" end
  return fmt_mp4_avf(w, h, fps), fmt_mp4_ffmpeg(w, h, fps), "AVFoundation"
end

-- Taille d'image lue dans l'en-tete MP4 / MOV (24/11, sans ffprobe) : piste video (hdlr "vide"), boite tkhd
-- (largeur / hauteur en 16.16), rotation de 90 / 270 degres de la matrice -> largeur et hauteur echangees.
local function mp4_size(file)
  local f = io.open(file, "rb")
  if not f then return nil end
  local fsize = f:seek("end")
  local function u32(s, i) return string.unpack(">I4", s, i) end
  local function boxes(from, to)                          -- iterateur : type, debut du contenu, fin
    local pos = from
    return function()
      if pos + 8 > to then return nil end
      f:seek("set", pos)
      local hd = f:read(8); if not hd or #hd < 8 then return nil end
      local size, typ, hl = u32(hd, 1), hd:sub(5, 8), 8
      if size == 1 then local x = f:read(8); if not x then return nil end; size = string.unpack(">I8", x); hl = 16
      elseif size == 0 then size = to - pos end
      if size < hl then return nil end
      local s, e = pos + hl, pos + size
      pos = e
      return typ, s, math.min(e, to)
    end
  end
  local w, h
  local ok = pcall(function()
    for typ, s, e in boxes(0, fsize) do
      if typ == "moov" then
        for t2, s2, e2 in boxes(s, e) do
          if t2 == "trak" then
            local tk, vide
            for t3, s3, e3 in boxes(s2, e2) do
              if t3 == "tkhd" then f:seek("set", s3); tk = f:read(e3 - s3)
              elseif t3 == "mdia" then
                for t4, s4 in boxes(s3, e3) do
                  if t4 == "hdlr" then f:seek("set", s4 + 8); vide = (f:read(4) == "vide") end
                end
              end
            end
            if vide and tk and #tk >= 84 then
              local v = tk:byte(1)
              -- debut de la matrice : version/flags, dates, id, reserve, duree, reserve 8, couche / groupe / volume
              local mo = (v == 1) and (1 + 4 + 8 + 8 + 4 + 4 + 8 + 8 + 8) or (1 + 4 + 4 + 4 + 4 + 4 + 4 + 8 + 8)
              local a, b = string.unpack(">i4", tk, mo), string.unpack(">i4", tk, mo + 4)
              local ww, hh = u32(tk, mo + 36) / 65536, u32(tk, mo + 40) / 65536
              if ww > 0 and hh > 0 then
                w, h = math.floor(ww + 0.5), math.floor(hh + 0.5)
                if a == 0 and b ~= 0 then w, h = h, w end       -- rotation 90 / 270
                return
              end
            end
          end
        end
      end
    end
  end)
  f:close()
  if ok and w then return w, h end
end

local function video_size(file, ffmpeg)
  if not file or file == "" then return nil end
  local ext = (file:match("%.(%w+)$") or ""):lower()
  if ext == "mp4" or ext == "mov" or ext == "m4v" then
    local w, h = mp4_size(file)
    if w then return w, h end
  end
  if ffmpeg == "" then return nil end
  local probe = PLAT.ffprobe_for(ffmpeg)
  local out = capture(string.format('"%s" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "%s"', probe, file))
  local w, h = out:match("(%d+),(%d+)")
  return tonumber(w), tonumber(h)
end

-- ── rendu REAPER (reglages du projet remis ensuite) ─────────────
local NUMS = { "RENDER_SETTINGS", "RENDER_BOUNDSFLAG", "RENDER_STARTPOS", "RENDER_ENDPOS", "RENDER_SRATE",
               "RENDER_CHANNELS", "RENDER_ADDTOPROJ", "RENDER_DITHER", "RENDER_NORMALIZE", "RENDER_TAILFLAG" }
local STRS = { "RENDER_FILE", "RENDER_PATTERN", "RENDER_FORMAT", "RENDER_FORMAT2" }

local function render(dir, name, fmt, t_end, dither, fmt2)
  local saved = { n = {}, s = {} }
  for _, k in ipairs(NUMS) do saved.n[k] = r.GetSetProjectInfo(0, k, 0, false) end
  for _, k in ipairs(STRS) do local _, v = r.GetSetProjectInfo_String(0, k, "", false); saved.s[k] = v end
  r.GetSetProjectInfo(0, "RENDER_SETTINGS", 0, true)        -- master mix
  r.GetSetProjectInfo(0, "RENDER_BOUNDSFLAG", 0, true)      -- plage personnalisee
  r.GetSetProjectInfo(0, "RENDER_STARTPOS", 0, true)
  r.GetSetProjectInfo(0, "RENDER_ENDPOS", t_end, true)
  r.GetSetProjectInfo(0, "RENDER_SRATE", 48000, true)
  r.GetSetProjectInfo(0, "RENDER_CHANNELS", 2, true)
  r.GetSetProjectInfo(0, "RENDER_ADDTOPROJ", 0, true)
  r.GetSetProjectInfo(0, "RENDER_DITHER", dither and 1 or 0, true)
  r.GetSetProjectInfo(0, "RENDER_NORMALIZE", 0, true)       -- le mix est deja au bon niveau
  r.GetSetProjectInfo(0, "RENDER_TAILFLAG", 0, true)
  r.GetSetProjectInfo_String(0, "RENDER_FILE", dir, true)
  r.GetSetProjectInfo_String(0, "RENDER_PATTERN", name, true)
  r.GetSetProjectInfo_String(0, "RENDER_FORMAT", fmt, true)
  r.GetSetProjectInfo_String(0, "RENDER_FORMAT2", fmt2 or "", true)   -- format secondaire : WAV + MP4 en un passage
  r.Main_OnCommand(41824, 0)                                -- File: Render project, using the most recent render settings
  for _, k in ipairs(NUMS) do r.GetSetProjectInfo(0, k, saved.n[k], true) end
  for _, k in ipairs(STRS) do r.GetSetProjectInfo_String(0, k, saved.s[k], true) end
end

-- ── export ────────────────────────────────────────────────────
-- ── Timeline DaVinci (FCPXML 1.10 23/11) ─────────────
-- Video de montage (piste Video), mix WAV exporte, sous-titres et titres en titres "Text" (police, taille,
-- couleur, position relevees sur le Video processor de chaque piste et sur les reglages par item).
local function xml_esc(t)
  return (tostring(t or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end
local function file_url(path)
  local p = path:gsub("\\", "/")
  if not p:match("^/") then p = "/" .. p end
  return "file://" .. p:gsub("[^%w%-%._~/:]", function(c) return string.format("%%%02X", c:byte()) end)
end
local function rate_of(fps)
  for _, x in ipairs({ { 23.976, 24000, 1001 }, { 29.97, 30000, 1001 }, { 59.94, 60000, 1001 } }) do
    if math.abs(fps - x[1]) < 0.01 then return x[2], x[3] end
  end
  return math.floor(fps + 0.5), 1
end
local function track_items(name_lower)
  local out = {}
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n:lower() == name_lower then
      for k = 0, r.CountTrackMediaItems(t) - 1 do
        local it = r.GetTrackMediaItem(t, k)
        if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then out[#out + 1] = it end
      end
      return out, t
    end
  end
  return out, nil
end
-- Pistes de titres (24/11) : une ou plusieurs, nom commencant par "Titles" (pas les sous-titres)
local function titles_tracks()
  local out = {}
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n:lower():match("^titles") then out[#out + 1] = t end
  end
  return out
end
local function item_ov(it)
  local _, v = r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", "", false)
  local o = {}
  for k, x in (v or ""):gmatch("([%w_]+)=([^;]*)") do o[({ x = "xpos", y = "ypos", rgb = "txt_rgb" })[k] or k] = tonumber(x) or x end
  return o
end
-- style de piste : parametres du Video processor (0 size, 1 ypos, 2 xpos, 5 layout, 6 txt_rgb) + police du preset
local function track_style(tr, style)
  local st_ = { size = 0.04, ypos = 0.9, xpos = 0.5, layout = 1, txt_rgb = 0xFFFFFF, font = "Open Sans", face = "Semibold" }
  if not tr then return st_ end
  local fx = style and style.find_fx(tr) or -1
  if fx and fx >= 0 then
    st_.size, st_.ypos, st_.xpos = r.TrackFX_GetParam(tr, fx, 0), r.TrackFX_GetParam(tr, fx, 1), r.TrackFX_GetParam(tr, fx, 2)
    st_.layout, st_.txt_rgb = math.floor(r.TrackFX_GetParam(tr, fx, 5) + 0.5), math.floor(r.TrackFX_GetParam(tr, fx, 6) + 0.5)
  end
  local _, preset = r.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", "", false)
  local ps = SL.STYLES and SL.STYLES[preset or ""]
  if ps then st_.font, st_.face = ps.font or st_.font, ps.face or st_.face end
  return st_
end

local function write_fcpxml(path, name, out_wav, t_end, ffmpeg)
  local vits = track_items("video plan")
  if #vits == 0 then vits = track_items("video") end
  if #vits == 0 then return false, "no item on the \"Video\" track" end
  local fps = SL.video_fps(0, ffmpeg) or 25
  local num, den = rate_of(fps)
  local function T(sec)                                   -- temps rationnel FCPXML, a l'image
    local f = math.floor(sec * num / den + 0.5)
    if den == 1 then return string.format("%d/%ds", f, num) end
    return string.format("%d/%ds", f * den, num)
  end
  -- DaVinci : timeline a 01:00:00:00 (REAPER a 0) -> la sequence et son contenu commencent a 1 h, a l'image
  -- (timecode non-drop : 3600 x la cadence nominale, aussi en 23,976 / 29,97)
  local tc_frames = 3600 * math.floor(num / den + 0.5)
  local TC = den == 1 and string.format("%d/%ds", tc_frames, num) or string.format("%d/%ds", tc_frames * den, num)
  local W, H = 1920, 1080
  local first = r.GetActiveTake(vits[1])
  local vfile = first and r.GetMediaSourceFileName(r.GetMediaItemTake_Source(first), "") or ""
  do
    local probe = PLAT.ffprobe_for(ffmpeg)
    local o = capture(string.format('"%s" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "%s"', probe, vfile))
    local w, h = o:match("(%d+),(%d+)")
    if w then W, H = tonumber(w), tonumber(h) end
  end
  local style = SL.load_style((DIR:gsub("[/\\]$", "")))
  local x = {}
  local function add(l) x[#x + 1] = l end
  add('<?xml version="1.0" encoding="UTF-8"?>')
  add('<!DOCTYPE fcpxml>')
  add('<fcpxml version="1.10">')
  add('  <resources>')
  add(string.format('    <format id="r1" frameDuration="%s" width="%d" height="%d"/>', den == 1 and ("1/" .. num .. "s") or (den .. "/" .. num .. "s"), W, H))
  local assets, aid = {}, 1
  for _, it in ipairs(vits) do
    local tk = r.GetActiveTake(it)
    local src = tk and r.GetMediaItemTake_Source(tk)
    local f = src and r.GetMediaSourceFileName(src, "") or ""
    if f ~= "" and not assets[f] then
      aid = aid + 1
      assets[f] = "r" .. aid
      local len = r.GetMediaSourceLength(src)
      add(string.format('    <asset id="r%d" name="%s" start="0s" duration="%s" hasVideo="1" hasAudio="0" format="r1" videoSources="1">',
        aid, xml_esc(f:match("([^/\\]+)$")), T(len)))
      add(string.format('      <media-rep kind="original-media" src="%s"/>', xml_esc(file_url(f))))
      add('    </asset>')
    end
  end
  aid = aid + 1
  local mix_id = "r" .. aid
  add(string.format('    <asset id="%s" name="%s" start="0s" duration="%s" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">',
    mix_id, xml_esc(out_wav:match("([^/\\]+)$")), T(t_end)))
  add(string.format('      <media-rep kind="original-media" src="%s"/>', xml_esc(file_url(out_wav))))
  add('    </asset>')
  aid = aid + 1
  local title_id = "r" .. aid
  add(string.format('    <effect id="%s" name="Basic Title" uid=".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"/>', title_id))
  add('  </resources>')
  add('  <library>')
  add(string.format('    <event name="Samahita">'))
  add(string.format('      <project name="%s">', xml_esc(name)))
  add(string.format('        <sequence format="r1" duration="%s" tcStart="%s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">', T(t_end), TC))
  add('          <spine>')
  -- Colonne principale (23/11 : DaVinci refuse un sous-titre rattache a un "gap") : la video de montage
  -- en clip(s) principal(aux), les trous en gaps ; mix, sous-titres et titres rattaches a l'element qui couvre
  -- leur debut (decalage local = debut de l'element dans sa source + ecart).
  local segs = {}
  for _, it in ipairs(vits) do
    local tk = r.GetActiveTake(it)
    local f = r.GetMediaSourceFileName(r.GetMediaItemTake_Source(tk), "")
    segs[#segs + 1] = { pos = r.GetMediaItemInfo_Value(it, "D_POSITION"), len = r.GetMediaItemInfo_Value(it, "D_LENGTH"),
                        start = r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"), ref = assets[f], name = f:match("([^/\\]+)$") }
  end
  table.sort(segs, function(a, b) return a.pos < b.pos end)
  local spine, cur = {}, 0
  for _, sg in ipairs(segs) do
    if sg.pos > cur + 0.001 then spine[#spine + 1] = { pos = cur, len = sg.pos - cur, start = 0, gap = true, kids = {} } end
    local p0 = math.max(sg.pos, cur)
    spine[#spine + 1] = { pos = p0, len = sg.pos + sg.len - p0, start = sg.start + (p0 - sg.pos), ref = sg.ref, name = sg.name, kids = {} }
    cur = sg.pos + sg.len
  end
  if t_end > cur + 0.001 then spine[#spine + 1] = { pos = cur, len = t_end - cur, start = 0, gap = true, kids = {} } end
  local function host(t, clip_only)
    local h
    for _, e in ipairs(spine) do
      if (not clip_only or not e.gap) and t >= e.pos - 0.0005 then h = e end
    end
    if not h then for _, e in ipairs(spine) do if not clip_only or not e.gap then h = e; break end end end
    return h or spine[1]
  end
  local sink
  local function put(l) sink[#sink + 1] = l end
  local function at(t, clip_only)                     -- choisit l'element hote, renvoie le decalage local
    local h = host(t, clip_only)
    sink = h.kids
    return T(h.start + (t - h.pos))
  end
  -- mix final (A1)
  do
    local off = at(0)
    put(string.format('              <asset-clip ref="%s" lane="-1" offset="%s" start="0s" duration="%s" name="%s" audioRole="dialogue"/>',
      mix_id, off, T(t_end), xml_esc(out_wav:match("([^/\\]+)$"))))
  end
  -- sous-titres (lane 2) et titres (lane 3) en titres "Text"
  local ts, n_sub, n_tit = 0, 0, 0
  local function titles_of(lname, lane, label)
    local its, tr = track_items(lname)
    if not tr then return 0 end
    local base = track_style(tr, style)
    local n = 0
    for _, it in ipairs(its) do
      local _, txt = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      txt = (txt or ""):gsub("\r", "")
      if txt:match("%S") then
        local o = item_ov(it)
        local size = o.size or base.size
        local ypos, xpos = o.ypos or base.ypos, o.xpos or base.xpos
        local layout = math.floor((o.layout or base.layout) + 0.5)
        local rgb = math.floor((o.txt_rgb or base.txt_rgb) + 0.5)
        local vanc = layout // 16
        local lines = 1; for _ in txt:gmatch("\n") do lines = lines + 1 end
        local em = size * H
        local blockh = em * 1.2 * lines
        local cy = (vanc >= 2) and (ypos * H + blockh / 2) or (vanc == 1 and ypos * H or (ypos * H - blockh / 2))
        local X, Y = (xpos - 0.5) * W, H / 2 - cy
        local pos, len = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemInfo_Value(it, "D_LENGTH")
        ts = ts + 1; n = n + 1
        local off = at(pos)
        put(string.format('              <title ref="%s" lane="%d" offset="%s" start="0s" duration="%s" name="%s %d">',
          title_id, lane, off, T(len), label, n))
        put(string.format('                <param name="Position" key="9999/999166631/999166633/1/100/101" value="%.1f %.1f"/>', X, Y))
        put(string.format('                <text><text-style ref="ts%d">%s</text-style></text>', ts, xml_esc(txt)))
        put(string.format('                <text-style-def id="ts%d"><text-style font="%s" fontSize="%.1f" fontFace="%s" fontColor="%.4f %.4f %.4f 1" alignment="center"/></text-style-def>',
          ts, xml_esc(base.font), em, xml_esc(base.face), ((rgb >> 16) & 255) / 255, ((rgb >> 8) & 255) / 255, (rgb & 255) / 255))
        put('              </title>')
      end
    end
    return n
  end
  -- sous-titres : vrais sous-titres FCPXML (<caption>, format SRT, langue du doublage) -> piste de sous-titres
  -- dans DaVinci (23/11 : en titres "Text" ils arrivaient sur une piste video)
  local lang = "fr"
  do
    local _, fn = r.EnumProjects(-1, "")
    local d = (fn or ""):match("(.+)[/\\]")
    local tw = d and SL.read_json and SL.read_json(d .. sep() .. "AutoSync" .. sep() .. "transcript_words.json")
    if tw and type(tw.language) == "string" and tw.language ~= "" then lang = tw.language end
  end
  local function captions_of(lname)
    local its, tr = track_items(lname)
    if not tr then return 0 end
    local n = 0
    for _, it in ipairs(its) do
      local _, txt = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      txt = (txt or ""):gsub("\r", "")
      if txt:match("%S") then
        local pos, len = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemInfo_Value(it, "D_LENGTH")
        ts = ts + 1; n = n + 1
        local off = at(pos, true)                     -- un sous-titre doit etre rattache a un clip (pas un gap)
        put(string.format('              <caption lane="2" offset="%s" start="0s" duration="%s" name="Subtitle %d" role="SRT?captionFormat=SRT.%s">',
          off, T(len), n, lang))
        put(string.format('                <text placement="bottom"><text-style ref="ts%d">%s</text-style></text>', ts, xml_esc(txt)))
        put(string.format('                <text-style-def id="ts%d"><text-style font="Helvetica" fontSize="13" fontColor="1 1 1 1"/></text-style-def>', ts))
        put('              </caption>')
      end
    end
    return n
  end
  -- sous-titres en titres "Text" (lane 2), avec leur style REAPER : DaVinci ignore les <caption> du FCPXML
  -- (essai du 23/11 : aucune piste de sous-titres creee) ; le .srt reste exporte pour une piste de sous-titres.
  if st.tl_subs then                                -- case "with the subtitles" (23/11)
    n_sub = titles_of("subtitles", 2, "Subtitle")
    if n_sub == 0 then n_sub = titles_of("sous-titres", 2, "Subtitle") end
  end
  n_tit = titles_of("titles", 3, "Title")
  for _, e in ipairs(spine) do
    local off = (function()                           -- position dans la sequence : 01:00:00:00 + debut
      local f = tc_frames + math.floor(e.pos * num / den + 0.5)
      return den == 1 and string.format("%d/%ds", f, num) or string.format("%d/%ds", f * den, num)
    end)()
    if e.gap then
      add(string.format('            <gap name="Gap" offset="%s" start="0s" duration="%s">', off, T(e.len)))
    else
      add(string.format('            <asset-clip ref="%s" offset="%s" start="%s" duration="%s" name="%s" format="r1">',
        e.ref, off, T(e.start), T(e.len), xml_esc(e.name)))
    end
    for _, l in ipairs(e.kids) do add(l) end
    add(e.gap and '            </gap>' or '            </asset-clip>')
  end
  add('          </spine>')
  add('        </sequence>')
  add('      </project>')
  add('    </event>')
  add('  </library>')
  add('</fcpxml>')
  local f = io.open(path, "wb")
  if not f then return false, "cannot write " .. path end
  f:write(table.concat(x, "\n") .. "\n"); f:close()
  return true, string.format("%dx%d, %s fps, %d video item(s), mix, %d subtitle(s), %d title(s)",
    W, H, den == 1 and tostring(num) or string.format("%.3f", num / den), #vits, n_sub, n_tit)
end

-- Timeline DaVinci (30/11/2026) : description JSON lue par le moteur (--mode drt), a la place du FCPXML.
-- Temps en IMAGES depuis le debut du projet (le moteur ajoute 01:00:00:00). Le style de la piste de
-- sous-titres (fenetre Option+T) passe en unites Resolve : taille Resolve = taille Option+T (px pour 1080) x DRT_SIZE_K
-- (ecrite x2 dans le .drt par le moteur), position (x, 1 - y + taille) : DaVinci compte Y depuis le bas et place
-- la ligne du bas plus bas que REAPER (capture 30/11 : environ une hauteur de ligne). A ETALONNER (serie de tests) :
-- 30/11 : Open Sans 43 dans REAPER = 35 dans DaVinci -> 35/43 ; l'etalonnage MoM du 04/11 donnait 30/43.
-- Les valeurs REAPER brutes sont aussi ecrites dans le JSON ("reaper") pour recalculer sans refaire l'export.
local DRT_SIZE_K = 35 / 43
local function jstr(s)
  s = tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", ""):gsub("\n", "\\n"):gsub("\t", "\\t")
  return '"' .. (s:gsub("[%z\1-\31]", "")) .. '"'
end
local DRT_FACES = { Regular = { 50, "Regular" }, Italic = { 50, "Italic" }, Light = { 25, "Light" },
  Medium = { 57, "Medium" }, Semibold = { 63, "SemiBold" }, ["Semibold Italic"] = { 63, "SemiBold Italic" },
  Bold = { 75, "Bold" }, ["Bold Italic"] = { 75, "Bold Italic" }, Extrabold = { 81, "ExtraBold" }, Black = { 87, "Black" } }

local function drt_sub_style()
  local tr = SL.find_track(0)
  if not tr then return nil end
  local style = SL.load_style((DIR:gsub("[/\\]$", "")))
  local fx = style and style.find_fx and style.find_fx(tr) or -1
  if not fx or fx < 0 then return nil end
  local P = function(i) return r.TrackFX_GetParam(tr, fx, i) end
  local size, ypos, xpos = P(0), P(1), P(2)
  local layout, rgb = math.floor(P(5) + 0.5), math.floor(P(6) + 0.5)
  local _, chunk = r.GetTrackStateChunk(tr, "", false)
  local family = (chunk:match("|// family: ([^\r\n]*)") or "Open Sans"):match("^%s*(.-)%s*$")
  local face = (chunk:match("|// face: ([^\r\n]*)") or "Bold"):match("^%s*(.-)%s*$")
  local fw = DRT_FACES[face] or DRT_FACES.Bold
  return string.format('{"font": %s, "weight": %d, "face": %s, "size": %d, "color": [%d, %d, %d], "caps": %s, ' ..
    '"pos": [%.6f, %.6f], "background": %s, "shadow": %s, "reaper": {"size": %.6f, "xpos": %.6f, "ypos": %.6f, "face": %s}}',
    jstr(family), fw[1], jstr(fw[2]), math.floor(size * 1080 * DRT_SIZE_K + 0.5), (rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255,
    tostring((layout // 4) % 4 == 1), xpos, 1 - ypos + size, tostring(P(14) > 0.5), tostring(P(13) > -0.5),
    size, xpos, ypos, jstr(face))
end

local function write_drt_json(path, name, out_wav, t_end, ffmpeg)
  local vits = track_items("video plan")
  if #vits == 0 then vits = track_items("video") end
  if #vits == 0 then return false, "no item on the \"Video\" track" end
  local fps = SL.video_fps(0, ffmpeg) or 25
  local num, den = rate_of(fps)
  local function F(sec) return math.floor(sec * num / den + 0.5) end   -- secondes -> images
  local W, H = 1920, 1080
  local first = r.GetActiveTake(vits[1])
  local vfile = first and r.GetMediaSourceFileName(r.GetMediaItemTake_Source(first), "") or ""
  do
    local probe = PLAT.ffprobe_for(ffmpeg)
    local o = capture(string.format('"%s" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "%s"', probe, vfile))
    local w, h = o:match("(%d+),(%d+)")
    if w then W, H = tonumber(w), tonumber(h) end
  end
  -- plans de la video de montage, tries ; un plan qui chevauche le precedent est raccourci (comme le FCPXML)
  local segs = {}
  for _, it in ipairs(vits) do
    local tk = r.GetActiveTake(it)
    local src = tk and r.GetMediaItemTake_Source(tk)
    if src then
      segs[#segs + 1] = { pos = r.GetMediaItemInfo_Value(it, "D_POSITION"), len = r.GetMediaItemInfo_Value(it, "D_LENGTH"),
                          start = r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS"), file = r.GetMediaSourceFileName(src, ""),
                          total = r.GetMediaSourceLength(src) }
    end
  end
  table.sort(segs, function(a, b) return a.pos < b.pos end)
  local clips, cur = {}, 0
  for _, sg in ipairs(segs) do
    local p0 = math.max(sg.pos, cur)
    if sg.pos + sg.len > p0 + 0.0005 then
      clips[#clips + 1] = string.format('{"path": %s, "start": %d, "dur": %d, "src": %d, "total": %d}',
        jstr(sg.file), F(p0), F(sg.pos + sg.len - p0), F(sg.start + (p0 - sg.pos)), F(sg.total))
    end
    cur = math.max(cur, sg.pos + sg.len)
  end
  -- titres (pistes "Titles...")
  local titles = {}
  for _, tr in ipairs(titles_tracks()) do
    for k = 0, r.CountTrackMediaItems(tr) - 1 do
      local it = r.GetTrackMediaItem(tr, k)
      if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
        local _, txt = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
        txt = (txt or ""):gsub("\r", "")
        if txt:match("%S") then
          titles[#titles + 1] = string.format('{"text": %s, "start": %d, "dur": %d}', jstr(txt),
            F(r.GetMediaItemInfo_Value(it, "D_POSITION")), F(r.GetMediaItemInfo_Value(it, "D_LENGTH")))
        end
      end
    end
  end
  local ok_ss, ss = pcall(drt_sub_style)
  local x = {}
  x[#x + 1] = "{"
  x[#x + 1] = string.format('  "name": %s, "fps_num": %d, "fps_den": %d, "w": %d, "h": %d,', jstr(name), num, den, W, H)
  x[#x + 1] = '  "clips": [\n    ' .. table.concat(clips, ",\n    ") .. "\n  ],"
  x[#x + 1] = string.format('  "audio": {"path": %s, "start": 0, "dur": %d, "total": %d},', jstr(out_wav), F(t_end), F(t_end))
  x[#x + 1] = '  "titles": [\n    ' .. table.concat(titles, ",\n    ") .. "\n  ],"
  x[#x + 1] = '  "sub_style": ' .. ((ok_ss and ss) or "null")
  x[#x + 1] = "}"
  local f = io.open(path, "wb")
  if not f then return false, "cannot write " .. path end
  f:write(table.concat(x, "\n") .. "\n"); f:close()
  return true, string.format("%dx%d, %s fps, %d video item(s), mix, %d title(s), %s",
    W, H, den == 1 and tostring(num) or string.format("%.3f", num / den), #clips, #titles,
    (ok_ss and ss) and "subtitle style from Option+T" or "template subtitle style")
end

local function export()
  local P = project()
  local rep = {}
  local function add(ok, s) rep[#rep + 1] = { ok = ok, s = s } end
  if not P then add(false, "Save the project first."); return rep end
  local name = clean_name(st.name)
  if name == "" then name = P.base end
  local out = P.dir .. sep() .. "Output"
  r.RecursiveCreateDirectory(out, 0)
  local base = out .. sep() .. name
  local ffmpeg = SL.find_ffmpeg()
  -- timeline DaVinci : le mix WAV et le .srt sont exportes avec (23/11)
  local keep_wav, keep_srt = st.wav, st.srt
  if st.tl then st.wav = true; st.srt = SL.find_track(0) ~= nil or st.srt end
  local vfiles, vend = video_items()
  local t_end = vend > 0 and vend or r.GetProjectLength(0)
  if t_end <= 0 then add(false, "The project is empty."); return rep end

  -- Video : d'abord la video de montage (regle de fin de chaine)
  if st.video or st.tl then
    local m = SL.video_to_plan(0)
    if m then add(not m:find("no editing video"), m) end
    vfiles = video_items()
  end

  -- Video : preparation (taille, images/s, sous-titres coupes si demande)
  local V
  if st.video then
    local vfile = vfiles[1]
    if not vfile or vfile == "" then add(false, "Video: no video on the \"Video\" track")
    else
      local w, h = video_size(vfile, ffmpeg)
      if not w then w, h = 1080, 1920; add(false, "Video: size not read (ffprobe), 1080x1920 used") end
      local subs = SL.find_track(0)
      V = { file = vfile, w = w, h = h, fps = SL.video_fps(0, ffmpeg) or 25, subs = subs,
            with = st.vsubs and subs ~= nil, titles = titles_tracks() }
      V.with_t = st.vtitles and #V.titles > 0
      V.name = name .. (V.with and "" or "_no-subtitles") .. ((#V.titles > 0 and not V.with_t) and "_no-titles" or "")
      V.path = out .. sep() .. V.name .. ".mp4"
      V.fmt, V.fmt_alt, V.enc = fmt_mp4(w, h, V.fps)
    end
  end
  local off = {}
  local function subs_off()
    if V and not V.with_t then                       -- titres non incrustes : Video processor des pistes Titles coupe
      for _, tt in ipairs(V.titles) do
        for i = 0, r.TrackFX_GetCount(tt) - 1 do
          if r.TrackFX_GetEnabled(tt, i) then off[#off + 1] = { tt, i }; r.TrackFX_SetEnabled(tt, i, false) end
        end
      end
    end
    if V and V.subs and not V.with then
      for i = 0, r.TrackFX_GetCount(V.subs) - 1 do
        if r.TrackFX_GetEnabled(V.subs, i) then off[#off + 1] = { V.subs, i }; r.TrackFX_SetEnabled(V.subs, i, false) end
      end
    end
  end
  local function subs_on() for _, x in ipairs(off) do r.TrackFX_SetEnabled(x[1], x[2], true) end; off = {} end

  -- WAV (aussi la source du MP3) ; avec la video : un seul rendu (WAV principal + MP4 secondaire)
  local wav = base .. ".wav"
  local tmp_wav
  local video_done = false
  if st.wav or st.mp3 then
    local target_name = st.wav and name or (name .. "_mp3tmp")
    local target = out .. sep() .. target_name .. ".wav"
    os.remove(target)
    if V then
      local made = out .. sep() .. target_name .. ".mp4"
      os.remove(made); os.remove(V.path)
      subs_off()
      render(out, target_name, FMT_WAV16, t_end, true, V.fmt)
      subs_on()
      if made ~= V.path and exists(made) then os.rename(made, V.path) end
      video_done = exists(V.path)
      -- 25/11 : si l'encodeur video echoue, REAPER abandonne tout le rendu (WAV de 0 Ko sous Windows) :
      -- le WAV est refait seul, la video est refaite plus bas (avec l'encodeur de repli)
      if not exists(target) then
        os.remove(target); os.remove(made)
        render(out, target_name, FMT_WAV16, t_end, true)
      end
    else
      render(out, target_name, FMT_WAV16, t_end, true)
    end
    if st.wav then add(exists(wav), exists(wav) and (name .. ".wav  (48 kHz, 16-bit)") or "WAV: render failed")
    else tmp_wav = target end
  end

  if st.mp3 then
    local src = st.wav and wav or tmp_wav
    local mp3 = base .. ".mp3"
    if ffmpeg == "" then add(false, "MP3: ffmpeg not found")
    elseif not exists(src) then add(false, "MP3: no mix to encode (render failed)")
    else
      os.remove(mp3)
      run(string.format('"%s" -y -v error -i "%s" -vn -c:a libmp3lame -q:a 0 "%s"', ffmpeg, src, mp3))
      add(exists(mp3), exists(mp3) and (name .. ".mp3  (VBR V0)") or "MP3: ffmpeg failed (libmp3lame?)")
    end
    if tmp_wav then os.remove(tmp_wav) end
  end

  if V then
    if not video_done then
      os.remove(V.path)
      subs_off()
      render(out, V.name, V.fmt, t_end, false)
      subs_on()
    end
    if not exists(V.path) and V.fmt_alt then           -- encodeur Mac indisponible : repli FFmpeg, video seule
      subs_off()
      render(out, V.name, V.fmt_alt, t_end, false)
      subs_on()
      V.enc, video_done = "FFmpeg (fallback)", false
    end
    local fname = V.file:match("([^/\\]+)$") or V.file
    add(exists(V.path), exists(V.path) and string.format("%s.mp4  (%s, %dx%d, %s subtitles%s%s)", V.name, fname, V.w, V.h,
                                                         V.with and "with" or "without", #V.titles > 0 and (V.with_t and ", with titles" or ", without titles") or "",
                                                         (video_done and ", same pass as the audio" or "") .. ", " .. tostring(V.enc))
                                       or (IS_WIN and "Video: REAPER could not render the MP4 (FFmpeg libraries for REAPER?)"
                                           or PLAT.IS_LINUX and "Video: REAPER could not render the MP4 (FFmpeg libraries for REAPER? sudo apt install ffmpeg)"
                                                  or "Video: REAPER could not render the MP4 (AVFoundation and FFmpeg encoders both failed)"))
  end

  if st.srt then
    local tr = SL.find_track(0)
    if not tr then add(false, "Subtitles: no \"Subtitles\" track (Shift+Ctrl+T creates it)")
    else
      pcall(SL.refresh, { proj = 0, subs_dir = P.dir .. sep() .. "AutoSync" .. sep() .. "subtitles", script_dir = DIR:gsub("[/\\]$", "") })
      local n, e = SL.write_srt(tr, base .. ".srt")
      add(not e and exists(base .. ".srt"), e and ("Subtitles: " .. e) or string.format("%s.srt  (%s subtitles)", name, tostring(n)))
    end
  end
  if st.tl then
    -- Timeline DaVinci .drt : Export.lua decrit la timeline en JSON (<projet>/AutoSync/drt/<nom>.json, 30/11),
    -- le moteur fabrique le .drt (zstd, gabarit Resolve mis au format de la video).
    local drt = base .. ".drt"
    local eng = PLAT.find_engine({ (DIR:gsub("[/\\]$", "")) })
    if not exists(wav) then add(false, "DaVinci timeline: the WAV mix was not rendered, timeline not written")
    elseif not eng then add(false, "DaVinci timeline: autosync-engine not found (reinstall Samahita)")
    else
      local wdir = P.dir .. sep() .. "AutoSync" .. sep() .. "drt"
      r.RecursiveCreateDirectory(wdir, 0)
      local fx = wdir .. sep() .. name .. ".json"         -- description de la timeline (plus de FCPXML, 30/11)
      local ok, m = write_drt_json(fx, name, wav, t_end, ffmpeg)
      if not ok then add(false, "DaVinci timeline: " .. tostring(m))
      else
        os.remove(drt)
        local srt = base .. ".srt"
        local fs = io.open(srt, "rb"); local has_srt = fs ~= nil; if fs then fs:close() end   -- exists() exige > 1 Ko
        local cmd = string.format('"%s" --mode drt --drt-fcpxml "%s" --drt-out "%s" --drt-name "%s"%s',
          eng, fx, drt, (name:gsub('"', '')), has_srt and string.format(' --drt-srt "%s"', srt) or "")
        local outp = PLAT.run(cmd, 120000) or ""
        local err = outp:match("DRT_ERROR ([^\r\n]*)")
        local done = outp:match("DRT_OK") and io.open(drt, "rb")
        if done then done:close() end
        add(done and true or false, done and (name .. ".drt  (DaVinci: File > Import > Timeline ; " .. m .. ")")
          or ("DaVinci timeline: " .. (err or ("engine failed: " .. (outp:match("([^\r\n]+)%s*$") or "no output")))))
      end
    end
  end
  st.wav, st.srt = keep_wav, keep_srt
  st.out_dir = out
  return rep
end

local function open_folder(p) PLAT.open_folder(p) end

-- ── fenetre ───────────────────────────────────────────────────
local ctx = ImGui.CreateContext(TITLE)

local function ui()
  local P = project()
  if not P then
    ImGui.Text(ctx, "Save the project first: the files go to an \"Output\" folder next to the session.")
    return
  end
  if st.proj_key ~= P.fn then st.proj_key = P.fn; st.name = P.base; st.report = nil end

  ImGui.Text(ctx, "Name of the files")
  -- champ du nom dans une autre couleur (21/11) ; nom du projet par defaut
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg, 0x2E5A88FF)
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBgHovered, 0x3A6FA6FF)
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBgActive, 0x4580BEFF)
  ImGui.SetNextItemWidth(ctx, -1)
  local _
  _, st.name = ImGui.InputText(ctx, "##name", st.name)
  ImGui.PopStyleColor(ctx, 3)
  ImGui.Text(ctx, "Folder:")
  ImGui.SameLine(ctx)
  ImGui.TextColored(ctx, 0xF2C14EFF, P.dir .. sep() .. "Output")
  ImGui.Separator(ctx)

  local c
  c, st.wav = ImGui.Checkbox(ctx, "Audio WAV  (48 kHz, 16-bit)", st.wav); if c then setb("wav", st.wav) end
  c, st.mp3 = ImGui.Checkbox(ctx, "Audio MP3  (VBR, Q=0, best)", st.mp3); if c then setb("mp3", st.mp3) end
  c, st.video = ImGui.Checkbox(ctx, "Video MP4  (editing video + REAPER audio)", st.video); if c then setb("video", st.video) end
  local subs = SL.find_track(0)
  ImGui.Indent(ctx, 24)
  ImGui.BeginDisabled(ctx, not st.video or not subs)
  c, st.vsubs = ImGui.Checkbox(ctx, "with the subtitles", st.vsubs); if c then setb("vsubs", st.vsubs) end
  ImGui.EndDisabled(ctx)
  local ntt = #titles_tracks()
  ImGui.BeginDisabled(ctx, not st.video or ntt == 0)
  c, st.vtitles = ImGui.Checkbox(ctx, ntt > 1 and string.format("with the titles (%d Titles tracks)", ntt) or "with the titles", st.vtitles)
  if c then setb("vtitles", st.vtitles) end
  ImGui.EndDisabled(ctx)
  if st.video then
    local vf = video_items()
    local plan = SL.find_plan_video and SL.find_plan_video(P.dir)
    local now = vf[1] and (vf[1]:match("([^/\\]+)$")) or "none"
    ImGui.TextDisabled(ctx, "Video track: " .. now .. (plan and ("   ->   " .. (plan:match("([^/\\]+)$") or plan)) or ""))
  end
  ImGui.Unindent(ctx, 24)
  ImGui.BeginDisabled(ctx, not subs)
  c, st.srt = ImGui.Checkbox(ctx, "Subtitles  (.srt)", st.srt); if c then setb("srt", st.srt) end
  ImGui.EndDisabled(ctx)
  if not subs then ImGui.TextDisabled(ctx, "   (no \"Subtitles\" track: Shift+Ctrl+T creates it)") end
  c, st.tl = ImGui.Checkbox(ctx, "DaVinci timeline  (.drt)", st.tl); if c then setb("tl", st.tl) end
  if c and st.tl then                              -- 29/11 : DaVinci coche aussi le WAV et le .srt
    st.wav = true; setb("wav", true)
    if subs then st.srt = true; setb("srt", true) end
  end
  if st.tl then
    ImGui.Indent(ctx, 24)
    ImGui.TextDisabled(ctx, "Editing video + WAV mix + titles (Text) + subtitles (subtitle track)")
    ImGui.TextDisabled(ctx, "Timeline size and frame rate follow the video (59.94 fps not yet). The WAV and the .srt are exported too.")
    ImGui.Unindent(ctx, 24)
  end
  ImGui.Separator(ctx)

  local any = st.wav or st.mp3 or st.video or (st.srt and subs) or st.tl
  ImGui.BeginDisabled(ctx, not any or st.busy > 0)
  if ImGui.Button(ctx, st.busy > 0 and "Exporting..." or "Export", 140, 30) then st.busy = 2; st.report = nil end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, "Files with the same name are replaced.")

  if st.report then
    ImGui.Separator(ctx)
    for _, x in ipairs(st.report) do
      ImGui.TextColored(ctx, x.ok and 0x5FD08AFF or 0xF06A5AFF, (x.ok and "OK   " or "!!   ") .. x.s)
    end
    if st.out_dir and ImGui.Button(ctx, "Open the Output folder") then open_folder(st.out_dir) end
  end
end

local function loop()
  ImGui.SetNextWindowSize(ctx, 560, 380, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, TITLE, true)
  if visible then
    ui()
    ImGui.End(ctx)
  end
  if st.busy > 0 then                        -- une image pour afficher "Exporting...", puis l'export
    st.busy = st.busy - 1
    if st.busy == 0 then
      r.Undo_BeginBlock2(0)
      local ok, rep = pcall(export)
      r.Undo_EndBlock2(0, "Samahita: export", -1)
      st.report = ok and rep or { { ok = false, s = "Error: " .. tostring(rep) } }
    end
  end
  if open then r.defer(loop) end
end
r.defer(loop)
