-- @description Samahita - Compare: English video <-> my mix (Shift+C)
-- @about
--   Each press switches between:
--     - the English video: "Video" track soloed (solo in place), volume 0 dB
--       (its audio is normalized to -15 LUFS-I at the import);
--     - my mix: solo removed, "Video" track volume at -inf.
--   Works during playback. No undo point (listening only).
local r = reaper
local TITLE = "Samahita - Compare"
local tr
for i = 0, r.CountTracks(0) - 1 do
  local t = r.GetTrack(0, i)
  local _, n = r.GetTrackName(t)
  if n:lower() == "video" then tr = t; break end
end
if not tr then r.ShowMessageBox('No "Video" track in this project.', TITLE, 0); return end
if r.CountTrackMediaItems(tr) == 0 then r.ShowMessageBox('The "Video" track is empty: no English video to compare with.', TITLE, 0); return end
local _, _, sec, cmd = r.get_action_context()
local to_video = r.GetMediaTrackInfo_Value(tr, "I_SOLO") == 0
r.PreventUIRefresh(1)
if to_video then
  r.SetMediaTrackInfo_Value(tr, "B_MUTE", 0)
  r.SetMediaTrackInfo_Value(tr, "D_VOL", 1)        -- 0 dB
  r.SetMediaTrackInfo_Value(tr, "I_SOLO", 2)       -- solo in place
else
  r.SetMediaTrackInfo_Value(tr, "I_SOLO", 0)
  r.SetMediaTrackInfo_Value(tr, "D_VOL", 0)        -- -inf
end
r.PreventUIRefresh(-1)
r.TrackList_AdjustWindows(false)
r.UpdateArrange()
if sec and cmd and cmd > 0 then r.SetToggleCommandState(sec, cmd, to_video and 1 or 0); r.RefreshToolbar2(sec, cmd) end
