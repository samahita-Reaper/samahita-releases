-- @description Subtitles: style settings (DaVinci Resolve-like window)
-- @version 2.0
-- @about
--   Fenêtre ReaImGui qui pilote un "Video processor" posé sur la piste des sous-titres
--   (items vides dont les notes contiennent le texte, ex. import SRT).
--   - Réglages en direct dans la fenêtre vidéo de REAPER (et donc au rendu).
--   - Le style est stocké dans le projet (dans le FX de la piste).
--   - Presets partagés entre projets : <ResourcePath>/Data/subtitle_styles_v2.lua
--   Requiert ReaImGui 0.9+ (ReaPack > ReaTeam Extensions).

local r = reaper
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
local SCRIPT_TITLE = "Subtitles - Style and position"
local FX_NAME = "Subtitles (style)"
local OLD_FX_NAME = "Sous-titres (style)"   -- sessions made before 07/11/2026
local MARK = "SUBSTYLE v2"
local PRESET_DIR = r.GetResourcePath() .. "/Data"
local PRESET_FILE = PRESET_DIR .. "/subtitle_styles_v2.lua"

-- reaper-mcp : chargé avec SUBSTYLE_AS_LIBRARY = true, le script ne montre pas de fenêtre et renvoie ses
-- fonctions de style (pose du Video processor avec un preset, depuis le pont).
local AS_LIB = SUBSTYLE_AS_LIBRARY
if not AS_LIB and not r.ImGui_GetBuiltinPath then
  r.MB("This script needs ReaImGui 0.9 or newer.\nInstall it via ReaPack > ReaTeam Extensions.", SCRIPT_TITLE, 0)
  return
end
local ImGui
if not AS_LIB then
  package.path = r.ImGui_GetBuiltinPath() .. "/?.lua"
  ImGui = require "imgui" "0.9"
end

---------------------------------------------------------------------------
-- Paramètres du Video processor (ordre = index des paramètres du FX, 24 max)
-- Distances (crénage, interligne, contour, ombre, fond) en fraction de la taille
-- du texte : un preset garde ses proportions quelle que soit la résolution.
-- Encodages : sh_a < 0 = ombre désactivée (valeur = -1 - opacité)
--             bg_mode < 0 = fond désactivé ; bg_w < 0 = taille forcée désactivée
--             layout = alignement + 4 * casse + 16 * ancre verticale (0 bas fixe, 1 centre, 2 haut fixe ; 21/11)
---------------------------------------------------------------------------
local PARAMS = {
  { k = "size",    l = "Text size",          old = "Taille texte",       min = 0.005, max = 0.25 },
  { k = "ypos",    l = "Position Y",         min = 0,     max = 1 },
  { k = "xpos",    l = "Position X",         min = 0,     max = 1 },
  { k = "lsp",     l = "Line spacing",         min = -0.5,  max = 1 },
  { k = "kern",    l = "Kerning",            min = -0.1,  max = 0.5 },
  { k = "layout",  l = "Alignment case",   min = 0,     max = 63,       int = true },
  { k = "txt_rgb", l = "Text RGB",          min = 0,     max = 0xFFFFFF, int = true },
  { k = "ol_w",    l = "Outline width",  min = 0,     max = 0.25 },
  { k = "ol_rgb",  l = "Outline RGB",        min = 0,     max = 0xFFFFFF, int = true },
  { k = "sh_dx",   l = "Shadow X",            min = -0.5,  max = 0.5 },
  { k = "sh_dy",   l = "Shadow Y",            min = -0.5,  max = 0.5 },
  { k = "sh_soft", l = "Shadow blur",         min = 0,     max = 0.5 },
  { k = "sh_rgb",  l = "Shadow RGB",          min = 0,     max = 0xFFFFFF, int = true },
  { k = "sh_a",    l = "Shadow opacity",      min = -2,    max = 1 },
  { k = "bg_mode", l = "Background mode",          min = -2,    max = 2,        int = true },
  { k = "bg_rgb",  l = "Background RGB",           min = 0,     max = 0xFFFFFF, int = true },
  { k = "bg_a",    l = "Background opacity",       min = 0,     max = 1 },
  { k = "bg_px",   l = "Background margin X",       min = 0,     max = 2 },
  { k = "bg_py",   l = "Background margin Y",       min = 0,     max = 1 },
  { k = "bg_rad",  l = "Background radius",         min = 0,     max = 2 },
  { k = "bg_ow",   l = "Background outline",       min = 0,     max = 0.5 },
  { k = "bg_orgb", l = "Background outline RGB",   min = 0,     max = 0xFFFFFF, int = true },
  { k = "bg_w",    l = "Background width",       min = -2,    max = 1 },
  { k = "bg_h",    l = "Background height",       min = 0,     max = 1 },
}

local FONTS = { "Open Sans", "Arial", "Helvetica", "Verdana", "Tahoma", "Segoe UI", "Roboto",
                "Montserrat", "Noto Sans", "Source Sans Pro", "Lato", "Poppins", "Inter" }

-- Graisse : suffixe ajouté au nom de famille (dépend du nommage de la police sur le système)
-- et/ou drapeaux gras/italique du moteur de texte.
local FACES = {
  { n = "Regular",         suffix = "",          flags = "" },
  { n = "Italic",          suffix = "",          flags = "I" },
  { n = "Light",           suffix = " Light",    flags = "" },
  { n = "Medium",          suffix = " Medium",   flags = "" },
  { n = "Semibold",        suffix = " Semibold", flags = "" },
  { n = "Semibold Italic", suffix = " Semibold", flags = "I" },
  { n = "Bold",            suffix = "",          flags = "B" },
  { n = "Bold Italic",     suffix = "",          flags = "BI" },
  { n = "Extrabold",       suffix = " ExtraBold", flags = "" },   -- presets Resolve MoM / Reels (AutoSync)
  { n = "Black",           suffix = " Black",    flags = "" },
}
local FACE_BY_NAME = {}
for _, f in ipairs(FACES) do FACE_BY_NAME[f.n] = f end

local CASES = { [0] = "Normal", [1] = "Uppercase", [2] = "Lowercase", [3] = "Title Case" }
local BG_TYPES = { [1] = "Band per line", [2] = "Single block" }

---------------------------------------------------------------------------
-- Styles
---------------------------------------------------------------------------
local function copy(t)
  local o = {}
  for k, v in pairs(t) do o[k] = (type(v) == "table") and copy(v) or v end
  return o
end
local function merge(base, over)
  local o = copy(base)
  for k, v in pairs(over or {}) do if base[k] ~= nil then o[k] = v end end
  return o
end
local function trim(s) return ((s or ""):match("^%s*(.-)%s*$")) end

-- Polices installees (26/11) : familles lues dans les fichiers .ttf / .otf / .ttc des dossiers de
-- polices du systeme et de l'utilisateur (table "name" : famille typographique n°16, sinon n°1).
-- Lu une seule fois, a la premiere ouverture de la liste.
local SYS_FONTS
local function font_families(path)
  local f = io.open(path, "rb"); if not f then return {} end
  local out = {}
  local function rd(pos, n) f:seek("set", pos); return f:read(n) or "" end
  local function u16(s, i) local a, b = s:byte(i, i + 1); return (a or 0) * 256 + (b or 0) end
  local function u32(s, i) return u16(s, i) * 65536 + u16(s, i + 2) end
  local function utf16be(s)
    local o = {}
    for i = 1, #s - 1, 2 do
      local c = s:byte(i) * 256 + s:byte(i + 1)
      if c < 0x80 then o[#o + 1] = string.char(c)
      elseif c < 0x800 then o[#o + 1] = string.char(0xC0 | (c >> 6), 0x80 | (c & 0x3F))
      else o[#o + 1] = string.char(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F)) end
    end
    return table.concat(o)
  end
  local function one(base)
    local hd = rd(base, 12); if #hd < 12 then return end
    local nt = u16(hd, 5)
    local dir = rd(base + 12, 16 * nt)
    for i = 0, nt - 1 do
      if dir:sub(16 * i + 1, 16 * i + 4) == "name" then
        local off = u32(dir, 16 * i + 9)
        local h = rd(off, 6); local cnt, so = u16(h, 3), u16(h, 5)
        local recs = rd(off + 6, 12 * cnt)
        local best = {}
        for j = 0, cnt - 1 do
          local r = 12 * j + 1
          local pid, eid, lid, nid, len, o = u16(recs, r), u16(recs, r + 2), u16(recs, r + 4), u16(recs, r + 6), u16(recs, r + 8), u16(recs, r + 10)
          if (nid == 1 or nid == 16) and ((pid == 3 and lid == 0x409) or (pid == 1 and eid == 0 and lid == 0)) then
            local s = rd(off + so + o, len)
            s = (pid == 3) and utf16be(s) or s
            if s ~= "" and (not best[nid] or pid == 3) then best[nid] = s end
          end
        end
        local fam = best[16] or best[1]
        if fam then out[#out + 1] = fam end
        return
      end
    end
  end
  local ok = pcall(function()
    local tag = rd(0, 4)
    if tag == "ttcf" then
      local h = rd(0, 12); local n = math.min(u32(h, 9), 8)
      local offs = rd(12, 4 * n)
      for k = 0, n - 1 do one(u32(offs, 4 * k + 1)) end
    else one(0) end
  end)
  f:close()
  return ok and out or {}
end
local function system_fonts()
  if SYS_FONTS then return SYS_FONTS end
  local dirs = PLAT.font_dirs()   -- polices du système (Mac / Windows)
  local seen, list = {}, {}
  for _, d in ipairs(dirs) do
    local i = 0
    while true do
      local fn = r.EnumerateFiles(d, i); if not fn then break end
      local ext = (fn:match("%.(%w+)$") or ""):lower()
      if ext == "ttf" or ext == "otf" or ext == "ttc" then
        for _, fam in ipairs(font_families(PLAT.join(d, fn))) do
          if fam:sub(1, 1) ~= "." and not seen[fam:lower()] then seen[fam:lower()] = true; list[#list + 1] = fam end
        end
      end
      i = i + 1
    end
  end
  table.sort(list, function(a, b) return a:lower() < b:lower() end)
  SYS_FONTS = (#list > 0) and list or FONTS
  return SYS_FONTS
end

-- Valeurs reprises de la capture Resolve (Open Sans Semibold 58, majuscules, centré)
local DEFAULT = {
  font = "Open Sans", face = "Semibold", txt_rgb = 0xFFFFFF,
  size = 58 / 1080, lsp = 0, kern = 0, fcase = 1, align = 1, vanc = 0,
  ol_w = 0.04, ol_rgb = 0x000000,
  xpos = 0.5, ypos = 0.92,
  sh_on = false, sh_rgb = 0x000000, sh_dx = 0, sh_dy = 0, sh_soft = 0.15, sh_a = 0.75,
  bg_on = false, bg_mode = 2, bg_rgb = 0x000000, bg_orgb = 0x000000, bg_ow = 0, bg_rad = 0.1,
  bg_a = 0.5, bg_px = 0.3, bg_py = 0.1, bg_ovr = false, bg_w = 0.8, bg_h = 0.15,
  wrap = 36,  -- caracteres par ligne : passage a la ligne auto entre deux mots
  anim = 0,   -- animation (29/11) : 0 normal, 1 mot a mot, 2 ecriture
}

local FACTORY = {
  { name = "YouTube 16:9", style = merge(DEFAULT, { wrap = 36 }) },
  { name = "MoM",          style = merge(DEFAULT, { size = 0.0343915, ol_w = 0, bg_on = true, bg_mode = 1, wrap = 29 }) },   -- 15/11 : reglage de l'auteur (10/11 : 0.034 ; avant 70/1080)
  { name = "Reels 9:16",   style = merge(DEFAULT, { size = 0.034, ypos = 0.74, ol_w = 0.06, wrap = 23,
                                                    sh_on = true, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05, sh_a = 0.6 }) },
}

local KEYS_CHAR   = { "font", "face", "txt_rgb", "size", "lsp", "kern", "fcase", "align", "vanc", "wrap", "anim" }

-- Caracteres par ligne d'apres le nom du preset (presets enregistres avant le reglage « wrap »)
local function wrap_for_name(name)
  name = (name or ""):lower()
  if name:find("mom") then return 29 end
  if name:find("9:16") or name:find("reel") or name:find("vertical") then return 23 end
  return 36
end

-- Caracteres par ligne choisis a Shift+Ctrl+T (AutoSync les note sur la piste)
local function track_wrap(tr)
  if not tr then return nil end
  local ok, v = r.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_chars", "", false)
  v = ok and tonumber(v) or nil
  if v and v >= 1 then return math.floor(v) end
  return nil
end
local KEYS_STROKE = { "ol_w", "ol_rgb" }
local KEYS_TRANS  = { "xpos", "ypos" }
local KEYS_SHADOW = { "sh_on", "sh_rgb", "sh_dx", "sh_dy", "sh_soft", "sh_a" }
local KEYS_BG     = { "bg_on", "bg_mode", "bg_rgb", "bg_orgb", "bg_ow", "bg_rad", "bg_a", "bg_px", "bg_py",
                      "bg_ovr", "bg_w", "bg_h" }
local KEYS_ALL = {}
for _, g in ipairs({ KEYS_CHAR, KEYS_STROKE, KEYS_TRANS, KEYS_SHADOW, KEYS_BG }) do
  for _, k in ipairs(g) do KEYS_ALL[#KEYS_ALL + 1] = k end
end

---------------------------------------------------------------------------
-- Presets : lecture / écriture
---------------------------------------------------------------------------
local function fmtn(v)
  if v == math.floor(v) and math.abs(v) < 2^53 then return string.format("%d", math.floor(v)) end
  return string.format("%.6g", v)
end

local function ser(v, ind)
  ind = ind or ""
  local t = type(v)
  if t == "number" then return fmtn(v)
  elseif t == "string" then return string.format("%q", v)
  elseif t == "boolean" then return tostring(v)
  elseif t == "table" then
    local out = { "{" }
    if #v > 0 then
      for i = 1, #v do out[#out + 1] = ind .. "  " .. ser(v[i], ind .. "  ") .. "," end
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = k end
      table.sort(keys)
      for _, k in ipairs(keys) do out[#out + 1] = ind .. "  " .. k .. " = " .. ser(v[k], ind .. "  ") .. "," end
    end
    out[#out + 1] = ind .. "}"
    return table.concat(out, "\n")
  end
  return "nil"
end

local presets

local function save_presets()
  r.RecursiveCreateDirectory(PRESET_DIR, 0)
  local f = io.open(PRESET_FILE, "w")
  if not f then return false end
  f:write("-- Subtitle style presets (generated by '" .. SCRIPT_TITLE .. "')\n")
  f:write("return " .. ser(presets) .. "\n")
  f:close()
  return true
end

local function load_presets()
  local ok, data = pcall(dofile, PRESET_FILE)
  presets = {}
  if ok and type(data) == "table" then
    for _, p in ipairs(data) do
      if type(p) == "table" and type(p.name) == "string" and type(p.style) == "table" then
        local st = merge(DEFAULT, p.style)
        if p.style.wrap == nil then st.wrap = wrap_for_name(p.name) end
        presets[#presets + 1] = { name = p.name, style = st }
      end
    end
  end
  if #presets == 0 then
    for _, p in ipairs(FACTORY) do presets[#presets + 1] = copy(p) end
    save_presets()
  end
end

---------------------------------------------------------------------------
-- Code du Video processor (EEL2). Les lignes @param et police sont générées.
---------------------------------------------------------------------------
local EEL_BODY = [==[
function ss_rgb(c, a) local(ci) (
  ci = c | 0;
  gfx_set(((ci >> 16) & 255) / 255, ((ci >> 8) & 255) / 255, (ci & 255) / 255, a);
);

function ss_clen(b) (
  b < 0x80 ? 1 : (b < 0xE0 ? 2 : (b < 0xF0 ? 3 : 4));
);

// largeur de #ss_ln avec crenage
function ss_meas() local(n, i, cl, w, cw, ch, cnt) (
  n = strlen(#ss_ln); i = 0; w = 0; cnt = 0;
  loop(n,
    i < n ? (
      cl = ss_clen(str_getchar(#ss_ln, i, 'cu'));
      strcpy_substr(#ss_ch, #ss_ln, i, cl);
      gfx_str_measure(#ss_ch, cw, ch);
      w += cw; cnt += 1; i += cl;
    );
  );
  cnt > 1 ? w += kpx * (cnt - 1);
  w;
);

// dessine #ss_ln en (x, y), caractere par caractere si crenage
function ss_draw(x, y) local(n, i, cl, cw, ch, xx) (
  kpx == 0 ? (
    gfx_str_draw(#ss_ln, x | 0, y | 0);
  ) : (
    n = strlen(#ss_ln); i = 0; xx = x;
    loop(n,
      i < n ? (
        cl = ss_clen(str_getchar(#ss_ln, i, 'cu'));
        strcpy_substr(#ss_ch, #ss_ln, i, cl);
        gfx_str_draw(#ss_ch, xx | 0, y | 0);
        gfx_str_measure(#ss_ch, cw, ch);
        xx += cw + kpx; i += cl;
      );
    );
  );
);

function ss_ring(x, y, rad, n) local(j, ang) (
  j = 0;
  loop(n,
    ang = 2 * $pi * j / n;
    ss_draw(x + cos(ang) * rad, y + sin(ang) * rad);
    j += 1;
  );
);

// casse : 1 majuscules, 2 minuscules, 3 initiales (ASCII + accents latins UTF-8, oe)
function ss_case(mode) local(n, i, b, nb, up, lo, cap) (
  n = strlen(#ss_txt); i = 0; cap = 1;
  loop(n,
    i < n ? (
      b = str_getchar(#ss_txt, i, 'cu');
      up = (mode == 1) || ((mode == 3) && cap);
      lo = (mode == 2);
      (((b == 0xC3) || (b == 0xC5)) && (i + 1 < n)) ? (
        nb = str_getchar(#ss_txt, i + 1, 'cu');
        up ? (
          ((b == 0xC3) && (nb >= 0xA0) && (nb <= 0xBE) && (nb != 0xB7)) ? str_setchar(#ss_txt, i + 1, nb - 0x20, 'cu');
          ((b == 0xC5) && (nb == 0x93)) ? str_setchar(#ss_txt, i + 1, 0x92, 'cu');
        );
        lo ? (
          ((b == 0xC3) && (nb >= 0x80) && (nb <= 0x9E) && (nb != 0x97)) ? str_setchar(#ss_txt, i + 1, nb + 0x20, 'cu');
          ((b == 0xC5) && (nb == 0x92)) ? str_setchar(#ss_txt, i + 1, 0x93, 'cu');
        );
        cap = 0;
        i += 2;
      ) : (
        (up && (b >= 97) && (b <= 122)) ? str_setchar(#ss_txt, i, b - 32, 'cu');
        (lo && (b >= 65) && (b <= 90)) ? str_setchar(#ss_txt, i, b + 32, 'cu');
        cap = (b == 32) || (b == 10) || (b == 13) || (b == 9) || (b == 45);
        i += 1;
      );
    );
  );
);

// retrait horizontal d'une rangee a la distance d du bord, pour un coin de rayon rad
function ss_inset(d, rad) local(dy) (
  dy = rad - d - 0.5;
  rad - sqrt(max(rad * rad - dy * dy, 0));
);

function ss_rrect(x, y, w, h, rad) local(j, o) (
  x |= 0; y |= 0; w |= 0; h |= 0;
  rad = min(rad, min(w, h) / 2) | 0;
  (w > 0 && h > 0) ? (
    rad < 1 ? (
      gfx_fillrect(x, y, w, h);
    ) : (
      j = 0;
      loop(rad,
        o = (ss_inset(j, rad) + 0.5) | 0;
        gfx_fillrect(x + o, y + j, w - 2 * o, 1);
        gfx_fillrect(x + o, y + h - 1 - j, w - 2 * o, 1);
        j += 1;
      );
      gfx_fillrect(x, y + rad, w, h - 2 * rad);
    );
  );
);

function ss_rframe(x, y, w, h, rad, ow) local(j, jj, ih, o, ii, ir) (
  x |= 0; y |= 0; w |= 0; h |= 0; ow = max(ow | 0, 1);
  rad = min(rad, min(w, h) / 2) | 0;
  ir = max(rad - ow, 0);
  ih = h - 2 * ow;
  j = 0;
  loop(h,
    o = j < rad ? ss_inset(j, rad) : (j >= h - rad ? ss_inset(h - 1 - j, rad) : 0);
    o = (o + 0.5) | 0;
    ((j < ow) || (j >= h - ow)) ? (
      gfx_fillrect(x + o, y + j, w - 2 * o, 1);
    ) : (
      jj = j - ow;
      ii = jj < ir ? ss_inset(jj, ir) : (jj >= ih - ir ? ss_inset(ih - 1 - jj, ir) : 0);
      ii = (ii + ow + 0.5) | 0;
      gfx_fillrect(x + o, y + j, ii - o, 1);
      gfx_fillrect(x + w - ii, y + j, ii - o, 1);
    );
    j += 1;
  );
);

function ss_box(x, y, w, h) local(ow, rad) (
  rad = bg_rad * em;
  ow = (bg_ow * em) | 0;
  ow >= 1 ? (
    ss_rgb(bg_rgb, bg_a);
    ss_rrect(x + ow, y + ow, w - 2 * ow, h - 2 * ow, max(rad - ow, 0));
    ss_rgb(bg_orgb, bg_a);
    ss_rframe(x, y, w, h, rad, ow);
  ) : (
    ss_rgb(bg_rgb, bg_a);
    ss_rrect(x, y, w, h, rad);
  );
);

// animation (29/11) : ss_rv = octets visibles de #ss_txt (-1 = tout) ; la ligne k est copiee dans #ss_ln
// jusqu'a la limite (sans couper un caractere UTF-8) et dessinee a sa place definitive. Renvoie sa longueur.
function ss_cut(k) local(L0, v) (
  L0 = LN[k * 2 + 1];
  ss_rv >= 0 ? (
    v = min(max((ss_rv | 0) - LN[k * 2], 0), L0);
    while(((v > 0) && (v < L0) && ((str_getchar(#ss_txt, LN[k * 2] + v, 'cu') & 0xC0) == 0x80)) ? (v += 1; 1) : 0);
    L0 = v;
  );
  L0 > 0 ? strcpy_substr(#ss_ln, #ss_txt, LN[k * 2], L0);
  L0;
);

// x de depart de la ligne k selon l'alignement
function ss_lx(k) (
  align < 0.5 ? bl : (align > 1.5 ? bl + maxw - LW[k] : cx - LW[k] / 2);
);

input = 0;
project_wh_valid === 0 ? input_info(input, project_w, project_h);
gfx_a2 = 0;
gfx_blit(input, 1);

#ss_txt = "";
input_get_name(-1, #ss_txt);
// valeurs de la piste (c_*), qu'un sous-titre peut remplacer (table ci-dessus 19/11)
//@@INIT@@
ss_rv = -1;
ss_fallback_text();
ss_len = strlen(#ss_txt);

ss_len > 0 ? (
  LN = 10000;
  LW = 20000;
  align = (layout | 0) % 4;
  fcase = (((layout | 0) / 4) | 0) % 4;
  vanc = ((layout | 0) / 16) | 0;
  fcase > 0 ? ss_case(fcase);
  em = max(size * project_h, 4) | 0;
  kpx = kern * em;
  abs(kpx) < 0.5 ? kpx = 0;
  gfx_setfont(em, ss_font, ss_flags);

  // decoupe en lignes (LN[k*2] = debut, LN[k*2+1] = longueur)
  nl = 0; st = 0; i = 0;
  loop(ss_len + 1,
    c = (i < ss_len) ? str_getchar(#ss_txt, i) : 10;
    (c == 10) ? (
      e = i;
      ((e > st) && (str_getchar(#ss_txt, e - 1) == 13)) ? e -= 1;
      LN[nl * 2] = st;
      LN[nl * 2 + 1] = e - st;
      nl += 1;
      st = i + 1;
    );
    i += 1;
  );
  while(((nl > 0) && (LN[(nl - 1) * 2 + 1] <= 0)) ? (nl -= 1; 1) : 0);

  // coupure automatique a ss_wrap caracteres, entre deux mots (0 = aucune)
  ss_wrap >= 1 ? (
    LM = 30000; m = 0; k = 0;
    loop(nl,
      p = LN[k * 2]; e0 = p + LN[k * 2 + 1];
      LN[k * 2 + 1] <= 0 ? (
        LM[m * 2] = p; LM[m * 2 + 1] = 0; m += 1;
      ) : (
        go = 1;
        while(go ? (
          while(((p < e0) && (str_getchar(#ss_txt, p, 'cu') == 32)) ? (p += 1; 1) : 0);
          p >= e0 ? (go = 0) : (
            q = p; cnt = 0; sp = -1; fsp = -1;
            while(((q < e0) && (fsp < 0)) ? (
              b = str_getchar(#ss_txt, q, 'cu');
              b == 32 ? ((cnt <= ss_wrap) ? (sp = q) : (fsp = q));
              (b & 0xC0) != 0x80 ? cnt += 1;
              q += 1;
              1) : 0);
            ((fsp < 0) && (cnt <= ss_wrap)) ? (brk = e0) : (
              brk = (sp > p) ? sp : fsp;
              brk < 0 ? brk = e0;
            );
            LM[m * 2] = p; LM[m * 2 + 1] = brk - p; m += 1;
            p = (brk >= e0) ? e0 : brk + 1;
            m >= 200 ? go = 0;
          );
          1) : 0);
      );
      k += 1;
    );
    k = 0;
    loop(m, LN[k * 2] = LM[k * 2]; LN[k * 2 + 1] = LM[k * 2 + 1]; k += 1);
    nl = m;
  );

  // mesures
  lh = 0; maxw = 0; k = 0;
  loop(nl,
    strcpy_substr(#ss_ln, #ss_txt, LN[k * 2], LN[k * 2 + 1]);
    gfx_str_measure(#ss_ln, tw, th);
    kpx != 0 ? tw = ss_meas();
    LW[k] = tw;
    th > lh ? lh = th;
    tw > maxw ? maxw = tw;
    k += 1;
  );
  lh < 1 ? lh = em;

  pitch = lh + lsp * em;
  blockh = lh + (nl - 1) * pitch;
  // ancre : ligne du bas fixe (0), centre du bloc fixe (1), ligne du haut fixe (2)
  top = ypos * project_h - (vanc >= 1.5 ? 0 : (vanc >= 0.5 ? blockh / 2 : blockh));
  top < 0 ? top = 0;
  cx = xpos * project_w;
  bl = cx - maxw / 2;
  padx = bg_px * em;
  pady = bg_py * em;
  olr = ol_w * em;

  // fond
  ((bg_mode >= 0.5) && (bg_a > 0)) ? (
    bg_mode >= 1.5 ? (
      bw = maxw + 2 * padx;
      bh = blockh + 2 * pady;
      bg_w > 0 ? bw = bg_w * project_w;
      ((bg_w > 0) && (bg_h > 0)) ? bh = bg_h * project_h;
      ss_box(cx - bw / 2, top + blockh / 2 - bh / 2, bw, bh);
    ) : (
      prev = -1000000; k = 0;
      loop(nl,
        LW[k] > 0 ? (
          y0 = (top + k * pitch - pady) | 0;
          y1 = (top + k * pitch + lh + pady) | 0;
          y0 < prev ? y0 = prev;
          ss_box(ss_lx(k) - padx, y0, LW[k] + 2 * padx, y1 - y0);
          prev = y1;
        );
        k += 1;
      );
    );
  );

  // ombre
  sh_a > 0 ? (
    sr = sh_soft * em;
    ns = sr >= 1 ? 17 : 1;
    ss_rgb(sh_rgb, ns > 1 ? 1 - (1 - sh_a) ^ (1 / ns) : sh_a);
    k = 0;
    loop(nl,
      ss_cut(k) > 0 ? (
        x = ss_lx(k) + sh_dx * em;
        y = top + k * pitch + sh_dy * em;
        ss_draw(x, y);
        ns > 1 ? (
          ss_ring(x, y, sr, 8);
          ss_ring(x, y, sr * 0.5, 8);
        );
      );
      k += 1;
    );
  );

  // contour
  olr >= 0.75 ? (
    ss_rgb(ol_rgb, 1);
    n = min(max(ceil(2 * $pi * olr / 1.5), 8), 32);
    k = 0;
    loop(nl,
      ss_cut(k) > 0 ? (
        x = ss_lx(k);
        y = top + k * pitch;
        ss_ring(x, y, olr, n);
        olr > 3 ? ss_ring(x, y, olr * 0.5, 8);
      );
      k += 1;
    );
  );

  // texte
  ss_rgb(txt_rgb, 1);
  k = 0;
  loop(nl,
    ss_cut(k) > 0 ? (
      ss_draw(ss_lx(k), top + k * pitch);
    );
    k += 1;
  );
);
]==]

local PBYKEY = {}
for i, p in ipairs(PARAMS) do p.i = i; PBYKEY[p.k] = p end

local function style_to_params(st)
  local raw = {
    size = st.size, ypos = st.ypos, xpos = st.xpos, lsp = st.lsp, kern = st.kern,
    layout = (st.align or 1) + 4 * (st.fcase or 0) + 16 * (st.vanc or 0),
    txt_rgb = st.txt_rgb, ol_w = st.ol_w, ol_rgb = st.ol_rgb,
    sh_dx = st.sh_dx, sh_dy = st.sh_dy, sh_soft = st.sh_soft, sh_rgb = st.sh_rgb,
    sh_a = st.sh_on and st.sh_a or (-1 - st.sh_a),
    bg_mode = st.bg_on and st.bg_mode or -st.bg_mode,
    bg_rgb = st.bg_rgb, bg_a = st.bg_a, bg_px = st.bg_px, bg_py = st.bg_py,
    bg_rad = st.bg_rad, bg_ow = st.bg_ow, bg_orgb = st.bg_orgb,
    bg_w = st.bg_ovr and st.bg_w or (-1 - st.bg_w),
    bg_h = st.bg_h,
  }
  local v = {}
  for i, p in ipairs(PARAMS) do
    local x = tonumber(raw[p.k]) or 0
    if p.int then x = math.floor(x + 0.5) end
    v[i] = math.max(p.min, math.min(p.max, x))
  end
  return v
end

local function params_to_style(v, st)
  local g = {}
  for i, p in ipairs(PARAMS) do g[p.k] = v[i] end
  for _, k in ipairs({ "size", "ypos", "xpos", "lsp", "kern", "txt_rgb", "ol_w", "ol_rgb", "sh_dx", "sh_dy",
                       "sh_soft", "sh_rgb", "bg_rgb", "bg_a", "bg_px", "bg_py", "bg_rad", "bg_ow", "bg_orgb", "bg_h" }) do
    st[k] = g[k]
  end
  local lay = math.floor(g.layout + 0.5)
  st.align, st.fcase, st.vanc = lay % 4, (lay // 4) % 4, lay // 16
  st.sh_on = g.sh_a > -0.5
  st.sh_a = st.sh_on and g.sh_a or (-1 - g.sh_a)
  st.bg_on = g.bg_mode > 0.5
  st.bg_mode = math.floor(math.abs(g.bg_mode) + 0.5)
  if st.bg_mode < 1 then st.bg_mode = 2 end
  st.bg_ovr = g.bg_w > -0.5
  st.bg_w = st.bg_ovr and g.bg_w or (-1 - g.bg_w)
  return st
end

-- reaper-mcp : texte de secours. input_get_name() renvoie le nom de la prise ou, à défaut, celui de la piste ;
-- pour des items vides (texte en note), il renvoie donc le nom de la piste. Le code contient alors une table
-- des sous-titres (début, fin, texte), reconstruite depuis les notes des items à chaque écriture du code.
local FALLBACK = { track = "", cues = {} }

local function eel_str(s)
  return (s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", ""):gsub("\n", "\\n"))
end

-- Reglages propres a des sous-titres (19/11) : P_EXT:AutoSync_ov de l'item, "cle=valeur;..." ;
-- cles = parametres du Video processor (valeurs codees comme les parametres : xpos, ypos, size, txt_rgb,
-- ol_w, sh_a, bg_mode...) + font, face, wrap. Invisible dans le texte ; repris dans la table du code.
-- Anciennes cles du 19/11 matin : x, y, rgb (= xpos, ypos, txt_rgb).
local OV_ALIAS = { x = "xpos", y = "ypos", rgb = "txt_rgb" }
local OV_STR = { font = true, face = true }
local OV_ORDER = {}
for _, p in ipairs(PARAMS) do OV_ORDER[#OV_ORDER + 1] = p.k end
for _, k in ipairs({ "font", "face", "wrap" }) do OV_ORDER[#OV_ORDER + 1] = k end
local OV_OK = {}
for _, k in ipairs(OV_ORDER) do OV_OK[k] = true end

local function item_ov(it)
  local _, v = r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", "", false)
  if not v or v == "" then return nil end
  local o, n = {}, 0
  for k, x in v:gmatch("([%w_]+)=([^;]*)") do
    k = OV_ALIAS[k] or k
    if OV_OK[k] then
      if OV_STR[k] then if x ~= "" then o[k] = x; n = n + 1 end
      elseif tonumber(x) then o[k] = tonumber(x); n = n + 1 end
    end
  end
  return n > 0 and o or nil
end

local function ov_text(o)
  if not o then return "" end
  local t = {}
  for _, k in ipairs(OV_ORDER) do
    local v = o[k]
    if v ~= nil then
      if OV_STR[k] then v = tostring(v):gsub("[;=]", " ") else v = fmtn(v) end
      t[#t + 1] = k .. "=" .. v
    end
  end
  return table.concat(t, ";")
end

local function track_cues(tr)
  local cues = {}
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
      local _, notes = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      notes = trim((notes or ""):gsub("\r", ""))
      if notes ~= "" then
        local p = r.GetMediaItemInfo_Value(it, "D_POSITION")
        cues[#cues + 1] = { s = p, e = p + r.GetMediaItemInfo_Value(it, "D_LENGTH"), text = notes, ov = item_ov(it) }
      end
    end
  end
  table.sort(cues, function(a, b) return a.s < b.s end)
  return cues
end

local function cues_signature(cues)
  local t = {}
  for _, c in ipairs(cues) do
    t[#t + 1] = string.format("%.3f|%.3f|%s", c.s, c.e, c.text) .. (c.ov and ("|" .. ov_text(c.ov)) or "")
  end
  local h = 5381
  for ch in table.concat(t, "\n"):gmatch(".") do h = (h * 33 + ch:byte()) % 4294967296 end
  return string.format("%08x-%d", h, #cues)
end

-- Animation (29/11) : 0 normal, 1 mot a mot, 2 ecriture (lettre apres lettre).
-- Temps des mots : transcription AssemblyAI du doublage (<projet>/AutoSync/subtitles/transcription.json), mots
-- du sous-titre retrouves par plus longue sous-suite commune (meme methode que l'edition des sous-titres) ;
-- mot absent de la transcription : temps reparti entre ses voisins ; aucun mot retrouve (piste Titles...) :
-- mots repartis regulierement (0,35 s par mot au plus, dans la duree du sous-titre).
local ANIM_NAMES = { "Normal", "Word by word", "Typewriter" }
local WT = { key = nil, words = nil, lib = nil }
local function anim_lib()
  if WT.lib == nil then
    local d = (debug.getinfo(1, "S").source:match("@(.+)") or ""):match("(.+[/\\])") or ""
    local ok, L = pcall(dofile, d .. "autosync_subtitles_lib.lua")
    WT.lib = (ok and type(L) == "table" and L.read_json and L.norm) and L or false
  end
  return WT.lib or nil
end
local function anim_norm(w)
  local L = anim_lib()
  if L then return L.norm(w) end
  return (w:lower():gsub("[%p%s]", ""))
end
local function anim_words()
  local L = anim_lib()
  if not L then return nil end
  local _, fn = r.EnumProjects(-1, "")
  local d = fn and fn:match("(.+)[/\\]")
  if not d then return nil end
  local s = package.config:sub(1, 1)
  local p = d .. s .. "AutoSync" .. s .. "subtitles" .. s .. "transcription.json"
  local f = io.open(p, "rb")
  if not f then return nil end
  local size = f:seek("end"); f:close()
  local key = p .. "|" .. tostring(size)
  if WT.key == key then return WT.words end
  WT.key, WT.words = key, nil
  local tr = L.read_json(p)
  if tr and tr.words then
    local out = {}
    for _, w in ipairs(tr.words) do
      if w.start and w["end"] then out[#out + 1] = { w.start / 1000, w["end"] / 1000, L.norm(w.text or "") } end
    end
    table.sort(out, function(a, b) return a[1] < b[1] end)
    WT.words = out
  end
  return WT.words
end
local function anim_align(toks, words)
  local n, m = #toks, #words
  local Lt = {}
  for i = 0, n do Lt[i] = {}; for j = 0, m do Lt[i][j] = 0 end end
  for i = n - 1, 0, -1 do
    for j = m - 1, 0, -1 do
      if toks[i + 1].n ~= "" and toks[i + 1].n == words[j + 1][3] then Lt[i][j] = Lt[i + 1][j + 1] + 1
      else Lt[i][j] = math.max(Lt[i + 1][j], Lt[i][j + 1]) end
    end
  end
  local map, i, j = {}, 0, 0
  while i < n and j < m do
    if toks[i + 1].n ~= "" and toks[i + 1].n == words[j + 1][3] then map[i + 1] = j + 1; i = i + 1; j = j + 1
    elseif Lt[i + 1][j] >= Lt[i][j + 1] then i = i + 1
    else j = j + 1 end
  end
  return map
end
-- Expression EEL du nombre d'octets visibles du texte a l'instant t (-1 = tout).
local function anim_expr(c, mode, words)
  local toks = {}
  for b0, tok, b1 in c.text:gmatch("()(%S+)()") do toks[#toks + 1] = { b0 = b0 - 1, b1 = b1 - 1, n = anim_norm(tok) } end
  if #toks == 0 then return nil end
  local win = {}
  for _, w in ipairs(words or {}) do if w[1] >= c.s - 1.0 and w[1] <= c.e + 1.0 then win[#win + 1] = w end end
  local map = (#win > 0) and anim_align(toks, win) or {}
  local found = 0
  for i = 1, #toks do
    local j = map[i]
    if j then toks[i].ws, toks[i].we = win[j][1], win[j][2]; found = found + 1 end
  end
  if found == 0 then
    local span = math.min(c.e - c.s, #toks * 0.35)
    for i, tk in ipairs(toks) do tk.ws = c.s + span * (i - 1) / #toks; tk.we = c.s + span * i / #toks end
  else
    local i = 1
    while i <= #toks do
      if toks[i].ws then i = i + 1 else
        local k = i
        while k <= #toks and not toks[k].ws do k = k + 1 end
        local a = (i > 1) and toks[i - 1].we or c.s
        local b = (k <= #toks) and toks[k].ws or math.min(c.e, a + (k - i) * 0.35)
        if b < a then b = a end
        for q = i, k - 1 do
          toks[q].ws = a + (b - a) * (q - i) / (k - i)
          toks[q].we = a + (b - a) * (q - i + 1) / (k - i)
        end
        i = k
      end
    end
  end
  local last = c.s
  for _, tk in ipairs(toks) do
    if tk.ws < last then tk.ws = last end
    if tk.we < tk.ws + 0.04 then tk.we = tk.ws + 0.04 end
    last = tk.ws
  end
  local expr, close, prev_end = "", 0, 0
  for _, tk in ipairs(toks) do
    if mode == 1 then
      expr = expr .. string.format("t < %.3f ? %d : (", tk.ws, prev_end)
      close = close + 1
    else
      local k = (tk.b1 - tk.b0) / (tk.we - tk.ws)
      expr = expr .. string.format("t < %.3f ? %d : (t < %.3f ? %d + (t - %.3f) * %.4f : (",
        tk.ws, prev_end, tk.we, tk.b0, tk.ws, k)
      close = close + 2
    end
    prev_end = tk.b1
  end
  return expr .. "-1" .. string.rep(")", close)
end

local function fallback_code()
  local t = { "// cues: " .. cues_signature(FALLBACK.cues),
              "function ss_fallback_text() local(t) (",
              '  (strlen(#ss_txt) == 0 || strcmp(#ss_txt, "' .. eel_str(FALLBACK.track) .. '") == 0) ? (',
              '    #ss_txt = ""; t = project_time;' }
  for _, c in ipairs(FALLBACK.cues) do
    local o, extra = c.ov, ""
    if o then
      for _, p in ipairs(PARAMS) do
        if o[p.k] then extra = extra .. " c_" .. p.k .. " = " .. fmtn(p.int and math.floor(o[p.k] + 0.5) or o[p.k]) .. ";" end
      end
      if o.font or o.face then
        local face = FACE_BY_NAME[o.face or ""] or FACE_BY_NAME[FALLBACK.face or ""] or FACES[1]
        local fam = trim(tostring(o.font or FALLBACK.family or "Arial"):gsub('["|\r\n]', ""))
        extra = extra .. ' c_font = "' .. eel_str(fam .. face.suffix) .. '"; c_flags = ' ..
                (face.flags == "" and "0" or ("'" .. face.flags .. "'")) .. ";"
      end
      if o.wrap then extra = extra .. " c_wrap = " .. math.max(1, math.floor(o.wrap)) .. ";" end
    end
    local rv = (FALLBACK.anim or 0) > 0 and anim_expr(c, FALLBACK.anim, FALLBACK.words) or nil
    if rv then extra = extra .. " ss_rv = " .. rv .. ";" end
    if extra == "" then
      t[#t + 1] = string.format('    t >= %.3f && t < %.3f ? #ss_txt = "%s";', c.s, c.e, eel_str(c.text))
    else
      t[#t + 1] = string.format('    t >= %.3f && t < %.3f ? (#ss_txt = "%s";%s);', c.s, c.e, eel_str(c.text), extra)
    end
  end
  t[#t + 1] = "  );"
  t[#t + 1] = ");"
  return t
end

local function build_code(st)
  local face = FACE_BY_NAME[st.face] or FACES[1]
  local family = trim((st.font or ""):gsub('["|\r\n]', ""))
  if family == "" then family = "Arial" end
  local t = {
    "// " .. MARK .. " - generated by the script '" .. SCRIPT_TITLE .. "'",
    "// Do not edit by hand: use the script window.",
    "// family: " .. family,
    "// face: " .. face.n,
  }
  local v = style_to_params(st)
  for i, p in ipairs(PARAMS) do
    t[#t + 1] = string.format("//@param%d:%s '%s' %s %s %s %s %s", i, p.k, p.l,
      fmtn(v[i]), fmtn(p.min), fmtn(p.max),
      fmtn(p.int and math.floor((p.min + p.max) / 2) or (p.min + p.max) / 2), p.int and "1" or "0.001")
  end
  t[#t + 1] = 'ss_font = "' .. family .. face.suffix .. '";'
  t[#t + 1] = face.flags == "" and "ss_flags = 0;" or ("ss_flags = '" .. face.flags .. "';")
  t[#t + 1] = string.format("ss_wrap = %d;", math.max(1, math.floor(tonumber(st.wrap) or 36)))
  local anim = math.floor(tonumber(st.anim) or 0)
  if anim < 0 or anim > 2 then anim = 0 end
  t[#t + 1] = string.format("ss_anim = %d;", anim)
  t[#t + 1] = ""
  FALLBACK.family, FALLBACK.face = family, face.n
  FALLBACK.anim = anim
  FALLBACK.words = anim > 0 and anim_words() or nil
  for _, l in ipairs(fallback_code()) do t[#t + 1] = l end
  t[#t + 1] = ""
  -- corps : chaque reglage lu dans sa valeur effective c_<cle> (piste, ou sous-titre qui la remplace)
  local init = {}
  for _, p in ipairs(PARAMS) do init[#init + 1] = "c_" .. p.k .. " = " .. p.k .. ";" end
  init[#init + 1] = "c_font = ss_font; c_flags = ss_flags; c_wrap = ss_wrap;"
  local body = EEL_BODY
  for _, p in ipairs(PARAMS) do body = body:gsub("%f[%w_]" .. p.k .. "%f[^%w_]", "c_" .. p.k) end
  body = body:gsub("%f[%w_]ss_font%f[^%w_]", "c_font"):gsub("%f[%w_]ss_flags%f[^%w_]", "c_flags")
             :gsub("%f[%w_]ss_wrap%f[^%w_]", "c_wrap")
  body = body:gsub("//@@INIT@@", (table.concat(init, " "):gsub("%%", "%%%%")))
  for l in (body .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
  return t, v
end

---------------------------------------------------------------------------
-- Chunk de piste : localisation / remplacement du bloc VIDEO_EFFECT
---------------------------------------------------------------------------
local function chunk_lines(chunk)
  local t = {}
  for l in (chunk:gsub("\r", "") .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
  return t
end

local function block_end(lines, i)
  local d = 0
  for j = i, #lines do
    local s = trim(lines[j])
    if s:sub(1, 1) == "<" then
      d = d + 1
    elseif s == ">" then
      d = d - 1
      if d == 0 then return j end
    end
  end
end

-- blocs VIDEO_EFFECT de la chaîne FX de piste (pas des FX de prise)
local function video_blocks(lines)
  local fs
  for i, l in ipairs(lines) do
    if trim(l) == "<FXCHAIN" then fs = i break end
  end
  if not fs then return {} end
  local fe = block_end(lines, fs) or #lines
  local res, i = {}, fs + 1
  while i < fe do
    local s = trim(lines[i])
    if s:sub(1, 1) == "<" then
      local e = block_end(lines, i) or fe
      if s:match("^<VIDEO_EFFECT") then
        local ours = false
        for j = i, e do
          if lines[j]:find("SUBSTYLE v", 1, true) then ours = true break end
        end
        res[#res + 1] = { s = i, e = e, ours = ours }
      end
      i = e + 1
    else
      i = i + 1
    end
  end
  return res
end

-- which = "ours" (bloc déjà installé) ou "last" (Video processor qu'on vient d'ajouter)
local function write_block(tr, st, which)
  local _, tname = r.GetTrackName(tr)
  FALLBACK.track, FALLBACK.cues = tname or "", track_cues(tr)
  local ok, chunk = r.GetTrackStateChunk(tr, "", false)
  if not ok then return false end
  local lines = chunk_lines(chunk)
  local target
  for _, b in ipairs(video_blocks(lines)) do
    if which == "last" or b.ours then target = b end
  end
  if not target then return false end
  local code, v = build_code(st)
  local new = {}
  for i = 1, target.s - 1 do new[#new + 1] = lines[i] end
  new[#new + 1] = lines[target.s] -- garde l'en-tête d'origine (nom éventuel du FX)
  new[#new + 1] = "<CODE"
  for _, l in ipairs(code) do new[#new + 1] = "|" .. l end
  new[#new + 1] = ">"
  local nums = {}
  for i = 1, #v do nums[i] = fmtn(v[i]) end
  new[#new + 1] = "CODEPARM " .. table.concat(nums, " ")
  new[#new + 1] = ">"
  for i = target.e + 1, #lines do new[#new + 1] = lines[i] end
  return r.SetTrackStateChunk(tr, table.concat(new, "\n"), false)
end

---------------------------------------------------------------------------
-- État + liens avec REAPER
---------------------------------------------------------------------------
local S = {
  tr = nil, fx = -1, style = nil, ref = nil, preset_idx = 1,
  tab = 1, new_name = "", font_buf = "", msg = "",
  dirty = false, font_dirty = false, dis = false,
}

local function find_fx(tr)
  if not tr then return -1 end
  local n = r.TrackFX_GetCount(tr)
  for i = 0, n - 1 do
    local ok, nm = r.TrackFX_GetNamedConfigParm(tr, i, "renamed_name")
    if ok and (nm == FX_NAME or nm == OLD_FX_NAME) then return i end
  end
  for i = 0, n - 1 do
    if r.TrackFX_GetNumParams(tr, i) >= #PARAMS then
      local _, a = r.TrackFX_GetParamName(tr, i, 0)
      local _, b = r.TrackFX_GetParamName(tr, i, 1)
      if (a == PARAMS[1].l or a == PARAMS[1].old) and b == PARAMS[2].l then return i end
    end
  end
  return -1
end

local function autodetect_track()
  -- d'abord par le nom (une piste "Titles" stylee peut etre au-dessus 19/11), puis par le style
  for pass = 1, 2 do
    for i = 0, r.CountTracks(0) - 1 do
      local tr = r.GetTrack(0, i)
      local _, nm = r.GetTrackName(tr)
      local l = nm:lower()
      if pass == 1 and (l:find("sous%-titre") or l:find("subtitle") or l:find("srt")) then return tr end
      if pass == 2 and find_fx(tr) >= 0 then return tr end
    end
  end
  return r.GetSelectedTrack(0, 0)
end

-- N'ecrit que les parametres qui changent : un TrackFX_SetParam, meme a valeur egale, cree un point
-- d'annulation "Edit FX parameter" (il fallait 2 Cmd+Z pour annuler une coupe de sous-titre, 19/11).
local function set_params(tr, fx, vals)
  for i, v in ipairs(vals) do
    if math.abs((r.TrackFX_GetParam(tr, fx, i - 1)) - v) > 1e-5 * math.max(1, math.abs(v)) then r.TrackFX_SetParam(tr, fx, i - 1, v) end   -- tolerance : %.6g du chunk
  end
end

local function push_params()
  if not S.tr or S.fx < 0 then return end
  set_params(S.tr, S.fx, style_to_params(S.style))
end

local function rebuild_code()
  r.Undo_BeginBlock()
  local ok = write_block(S.tr, S.style, "ours")
  r.Undo_EndBlock("Subtitles: font", -1)
  S.fx = find_fx(S.tr)
  if ok then push_params() else S.msg = "Could not update the font." end
end

-- Nombre reel de caracteres par ligne : piste (Shift+Ctrl+T), puis projet, puis preset courant
local function default_wrap(tr)
  local v = track_wrap(tr)
  if v then return v end
  local ok, pv = r.GetProjExtState(0, "AutoSync", "subtitle_chars")
  pv = tonumber(pv)
  if ok == 1 and pv and pv >= 1 then return math.floor(pv) end
  local p = presets and presets[S.preset_idx or 1]
  return wrap_for_name(p and p.name)
end

-- 08/12 : le preset affiche = celui choisi dans Shift+Ctrl+G (MoM / Reels / YouTube). D'abord le preset
-- note sur la piste par la pose des sous-titres (P_EXT:AutoSync_subtitle_preset), sinon le format choisi
-- dans la fenetre G pour ce projet. Le style de la piste n'est pas touche : seule la liste se place.
local CHAIN_PRESET = { "MoM", "Reels 9:16", "YouTube 16:9" }     -- ordre des FORMATS de autosync_chain.lua
local function preset_from_chain(tr)
  local name
  if tr then
    local _, p = r.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", "", false)
    if p and p ~= "" then name = p end
  end
  if not name then
    local ok, v = r.GetProjExtState(0, "AutoSync_chain", "choices")
    local f = ok == 1 and tonumber((v or ""):match("^(%d+)|")) or nil
    name = f and CHAIN_PRESET[f]
  end
  if not name or not presets then return end
  for i, x in ipairs(presets) do
    if x.name == name then S.preset_idx = i; return end
  end
end

local function on_target_changed()
  preset_from_chain(S.tr)
  S.fx = find_fx(S.tr)
  if S.fx < 0 then return end
  local _, chunk = r.GetTrackStateChunk(S.tr, "", false)
  if not chunk:find(MARK, 1, true) then
    -- ancienne version du code : on réécrit avec le style courant
    rebuild_code()
    S.msg = "Style updated to the new version."
    return
  end
  local v = {}
  for i = 1, #PARAMS do v[i] = r.TrackFX_GetParam(S.tr, S.fx, i - 1) end
  local st = params_to_style(v, copy(DEFAULT))
  st.font = trim(chunk:match("|// family: ([^\r\n]*)") or st.font)
  local face = trim(chunk:match("|// face: ([^\r\n]*)") or "")
  if FACE_BY_NAME[face] then st.face = face end
  local w = tonumber(chunk:match("|ss_wrap = (%d+);"))
  if w and w < 1 then w = nil end      -- 0 ecrit par la 1re version : on prend le vrai nombre
  st.wrap = w or default_wrap(S.tr)
  st.anim = tonumber(chunk:match("|ss_anim = (%d+);")) or 0
  S.style = st
  S.track_style = copy(st)
  S.scope_loaded = nil
  if not w then rebuild_code() end      -- code sans nombre : on l'ajoute
end

---------------------------------------------------------------------------
-- Reglages des items selectionnes (19/11) : la fenetre regle soit la piste, soit les items
-- selectionnes de la piste (P_EXT:AutoSync_ov, voir item_ov). Seules les cles touchees sont ecrites :
-- chaque item garde ses autres reglages propres.
---------------------------------------------------------------------------
local STYLE2PARAM = { align = "layout", fcase = "layout", vanc = "layout", sh_on = "sh_a", bg_on = "bg_mode", bg_ovr = "bg_w" }
local OV_COLOR = r.ColorToNative(255, 150, 0) | 0x1000000

local function selected_items(tr)
  local t = {}
  if not tr then return t end
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    if r.IsMediaItemSelected(it) then t[#t + 1] = it end
  end
  return t
end

-- style vu pour un item : style de la piste + ses reglages propres
local function item_style(it)
  local base = S.track_style or S.style
  local o = item_ov(it)
  if not o then return copy(base) end
  local v = style_to_params(base)
  for i, p in ipairs(PARAMS) do if o[p.k] then v[i] = o[p.k] end end
  local st = params_to_style(v, copy(base))
  if o.font then st.font = o.font end
  if o.face and FACE_BY_NAME[o.face] then st.face = o.face end
  if o.wrap then st.wrap = o.wrap end
  return st
end

local function write_items(targets, prev, cur)
  local base = S.track_style or prev
  local tv, nv = style_to_params(base), style_to_params(cur)
  local keys = {}
  for _, k in ipairs(KEYS_ALL) do
    if prev[k] ~= cur[k] then keys[STYLE2PARAM[k] or k] = true end
  end
  if next(keys) == nil then return false end
  for _, it in ipairs(targets) do
    local o = item_ov(it) or {}
    for i, p in ipairs(PARAMS) do
      if keys[p.k] then if math.abs(nv[i] - tv[i]) < 1e-9 then o[p.k] = nil else o[p.k] = nv[i] end end
    end
    for _, k in ipairs({ "font", "face", "wrap" }) do
      if keys[k] then if cur[k] == base[k] then o[k] = nil else o[k] = cur[k] end end
    end
    local txt = ov_text(o)
    r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", txt, true)
    r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", txt ~= "" and OV_COLOR or 0)
  end
  return true
end

local function install()
  local tr = S.tr
  r.Undo_BeginBlock()
  r.PreventUIRefresh(1)
  local idx = r.TrackFX_AddByName(tr, "Video processor", false, -1)
  local ok = idx >= 0 and write_block(tr, S.style, "last")
  if ok then
    r.TrackFX_SetNamedConfigParm(tr, idx, "renamed_name", FX_NAME)
    S.fx = find_fx(tr)
    ok = S.fx >= 0
  elseif idx >= 0 then
    r.TrackFX_Delete(tr, idx)
  end
  r.PreventUIRefresh(-1)
  r.Undo_EndBlock("Subtitles: install style", -1)
  if ok then
    push_params()
    S.msg = "Style installed on the track."
  else
    S.fx = -1
    S.msg = "Video processor installation failed (see console)."
    r.ShowConsoleMsg("[Subtitles] Could not write the Video processor code into the track.\n")
  end
end

-- Export
local CHAR_LIMITS = {
  { n = "None", v = 0 }, { n = "Landscape 16:9 (36)", v = 36 },
  { n = "MoM (29)", v = 29 }, { n = "Vertical 9:16 (23)", v = 23 },
}
local ASS_RES = { { 1920, 1080 }, { 1080, 1920 }, { 3840, 2160 }, { 2160, 3840 } }
local E = {
  srt = true, vtt = false, ass = false,
  range = 1, rel = true, offset_ms = 0, apply_case = true, limit = 2, res = 1, bom = false,
  folder = nil, name = nil, cache = nil, cache_t = 0, last_files = nil,
}

local function limit_for_preset(name)
  name = name or ""
  if name:find("MoM") then return 3 end
  if name:find("9:16") or name:lower():find("reel") or name:lower():find("vertical") then return 4 end
  return 2
end

local function apply_preset(i)
  local p = presets[i]
  if not p then return end
  E.limit = limit_for_preset(p.name)
  S.preset_idx = i
  S.style = merge(DEFAULT, p.style)
  S.ref = copy(S.style)
  S.dirty, S.font_dirty = true, true
  S.msg = "Preset \"" .. p.name .. "\" applied."
end

local function set(key, v)
  if S.style[key] ~= v then
    S.style[key] = v
    S.dirty = true
    if key == "font" or key == "face" then S.font_dirty = true end
  end
end

if AS_LIB then
  load_presets()
  -- Pose (ou met à jour) le Video processor de style sur la piste, avec le style du preset nommé,
  -- ou avec un style complet passé en table (AutoSync : presets repris de Resolve).
  local function apply_on_track(tr, preset_name)
    local st
    if type(preset_name) == "table" then st = preset_name; preset_name = "(style Samahita)" end
    for _, p in ipairs(presets) do if p.name == preset_name then st = p.style end end
    if not st then return false, "unknown preset: " .. tostring(preset_name) end
    S.tr, S.style = tr, merge(DEFAULT, st)
    -- caracteres par ligne choisis a Shift+Ctrl+T (notes sur la piste) d'abord, aussi avec un preset enregistre (21/11)
    S.style.wrap = track_wrap(tr) or (st.wrap ~= nil and S.style.wrap) or wrap_for_name(preset_name)
    S.fx = find_fx(tr)
    if S.fx < 0 then install() else rebuild_code() end
    return S.fx >= 0, S.msg
  end
  -- Texte de secours à jour avec les items de la piste (appelé par le pont quand le projet change) :
  -- réécrit le code seulement si la table qu'il contient ne correspond plus aux items.
  local function sync_cues(tr)
    if find_fx(tr) < 0 then return false end
    local _, chunk = r.GetTrackStateChunk(tr, "", false)
    if chunk:find("// cues: " .. cues_signature(track_cues(tr)), 1, true) then return false end
    S.tr = tr
    on_target_changed()                                   -- style actuel relu dans le FX (réglages gardés)
    if not write_block(tr, S.style, "ours") then return false end
    S.fx = find_fx(tr)
    push_params()
    return true
  end
  return { apply_on_track = apply_on_track, sync_cues = sync_cues, find_fx = find_fx, FX_NAME = FX_NAME,
           item_ov = item_ov, ov_text = ov_text,
           preset_names = function() local t = {} for _, p in ipairs(presets) do t[#t + 1] = p.name end return t end }
end

---------------------------------------------------------------------------
-- Thème et widgets (style DaVinci Resolve)
---------------------------------------------------------------------------
local ctx = ImGui.CreateContext(SCRIPT_TITLE)
-- titres un peu plus grands (21/11) : polices attachees au depart (ReaImGui 0.9)
local FONT_M = ImGui.CreateFont("sans-serif", 16); ImGui.Attach(ctx, FONT_M)
local FONT_L = ImGui.CreateFont("sans-serif", 19); ImGui.Attach(ctx, FONT_L)
local YELLOW, GREEN = 0xF2C14EFF, 0x7FD27FFF
local LABEL_W, RESET_W, NUM_W = 128, 26, 70

local COL = {
  text = 0xDCDCE0FF, dim = 0x7A7A82FF, faint = 0x4A4A52FF,
  knob = 0x9A9AA0FF, knob_hot = 0xE6E6EAFF, track = 0x141418FF,
  on = 0xE04848FF, off = 0x6E6E75FF, pill = 0x18181CFF, line = 0x3A3A42FF,
}

local function dimcol(c) return S.dis and ((c & 0xFFFFFF00) | math.floor((c & 0xFF) * 0.35)) or c end

local function push_theme()
  local cols = {
    { ImGui.Col_WindowBg, 0x28282EFF }, { ImGui.Col_PopupBg, 0x2E2E34FF },
    { ImGui.Col_Text, COL.text }, { ImGui.Col_TextDisabled, 0x5E5E66FF },
    { ImGui.Col_FrameBg, 0x1B1B1FFF }, { ImGui.Col_FrameBgHovered, 0x222227FF }, { ImGui.Col_FrameBgActive, 0x222227FF },
    { ImGui.Col_Button, 0x1F1F24FF }, { ImGui.Col_ButtonHovered, 0x34343BFF }, { ImGui.Col_ButtonActive, 0x3E3E46FF },
    { ImGui.Col_Header, 0x34343BFF }, { ImGui.Col_HeaderHovered, 0x2F2F36FF }, { ImGui.Col_HeaderActive, 0x3E3E46FF },
    { ImGui.Col_Separator, 0x3A3A42FF }, { ImGui.Col_Border, 0x3A3A42FF }, { ImGui.Col_CheckMark, COL.text },
  }
  for _, c in ipairs(cols) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 3)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 8, 7)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 14, 12)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_CellPadding, 6, 4)
  return #cols, 5
end

-- icône ↺ ; remet les clés au niveau du preset de référence
local function reset_icon(id, keys)
  local sz = ImGui.GetFrameHeight(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, sz, sz)
  local hov = ImGui.IsItemHovered(ctx)
  local same = true
  for _, k in ipairs(keys) do if S.style[k] ~= S.ref[k] then same = false break end end
  local col = dimcol(hov and 0xFFFFFFFF or (same and COL.faint or 0xA8A8AEFF))
  local dl = ImGui.GetWindowDrawList(ctx)
  local cx, cy, rr = x + sz / 2, y + sz / 2, sz * 0.27
  local a0 = -math.pi * 0.75
  ImGui.DrawList_PathArcTo(dl, cx, cy, rr, a0, a0 + math.pi * 1.6, 20)
  ImGui.DrawList_PathStroke(dl, col, ImGui.DrawFlags_None, 1.5)
  local px, py = cx + math.cos(a0) * rr, cy + math.sin(a0) * rr
  local dx, dy = math.sin(a0), -math.cos(a0)
  local nx, ny = math.cos(a0), math.sin(a0)
  ImGui.DrawList_AddTriangleFilled(dl, px + dx * 3.5, py + dy * 3.5, px + nx * 3, py + ny * 3, px - nx * 3, py - ny * 3, col)
  if hov then ImGui.SetItemTooltip(ctx, "Back to the preset value") end
  if clicked and not same then
    for _, k in ipairs(keys) do set(k, S.ref[k]) end
    return true
  end
  return false
end

-- interrupteur (pastille rouge à droite quand actif)
local function toggle(id, v)
  local fh = ImGui.GetFrameHeight(ctx)
  local h, w = fh * 0.75, fh * 1.5
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, fh)
  if clicked then v = not v end
  local dl = ImGui.GetWindowDrawList(ctx)
  local ty = y + (fh - h) / 2
  ImGui.DrawList_AddRectFilled(dl, x, ty, x + w, ty + h, COL.pill, h / 2)
  ImGui.DrawList_AddRect(dl, x, ty, x + w, ty + h, COL.line, h / 2, ImGui.DrawFlags_None, 1)
  local kx = v and (x + w - h / 2) or (x + h / 2)
  ImGui.DrawList_AddCircleFilled(dl, kx, ty + h / 2, h / 2 - 3, v and COL.on or COL.off)
  return clicked, v
end

-- curseur fin avec bouton rond
local function knob_slider(id, v, lo, hi, w)
  local h = ImGui.GetFrameHeight(ctx)
  w = math.max(w, 30)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  ImGui.InvisibleButton(ctx, id, w, h)
  local active, hov = ImGui.IsItemActive(ctx), ImGui.IsItemHovered(ctx)
  local changed = false
  if active then
    local mx = ImGui.GetMousePos(ctx)
    local t = math.max(0, math.min(1, (mx - x - 7) / (w - 14)))
    local nv = lo + t * (hi - lo)
    if nv ~= v then v = nv; changed = true end
  end
  local dl = ImGui.GetWindowDrawList(ctx)
  local cy = y + h / 2
  ImGui.DrawList_AddLine(dl, x + 7, cy, x + w - 7, cy, dimcol(COL.track), 3)
  local t = (math.max(lo, math.min(hi, v)) - lo) / (hi - lo)
  ImGui.DrawList_AddCircleFilled(dl, x + 7 + t * (w - 14), cy, 6.5, dimcol((active or hov) and COL.knob_hot or COL.knob))
  return changed, v
end

local function row(label, tip)
  ImGui.TableNextRow(ctx)
  ImGui.TableSetColumnIndex(ctx, 0)
  local tw = ImGui.CalcTextSize(ctx, label)
  local aw = ImGui.GetContentRegionAvail(ctx)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + math.max(0, aw - tw))
  ImGui.AlignTextToFramePadding(ctx)
  if S.dis then ImGui.TextDisabled(ctx, label) else ImGui.Text(ctx, label) end
  if tip then ImGui.SetItemTooltip(ctx, tip) end
  ImGui.TableSetColumnIndex(ctx, 1)
end

local function reset_col(key_or_keys)
  ImGui.TableSetColumnIndex(ctx, 2)
  local keys = type(key_or_keys) == "table" and key_or_keys or { key_or_keys }
  reset_icon("##r" .. table.concat(keys, "_"), keys)
end

local function begin_rows(id)
  local ok = ImGui.BeginTable(ctx, id, 3)
  if ok then
    ImGui.TableSetupColumn(ctx, "l", ImGui.TableColumnFlags_WidthFixed, LABEL_W)
    ImGui.TableSetupColumn(ctx, "w", ImGui.TableColumnFlags_WidthStretch)
    ImGui.TableSetupColumn(ctx, "r", ImGui.TableColumnFlags_WidthFixed, RESET_W)
  end
  return ok
end

local function row_slider(label, key, lo, hi, scale, fmt, tip)
  row(label, tip)
  local v = S.style[key] * scale
  local aw = ImGui.GetContentRegionAvail(ctx)
  local c1, v1 = knob_slider("##k" .. key, v, lo, hi, aw - NUM_W - 8)
  ImGui.SameLine(ctx, 0, 8)
  ImGui.SetNextItemWidth(ctx, NUM_W)
  local c2, v2 = ImGui.InputDouble(ctx, "##n" .. key, c1 and v1 or v, 0, 0, fmt)
  if c2 then set(key, v2 / scale) elseif c1 then set(key, v1 / scale) end
  reset_col(key)
end

local function color_swatch(key)
  local rgb = math.floor(S.style[key]) & 0xFFFFFF
  local id = "##c" .. key
  if ImGui.ColorButton(ctx, id, (rgb << 8) | 0xFF, ImGui.ColorEditFlags_NoTooltip, 76, ImGui.GetFrameHeight(ctx)) then
    ImGui.OpenPopup(ctx, id .. "p")
  end
  if ImGui.BeginPopup(ctx, id .. "p") then
    local rv, c = ImGui.ColorPicker3(ctx, id .. "k", rgb, ImGui.ColorEditFlags_NoSidePreview | ImGui.ColorEditFlags_NoLabel)
    if rv then set(key, c & 0xFFFFFF) end
    ImGui.EndPopup(ctx)
  end
end

local function row_color(label, key)
  row(label)
  color_swatch(key)
  reset_col(key)
end

local function row_combo(label, key, items, first, last)
  row(label)
  ImGui.SetNextItemWidth(ctx, -1)
  local cur = S.style[key]
  if ImGui.BeginCombo(ctx, "##cb" .. key, items[cur] or tostring(cur)) then
    for i = first, last do
      if ImGui.Selectable(ctx, items[i], i == cur) then set(key, i) end
    end
    ImGui.EndCombo(ctx)
  end
  reset_col(key)
end

local function align_icon(id, mode, active)
  local w, h = 34, ImGui.GetFrameHeight(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, h)
  local col = dimcol(active and 0xFFFFFFFF or (ImGui.IsItemHovered(ctx) and 0xC8C8CEFF or COL.dim))
  local dl = ImGui.GetWindowDrawList(ctx)
  local L = { 18, 11, 18, 11 }
  local x0, y0 = x + (w - 18) / 2, y + (h - 13) / 2
  for i = 1, 4 do
    local lw = L[i]
    local lx = mode == 0 and x0 or (mode == 1 and x0 + (18 - lw) / 2 or x0 + 18 - lw)
    local ly = y0 + (i - 1) * 4
    ImGui.DrawList_AddLine(dl, lx, ly, lx + lw, ly, col, active and 2 or 1.5)
  end
  return clicked
end

-- icone d'ancre verticale : deux lignes de texte et un trait jaune sur la ligne qui reste fixe
local function anchor_icon(id, mode, active)
  local w, h = 30, ImGui.GetFrameHeight(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, h)
  local col = dimcol(active and 0xFFFFFFFF or (ImGui.IsItemHovered(ctx) and 0xC8C8CEFF or COL.dim))
  local dl = ImGui.GetWindowDrawList(ctx)
  local x0, y0 = x + (w - 16) / 2, y + (h - 12) / 2
  ImGui.DrawList_AddLine(dl, x0, y0 + 2, x0 + 16, y0 + 2, col, 1.5)
  ImGui.DrawList_AddLine(dl, x0 + 2, y0 + 10, x0 + 14, y0 + 10, col, 1.5)
  local ay = ({ [0] = y0 + 10, [1] = y0 + 6, [2] = y0 + 2 })[mode]
  local acol = active and 0xF2C14EFF or dimcol(0x8A7A50FF)
  ImGui.DrawList_AddLine(dl, x0 - 4, ay, x0 - 1, ay, acol, 2.5)
  ImGui.DrawList_AddLine(dl, x0 + 17, ay, x0 + 20, ay, acol, 2.5)
  return clicked
end

-- en-tête de section repliable (chevron)
local function tree_section(title, open_default)
  ImGui.Separator(ctx)
  local flags = ImGui.TreeNodeFlags_NoTreePushOnOpen | ImGui.TreeNodeFlags_SpanAvailWidth
  if open_default then flags = flags | ImGui.TreeNodeFlags_DefaultOpen end
  return ImGui.TreeNode(ctx, title, flags)
end

-- en-tête de section avec interrupteur
local function toggle_section(title, key, keys)
  ImGui.Separator(ctx)
  local rv, v = toggle("##tg" .. key, S.style[key])
  if rv then set(key, v) end
  ImGui.SameLine(ctx, 0, 12)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, title)
  ImGui.SameLine(ctx)
  local aw = ImGui.GetContentRegionAvail(ctx)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + aw - ImGui.GetFrameHeight(ctx) - 6)
  reset_icon("##rs" .. key, keys)
  return S.style[key]
end

local function segmented(labels, cur)
  local aw = ImGui.GetContentRegionAvail(ctx)
  local w = aw / #labels
  local out = cur
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 0, 0)
  for i, l in ipairs(labels) do
    if i > 1 then ImGui.SameLine(ctx) end
    local active = (i == cur)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, active and 0x1B1B1FFF or 0x2E2E34FF)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, active and 0xFFFFFFFF or COL.dim)
    if ImGui.Button(ctx, l, w, ImGui.GetFrameHeight(ctx) * 1.35) then out = i end
    ImGui.PopStyleColor(ctx, 2)
  end
  ImGui.PopStyleVar(ctx)
  return out
end

-- Pave XY (21/11) : on glisse le point = centre (X) / bas (Y) du bloc de texte, en direct.
-- Shift : reste centre en largeur. Format de l'image d'apres le preset de la piste Subtitles.
local function pad_aspect()
  local tr
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n == "Subtitles" or n == "Sous-titres" then tr = t; break end
  end
  tr = tr or S.tr
  if not tr then return 16 / 9 end
  local _, preset = r.GetSetMediaTrackInfo_String(tr, "P_EXT:AutoSync_subtitle_preset", "", false)
  return (preset or ""):find("9:16") and (9 / 16) or (16 / 9)
end

local function xy_pad()
  local st = S.style
  local avail = ImGui.GetContentRegionAvail(ctx)
  local asp = pad_aspect()
  local h = 170
  local w = h * asp
  if w > avail - 20 then w = avail - 20; h = w / asp end
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + math.max(0, (avail - w) / 2))
  local px, py = ImGui.GetCursorScreenPos(ctx)
  ImGui.InvisibleButton(ctx, "##xypad", w, h)
  local active = ImGui.IsItemActive(ctx)
  if active then
    local mx, my = ImGui.GetMousePos(ctx)
    local nx = math.max(0, math.min(1, (mx - px) / w))
    local ny = math.max(0, math.min(1, (my - py) / h))
    if ImGui.IsKeyDown(ctx, ImGui.Mod_Shift) then nx = 0.5 end
    set("xpos", nx); set("ypos", ny)
  end
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_AddRectFilled(dl, px, py, px + w, py + h, 0x202428FF)
  ImGui.DrawList_AddRect(dl, px, py, px + w, py + h, 0x808890FF)
  ImGui.DrawList_AddLine(dl, px + w / 2, py, px + w / 2, py + h, 0x40485060)
  local cx, cy = px + st.xpos * w, py + st.ypos * h
  local bw, bh = w * 0.45, math.max(4, (st.size or 0.04) * h * 1.2)
  local c = st.txt_rgb or 0xFFFFFF
  local col = ((c >> 16) & 255) << 24 | ((c >> 8) & 255) << 16 | (c & 255) << 8 | 0x99
  ImGui.DrawList_AddRectFilled(dl, cx - bw / 2, cy - bh, cx + bw / 2, cy, col)
  ImGui.DrawList_AddCircleFilled(dl, cx, cy, 5, active and 0xFFD040FF or 0xFFFFFFFF)
  ImGui.TextDisabled(ctx, "Drag the dot (block centre / bottom). Shift: stays centred.")
end

---------------------------------------------------------------------------
-- Onglet Style
---------------------------------------------------------------------------
local function tab_style()
  local st = S.style

  -- titre + preset + réinitialiser tout
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.PushFont(ctx, FONT_M); ImGui.TextColored(ctx, GREEN, "Preset"); ImGui.PopFont(ctx)
  ImGui.SameLine(ctx)
  local aw = ImGui.GetContentRegionAvail(ctx)
  local cw = 170
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + aw - cw - ImGui.GetFrameHeight(ctx) - 14)
  ImGui.SetNextItemWidth(ctx, cw)
  local cur = presets[S.preset_idx]
  if ImGui.BeginCombo(ctx, "##preset", cur and cur.name or "-") then
    for i, p in ipairs(presets) do
      if ImGui.Selectable(ctx, p.name, i == S.preset_idx) then apply_preset(i) end
    end
    ImGui.EndCombo(ctx)
  end
  ImGui.SameLine(ctx, 0, 8)
  reset_icon("##rall", KEYS_ALL)

  -- Caractère
  if tree_section("Character", true) and begin_rows("t_char") then
    row("Font")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##font", st.font) then
      ImGui.SetNextItemWidth(ctx, 220)
      local rv
      if ImGui.IsWindowAppearing(ctx) then ImGui.SetKeyboardFocusHere(ctx) end
      rv, S.font_buf = ImGui.InputTextWithHint(ctx, "##fontbuf", "Search, or type a name + Enter", S.font_buf,
        ImGui.InputTextFlags_EnterReturnsTrue)
      if rv and trim(S.font_buf) ~= "" then
        set("font", trim(S.font_buf)); S.font_buf = ""; ImGui.CloseCurrentPopup(ctx)
      end
      ImGui.Separator(ctx)
      -- toutes les polices installees (26/11), filtrees par le texte tape
      local q = trim(S.font_buf):lower()
      local fonts = system_fonts()
      ImGui.TextDisabled(ctx, string.format("%d font(s) installed", #fonts))
      for i, f in ipairs(fonts) do
        if q == "" or f:lower():find(q, 1, true) then
          if ImGui.Selectable(ctx, f .. "##sf" .. i, f == st.font) then set("font", f); S.font_buf = "" end
        end
      end
      ImGui.EndCombo(ctx)
    end
    reset_col("font")

    row("Weight", "Light/Medium/Semibold/Black: adds the suffix to the font name.\nBold/Italic: synthesized bold/italic.")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##face", st.face) then
      for _, f in ipairs(FACES) do
        if ImGui.Selectable(ctx, f.n, f.n == st.face) then set("face", f.n) end
      end
      ImGui.EndCombo(ctx)
    end
    reset_col("face")

    row_color("Color", "txt_rgb")
    row_slider("Size", "size", 10, 200, 1080, "%.0f", "Pixels for a 1080 px high frame")
    row_slider("Line spacing", "lsp", -50, 100, 100, "%.0f", "Space added between lines, in % of the size")
    row_slider("Kerning", "kern", -10, 50, 100, "%.1f", "Space added between characters, in % of the size")
    row_combo("Case", "fcase", CASES, 0, 3)

    row("Alignment")
    for m = 0, 2 do
      if m > 0 then ImGui.SameLine(ctx, 0, 4) end
      if align_icon("##al" .. m, m, st.align == m) then set("align", m) end
    end
    -- ancre verticale (comme DaVinci, a cote de l'alignement) : quelle ligne reste fixe
    ImGui.SameLine(ctx, 0, 16)
    for m = 0, 2 do
      if m > 0 then ImGui.SameLine(ctx, 0, 4) end
      if anchor_icon("##va" .. m, m, (st.vanc or 0) == m) then set("vanc", m) end
      if ImGui.IsItemHovered(ctx) then
        ImGui.SetTooltip(ctx, ({ [0] = "Bottom line stays fixed", [1] = "Centre between the lines stays fixed",
                                 [2] = "Top line stays fixed" })[m])
      end
    end
    reset_col({ "align", "vanc" })
    ImGui.EndTable(ctx)
  end

  -- Contour
  if tree_section("Outline", false) and begin_rows("t_stroke") then
    row_color("Color", "ol_rgb")
    row_slider("Width", "ol_w", 0, 25, 100, "%.1f", "In % of the text size (0 = none)")
    ImGui.EndTable(ctx)
  end

  -- Position (ex-Transformation, 21/11) : pave XY repris de la fenetre d'edition + les deux curseurs
  if tree_section("Position", true) then
    xy_pad()
    if begin_rows("t_trans") then
      row_slider("Position X", "xpos", 0, 100, 100, "%.1f", "Block center, in % of the width")
      row_slider("Position Y", "ypos", 0, 100, 100, "%.1f", "Fixed line (anchor: bottom, centre or top), in % of the height")
      ImGui.EndTable(ctx)
    end
  end

  -- Ombre portée
  -- section desactivee : ses parametres sont caches (comme les autres sections repliees, 21/11)
  local on = toggle_section("Drop shadow", "sh_on", KEYS_SHADOW)
  if on and begin_rows("t_shadow") then
    row_color("Color", "sh_rgb")
    row("Offset", "In % of the text size")
    local w = (ImGui.GetContentRegionAvail(ctx) - 40) / 2
    for _, a in ipairs({ { "X", "sh_dx" }, { "Y", "sh_dy" } }) do
      if a[1] == "Y" then ImGui.SameLine(ctx, 0, 10) end
      ImGui.AlignTextToFramePadding(ctx)
      ImGui.TextDisabled(ctx, a[1])
      ImGui.SameLine(ctx, 0, 6)
      ImGui.SetNextItemWidth(ctx, w)
      local rv, v = ImGui.InputDouble(ctx, "##n" .. a[2], st[a[2]] * 100, 0, 0, "%.1f")
      if rv then set(a[2], v / 100) end
    end
    reset_col({ "sh_dx", "sh_dy" })
    row_slider("Flou", "sh_soft", 0, 50, 100, "%.0f", "In % of the text size")
    row_slider("Opacity", "sh_a", 0, 100, 100, "%.0f")
    ImGui.EndTable(ctx)
  end
  S.dis = false

  -- Fond
  on = toggle_section("Background", "bg_on", KEYS_BG)
  if on and begin_rows("t_bg") then
    row_combo("Type", "bg_mode", BG_TYPES, 1, 2)
    row_color("Color", "bg_rgb")
    row_color("Outline color", "bg_orgb")
    row_slider("Outline width", "bg_ow", 0, 25, 100, "%.1f", "In % of the text size")
    row_slider("Corner radius", "bg_rad", 0, 100, 100, "%.0f", "In % of the text size")
    row_slider("Opacity", "bg_a", 0, 100, 100, "%.0f")
    row_slider("Horizontal margin", "bg_px", 0, 200, 100, "%.0f", "In % of the text size")
    row_slider("Vertical margin", "bg_py", 0, 100, 100, "%.0f", "In % of the text size")

    row("")
    local rv, v = ImGui.Checkbox(ctx, "Fixed size", st.bg_ovr)
    if rv then set("bg_ovr", v); if v then set("bg_mode", 2) end end
    ImGui.SetItemTooltip(ctx, "Fixed-size background (Single block type), centered on the text")
    reset_col("bg_ovr")
    local was = S.dis
    S.dis = was or not st.bg_ovr
    ImGui.BeginDisabled(ctx, not st.bg_ovr)
    row_slider("Width", "bg_w", 0, 100, 100, "%.0f", "In % of the frame width")
    row_slider("Height", "bg_h", 0, 100, 100, "%.0f", "In % of the frame height (0 = follows the text)")
    ImGui.EndDisabled(ctx)
    S.dis = was
    ImGui.EndTable(ctx)
  end
  S.dis = false
end

---------------------------------------------------------------------------
-- Onglet Presets
---------------------------------------------------------------------------
local function tab_presets()
  ImGui.TextDisabled(ctx, "Click = apply the preset to the track")
  if ImGui.BeginListBox(ctx, "##plist", -1, 160) then
    for i, p in ipairs(presets) do
      if ImGui.Selectable(ctx, p.name, i == S.preset_idx) then apply_preset(i) end
    end
    ImGui.EndListBox(ctx)
  end
  local cur = presets[S.preset_idx]
  if ImGui.Button(ctx, "Update \"" .. (cur and cur.name or "-") .. "\"") and cur then
    cur.style = copy(S.style)
    S.ref = copy(S.style)
    S.msg = save_presets() and ("Preset \"" .. cur.name .. "\" updated.") or "Could not write the presets."
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Delete") and cur and #presets > 1 then
    table.remove(presets, S.preset_idx)
    S.preset_idx = math.max(1, math.min(S.preset_idx, #presets))
    save_presets()
    S.msg = "Preset \"" .. cur.name .. "\" deleted."
  end
  ImGui.Spacing(ctx)
  ImGui.SetNextItemWidth(ctx, ImGui.GetContentRegionAvail(ctx) - 140)
  local _
  _, S.new_name = ImGui.InputTextWithHint(ctx, "##newname", "New preset name", S.new_name)
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Save as", -1) then
    local name = trim(S.new_name)
    if name ~= "" then
      local found
      for i, p in ipairs(presets) do if p.name == name then found = i end end
      if found then
        presets[found].style = copy(S.style); S.preset_idx = found
      else
        presets[#presets + 1] = { name = name, style = copy(S.style) }; S.preset_idx = #presets
      end
      S.ref = copy(S.style)
      S.new_name = ""
      S.msg = save_presets() and ("Preset \"" .. name .. "\" saved.") or "Could not write the presets."
    end
  end
  ImGui.Spacing(ctx)
  ImGui.TextDisabled(ctx, PRESET_FILE)
end

---------------------------------------------------------------------------
-- Export : lecture des items, contrôles, écriture SRT / VTT / ASS
---------------------------------------------------------------------------
local UPC, LOC = {}, {}
for c = 0x61, 0x7A do UPC[c] = c - 32; LOC[c - 32] = c end
for c = 0xE0, 0xFE do if c ~= 0xF7 then UPC[c] = c - 32; LOC[c - 32] = c end end
UPC[0x153], LOC[0x152], UPC[0xFF], LOC[0x178] = 0x152, 0x153, 0x178, 0xFF

local function conv_case(s, mode)
  if not mode or mode == 0 then return s end
  local out, cap = {}, true
  local ok = pcall(function()
    for _, cp in utf8.codes(s) do
      local nc = cp
      if (mode == 1 or (mode == 3 and cap)) and UPC[cp] then nc = UPC[cp]
      elseif mode == 2 and LOC[cp] then nc = LOC[cp] end
      out[#out + 1] = utf8.char(nc)
      cap = (cp == 32 or cp == 10 or cp == 9 or cp == 45)
    end
  end)
  return ok and table.concat(out) or s
end

local function ulen(s) return utf8.len(s) or #s end

local function project_defaults()
  local _, fn = r.EnumProjects(-1, "")
  local dir = (fn or ""):match("^(.*)[/\\]") or r.GetProjectPath("")
  local name = (r.GetProjectName(0, "") or ""):gsub("%.[Rr][Pp][Pp]$", "")
  if name == "" then name = "subtitles" end
  -- export dans <dossier de la session>/Output (cree a l'export s'il n'existe pas ; 21/11)
  return dir .. (dir:find("\\") and "\\" or "/") .. "Output", name .. "_FR"
end

-- items non muets de la piste -> {s, e, lines}
local function collect_cues()
  local cues = {}
  local tr = S.tr
  if not tr then return cues, 0 end
  local ts, te = r.GetSet_LoopTimeRange(false, false, 0, 0, false)
  local use_sel = (E.range == 2) and te > ts
  local base = (use_sel and E.rel) and ts or 0
  local off = (E.offset_ms or 0) / 1000
  local mode = E.apply_case and S.style.fcase or 0
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
      local _, notes = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      local s = r.GetMediaItemInfo_Value(it, "D_POSITION")
      local e = s + r.GetMediaItemInfo_Value(it, "D_LENGTH")
      local keep = true
      if use_sel then
        if e <= ts or s >= te then keep = false else s, e = math.max(s, ts), math.min(e, te) end
      end
      if keep then
        local lines = {}
        for raw in ((notes or ""):gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("(.-)\n") do
          local l = trim(raw)
          if l ~= "" then lines[#lines + 1] = conv_case(l, mode) end
        end
        if #lines > 0 then
          cues[#cues + 1] = { s = math.max(0, s - base + off), e = math.max(0, e - base + off), lines = lines, src = s }
        end
      end
    end
  end
  table.sort(cues, function(a, b) return a.s < b.s end)
  -- toujours 1 ms entre deux sous-titres à l'export, même s'ils se touchent dans REAPER (28/10)
  for i = 2, #cues do
    if cues[i].s - cues[i - 1].e < 0.001 then cues[i - 1].e = math.max(cues[i - 1].s, cues[i].s - 0.001) end
  end
  return cues, use_sel and 1 or 0
end

local function tc(t, sep)
  local ms = math.floor(t * 1000 + 0.5)
  local h = ms // 3600000; ms = ms % 3600000
  local m = ms // 60000; ms = ms % 60000
  local s = ms // 1000; ms = ms % 1000
  return string.format("%02d:%02d:%02d%s%03d", h, m, s, sep, ms)
end

local function check_cues(cues)
  local lim = CHAR_LIMITS[E.limit].v
  local rep = { long = {}, overlaps = 0, short = 0 }
  for i, c in ipairs(cues) do
    if lim > 0 then
      for _, l in ipairs(c.lines) do
        local n = ulen(l)
        if n > lim then rep.long[#rep.long + 1] = { t = c.s, src = c.src, n = n, l = l } end
      end
    end
    if i > 1 and c.s < cues[i - 1].e - 0.001 then rep.overlaps = rep.overlaps + 1 end
    if c.e - c.s < 1.0 then rep.short = rep.short + 1 end
  end
  return rep
end

local function write_srt(cues)
  local out = {}
  for i, c in ipairs(cues) do
    out[#out + 1] = tostring(i)
    out[#out + 1] = tc(c.s, ",") .. " --> " .. tc(c.e, ",")
    for _, l in ipairs(c.lines) do out[#out + 1] = l end
    out[#out + 1] = ""
  end
  return table.concat(out, "\r\n")
end

local function write_vtt(cues)
  local out = { "WEBVTT", "" }
  for _, c in ipairs(cues) do
    out[#out + 1] = tc(c.s, ".") .. " --> " .. tc(c.e, ".")
    for _, l in ipairs(c.lines) do out[#out + 1] = l end
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

local function ass_col(rgb, a)
  rgb = math.floor(rgb) & 0xFFFFFF
  local aa = math.floor((1 - (a or 1)) * 255 + 0.5)
  return string.format("&H%02X%02X%02X%02X", aa, rgb & 255, (rgb >> 8) & 255, (rgb >> 16) & 255)
end

local function ass_time(t)
  local cs = math.floor(t * 100 + 0.5)
  local h = cs // 360000; cs = cs % 360000
  local m = cs // 6000; cs = cs % 6000
  local s = cs // 100; cs = cs % 100
  return string.format("%d:%02d:%02d.%02d", h, m, s, cs)
end

-- ASS : traduction approchée du style (pas de flou, ombre en diagonale, fond = BorderStyle 3)
local function write_ass(cues)
  local st = S.style
  local W, H = ASS_RES[E.res][1], ASS_RES[E.res][2]
  local face = FACE_BY_NAME[st.face] or FACES[1]
  local fs = math.floor(st.size * H + 0.5)
  local bold = face.flags:find("B", 1, true) and -1 or 0
  local italic = face.flags:find("I", 1, true) and -1 or 0
  local border, outline, shadow, ocol, bcol
  if st.bg_on then
    border, outline = 3, math.floor(st.bg_py * fs + 0.5)
    ocol = ass_col(st.bg_rgb, st.bg_a)
    shadow = 0
    bcol = ass_col(st.bg_rgb, st.bg_a)
  else
    border, outline = 1, math.floor(st.ol_w * fs * 10 + 0.5) / 10
    ocol = ass_col(st.ol_rgb, 1)
    shadow = st.sh_on and math.floor(math.max(math.abs(st.sh_dx), math.abs(st.sh_dy)) * fs * 10 + 0.5) / 10 or 0
    bcol = ass_col(st.sh_rgb, st.sh_on and st.sh_a or 0)
  end
  local align = ({ [0] = 1, [1] = 2, [2] = 3 })[st.align] or 2
  local marginv = math.floor((1 - st.ypos) * H + 0.5)
  local family = trim(st.font) .. face.suffix
  local out = {
    "[Script Info]", "; " .. SCRIPT_TITLE, "ScriptType: v4.00+",
    "PlayResX: " .. W, "PlayResY: " .. H, "WrapStyle: 2", "ScaledBorderAndShadow: yes", "",
    "[V4+ Styles]",
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, "
      .. "Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, "
      .. "MarginL, MarginR, MarginV, Encoding",
    string.format("Style: Default,%s,%d,%s,%s,%s,%s,%d,%d,0,0,100,100,%s,0,%d,%s,%s,%d,%d,%d,%d,1",
      family, fs, ass_col(st.txt_rgb, 1), ass_col(st.txt_rgb, 1), ocol, bcol, bold, italic,
      fmtn(math.floor(st.kern * fs * 10 + 0.5) / 10), border, fmtn(outline), fmtn(shadow), align,
      math.floor(W * 0.05), math.floor(W * 0.05), marginv),
    "", "[Events]",
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
  }
  for _, c in ipairs(cues) do
    local txt = table.concat(c.lines, "\\N"):gsub("[{}]", { ["{"] = "(", ["}"] = ")" })
    out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s", ass_time(c.s), ass_time(c.e), txt)
  end
  return table.concat(out, "\r\n") .. "\r\n"
end

local function do_export()
  local cues = collect_cues()
  if #cues == 0 then S.msg = "No subtitle to export on this track / range." return end
  local folder, name = trim(E.folder), trim(E.name)
  if folder == "" or name == "" then S.msg = "Enter a folder and a file name." return end
  if not (E.srt or E.vtt or E.ass) then S.msg = "Tick at least one format." return end
  r.RecursiveCreateDirectory(folder, 0)
  local jobs = {}
  if E.srt then jobs[#jobs + 1] = { "srt", write_srt } end
  if E.vtt then jobs[#jobs + 1] = { "vtt", write_vtt } end
  if E.ass then jobs[#jobs + 1] = { "ass", write_ass } end
  local done, failed = {}, {}
  for _, j in ipairs(jobs) do
    local path = folder .. "/" .. name .. "." .. j[1]
    local f = io.open(path, "wb")
    if f then
      f:write((E.bom and "\239\187\191" or "") .. j[2](cues))
      f:close()
      done[#done + 1] = name .. "." .. j[1]
    else
      failed[#failed + 1] = path
    end
  end
  E.last_files = done
  S.msg = (#done > 0 and (#cues .. " subtitles exported: " .. table.concat(done, ", ")) or "")
    .. (#failed > 0 and ("  Write failed: " .. table.concat(failed, ", ")) or "")
end

local function tab_export()
  if not E.folder then E.folder, E.name = project_defaults() end
  if not S.tr then
    ImGui.TextDisabled(ctx, "No subtitle track.")
    return
  end

  -- aperçu rafraîchi toutes les 0,5 s
  local now = r.time_precise()
  if not E.cache or now - E.cache_t > 0.5 then
    local cues = collect_cues()
    E.cache = { cues = cues, rep = check_cues(cues) }
    E.cache_t = now
  end
  local cues, rep = E.cache.cues, E.cache.rep

  if begin_rows("t_export") then
    row("Formats")
    local rv
    rv, E.srt = ImGui.Checkbox(ctx, "SRT", E.srt)
    ImGui.SameLine(ctx, 0, 14)
    rv, E.vtt = ImGui.Checkbox(ctx, "WebVTT", E.vtt)
    ImGui.SameLine(ctx, 0, 14)
    rv, E.ass = ImGui.Checkbox(ctx, "ASS (with style)", E.ass)
    ImGui.SetItemTooltip(ctx, "Style translated approximately: no shadow blur,\ndiagonal shadow, background = opaque box.")

    row("Range")
    ImGui.SetNextItemWidth(ctx, -1)
    local ranges = { "Whole project", "Time selection" }
    if ImGui.BeginCombo(ctx, "##range", ranges[E.range]) then
      for i, n in ipairs(ranges) do
        if ImGui.Selectable(ctx, n, i == E.range) then E.range = i; E.cache = nil end
      end
      ImGui.EndCombo(ctx)
    end
    if E.range == 2 then
      row("")
      rv, E.rel = ImGui.Checkbox(ctx, "Times relative to the selection start", E.rel)
      if rv then E.cache = nil end
    end

    row("Offset (ms)", "Added to all times (negative = earlier)")
    ImGui.SetNextItemWidth(ctx, NUM_W + 40)
    local v
    rv, v = ImGui.InputDouble(ctx, "##off", E.offset_ms, 0, 0, "%.0f")
    if rv then E.offset_ms = v; E.cache = nil end

    row("Case")
    rv, E.apply_case = ImGui.Checkbox(ctx, "Apply the style case (" .. CASES[S.style.fcase] .. ")", E.apply_case)
    if rv then E.cache = nil end

    row("Limit / line", "Check only: the text is not changed")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##lim", CHAR_LIMITS[E.limit].n) then
      for i, l in ipairs(CHAR_LIMITS) do
        if ImGui.Selectable(ctx, l.n, i == E.limit) then E.limit = i; E.cache = nil end
      end
      ImGui.EndCombo(ctx)
    end

    if E.ass then
      row("ASS resolution")
      ImGui.SetNextItemWidth(ctx, -1)
      local function rn(i) return ASS_RES[i][1] .. " × " .. ASS_RES[i][2] end
      if ImGui.BeginCombo(ctx, "##res", rn(E.res)) then
        for i = 1, #ASS_RES do
          if ImGui.Selectable(ctx, rn(i), i == E.res) then E.res = i end
        end
        ImGui.EndCombo(ctx)
      end
    end

    row("Folder")
    local has_browse = r.JS_Dialog_BrowseForFolder ~= nil
    ImGui.SetNextItemWidth(ctx, has_browse and -34 or -1)
    rv, E.folder = ImGui.InputText(ctx, "##folder", E.folder)
    if has_browse then
      ImGui.SameLine(ctx, 0, 4)
      if ImGui.Button(ctx, "...", 28) then
        local ok, p = r.JS_Dialog_BrowseForFolder("Subtitle export folder", E.folder)
        if ok == 1 and p and p ~= "" then E.folder = p end
      end
    end
    row("File name")
    ImGui.SetNextItemWidth(ctx, -1)
    rv, E.name = ImGui.InputText(ctx, "##fname", E.name)
    row("")
    rv, E.bom = ImGui.Checkbox(ctx, "UTF-8 with BOM", E.bom)
    ImGui.SetItemTooltip(ctx, "For some Windows software that misreads accents without a BOM")
    ImGui.EndTable(ctx)
  end

  -- contrôles
  ImGui.Separator(ctx)
  if #cues == 0 then
    ImGui.TextDisabled(ctx, "No subtitle in the chosen range.")
  else
    ImGui.Text(ctx, string.format("%d subtitles  ·  %s → %s", #cues, tc(cues[1].s, ","), tc(cues[#cues].e, ",")))
    local lim = CHAR_LIMITS[E.limit].v
    local function status(ok, txt)
      ImGui.TextColored(ctx, ok and 0x7FD27FFF or 0xE0B050FF, (ok and "OK  " or "!   ") .. txt)
    end
    if lim > 0 then status(#rep.long == 0, #rep.long .. " line(s) > " .. lim .. " characters") end
    status(rep.overlaps == 0, rep.overlaps .. " chevauchement(s)")
    status(rep.short == 0, rep.short .. " subtitle(s) shorter than 1 s")
    if #rep.long > 0 and ImGui.TreeNode(ctx, "Lines too long", ImGui.TreeNodeFlags_NoTreePushOnOpen) then
      for i = 1, math.min(#rep.long, 30) do
        local L = rep.long[i]
        if ImGui.Selectable(ctx, string.format("%s  (%d)  %s##lg%d", tc(L.t, ","), L.n, L.l, i), false) then
          r.SetEditCurPos(L.src, true, false)
        end
        ImGui.SetItemTooltip(ctx, "Click: move the edit cursor to this subtitle")
      end
      if #rep.long > 30 then ImGui.TextDisabled(ctx, "… " .. (#rep.long - 30) .. " more") end
    end
  end

  ImGui.Spacing(ctx)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0x8E2E2EFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0xB03A3AFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, 0xC84444FF)
  if ImGui.Button(ctx, "Export", 120) then do_export() end
  ImGui.PopStyleColor(ctx, 3)
  if r.CF_ShellExecute then
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Open folder") then r.CF_ShellExecute(trim(E.folder)) end
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Render video with burned-in subtitles...") then r.Main_OnCommand(40015, 0) end
  ImGui.SetItemTooltip(ctx, "Opens REAPER's render window: the style is burned in by the Video processor")
end

---------------------------------------------------------------------------
-- Fenêtre
---------------------------------------------------------------------------
local function frame()
  S.dirty, S.font_dirty = false, false

  -- piste cible
  if S.tr and not r.ValidatePtr2(0, S.tr, "MediaTrack*") then S.tr = nil; S.fx = -1 end
  if not S.tr then
    S.tr = autodetect_track()
    if S.tr then on_target_changed() end
  else
    S.fx = find_fx(S.tr)
  end

  -- suit la selection de REAPER (23/11) : items selectionnes sur une piste stylee -> ces items ;
  -- sinon piste stylee selectionnee -> toute la piste. Rien de selectionne : on garde la cible actuelle.
  if not ImGui.IsAnyItemActive(ctx) then
    local want_tr, want_scope
    local it = r.GetSelectedMediaItem(0, 0)
    if it then
      local t = r.GetMediaItem_Track(it)
      if t and find_fx(t) >= 0 then want_tr, want_scope = t, 2 end
    end
    if not want_tr then
      local t = r.GetSelectedTrack(0, 0)
      if t and find_fx(t) >= 0 then want_tr, want_scope = t, 1 end
    end
    if want_tr then
      if want_tr ~= S.tr then
        if S.scope == 2 then S.scope = 1; S.style = copy(S.track_style or S.style); S.scope_loaded = nil end
        S.tr = want_tr; on_target_changed()
      end
      if want_scope == 2 and S.scope ~= 2 then
        S.track_style = copy(S.style); S.scope = 2; S.scope_loaded = nil
      elseif want_scope == 1 and S.scope == 2 then
        S.scope = 1; S.style = copy(S.track_style or S.style); S.scope_loaded = nil
      end
    end
  end

  if S.tr and S.fx >= 0 then
    local en = r.TrackFX_GetEnabled(S.tr, S.fx)
    local rv, v = toggle("##fxon", en)
    if rv then r.TrackFX_SetEnabled(S.tr, S.fx, v) end
    ImGui.SetItemTooltip(ctx, "Show / hide the subtitles")
    ImGui.SameLine(ctx, 0, 10)
  end
  ImGui.AlignTextToFramePadding(ctx)
  if S.tr then
    local _, nm = r.GetTrackName(S.tr)
    if nm == "Sous-titres" then nm = "Subtitles" end         -- nom anglais (anciennes sessions)
    ImGui.PushFont(ctx, FONT_L); ImGui.Text(ctx, nm); ImGui.PopFont(ctx)
  else
    ImGui.TextDisabled(ctx, "No subtitle track")
  end
  ImGui.SameLine(ctx)
  local bw = (S.tr and S.fx < 0) and 210 or 130
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + ImGui.GetContentRegionAvail(ctx) - bw)
  if S.tr and S.fx < 0 then
    if ImGui.Button(ctx, "Install") then install() end
    ImGui.SameLine(ctx, 0, 6)
  end
  if ImGui.Button(ctx, "Selected track") then
    local t = r.GetSelectedTrack(0, 0)
    if t then S.tr = t; on_target_changed() end
  end
  -- 29/11  : nouvelle piste Titles avec un titre vide au curseur d'edition
  if ImGui.Button(ctx, "+ New Titles track (empty title at the edit cursor)", -1) then
    local d = (debug.getinfo(1, "S").source:match("@(.+)") or ""):match("(.+)[/\\]") or ""
    local okl, L = pcall(dofile, d .. "/autosync_subtitles_lib.lua")
    if okl and L.new_titles_track then
      local t, it, err = L.new_titles_track(0, d, r.GetCursorPosition(), 4)
      if t then S.tr = t; on_target_changed() end
      if err or not t then r.ShowMessageBox("New Titles track: " .. tostring(err or it), SCRIPT_TITLE, 0) end
    else
      r.ShowMessageBox("autosync_subtitles_lib.lua not found next to this script.", SCRIPT_TITLE, 0)
    end
  end

  -- portee des reglages : la piste, ou les items selectionnes de la piste (19/11)
  if S.tr and S.fx >= 0 then
    local targets = selected_items(S.tr)
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.PushFont(ctx, FONT_M); ImGui.TextColored(ctx, YELLOW, "Apply to"); ImGui.PopFont(ctx)
    ImGui.SameLine(ctx, 0, 10)
    if ImGui.RadioButton(ctx, "Whole track", (S.scope or 1) == 1) and S.scope == 2 then
      S.scope = 1; S.style = copy(S.track_style or S.style); S.scope_loaded = nil
    end
    ImGui.SameLine(ctx, 0, 14)
    if ImGui.RadioButton(ctx, string.format("Selected items (%d)", #targets), S.scope == 2) and S.scope ~= 2 then
      S.track_style = copy(S.style); S.scope = 2; S.scope_loaded = nil
    end
    ImGui.SameLine(ctx, 0, 10)
    ImGui.TextDisabled(ctx, "(follows the selection)")
    if S.scope == 2 then
      local sig = {}
      for _, it in ipairs(targets) do sig[#sig + 1] = tostring(it) end
      sig = table.concat(sig, ",")
      if S.scope_loaded ~= sig then                -- selection changee : on montre le style du premier
        S.scope_loaded = sig
        S.style = targets[1] and item_style(targets[1]) or copy(S.track_style or S.style)
      end
      if #targets == 0 then
        ImGui.TextColored(ctx, 0xE0B050FF, "Select subtitle items on this track (they turn orange once changed).")
      else
        local any = false
        for _, it in ipairs(targets) do if item_ov(it) then any = true; break end end
        if any then
          ImGui.SameLine(ctx, 0, 14)
          if ImGui.Button(ctx, "Back to track style") then
            for _, it in ipairs(targets) do
              r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", "", true)
              r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", 0)
            end
            S.items_sync = 0; S.items_undo = true
            S.style = copy(S.track_style); S.scope_loaded = sig
            S.msg = #targets .. " item(s) follow the track style again."
          end
        end
      end
    end
  end
  S.prev = copy(S.style)

  -- caracteres par ligne : en premier, visible quel que soit l'onglet
  ImGui.Spacing(ctx)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Characters per line")
  ImGui.SetItemTooltip(ctx, "Automatic line break in the video, between two words.\n"
    .. "A line longer than this goes to the next line.\nStarts from Shift+Ctrl+T or the preset (MoM 29, Reels 23, YouTube 36).")
  ImGui.SameLine(ctx, 0, 10)
  ImGui.SetNextItemWidth(ctx, 110)
  local rvw, w = ImGui.InputInt(ctx, "##wrap", math.floor(S.style.wrap or 36), 1, 5)
  if rvw then
    w = math.max(10, math.min(80, w))
    if w ~= S.style.wrap then S.style.wrap = w; S.dirty, S.font_dirty = true, true end
  end
  -- animation (29/11) : mot a mot / ecriture, sur le temps des mots du doublage
  ImGui.SameLine(ctx, 0, 18)
  ImGui.Text(ctx, "Animation")
  ImGui.SetItemTooltip(ctx, "Word by word: each word appears when it is spoken.\n"
    .. "Typewriter: the letters of each word are written while it is spoken.\n"
    .. "Timing from the dub transcription (AutoSync/subtitles/transcription.json); without it (Titles...),\n"
    .. "words are spread evenly. Shown in REAPER and in the MP4 rendered by REAPER only (not in .srt / DaVinci).")
  ImGui.SameLine(ctx, 0, 8)
  ImGui.SetNextItemWidth(ctx, 130)
  local an = math.floor(S.style.anim or 0)
  if ImGui.BeginCombo(ctx, "##anim", ANIM_NAMES[an + 1] or ANIM_NAMES[1]) then
    for i, nm in ipairs(ANIM_NAMES) do
      if ImGui.Selectable(ctx, nm, an == i - 1) and an ~= i - 1 then
        S.style.anim = i - 1
        if S.scope == 2 then                       -- reglage de piste, meme si des items sont selectionnes
          S.track_style = S.track_style or copy(S.style)
          S.track_style.anim = i - 1
          S.items_sync = r.time_precise() - 1      -- code de la piste reecrit a la fin de ce tour
        else
          S.dirty, S.font_dirty = true, true
        end
      end
    end
    ImGui.EndCombo(ctx)
  end

  ImGui.Spacing(ctx)
  S.tab = segmented({ "Style", "Presets", "Export" }, S.tab)
  ImGui.Spacing(ctx)

  if S.tab == 1 then tab_style() elseif S.tab == 2 then tab_presets() else tab_export() end

  ImGui.Separator(ctx)
  if S.msg ~= "" then ImGui.TextDisabled(ctx, S.msg) end

  -- application
  if S.tr and S.fx >= 0 then
    if S.scope == 2 then
      -- items selectionnes : reglages ecrits dans les items, code reecrit avec le style de la piste
      local targets = selected_items(S.tr)
      if #targets > 0 and write_items(targets, S.prev, S.style) then
        S.items_sync = S.items_sync or r.time_precise(); S.items_undo = true
      elseif #targets == 0 then
        S.style = copy(S.prev)                     -- rien a regler : on n'enregistre rien
      end
      if S.items_sync and r.time_precise() - S.items_sync >= 0.15 then
        S.items_sync = nil
        write_block(S.tr, S.track_style, "ours")
        S.fx = find_fx(S.tr)
        if S.fx >= 0 then
          set_params(S.tr, S.fx, style_to_params(S.track_style))
        end
        r.UpdateArrange()
      end
      if S.items_undo and not S.items_sync and not ImGui.IsAnyItemActive(ctx) then
        S.items_undo = nil
        r.Undo_OnStateChangeEx2(0, "Subtitles: style of the selected items", 4, -1)
      end
    else
      if S.font_dirty then rebuild_code() elseif S.dirty then push_params() end
      S.track_style = copy(S.style)
    end
  end
end

-- presets YouTube / MoM / Reels mis a jour une fois avec les styles AutoSync (21/11), avant de les lire
pcall(function()
  local d = (debug.getinfo(1, "S").source:match("@(.+)") or ""):match("(.+[/\\])") or ""
  local L = dofile(d .. "autosync_subtitles_lib.lua")
  L.update_saved_presets_once()
  L.ensure_title_presets()          -- presets Titles YouTube / MoM / Reels (21/11)
end)
load_presets()
S.style = merge(DEFAULT, presets[1].style)
S.ref = copy(S.style)

local function loop()
  local nc, nv = push_theme()
  ImGui.SetNextWindowSize(ctx, 480, 820, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, SCRIPT_TITLE, true)
  if visible then
    frame()
    ImGui.End(ctx)
  end
  ImGui.PopStyleVar(ctx, nv)
  ImGui.PopStyleColor(ctx, nc)
  if open then r.defer(loop) end
end

r.defer(loop)
