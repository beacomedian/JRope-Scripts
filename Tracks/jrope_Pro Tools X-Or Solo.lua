--[[
 * Name: Pro Tools X-Or Solo
 * Author: Jesse Rope
 * AI: Claude Opus 5
 * Repository: github.com/beacomedian/JRope-Scripts
 * Licence: GPL v3
 * REAPER: 7.8
 * Version: 1.1
 * Provides:
   [main] . >
 * Link: https://www.jesserope.com
 * About:
   # Pro Tools style X-OR (exclusive) solo toggle.
   # If all selected tracks are soloed, unsolo all tracks.
   # Otherwise, solo-in-place the selected tracks and unsolo every other track
   # Optionally (USE_SELECTED_ITEMS_TRACKS), the tracks of selected items are used instead of selected tracks
 * Changelog:
  # v1.1: Added option to treat tracks of selected items as selected (takes priority over track selection)
  # v1.0: Initial Release
 * To Do:
  #

]]



---------------------------------
---------- USER CONFIG ----------
---------------------------------

-- Must be global (no `local`) so the shared Log() in Common Functions can read it.
ENABLE_DEBUG_LOG = false  -- set to true to print debug output to the REAPER console

-- When items are selected, act on their tracks instead of the selected tracks.
-- Track selection is only used when no items are selected.
local USE_SELECTED_ITEMS_TRACKS = true


---------------------------------
----------- CONSTANTS -----------
---------------------------------

local SCRIPT_NAME = ({reaper.get_action_context()})[2]:match("([^/\\_]+)%.lua$")
local SCRIPT_DIR = ({reaper.get_action_context()})[2]:sub(1,({reaper.get_action_context()})[2]:find("\\[^\\]*$"))
local time_init = reaper.time_precise()
local r = reaper
local proj = 0

local SOLO_OFF = 0
local SOLO_IN_PLACE = 2

---------------------------------
----------- FUNCTIONS -----------
---------------------------------

-- Load my common functions
local script_path = debug.getinfo(1, "S").source:match([[^@?(.*[\/])[^\/]-$]])
local parent_path = script_path:match([[^(.*[\/])[^\/]-[\/]$]])
package.path = parent_path .. "Functions/?.lua;" .. package.path
require("jrope__Common Functions")


-- Build the set of tracks to act on, keyed by MediaTrack (set[track] = true).
-- With USE_SELECTED_ITEMS_TRACKS on and any items selected, the item tracks win and
-- track selection is ignored; otherwise fall back to the selected tracks.
local function GetTargetTracks()
  local targets, count = {}, 0
  local function add(track)
    if track and not targets[track] then
      targets[track] = true
      count = count + 1
    end
  end

  if USE_SELECTED_ITEMS_TRACKS and r.CountSelectedMediaItems(proj) > 0 then
    for item in EnumSelectedItems() do
      add(r.GetMediaItem_Track(item))
    end
    Log("Source: selected items (", r.CountSelectedMediaItems(proj), "items ->", count, "tracks )")
  else
    for track in EnumSelectedTracks() do
      add(track)
    end
    Log("Source: selected tracks (", count, ")")
  end
  return targets, count
end


-- True if every target track has some solo state (solo, solo-in-place, etc.).
-- No targets also returns true, so the script falls through to "unsolo all".
local function AreAllTargetsSoloed(targets)
  for track in pairs(targets) do
    if r.GetMediaTrackInfo_Value(track, "I_SOLO") == SOLO_OFF then
      return false
    end
  end
  return true
end


-- Read-only pass: collect only the tracks whose solo state must change.
-- Writing I_SOLO triggers a solo/routing recalc, so skipping no-op writes is the main speedup.
-- unsolo_all: true = every track goes to SOLO_OFF; false = targets -> SOLO_IN_PLACE, others -> SOLO_OFF
local function GetSoloChanges(unsolo_all, targets)
  local changes = {}
  local track_count = r.CountTracks(proj)
  for i = 0, track_count - 1 do
    local track = r.GetTrack(proj, i)
    local want = (not unsolo_all and targets[track]) and SOLO_IN_PLACE or SOLO_OFF
    if r.GetMediaTrackInfo_Value(track, "I_SOLO") ~= want then
      changes[#changes + 1] = {track = track, solo = want}
    end
  end
  Log("Tracks:", track_count, "| To change:", #changes)
  return changes
end


function main(changes)
  for _, c in ipairs(changes) do
    r.SetMediaTrackInfo_Value(c.track, "I_SOLO", c.solo)
  end
end -- main


---------------------------------
-------------- MAIN -------------
---------------------------------

local targets = GetTargetTracks()
local unsolo_all = AreAllTargetsSoloed(targets)
Log("Mode:", unsolo_all and "unsolo all" or "solo in place exclusive")

local changes = GetSoloChanges(unsolo_all, targets)

-- Nothing to do: skip the undo point entirely
if #changes == 0 then
  Log("No solo changes needed")
  return
end

reaper.PreventUIRefresh(1)
reaper.Undo_BeginBlock()

main(changes)

-- 1 = UNDO_STATE_TRACKCFG: solo is track config, so avoid snapshotting the whole project (-1)
reaper.Undo_EndBlock("jrope_"..SCRIPT_NAME, 1)
reaper.PreventUIRefresh(-1)

Log(string.format("Done in %.4f s", reaper.time_precise() - time_init))
