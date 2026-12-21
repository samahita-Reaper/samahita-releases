-- @description Samahita - Shortcuts (recap sheet inside REAPER)
-- @version 1.0
-- @author (AutoSync)
-- @about
--   Shows all AutoSync shortcuts in a REAPER window (no dependency, gfx only).
--   Shortcut: Shift+Ctrl+Space. Press it again, Esc or any key to close.

if reaper.set_action_options then reaper.set_action_options(1) end -- re-run = close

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
local IS_MAC = PLAT.IS_MAC
local ALT = PLAT.ALT_NAME

local C = {
  bg   = {0.11,0.12,0.14}, text={0.93,0.93,0.95}, dim={0.62,0.64,0.68},
  key  = {0.22,0.24,0.28}, keyt={1,1,1},
  work = {0.29,0.56,0.96}, mix={0.98,0.60,0.20}, sub={0.27,0.78,0.50}, set={0.70,0.50,0.95},
  all  = {1.00,0.80,0.25},
}

-- Global Process : mis a part (encadre dore) car il enchaine toutes les etapes.
local GLOBAL = { key="Shift+Ctrl+G", name="Global Process",
  desc="Does ALL the steps of page 2, in order, by itself (one window, then hands-off)",
  flow="Import  >  Edit  >  Boost editing  >  Mix  >  Subtitles     (then export with Shift+Ctrl+O)" }

-- 2 pages (21/11) : 1 = Global Process + outils, 2 = les etapes une par une.
local PAGES = {
  { tab="1  Global + tools", global=true, sections={
    { title="EDITING TOOLS", col=C.work, rows={
      {"S",              "Split",          "Splits the selected items at the edit cursor, with a crossfade"},
      {"A",              "Join",           "Selected items end to end, 50 ms crossfade (crossfaded items = one block)"},
      {"Q",              "Move",           "Aligns the item under the mouse on the selected item"},
      {"Shift+Q",        "Split track",    "Shows / hides the muted \"Dialogue split\" track"},
      {"Shift+O",        "Offset",         "Shifts all Dub items by N ms (+ later, - earlier)"},
      {ALT.."+drag edge", "Speed",         "Drag an item edge with "..ALT.." held: changes its speed"},
    }},
    { title="MIX TOOLS", col=C.mix, rows={
      {"Shift+C",        "Compare",        "English video (solo, 0 dB) <-> my mix (no solo, Video at -inf)"},
    }},
    { title="SUBTITLES TOOLS", col=C.sub, rows={
      {"Shift+T",        "Edit subtitles", "Shift+Left/Right move text, Shift+Down cuts in two, Titles track"},
      {ALT.."+T",        "Subtitle style", "Position (XY pad), font, size, colours: whole track or selected items"},
      {"Ctrl+"..ALT.."+T",  "Realign subtitles", "After moving Dub blocks: subtitles follow, gaps of 2 frames or less closed, .srt updated"},
    }},
    { title="EXPORT", col=C.mix, rows={
      {"Shift+Ctrl+O",   "Export",         "WAV 48k/16, MP3 V0, video (with/without subtitles), .srt -> Output folder"},
    }},
  }},
  { tab="2  Step by step", sections={
    { title="AUTOSYNC, ONE STEP AT A TIME  (in this order)", col=C.work, rows={
      {"Shift+Ctrl+I",   "1  Import",        "Imports the session audio (video, Dialogue, Music, FX, Dub)"},
      {"Shift+Ctrl+E",   "2  Edit",          "Runs Samahita: places each Dub sentence on the original"},
      {"Shift+Ctrl+B",   "3  Boost editing", "R8: re-times unmatched / glued blocks with the LLM"},
      {"Shift+Ctrl+M",   "4  Mix",           "Track levels, de-ess, review markers (unmatched in red)"},
      {"Shift+Ctrl+T",   "5  Subtitles",     "Creates the subtitles from the Dub"},
    }},
    { title="THEN", col=C.mix, rows={
      {"Shift+Ctrl+O",   "Export",           "WAV, MP3, video, .srt -> Output folder next to the session"},
    }},
    { title="HELP", col=C.set, rows={
      {"Shift+Ctrl+Space", "Shortcuts",    "Shows / hides this sheet  (Tab or 1 / 2: change page)"},
    }},
  }},
}
local page = tonumber(reaper.GetExtState("AutoSync_shortcuts", "page")) or 1
if not PAGES[page] then page = 1 end

local W, H = 840, 720
gfx.init("Samahita - Shortcuts", W, H, 0, 200, 150)
gfx.ext_retina = 1

local TABS
local function col(c, a) gfx.set(c[1], c[2], c[3], a or 1) end

local function draw()
  local s = (gfx.ext_retina and gfx.ext_retina > 1) and gfx.ext_retina or 1
  local face = PLAT.UI_FONT
  gfx.setfont(1, face, 22*s, string.byte('b'))
  gfx.setfont(2, face, 14*s, string.byte('b'))
  gfx.setfont(3, face, 14*s)
  gfx.setfont(4, face, 12*s, string.byte('b'))
  col(C.bg); gfx.rect(0, 0, gfx.w, gfx.h, 1)
  local x0, y = 20*s, 16*s
  gfx.setfont(1); col(C.text); gfx.x, gfx.y = x0, y; gfx.drawstr("Samahita V4 - Keyboard shortcuts")
  gfx.setfont(3); col(C.dim)
  local hint = IS_MAC and "Mac: Control key (not Command)" or PLAT.IS_LINUX and "Linux" or "Windows"
  gfx.x, gfx.y = x0, y + 28*s; gfx.drawstr(hint .. "   ·   Tab: other page   ·   Esc or Shift+Ctrl+Space to close")
  y = y + 52*s
  -- onglets
  gfx.setfont(2)
  TABS = {}
  local tx = x0
  for i, p in ipairs(PAGES) do
    local tw, th = gfx.measurestr(p.tab)
    local w, h = tw + 24*s, th + 10*s
    if i == page then col(C.all, 0.85); gfx.rect(tx, y, w, h, 1); col(C.bg)
    else col(C.key); gfx.rect(tx, y, w, h, 1); col(C.dim) end
    gfx.x, gfx.y = tx + 12*s, y + 5*s; gfx.drawstr(p.tab)
    TABS[i] = { tx, y, w, h }
    tx = tx + w + 8*s
  end
  y = y + 40*s
  local P = PAGES[page]
  local rowh = 26*s
  local kx, nx, dx = x0 + 12*s, x0 + 172*s, x0 + 310*s
  local bw = gfx.w - 2*x0

  if P.global then
    -- Bloc Global Process (fait toutes les etapes)
    local bh = 92*s
    col(C.all, 0.13); gfx.rect(x0, y, bw, bh, 1)
    col(C.all); gfx.rect(x0, y, bw, bh, 0); gfx.rect(x0 + 1, y + 1, bw - 2, bh - 2, 0)
    gfx.setfont(4); gfx.x, gfx.y = x0 + 12*s, y + 8*s; gfx.drawstr("ALL-IN-ONE")
    gfx.setfont(1)
    local tw, th = gfx.measurestr(GLOBAL.key)
    local gy = y + 28*s
    col(C.all, 0.30); gfx.rect(kx, gy, tw + 16*s, th + 8*s, 1)
    col(C.all); gfx.rect(kx, gy, tw + 16*s, th + 8*s, 0)
    col(C.keyt); gfx.x, gfx.y = kx + 8*s, gy + 4*s; gfx.drawstr(GLOBAL.key)
    local gx = kx + tw + 30*s
    col(C.all); gfx.x, gfx.y = gx, gy + 4*s; gfx.drawstr(GLOBAL.name)
    gfx.setfont(2); col(C.text); gfx.x, gfx.y = kx, gy + th + 16*s; gfx.drawstr(GLOBAL.desc)
    y = y + bh + 8*s
    gfx.setfont(3); col(C.all); gfx.x, gfx.y = x0 + 12*s, y; gfx.drawstr(GLOBAL.flow)
    y = y + 30*s
  end

  for _, sec in ipairs(P.sections) do
    col(sec.col); gfx.rect(x0, y + 2*s, 4*s, 14*s, 1)
    gfx.setfont(4); gfx.x, gfx.y = x0 + 12*s, y + 2*s; gfx.drawstr(sec.title)
    y = y + 22*s
    for _, r in ipairs(sec.rows) do
      gfx.setfont(2)
      local tw, th = gfx.measurestr(r[1])
      col(sec.col, 0.22); gfx.rect(kx, y, tw + 14*s, th + 6*s, 1)
      col(sec.col); gfx.rect(kx, y, tw + 14*s, th + 6*s, 0)
      col(C.keyt); gfx.x, gfx.y = kx + 7*s, y + 3*s; gfx.drawstr(r[1])
      col(sec.col); gfx.x, gfx.y = nx, y + 3*s; gfx.drawstr(r[2])
      gfx.setfont(3); col(C.text); gfx.x, gfx.y = dx, y + 3*s; gfx.drawstr(r[3])
      y = y + rowh
    end
    y = y + 8*s
  end
end

local function set_page(i)
  if PAGES[i] and i ~= page then page = i; reaper.SetExtState("AutoSync_shortcuts", "page", tostring(i), true) end
end

local was_down = false
local function loop()
  local c = gfx.getchar()
  if c < 0 or c == 27 then gfx.quit() return end
  if c == 9 or c == 1919379572 or c == 1818584692 then set_page(page % #PAGES + 1)   -- Tab, fleches droite / gauche
  elseif c == 49 then set_page(1) elseif c == 50 then set_page(2) end
  local down = gfx.mouse_cap & 1 == 1
  if down and not was_down and TABS then
    local s = (gfx.ext_retina and gfx.ext_retina > 1) and gfx.ext_retina or 1
    for i, t in ipairs(TABS) do
      if gfx.mouse_x >= t[1] and gfx.mouse_x <= t[1] + t[3] and gfx.mouse_y >= t[2] and gfx.mouse_y <= t[2] + t[4] then set_page(i) end
    end
  end
  was_down = down
  draw(); gfx.update()
  reaper.defer(loop)
end
loop()
