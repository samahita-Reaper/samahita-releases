-- @description Sous-titres : réglages de style (fenêtre type DaVinci Resolve)
-- @version 2.0
-- @about
--   Fenêtre ReaImGui qui pilote un "Video processor" posé sur la piste des sous-titres
--   (items vides dont les notes contiennent le texte, ex. import SRT).
--   - Réglages en direct dans la fenêtre vidéo de REAPER (et donc au rendu).
--   - Le style est stocké dans le projet (dans le FX de la piste).
--   - Presets partagés entre projets : <ResourcePath>/Data/subtitle_styles_v2.lua
--   Requiert ReaImGui 0.9+ (ReaPack > ReaTeam Extensions).

local r = reaper
local SCRIPT_TITLE = "Sous-titres - Style et position"
local FX_NAME = "Sous-titres (style)"
local MARK = "SUBSTYLE v2"
local PRESET_DIR = r.GetResourcePath() .. "/Data"
local PRESET_FILE = PRESET_DIR .. "/subtitle_styles_v2.lua"

-- reaper-mcp : chargé avec SUBSTYLE_AS_LIBRARY = true, le script ne montre pas de fenêtre et renvoie ses
-- fonctions de style (pose du Video processor avec un preset, depuis le pont).
local AS_LIB = SUBSTYLE_AS_LIBRARY
if not AS_LIB and not r.ImGui_GetBuiltinPath then
  r.MB("Ce script nécessite ReaImGui 0.9 ou plus récent.\nInstalle-le via ReaPack > ReaTeam Extensions.", SCRIPT_TITLE, 0)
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
--             layout = alignement + 4 * casse
---------------------------------------------------------------------------
local PARAMS = {
  { k = "size",    l = "Taille texte",       min = 0.005, max = 0.25 },
  { k = "ypos",    l = "Position Y",         min = 0,     max = 1 },
  { k = "xpos",    l = "Position X",         min = 0,     max = 1 },
  { k = "lsp",     l = "Interligne",         min = -0.5,  max = 1 },
  { k = "kern",    l = "Crenage",            min = -0.1,  max = 0.5 },
  { k = "layout",  l = "Alignement casse",   min = 0,     max = 15,       int = true },
  { k = "txt_rgb", l = "Texte RGB",          min = 0,     max = 0xFFFFFF, int = true },
  { k = "ol_w",    l = "Contour epaisseur",  min = 0,     max = 0.25 },
  { k = "ol_rgb",  l = "Contour RGB",        min = 0,     max = 0xFFFFFF, int = true },
  { k = "sh_dx",   l = "Ombre X",            min = -0.5,  max = 0.5 },
  { k = "sh_dy",   l = "Ombre Y",            min = -0.5,  max = 0.5 },
  { k = "sh_soft", l = "Ombre flou",         min = 0,     max = 0.5 },
  { k = "sh_rgb",  l = "Ombre RGB",          min = 0,     max = 0xFFFFFF, int = true },
  { k = "sh_a",    l = "Ombre opacite",      min = -2,    max = 1 },
  { k = "bg_mode", l = "Fond mode",          min = -2,    max = 2,        int = true },
  { k = "bg_rgb",  l = "Fond RGB",           min = 0,     max = 0xFFFFFF, int = true },
  { k = "bg_a",    l = "Fond opacite",       min = 0,     max = 1 },
  { k = "bg_px",   l = "Fond marge X",       min = 0,     max = 2 },
  { k = "bg_py",   l = "Fond marge Y",       min = 0,     max = 1 },
  { k = "bg_rad",  l = "Fond rayon",         min = 0,     max = 2 },
  { k = "bg_ow",   l = "Fond contour",       min = 0,     max = 0.5 },
  { k = "bg_orgb", l = "Fond contour RGB",   min = 0,     max = 0xFFFFFF, int = true },
  { k = "bg_w",    l = "Fond largeur",       min = -2,    max = 1 },
  { k = "bg_h",    l = "Fond hauteur",       min = 0,     max = 1 },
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

local CASES = { [0] = "Normal", [1] = "Majuscules", [2] = "Minuscules", [3] = "Initiales en majuscule" }
local BG_TYPES = { [1] = "Bandeau par ligne", [2] = "Bloc unique" }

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

-- Valeurs reprises de la capture Resolve (Open Sans Semibold 58, majuscules, centré)
local DEFAULT = {
  font = "Open Sans", face = "Semibold", txt_rgb = 0xFFFFFF,
  size = 58 / 1080, lsp = 0, kern = 0, fcase = 1, align = 1,
  ol_w = 0.04, ol_rgb = 0x000000,
  xpos = 0.5, ypos = 0.92,
  sh_on = false, sh_rgb = 0x000000, sh_dx = 0, sh_dy = 0, sh_soft = 0.15, sh_a = 0.75,
  bg_on = false, bg_mode = 2, bg_rgb = 0x000000, bg_orgb = 0x000000, bg_ow = 0, bg_rad = 0.1,
  bg_a = 0.5, bg_px = 0.3, bg_py = 0.1, bg_ovr = false, bg_w = 0.8, bg_h = 0.15,
}

local FACTORY = {
  { name = "YouTube 16:9", style = merge(DEFAULT, {}) },
  { name = "MoM",          style = merge(DEFAULT, { size = 0.0343915, ol_w = 0, bg_on = true, bg_mode = 1 }) },   -- 15/11 : reglage de l'auteur (10/11 : 0.034 ; avant 70/1080)
  { name = "Reels 9:16",   style = merge(DEFAULT, { size = 0.034, ypos = 0.74, ol_w = 0.06,
                                                    sh_on = true, sh_dx = 0.03, sh_dy = 0.03, sh_soft = 0.05, sh_a = 0.6 }) },
}

local KEYS_CHAR   = { "font", "face", "txt_rgb", "size", "lsp", "kern", "fcase", "align" }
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
  f:write("-- Presets de style de sous-titres (généré par '" .. SCRIPT_TITLE .. "')\n")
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
        presets[#presets + 1] = { name = p.name, style = merge(DEFAULT, p.style) }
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
ss_fallback_text();
ss_len = strlen(#ss_txt);

ss_len > 0 ? (
  LN = 10000;
  LW = 20000;
  align = (layout | 0) % 4;
  fcase = ((layout | 0) / 4) | 0;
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
  top = ypos * project_h - blockh;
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
      LN[k * 2 + 1] > 0 ? (
        strcpy_substr(#ss_ln, #ss_txt, LN[k * 2], LN[k * 2 + 1]);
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
      LN[k * 2 + 1] > 0 ? (
        strcpy_substr(#ss_ln, #ss_txt, LN[k * 2], LN[k * 2 + 1]);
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
    LN[k * 2 + 1] > 0 ? (
      strcpy_substr(#ss_ln, #ss_txt, LN[k * 2], LN[k * 2 + 1]);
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
    layout = (st.align or 1) + 4 * (st.fcase or 0),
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
  st.align, st.fcase = lay % 4, lay // 4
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

local function track_cues(tr)
  local cues = {}
  for i = 0, r.CountTrackMediaItems(tr) - 1 do
    local it = r.GetTrackMediaItem(tr, i)
    if r.GetMediaItemInfo_Value(it, "B_MUTE") < 0.5 then
      local _, notes = r.GetSetMediaItemInfo_String(it, "P_NOTES", "", false)
      notes = trim((notes or ""):gsub("\r", ""))
      if notes ~= "" then
        local p = r.GetMediaItemInfo_Value(it, "D_POSITION")
        cues[#cues + 1] = { s = p, e = p + r.GetMediaItemInfo_Value(it, "D_LENGTH"), text = notes }
      end
    end
  end
  table.sort(cues, function(a, b) return a.s < b.s end)
  return cues
end

local function cues_signature(cues)
  local t = {}
  for _, c in ipairs(cues) do t[#t + 1] = string.format("%.3f|%.3f|%s", c.s, c.e, c.text) end
  local h = 5381
  for ch in table.concat(t, "\n"):gmatch(".") do h = (h * 33 + ch:byte()) % 4294967296 end
  return string.format("%08x-%d", h, #cues)
end

local function fallback_code()
  local t = { "// cues: " .. cues_signature(FALLBACK.cues),
              "function ss_fallback_text() local(t) (",
              '  (strlen(#ss_txt) == 0 || strcmp(#ss_txt, "' .. eel_str(FALLBACK.track) .. '") == 0) ? (',
              '    #ss_txt = ""; t = project_time;' }
  for _, c in ipairs(FALLBACK.cues) do
    t[#t + 1] = string.format('    t >= %.3f && t < %.3f ? #ss_txt = "%s";', c.s, c.e, eel_str(c.text))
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
    "// " .. MARK .. " - genere par le script '" .. SCRIPT_TITLE .. "'",
    "// Ne pas editer a la main : utiliser la fenetre du script.",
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
  t[#t + 1] = ""
  for _, l in ipairs(fallback_code()) do t[#t + 1] = l end
  t[#t + 1] = ""
  for l in (EEL_BODY .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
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
    if ok and nm == FX_NAME then return i end
  end
  for i = 0, n - 1 do
    if r.TrackFX_GetNumParams(tr, i) >= #PARAMS then
      local _, a = r.TrackFX_GetParamName(tr, i, 0)
      local _, b = r.TrackFX_GetParamName(tr, i, 1)
      if a == PARAMS[1].l and b == PARAMS[2].l then return i end
    end
  end
  return -1
end

local function autodetect_track()
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    local _, nm = r.GetTrackName(tr)
    local l = nm:lower()
    if l:find("sous%-titre") or l:find("subtitle") or l:find("srt") or find_fx(tr) >= 0 then return tr end
  end
  return r.GetSelectedTrack(0, 0)
end

local function push_params()
  if not S.tr or S.fx < 0 then return end
  for i, v in ipairs(style_to_params(S.style)) do r.TrackFX_SetParam(S.tr, S.fx, i - 1, v) end
end

local function rebuild_code()
  r.Undo_BeginBlock()
  local ok = write_block(S.tr, S.style, "ours")
  r.Undo_EndBlock("Sous-titres : police", -1)
  S.fx = find_fx(S.tr)
  if ok then push_params() else S.msg = "Impossible de mettre à jour la police." end
end

local function on_target_changed()
  S.fx = find_fx(S.tr)
  if S.fx < 0 then return end
  local _, chunk = r.GetTrackStateChunk(S.tr, "", false)
  if not chunk:find(MARK, 1, true) then
    -- ancienne version du code : on réécrit avec le style courant
    rebuild_code()
    S.msg = "Style mis à jour vers la nouvelle version."
    return
  end
  local v = {}
  for i = 1, #PARAMS do v[i] = r.TrackFX_GetParam(S.tr, S.fx, i - 1) end
  local st = params_to_style(v, copy(DEFAULT))
  st.font = trim(chunk:match("|// family: ([^\r\n]*)") or st.font)
  local face = trim(chunk:match("|// face: ([^\r\n]*)") or "")
  if FACE_BY_NAME[face] then st.face = face end
  S.style = st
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
  r.Undo_EndBlock("Sous-titres : installer le style", -1)
  if ok then
    push_params()
    S.msg = "Style installé sur la piste."
  else
    S.fx = -1
    S.msg = "Échec de l'installation du Video processor (voir console)."
    r.ShowConsoleMsg("[Sous-titres] Impossible d'écrire le code du Video processor dans la piste.\n")
  end
end

-- Export
local CHAR_LIMITS = {
  { n = "Aucune", v = 0 }, { n = "Paysage 16:9 (36)", v = 36 },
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
  S.msg = "Preset « " .. p.name .. " » appliqué."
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
    if not st then return false, "preset inconnu : " .. tostring(preset_name) end
    S.tr, S.style = tr, merge(DEFAULT, st)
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
           preset_names = function() local t = {} for _, p in ipairs(presets) do t[#t + 1] = p.name end return t end }
end

---------------------------------------------------------------------------
-- Thème et widgets (style DaVinci Resolve)
---------------------------------------------------------------------------
local ctx = ImGui.CreateContext(SCRIPT_TITLE)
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
  if hov then ImGui.SetItemTooltip(ctx, "Revenir à la valeur du preset") end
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

---------------------------------------------------------------------------
-- Onglet Style
---------------------------------------------------------------------------
local function tab_style()
  local st = S.style

  -- titre + preset + réinitialiser tout
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.Text(ctx, "Style et position")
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
  if tree_section("Caractère", true) and begin_rows("t_char") then
    row("Police")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##font", st.font) then
      ImGui.SetNextItemWidth(ctx, 220)
      local rv
      rv, S.font_buf = ImGui.InputTextWithHint(ctx, "##fontbuf", "Autre police (Entrée)", S.font_buf,
        ImGui.InputTextFlags_EnterReturnsTrue)
      if rv and trim(S.font_buf) ~= "" then
        set("font", trim(S.font_buf)); S.font_buf = ""; ImGui.CloseCurrentPopup(ctx)
      end
      ImGui.Separator(ctx)
      for _, f in ipairs(FONTS) do
        if ImGui.Selectable(ctx, f, f == st.font) then set("font", f) end
      end
      ImGui.EndCombo(ctx)
    end
    reset_col("font")

    row("Graisse", "Light/Medium/Semibold/Black : ajoute le suffixe au nom de la police.\nBold/Italic : gras/italique synthétisés.")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##face", st.face) then
      for _, f in ipairs(FACES) do
        if ImGui.Selectable(ctx, f.n, f.n == st.face) then set("face", f.n) end
      end
      ImGui.EndCombo(ctx)
    end
    reset_col("face")

    row_color("Couleur", "txt_rgb")
    row_slider("Taille", "size", 10, 200, 1080, "%.0f", "Pixels pour une image de 1080 px de haut")
    row_slider("Interligne", "lsp", -50, 100, 100, "%.0f", "Espace ajouté entre les lignes, en % de la taille")
    row_slider("Crénage", "kern", -10, 50, 100, "%.1f", "Espace ajouté entre les caractères, en % de la taille")
    row_combo("Casse", "fcase", CASES, 0, 3)

    row("Alignement")
    for m = 0, 2 do
      if m > 0 then ImGui.SameLine(ctx, 0, 4) end
      if align_icon("##al" .. m, m, st.align == m) then set("align", m) end
    end
    reset_col("align")
    ImGui.EndTable(ctx)
  end

  -- Contour
  if tree_section("Contour", false) and begin_rows("t_stroke") then
    row_color("Couleur", "ol_rgb")
    row_slider("Épaisseur", "ol_w", 0, 25, 100, "%.1f", "En % de la taille du texte (0 = aucun)")
    ImGui.EndTable(ctx)
  end

  -- Transformation
  if tree_section("Transformation", false) and begin_rows("t_trans") then
    row_slider("Position X", "xpos", 0, 100, 100, "%.1f", "Centre du bloc, en % de la largeur")
    row_slider("Position Y", "ypos", 0, 100, 100, "%.1f", "Bas du bloc, en % de la hauteur")
    ImGui.EndTable(ctx)
  end

  -- Ombre portée
  local on = toggle_section("Ombre portée", "sh_on", KEYS_SHADOW)
  S.dis = not on
  ImGui.BeginDisabled(ctx, not on)
  if begin_rows("t_shadow") then
    row_color("Couleur", "sh_rgb")
    row("Décalage", "En % de la taille du texte")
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
    row_slider("Flou", "sh_soft", 0, 50, 100, "%.0f", "En % de la taille du texte")
    row_slider("Opacité", "sh_a", 0, 100, 100, "%.0f")
    ImGui.EndTable(ctx)
  end
  ImGui.EndDisabled(ctx)
  S.dis = false

  -- Fond
  on = toggle_section("Fond", "bg_on", KEYS_BG)
  S.dis = not on
  ImGui.BeginDisabled(ctx, not on)
  if begin_rows("t_bg") then
    row_combo("Type", "bg_mode", BG_TYPES, 1, 2)
    row_color("Couleur", "bg_rgb")
    row_color("Couleur contour", "bg_orgb")
    row_slider("Épaisseur contour", "bg_ow", 0, 25, 100, "%.1f", "En % de la taille du texte")
    row_slider("Rayon des coins", "bg_rad", 0, 100, 100, "%.0f", "En % de la taille du texte")
    row_slider("Opacité", "bg_a", 0, 100, 100, "%.0f")
    row_slider("Marge horizontale", "bg_px", 0, 200, 100, "%.0f", "En % de la taille du texte")
    row_slider("Marge verticale", "bg_py", 0, 100, 100, "%.0f", "En % de la taille du texte")

    row("")
    local rv, v = ImGui.Checkbox(ctx, "Taille forcée", st.bg_ovr)
    if rv then set("bg_ovr", v); if v then set("bg_mode", 2) end end
    ImGui.SetItemTooltip(ctx, "Fond de taille fixe (type Bloc unique), centré sur le texte")
    reset_col("bg_ovr")
    local was = S.dis
    S.dis = was or not st.bg_ovr
    ImGui.BeginDisabled(ctx, not st.bg_ovr)
    row_slider("Largeur", "bg_w", 0, 100, 100, "%.0f", "En % de la largeur de l'image")
    row_slider("Hauteur", "bg_h", 0, 100, 100, "%.0f", "En % de la hauteur de l'image (0 = suit le texte)")
    ImGui.EndDisabled(ctx)
    S.dis = was
    ImGui.EndTable(ctx)
  end
  ImGui.EndDisabled(ctx)
  S.dis = false
end

---------------------------------------------------------------------------
-- Onglet Presets
---------------------------------------------------------------------------
local function tab_presets()
  ImGui.TextDisabled(ctx, "Clic = appliquer le preset à la piste")
  if ImGui.BeginListBox(ctx, "##plist", -1, 160) then
    for i, p in ipairs(presets) do
      if ImGui.Selectable(ctx, p.name, i == S.preset_idx) then apply_preset(i) end
    end
    ImGui.EndListBox(ctx)
  end
  local cur = presets[S.preset_idx]
  if ImGui.Button(ctx, "Mettre à jour « " .. (cur and cur.name or "-") .. " »") and cur then
    cur.style = copy(S.style)
    S.ref = copy(S.style)
    S.msg = save_presets() and ("Preset « " .. cur.name .. " » mis à jour.") or "Erreur d'écriture des presets."
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Supprimer") and cur and #presets > 1 then
    table.remove(presets, S.preset_idx)
    S.preset_idx = math.max(1, math.min(S.preset_idx, #presets))
    save_presets()
    S.msg = "Preset « " .. cur.name .. " » supprimé."
  end
  ImGui.Spacing(ctx)
  ImGui.SetNextItemWidth(ctx, ImGui.GetContentRegionAvail(ctx) - 140)
  local _
  _, S.new_name = ImGui.InputTextWithHint(ctx, "##newname", "Nom du nouveau preset", S.new_name)
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Enregistrer sous", -1) then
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
      S.msg = save_presets() and ("Preset « " .. name .. " » enregistré.") or "Erreur d'écriture des presets."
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
  if name == "" then name = "sous-titres" end
  return dir, name .. "_FR"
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
  if #cues == 0 then S.msg = "Aucun sous-titre à exporter sur cette piste / plage." return end
  local folder, name = trim(E.folder), trim(E.name)
  if folder == "" or name == "" then S.msg = "Indique un dossier et un nom de fichier." return end
  if not (E.srt or E.vtt or E.ass) then S.msg = "Coche au moins un format." return end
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
  S.msg = (#done > 0 and (#cues .. " sous-titres exportés : " .. table.concat(done, ", ")) or "")
    .. (#failed > 0 and ("  Échec d'écriture : " .. table.concat(failed, ", ")) or "")
end

local function tab_export()
  if not E.folder then E.folder, E.name = project_defaults() end
  if not S.tr then
    ImGui.TextDisabled(ctx, "Aucune piste de sous-titres.")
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
    rv, E.ass = ImGui.Checkbox(ctx, "ASS (avec style)", E.ass)
    ImGui.SetItemTooltip(ctx, "Style traduit approximativement : pas de flou d'ombre,\nombre en diagonale, fond = boîte opaque.")

    row("Plage")
    ImGui.SetNextItemWidth(ctx, -1)
    local ranges = { "Tout le projet", "Sélection temporelle" }
    if ImGui.BeginCombo(ctx, "##range", ranges[E.range]) then
      for i, n in ipairs(ranges) do
        if ImGui.Selectable(ctx, n, i == E.range) then E.range = i; E.cache = nil end
      end
      ImGui.EndCombo(ctx)
    end
    if E.range == 2 then
      row("")
      rv, E.rel = ImGui.Checkbox(ctx, "Temps relatifs au début de la sélection", E.rel)
      if rv then E.cache = nil end
    end

    row("Décalage (ms)", "Ajouté à tous les temps (négatif = plus tôt)")
    ImGui.SetNextItemWidth(ctx, NUM_W + 40)
    local v
    rv, v = ImGui.InputDouble(ctx, "##off", E.offset_ms, 0, 0, "%.0f")
    if rv then E.offset_ms = v; E.cache = nil end

    row("Casse")
    rv, E.apply_case = ImGui.Checkbox(ctx, "Appliquer la casse du style (" .. CASES[S.style.fcase] .. ")", E.apply_case)
    if rv then E.cache = nil end

    row("Limite / ligne", "Contrôle seulement : le texte n'est pas modifié")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##lim", CHAR_LIMITS[E.limit].n) then
      for i, l in ipairs(CHAR_LIMITS) do
        if ImGui.Selectable(ctx, l.n, i == E.limit) then E.limit = i; E.cache = nil end
      end
      ImGui.EndCombo(ctx)
    end

    if E.ass then
      row("Résolution ASS")
      ImGui.SetNextItemWidth(ctx, -1)
      local function rn(i) return ASS_RES[i][1] .. " × " .. ASS_RES[i][2] end
      if ImGui.BeginCombo(ctx, "##res", rn(E.res)) then
        for i = 1, #ASS_RES do
          if ImGui.Selectable(ctx, rn(i), i == E.res) then E.res = i end
        end
        ImGui.EndCombo(ctx)
      end
    end

    row("Dossier")
    local has_browse = r.JS_Dialog_BrowseForFolder ~= nil
    ImGui.SetNextItemWidth(ctx, has_browse and -34 or -1)
    rv, E.folder = ImGui.InputText(ctx, "##folder", E.folder)
    if has_browse then
      ImGui.SameLine(ctx, 0, 4)
      if ImGui.Button(ctx, "...", 28) then
        local ok, p = r.JS_Dialog_BrowseForFolder("Dossier d'export des sous-titres", E.folder)
        if ok == 1 and p and p ~= "" then E.folder = p end
      end
    end
    row("Nom du fichier")
    ImGui.SetNextItemWidth(ctx, -1)
    rv, E.name = ImGui.InputText(ctx, "##fname", E.name)
    row("")
    rv, E.bom = ImGui.Checkbox(ctx, "UTF-8 avec BOM", E.bom)
    ImGui.SetItemTooltip(ctx, "Pour certains logiciels Windows qui lisent mal les accents sans BOM")
    ImGui.EndTable(ctx)
  end

  -- contrôles
  ImGui.Separator(ctx)
  if #cues == 0 then
    ImGui.TextDisabled(ctx, "Aucun sous-titre dans la plage choisie.")
  else
    ImGui.Text(ctx, string.format("%d sous-titres  ·  %s → %s", #cues, tc(cues[1].s, ","), tc(cues[#cues].e, ",")))
    local lim = CHAR_LIMITS[E.limit].v
    local function status(ok, txt)
      ImGui.TextColored(ctx, ok and 0x7FD27FFF or 0xE0B050FF, (ok and "OK  " or "!   ") .. txt)
    end
    if lim > 0 then status(#rep.long == 0, #rep.long .. " ligne(s) > " .. lim .. " caractères") end
    status(rep.overlaps == 0, rep.overlaps .. " chevauchement(s)")
    status(rep.short == 0, rep.short .. " sous-titre(s) de moins d'1 s")
    if #rep.long > 0 and ImGui.TreeNode(ctx, "Lignes trop longues", ImGui.TreeNodeFlags_NoTreePushOnOpen) then
      for i = 1, math.min(#rep.long, 30) do
        local L = rep.long[i]
        if ImGui.Selectable(ctx, string.format("%s  (%d)  %s##lg%d", tc(L.t, ","), L.n, L.l, i), false) then
          r.SetEditCurPos(L.src, true, false)
        end
        ImGui.SetItemTooltip(ctx, "Clic : placer le curseur d'édition sur ce sous-titre")
      end
      if #rep.long > 30 then ImGui.TextDisabled(ctx, "… " .. (#rep.long - 30) .. " de plus") end
    end
  end

  ImGui.Spacing(ctx)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0x8E2E2EFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0xB03A3AFF)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, 0xC84444FF)
  if ImGui.Button(ctx, "Exporter", 120) then do_export() end
  ImGui.PopStyleColor(ctx, 3)
  if r.CF_ShellExecute then
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Ouvrir le dossier") then r.CF_ShellExecute(trim(E.folder)) end
  end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Rendu vidéo incrusté...") then r.Main_OnCommand(40015, 0) end
  ImGui.SetItemTooltip(ctx, "Ouvre la fenêtre de rendu de REAPER : le style est incrusté par le Video processor")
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

  if S.tr and S.fx >= 0 then
    local en = r.TrackFX_GetEnabled(S.tr, S.fx)
    local rv, v = toggle("##fxon", en)
    if rv then r.TrackFX_SetEnabled(S.tr, S.fx, v) end
    ImGui.SetItemTooltip(ctx, "Afficher / masquer les sous-titres")
    ImGui.SameLine(ctx, 0, 10)
  end
  ImGui.AlignTextToFramePadding(ctx)
  if S.tr then
    local _, nm = r.GetTrackName(S.tr)
    ImGui.Text(ctx, nm)
  else
    ImGui.TextDisabled(ctx, "Aucune piste de sous-titres")
  end
  ImGui.SameLine(ctx)
  local bw = (S.tr and S.fx < 0) and 210 or 130
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + ImGui.GetContentRegionAvail(ctx) - bw)
  if S.tr and S.fx < 0 then
    if ImGui.Button(ctx, "Installer") then install() end
    ImGui.SameLine(ctx, 0, 6)
  end
  if ImGui.Button(ctx, "Piste sélectionnée") then
    local t = r.GetSelectedTrack(0, 0)
    if t then S.tr = t; on_target_changed() end
  end

  ImGui.Spacing(ctx)
  S.tab = segmented({ "Style", "Presets", "Export" }, S.tab)
  ImGui.Spacing(ctx)

  if S.tab == 1 then tab_style() elseif S.tab == 2 then tab_presets() else tab_export() end

  ImGui.Separator(ctx)
  if S.msg ~= "" then ImGui.TextDisabled(ctx, S.msg) end

  -- application
  if S.tr and S.fx >= 0 then
    if S.font_dirty then rebuild_code() elseif S.dirty then push_params() end
  end
end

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
