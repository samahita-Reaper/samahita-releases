-- @description Samahita — Settings (API Key / Server) + keys in Keychain
-- @version 2.0
-- @about
--   Configure the semantic (AI) backend. Two modes:
--     1) Direct API — your own provider key. Gemini (native) or OpenAI / ChatGPT.
--     2) My Server  — an OpenAI-compatible proxy (e.g. LiteLLM): a Server URL + a Token.
--        Use this for Claude and anything else: the proxy holds the real provider keys.
--   Secrets are stored in the macOS Keychain (never plaintext on disk).
--   Non-secret config -> autosync_config.json in the user data dir (read by the pipeline).
--   The frozen Python engine is unchanged: everything collapses to base_url / key / model.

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

local function script_dir()
  local info = debug.getinfo(1, "S")
  local src = info.source:match("@(.+)") or ""
  return (src:match("(.+)[/\\]") or ".") .. "/"
end

-- autosync_config.json lives in the user data dir (shared with the pipeline).
-- macOS: ~/Library/Application Support/REAPER/AutoSync ; Win: %APPDATA%\REAPER\AutoSync
local function config_path()
  local dir = PLAT.autosync_dir()
  reaper.RecursiveCreateDirectory(dir, 0)
  local dst = PLAT.join(dir, "autosync_config.json")
  -- One-time migration from the old location next to the script.
  local df = io.open(dst, "r")
  if df then df:close() else
    local sf = io.open(script_dir() .. "autosync_config.json", "r")
    if sf then
      local c = sf:read("*a"); sf:close()
      local of = io.open(dst, "w")
      if of then of:write(c); of:close() end
    end
  end
  return dst
end

-- Clés : Trousseau macOS / DPAPI Windows (autosync_platform.lua).
local function keychain_get(account) return PLAT.secret_get(account) end
local function keychain_set(account, value) return PLAT.secret_set(account, value) end

local function mask(k)
  if not k or k == "" then return "" end
  if #k <= 10 then return string.rep("*", #k) end
  return k:sub(1, 4) .. string.rep("*", #k - 8) .. k:sub(-4)
end

local function load_config()
  local cfg = {
    mode         = "",
    llm_provider = "openai",       -- coherent avec llm_model/llm_base_url
    llm_model    = "gpt-5.6-luna",
    llm_base_url = "https://api.openai.com/v1",  -- gpt-5.6-luna = modele OpenAI
    asr_base_url = "",
    asr_provider = "elevenlabs",   -- V2 : "elevenlabs" | "assemblyai"
    llm_reasoning = "none",        -- coherent avec le modele par defaut (Luna)
    email        = "",
    python_cmd   = "",
  }
  local fh = io.open(config_path(), "r")
  if fh then
    local c = fh:read("*a"); fh:close()
    for _, k in ipairs({ "mode", "llm_provider", "llm_model", "llm_base_url", "asr_base_url", "asr_provider", "llm_reasoning", "email", "python_cmd" }) do
      local v = c:match('"' .. k .. '"%s*:%s*"([^"]*)"')
      if v ~= nil then cfg[k] = v end
    end
  end
  -- Migration: if no explicit mode (legacy config), infer it.
  -- Server mode is the one that ALSO routes transcription, so it is defined by a
  -- non-empty asr_base_url. Everything else -- including a custom OpenAI-compatible
  -- LLM URL (e.g. mammouth.ai) with ElevenLabs called directly -- is API Key mode.
  if cfg.mode ~= "direct" and cfg.mode ~= "server" then
    if cfg.asr_base_url ~= "" then
      cfg.mode = "server"
    else
      cfg.mode = "direct"
    end
  end
  return cfg
end

local function save_config(cfg)
  local function je(s) return (tostring(s or ""):gsub("[\r\n]", ""):gsub('\\', '\\\\'):gsub('"', '\\"')) end
  local fh = io.open(config_path(), "w")
  if not fh then
    reaper.ShowMessageBox("Cannot write autosync_config.json", "Samahita — Settings", 0)
    return false
  end
  fh:write("{\n")
  fh:write(string.format('  "mode": "%s",\n',         je(cfg.mode)))
  fh:write(string.format('  "llm_provider": "%s",\n', je(cfg.llm_provider)))
  fh:write(string.format('  "llm_model": "%s",\n',    je(cfg.llm_model)))
  fh:write(string.format('  "llm_base_url": "%s",\n', je(cfg.llm_base_url)))
  fh:write(string.format('  "asr_base_url": "%s",\n', je(cfg.asr_base_url)))
  fh:write(string.format('  "asr_provider": "%s",\n', je(cfg.asr_provider)))
  fh:write(string.format('  "llm_reasoning": "%s",\n', je(cfg.llm_reasoning)))
  fh:write(string.format('  "email": "%s",\n',        je(cfg.email)))
  fh:write(string.format('  "python_cmd": "%s"\n',    je(cfg.python_cmd)))
  fh:write("}\n")
  fh:close()
  return true
end

local function split_csv(csv)
  local t = {}
  for v in (csv .. ","):gmatch("([^,]*),") do t[#t + 1] = v:match("^%s*(.-)%s*$") end
  return t
end

-- ── Dialogs ─────────────────────────────────────────────────
local cfg      = load_config()
local el_disp  = mask(keychain_get("elevenlabs_api_key"))
local key_disp = mask(keychain_get("llm_api_key"))
local stored   = {}

-- Step 1/2 : mode + shared settings (labels must contain no commas)
-- Mode picker only. (Engine/Python command is a dev-only setting; it is kept
-- as-is in the config and no longer shown, to avoid confusing end users who run
-- the frozen engine.)
local ret1, csv1 = reaper.GetUserInputs(
  "Samahita — Settings (1/2)", 1,
  "Mode: 1=API Key  2=Server," ..
  "extrawidth=360",
  ((cfg.mode == "server") and "2" or "1")
)
if not ret1 then return end
local a = split_csv(csv1)
cfg.mode = ((a[1] or "1") == "2") and "server" or "direct"

-- Le chemin Python n'est plus demande a l'utilisateur : il est pose par
-- l'installeur (ou hérité de la config existante) et conserve tel quel ici.
-- cfg.python_cmd est relu puis reecrit par save_config sans modification.

-- Step 2/2 : mode-specific fields
if cfg.mode == "direct" then
  -- Pre-fill: a keyword for native providers, or the stored custom URL as-is.
  local endpoint0
  if cfg.llm_base_url ~= "" and cfg.llm_base_url ~= "https://api.openai.com/v1" then
    endpoint0 = cfg.llm_base_url
  elseif cfg.llm_provider == "openai" then
    endpoint0 = "openai"
  else
    endpoint0 = "gemini"
  end
  local aai_disp = mask(keychain_get("assemblyai_api_key"))
  local ret2, csv2 = reaper.GetUserInputs(
    -- Les valeurs acceptees passent dans le TITRE : REAPER tronque les libelles
    -- au-dela d'une trentaine de caracteres (celui-ci en faisait 48).
    "API Key (2/2)     Provider:  gemini  |  openai  |  https://...  (any OpenAI-compatible)", 7,
    "Provider or URL:," ..
    "Model:," ..
    "Reasoning (none = off):," ..
    "LLM API key:," ..
    "Transcription engine:," ..
    "ElevenLabs API key:," ..
    "AssemblyAI API key:," ..
    "extrawidth=430",
    endpoint0 .. "," .. cfg.llm_model .. "," .. (cfg.llm_reasoning or "") .. "," ..
    key_disp .. "," .. (cfg.asr_provider or "elevenlabs") .. "," .. el_disp .. "," .. aai_disp
  )
  if not ret2 then return end
  local b = split_csv(csv2)
  local sel = (b[1] or ""):gsub("%s+$", "")
  local sel_l = sel:lower()
  if sel_l == "gemini" then
    cfg.llm_provider = "gemini"; cfg.llm_base_url = ""                     -- native Google
  elseif sel_l == "openai" then
    cfg.llm_provider = "openai"; cfg.llm_base_url = "https://api.openai.com/v1"
  elseif sel:match("^https?://") then
    cfg.llm_provider = "openai"; cfg.llm_base_url = sel:gsub("/+$", "")    -- any OpenAI-compatible endpoint
  else
    reaper.ShowMessageBox(
      "Enter 'gemini', 'openai', or a full OpenAI-compatible URL (https://...).",
      "Samahita — Settings", 0)
    return
  end
  local model_in = b[2] or ""
  if model_in ~= "" then
    cfg.llm_model = model_in
  elseif cfg.llm_model == "" then
    cfg.llm_model = (cfg.llm_provider == "gemini") and "gemini-3.6-flash" or "gpt-5.6-luna"
  end
  cfg.asr_base_url = ""   -- API Key mode: ElevenLabs is called directly (your EL key)
  -- Raisonnement : "none" coupe les tokens de reflexion des modeles qui en
  -- font (Luna, o-series). Ils sont INVISIBLES mais factures au tarif de
  -- sortie et multiplient la note par 4,2 sur une tache d'appariement qui
  -- n'en a aucun besoin. Un champ VIDE vaut donc "none" : laisser le defaut
  -- du modele reviendrait a rallumer la facture sans que personne le voie.
  -- "default" / "auto" restent possibles pour un modele qui refuse le champ.
  local reas = (b[3] or ""):gsub("%s", ""):lower()
  if reas == "" or reas == "off" or reas == "false" then reas = "none" end
  if reas == "none" or reas == "low" or reas == "medium" or reas == "high"
     or reas == "default" or reas == "auto" then
    cfg.llm_reasoning = reas
  else
    reaper.ShowMessageBox(
      "Reasoning must be empty (= off) or one of:\n" ..
      "    none / low / medium / high\n" ..
      "    default  (let the model decide — costs more)\n\nYou typed: "
      .. (b[3] or ""),
      "Samahita — Settings", 0)
    return
  end

  local nkey = b[4] or ""
  if nkey ~= "" and nkey ~= key_disp then keychain_set("llm_api_key", nkey); stored[#stored + 1] = "LLM key" end

  -- V2 : moteur de transcription. Valeur libre mais validee ; on refuse plutot
  -- que d'accepter silencieusement une valeur qui ferait echouer le run.
  local asr_in = (b[5] or ""):gsub("[%s%-_]", ""):lower()
  if asr_in ~= "" then
    local ALIASES = {
      elevenlabs = "elevenlabs", eleven = "elevenlabs", ["11labs"] = "elevenlabs",
      el = "elevenlabs", ["11"] = "elevenlabs", scribe = "elevenlabs",
      assemblyai = "assemblyai", assembly = "assemblyai", aai = "assemblyai",
    }
    local resolved = ALIASES[asr_in]
    if resolved then
      cfg.asr_provider = resolved
    else
      reaper.ShowMessageBox(
        "Transcription engine must be one of:\n\n" ..
        "    elevenlabs      (ElevenLabs Scribe v2)\n" ..
        "    assemblyai      (AssemblyAI)\n\n" ..
        "You typed: " .. (b[5] or ""),
        "Samahita — Settings", 0)
      return
    end
  end

  local nel = b[6] or ""
  if nel ~= "" and nel ~= el_disp then keychain_set("elevenlabs_api_key", nel); stored[#stored + 1] = "ElevenLabs" end
  local naai = b[7] or ""
  if naai ~= "" and naai ~= aai_disp then keychain_set("assemblyai_api_key", naai); stored[#stored + 1] = "AssemblyAI" end

else -- server: one AutoSync server address handles BOTH the LLM and transcription
  -- Pre-fill the address from the stored LLM base URL (without the /v1 suffix).
  local base_pref = (cfg.llm_base_url or ""):gsub("/+$", ""):gsub("/v1$", "")
  local ret2, csv2 = reaper.GetUserInputs(
    "Samahita — Server (2/2)", 4,
    "Server address (e.g. https://sync.yourdomain.com):," ..
    "Identifier (your email):," ..
    "Token:," ..
    "Model (e.g. gpt-4o-mini):," ..
    "extrawidth=460",
    base_pref .. "," .. cfg.email .. "," .. key_disp .. "," .. cfg.llm_model
  )
  if not ret2 then return end
  local b = split_csv(csv2)
  local base = (b[1] or ""):gsub("%s+$", "")
  if not base:match("^https?://") then
    reaper.ShowMessageBox(
      "Server address must start with http:// or https://\n" ..
      "Example: https://sync.yourdomain.com",
      "Samahita — Settings", 0)
    return
  end
  -- Normalise: drop trailing slash and an optional /v1 the user may have typed.
  base = base:gsub("/+$", ""):gsub("/v1$", "")
  cfg.llm_provider = "openai"       -- server is OpenAI-compatible (LiteLLM)
  cfg.llm_base_url = base .. "/v1"  -- LLM  -> {server}/v1/chat/completions
  cfg.asr_base_url = base           -- ASR  -> {server}/v1/speech-to-text
  cfg.email        = b[2] or ""
  local model_in   = b[4] or ""
  if model_in ~= "" then
    cfg.llm_model = model_in
  elseif cfg.llm_model == "" then
    cfg.llm_model = "gpt-4o-mini"
  end
  local ntok = b[3] or ""
  if ntok ~= "" and ntok ~= key_disp then keychain_set("llm_api_key", ntok); stored[#stored + 1] = "Token" end
end

save_config(cfg)

-- ── Confirmation ────────────────────────────────────────────
do
  local lines
  if cfg.mode == "direct" then
    lines =
      "Mode     : API Key\n" ..
      "Endpoint : " .. ((cfg.llm_base_url ~= "") and cfg.llm_base_url or "Gemini (native)") .. "\n" ..
      "Model    : " .. cfg.llm_model
  else
    lines =
      "Mode      : Server\n" ..
      "Server    : " .. (cfg.llm_base_url:gsub("/v1$", "")) .. "\n" ..
      "Handles   : LLM + transcription\n" ..
      "Identifier: " .. ((cfg.email ~= "") and cfg.email or "(none)") .. "\n" ..
      "Model     : " .. cfg.llm_model
  end
  reaper.ShowMessageBox(
    "Settings saved.\n\n" .. lines ..
    "\nSecrets -> " .. PLAT.SECRET_STORE .. " : " .. ((#stored > 0) and table.concat(stored, ", ") or "(unchanged)"),
    "Samahita — Settings", 0)
end
