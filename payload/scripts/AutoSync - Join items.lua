-- @description Samahita - Join items (crossfade 50 ms)
-- @version 1.0
-- @about
--   Selected items, track by track: each item (or block) is moved to start on the end of the
--   previous one, with a 50 ms crossfade. Items that already overlap (crossfade) form one block
--   that moves as a whole. The first item / block does not move. Shortcut: A.

local XF  = 0.050   -- crossfade (s)
local EPS = 0.001   -- chevauchement minimal pour dire "deja en crossfade" (s)
local r = reaper

local by_track, order = {}, {}
for i = 0, r.CountSelectedMediaItems(0) - 1 do
  local it = r.GetSelectedMediaItem(0, i)
  local tr = r.GetMediaItem_Track(it)
  if not by_track[tr] then by_track[tr] = {}; order[#order + 1] = tr end
  local pos = r.GetMediaItemInfo_Value(it, "D_POSITION")
  local len = r.GetMediaItemInfo_Value(it, "D_LENGTH")
  table.insert(by_track[tr], { it = it, s = pos, e = pos + len, len = len })
end
if #order == 0 then return end

-- Blocs : items tries ; un item qui commence avant la fin du bloc courant (chevauchement) en fait partie.
local function blocks_of(items)
  table.sort(items, function(a, b) return a.s < b.s end)
  local blocks, cur = {}, nil
  for _, x in ipairs(items) do
    if cur and x.s < cur.e - EPS then
      cur.items[#cur.items + 1] = x
      if x.e > cur.e then cur.e = x.e; cur.last = x end
    else
      cur = { items = { x }, s = x.s, e = x.e, first = x, last = x }
      blocks[#blocks + 1] = cur
    end
  end
  return blocks
end

local function set_fade(it, key, len)
  r.SetMediaItemInfo_Value(it, key, len)
  r.SetMediaItemInfo_Value(it, key .. "_AUTO", 0)   -- pas de fondu auto qui passerait devant
end

r.Undo_BeginBlock()
r.PreventUIRefresh(1)
local moved = 0
for _, tr in ipairs(order) do
  local blocks = blocks_of(by_track[tr])
  for k = 2, #blocks do
    local prev, b = blocks[k - 1], blocks[k]
    local d = (prev.e - XF) - b.s
    for _, x in ipairs(b.items) do
      r.SetMediaItemInfo_Value(x.it, "D_POSITION", x.s + d)
      x.s, x.e = x.s + d, x.e + d
    end
    b.s, b.e = b.s + d, b.e + d
    local xf = math.min(XF, prev.last.len, b.first.len)
    set_fade(prev.last.it, "D_FADEOUTLEN", xf)
    set_fade(b.first.it, "D_FADEINLEN", xf)
    if math.abs(d) > 1e-9 then moved = moved + 1 end
  end
end
r.PreventUIRefresh(-1)
r.UpdateArrange()
r.Undo_EndBlock("Samahita: join items (crossfade 50 ms)", -1)
