-- @description Samahita - Show / hide the "Dialogue split" track (Shift+Q)
-- @version 1.0
-- @author (AutoSync)
-- @about
--   AutoSync (Shift+Ctrl+E) hides the muted "Dialogue split" track at the end of the sync.
--   Shift+Q shows it (arrange + mixer), Shift+Q again hides it. Mute and routing are not touched.

local r = reaper
local NAME = "Dialogue split"

local tr
for i = 0, r.CountTracks(0) - 1 do
  local t = r.GetTrack(0, i)
  local _, n = r.GetTrackName(t)
  if n == NAME then tr = t; break end
end
if not tr then
  r.ShowMessageBox('No "' .. NAME .. '" track in this project (it is created by Samahita, Shift+Ctrl+E).', "Samahita", 0)
  return
end

local show = r.GetMediaTrackInfo_Value(tr, "B_SHOWINTCP") < 0.5
r.Undo_BeginBlock2(0)
r.SetMediaTrackInfo_Value(tr, "B_SHOWINTCP", show and 1 or 0)
r.SetMediaTrackInfo_Value(tr, "B_SHOWINMIXER", show and 1 or 0)
r.TrackList_AdjustWindows(false)
if show then
  r.SetOnlyTrackSelected(tr)
  r.Main_OnCommand(40913, 0)   -- Track: Vertical scroll selected tracks into view
end
r.UpdateArrange()
r.Undo_EndBlock2(0, show and 'Samahita: show "Dialogue split"' or 'Samahita: hide "Dialogue split"', -1)
