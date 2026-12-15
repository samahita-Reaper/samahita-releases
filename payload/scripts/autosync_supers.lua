-- @description Samahita — Titles detection: supers (on-screen titles) of the English video -> "Titles" track
-- @about
--   22/11/2026. Le moteur AutoSync (--mode supers, supers_detect.py + autosync_supers.py) lit la video
--   anglaise par OCR (local), ecarte les sous-titres (bande de hauteur la plus peuplee, qui change sans cesse),
--   les erreurs de lecture, regroupe les morceaux d'un meme super, et le traduit avec le LLM des Settings.
--   Ce script : trouve la video anglaise ("OCD-..." sur la piste Video, sinon dans le dossier), lance le moteur,
--   puis pose chaque super sur la piste "Titles" (creee au besoin, preset de titres du format) avec son timing,
--   et sa position / taille / couleur d'origine en reglage par item (comme "Selected items" de la fenetre de
--   style ; items en orange). Une relance remplace les supers deja poses par ce script. Un Cmd+Z annule tout.
--   Chaine Shift+Ctrl+G (case "Titles detection") : demande "id|langue|format" dans AutoSync_chain/supers_request.

local r = reaper
local TITLE = "Samahita — Titles detection"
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
local SEP = PLAT.SEP
local function script_dir()
  local src = debug.getinfo(1, "S").source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end
local function file_exists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end
local function read_file(p) local f = io.open(p, "rb"); if not f then return nil end local c = f:read("*a"); f:close(); return c end
local DATA = r.GetResourcePath() .. SEP .. "AutoSync"
local OV_COLOR = r.ColorToNative(255, 150, 0) | 0x1000000

-- ── mode chaine ─────────────────────────────────────────────
local CHR = nil
do
  local v = r.GetExtState("AutoSync_chain", "supers_request")
  if v ~= "" then
    r.DeleteExtState("AutoSync_chain", "supers_request", false)
    local id, lang, fmt, max_s = v:match("^([^|]*)|?([^|]*)|?([^|]*)|?([^|]*)")
    CHR = { id = id, lang = lang, fmt = fmt, max_s = tonumber(max_s) }
  end
end
local function done_msg(status, text)
  if CHR then
    local t = tostring(text or ""):gsub("|", "/"):gsub("\r", ""):gsub("\n+", "\t")
    r.SetExtState("AutoSync_chain", "supers_report", CHR.id .. "|" .. status .. "|" .. t, false)
    CHR = nil
  else
    r.ShowMessageBox(text, TITLE, 0)
  end
end

-- ── cles et LLM (memes sources que la synchro et R8) ────────
local function keychain_get(account) return PLAT.secret_get(account) end   -- Trousseau / DPAPI
local function llm_env()
  local c = read_file(DATA .. SEP .. "autosync_config.json") or ""
  local function jv(k) local x = c:match('"' .. k .. '"%s*:%s*"([^"]*)"'); return x and x:gsub("[\r\n]", "") or nil end
  local base = jv("llm_base_url") or ""
  local env = { SYNC_LLM_BASE_URL = base, SYNC_LLM_MODEL = jv("llm_model") or "",
                SYNC_LLM_REASONING = (jv("llm_reasoning") ~= "" and jv("llm_reasoning")) or "none",
                SYNC_LLM_API_KEY = keychain_get("llm_api_key") }
  local g = keychain_get("gemini_api_key")
  if g == "" and base == "" then g = env.SYNC_LLM_API_KEY end
  env.SYNC_GEMINI_KEY = g
  return env
end
local function find_engine() return PLAT.find_engine() end

-- ── video anglaise : piste Video (ni "All video" ni "Plan"), sinon "OCD..." dans le dossier, place comme la video de montage ──
local VIDEO_EXT = { mp4 = true, mov = true, m4v = true, mkv = true }
local function basename(p) return (p or ""):match("([^/\\]+)$") or "" end
local function silent(name) name = name:lower():gsub("[%s_%-%.]+", " "); return name:find("%f[%a]all ?videos?%f[%A]") or name:find("%f[%a]plan") or name:find("%f[%a]all ?titles?%f[%A]") end   -- 28/11   -- 27/11
local function english_video(pdir)
  -- apres les sous-titres, la piste Video porte la video de montage, placee comme l'etait la video anglaise
  -- (meme position, meme decalage) : ce placement sert pour la video anglaise trouvee dans le dossier
  local tpos, toffs = 0, 0
  for i = 0, r.CountTracks(0) - 1 do
    local t = r.GetTrack(0, i)
    local _, n = r.GetTrackName(t)
    if n:lower() == "video" then
      for k = 0, r.CountTrackMediaItems(t) - 1 do
        local it = r.GetTrackMediaItem(t, k)
        local tk = r.GetActiveTake(it)
        local src = tk and r.GetMediaItemTake_Source(tk)
        local f = src and r.GetMediaSourceFileName(src, "") or ""
        if f ~= "" and VIDEO_EXT[(f:match("%.(%w+)$") or ""):lower()] then
          if not silent(basename(f)) then
            return f, r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS")
          elseif k == 0 then
            tpos, toffs = r.GetMediaItemInfo_Value(it, "D_POSITION"), r.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS")
          end
        end
      end
    end
  end
  local i = 0
  while true do
    local f = r.EnumerateFiles(pdir, i); if not f then break end
    if VIDEO_EXT[(f:match("%.(%w+)$") or ""):lower()] and (f:lower():find("ocd") or f:lower():find("%f[%a]vp%f[%A]")) and not silent(f) then
      return pdir .. SEP .. f, tpos, toffs
    end
    i = i + 1
  end
end

local function main()
  local _, projfn = r.EnumProjects(-1, "")
  local pdir = (projfn or ""):match("(.+)[/\\]")
  if not pdir then return done_msg("error", "Save the project first.") end
  local okl, lib = pcall(dofile, script_dir() .. SEP .. "autosync_subtitles_lib.lua")
  if not okl then return done_msg("error", "autosync_subtitles_lib.lua missing: " .. tostring(lib)) end
  local engine = find_engine()
  if not engine then return done_msg("error", "Samahita engine not found in " .. DATA) end
  local video, vpos, voffs = english_video(pdir)
  if not video then return done_msg("ok", "Titles detection: no English video (OCD... / VP...) found, nothing done") end
  local adir = pdir .. SEP .. "AutoSync"
  local tw = lib.read_json(adir .. SEP .. "transcript_words.json") or {}
  local lang = (CHR and CHR.lang ~= "" and CHR.lang) or tw.language or "fr"
  local fmt = CHR and CHR.fmt ~= "" and CHR.fmt or nil
  local env = llm_env()
  local max_s = (CHR and CHR.max_s) or 120         -- plage lue depuis le debut (0 = toute la video ; 2 min par defaut)
  local wdir = adir .. SEP .. "supers"
  r.RecursiveCreateDirectory(wdir, 0)
  local fout, flog, fdone = wdir .. SEP .. "supers.json", wdir .. SEP .. "supers_log.txt", wdir .. SEP .. "supers_done.txt"
  os.remove(fout); os.remove(fdone)
  PLAT.run_engine_bg(string.format('"%s" --mode supers --sup-video "%s" --sup-out "%s" --sup-lang %s --sup-max-s %d',
    engine, video, fout, lang, max_s), env, flog, fdone)

  local proj = r.EnumProjects(-1, "")
  local t0 = os.time()
  if not CHR then gfx.init(TITLE, 460, 120, 0, 200, 200) end
  local function draw(l1, l2)
    if CHR then return end
    gfx.set(0.12, 0.12, 0.14, 1); gfx.rect(0, 0, gfx.w, gfx.h, true)
    gfx.setfont(1, "Arial", 18); gfx.set(0.9, 0.9, 0.92, 1)
    gfx.x, gfx.y = 20, 24; gfx.drawstr(l1); gfx.x, gfx.y = 20, 56; gfx.drawstr(l2 or "")
    gfx.update()
  end
  local function finish()
    if not CHR then gfx.quit() end
    local out = lib.read_json(fout)
    if not out or not out.ok then
      return done_msg("error", "Titles detection failed (see AutoSync/supers/supers_log.txt): " .. (read_file(flog) or ""):sub(-300))
    end
    if r.EnumProjects(-1, "") ~= proj then return done_msg("error", "Another project tab became active: titles not placed.") end
    local supers = out.supers or {}
    local nd = #(out.dropped or {})
    if #supers == 0 then
      return done_msg("ok", string.format("Titles detection: no super found in %s (%d text(s) set aside: subtitles, OCR errors)", basename(video), nd))
    end
    r.Undo_BeginBlock(); r.PreventUIRefresh(1)
    local sdir = script_dir()
    local tr = lib.titles_track(0, sdir, true, lib.titles_preset_for(0, fmt))
    -- relance : les supers poses avant par ce script sont remplaces
    for i = r.CountTrackMediaItems(tr) - 1, 0, -1 do
      local it = r.GetTrackMediaItem(tr, i)
      local _, mark = r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_super", "", false)
      if mark == "1" then r.DeleteTrackMediaItem(tr, it) end
    end
    for _, s in ipairs(supers) do
      local b = s.box_norm
      local pos = vpos + (s.start_s - voffs)
      local len = s.end_s - s.start_s
      if pos + len > 0 and len > 0.05 then
        if pos < 0 then len = len + pos; pos = 0 end
        local it = r.AddMediaItemToTrack(tr)
        r.SetMediaItemInfo_Value(it, "D_POSITION", pos)
        r.SetMediaItemInfo_Value(it, "D_LENGTH", len)
        r.SetMediaItemInfo_Value(it, "D_FADEINLEN", math.min(s.fade_in_s or 0, len / 3))
        r.SetMediaItemInfo_Value(it, "D_FADEOUTLEN", math.min(s.fade_out_s or 0, len / 3))
        r.GetSetMediaItemInfo_String(it, "P_NOTES", s.text, true)
        r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_super", "1", true)
        r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_super_en", (s.text_en or ""):gsub("\n", " / "), true)
        -- position / taille / couleur d'origine : centre du bloc (x), haut du bloc (ligne du haut fixe),
        -- taille d'apres la hauteur de ligne, casse et retours a la ligne du texte gardes
        local rgb = tonumber((s.color or "#FFFFFF"):gsub("#", ""), 16) or 0xFFFFFF
        local ov = string.format("size=%.5f;ypos=%.4f;xpos=%.4f;layout=%d;txt_rgb=%d;wrap=99",
          math.max(0.012, (s.line_height_norm or 0.04) / 1.15), b.y, b.x + b.w / 2, 1 + 16 * 2, rgb)
        r.GetSetMediaItemInfo_String(it, "P_EXT:AutoSync_ov", ov, true)
        r.SetMediaItemInfo_Value(it, "I_CUSTOMCOLOR", OV_COLOR)
      end
    end
    local style = lib.load_style(sdir)
    if style then pcall(style.sync_cues, tr) end
    r.PreventUIRefresh(-1); r.UpdateArrange()
    r.Undo_EndBlock("Samahita: titles detection (supers)", -1)
    local list = {}
    for _, s in ipairs(supers) do list[#list + 1] = string.format("%.1f s \"%s\"", vpos + s.start_s - voffs, (s.text:gsub("\n", " "))) end
    done_msg("ok", string.format("Titles detection: %d super(s) placed on the Titles track%s (%s) ; %d text(s) set aside (subtitles, OCR errors)",
      #supers, out.error and (" in English, " .. out.error) or "", table.concat(list, ", "), nd))
  end
  local function loop()
    if CHR and r.GetExtState("AutoSync_chain", "cancel") == "1" then   -- 15/12 : Stop de la chaine
      return done_msg("error", "Titles detection: stopped by the user")
    end
    if file_exists(fdone) then return finish() end
    if os.time() - t0 > 1800 then if not CHR then gfx.quit() end; return done_msg("error", "Titles detection: no answer after 30 min (see AutoSync/supers/supers_log.txt)") end
    local dots = string.rep(".", math.floor(os.clock() * 2) % 4)
    draw("Titles detection: reading the English video" .. dots, string.format("%d s — REAPER stays usable", os.time() - t0))
    r.defer(loop)
  end
  r.defer(loop)
end

local ok, err = pcall(main)
if not ok then done_msg("error", "Titles detection: " .. tostring(err)) end
