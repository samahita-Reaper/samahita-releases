-- @description Offset Dub — décaler la piste Dub de +/- ms
-- @version 1.1
-- @author (pipeline AutoSync)
-- @about
--   Applique un offset global (nudge) en millisecondes sur les items de la piste Dub.
--   C'était le champ "Offset ms" du pipeline AutoSync, sorti en script autonome
--   pour l'appliquer APRÈS coup, autant de fois qu'on veut.
--
--   Cible : TOUS les items de la piste nommée "Dub" (ou dub/doublage/dubbing),
--   peu importe leur nom et la sélection en cours.
--
--   Offset positif  = décale plus TARD (retard, vers la droite).
--   Offset négatif  = décale plus TÔT (avance, vers la gauche).

-- Reconnaît une piste "Dub" par son nom.
local function is_dub_name(name)
  local lower = (name or ""):lower()
  return lower:find("dub", 1, true)
      or lower:find("dubbing", 1, true)
      or lower:find("doublage", 1, true)
end

-- Trouve la première piste dont le nom correspond à "Dub".
local function find_dub_track()
  local count = reaper.CountTracks(0)
  for i = 0, count - 1 do
    local track = reaper.GetTrack(0, i)
    local _, name = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
    if is_dub_name(name) then
      return track
    end
  end
  return nil
end

-- Récupère TOUS les items de la piste Dub.
local function collect_target_items()
  local dub = find_dub_track()
  if not dub then
    return nil
  end
  local items = {}
  local n = reaper.CountTrackMediaItems(dub)
  for i = 0, n - 1 do
    items[#items + 1] = reaper.GetTrackMediaItem(dub, i)
  end
  return items
end

local function main()
  -- Demande de l'offset en millisecondes.
  local ok, csv = reaper.GetUserInputs("Offset Dub", 1,
    "Offset (ms, + = plus tard / - = plus tôt) :", "0")
  if not ok then
    return
  end

  local offset_ms = tonumber((csv:gsub(",", ".")))
  if not offset_ms then
    reaper.MB("Valeur invalide. Entre un nombre en millisecondes (ex : 70 ou -50).",
      "Offset Dub", 0)
    return
  end
  if offset_ms == 0 then
    return
  end
  local offset_s = offset_ms / 1000.0

  local items = collect_target_items()
  if not items then
    reaper.MB("Aucune piste 'Dub' trouvée.", "Offset Dub", 0)
    return
  end
  if #items == 0 then
    reaper.MB("La piste Dub ne contient aucun item.", "Offset Dub", 0)
    return
  end

  reaper.Undo_BeginBlock()
  for _, item in ipairs(items) do
    local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local new_pos = pos + offset_s
    if new_pos < 0 then new_pos = 0 end
    reaper.SetMediaItemInfo_Value(item, "D_POSITION", new_pos)
  end
  reaper.UpdateArrange()
  reaper.Undo_EndBlock(string.format("Offset Dub %.0f ms", offset_ms), -1)
end

reaper.defer(main)
