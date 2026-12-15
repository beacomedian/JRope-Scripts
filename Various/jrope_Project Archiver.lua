--[[
 * Name: JROPE - Project Archiver (GUI)
 * Author: Jesse Rope
 * AI: Claude Opus 5.5
 * Repository: github.com/beacomedian/JRope-Scripts
 * Licence: GPL v3
 * REAPER: 7.4
 * Version: 0.6
 * Provides:
    [main] . >
 * Link: https://www.jesserope.com
 * About:
    # Archive several REAPER sessions that share the same source recordings.
    # Like "Save As > copy media, convert, trim with handles", but MORE.
 * Changelog:
    # 0.6 - will now discard and trim reversed, warped, pitched, and loop sections. optionally drops unused takes
    #   - New "Compress audio" and "Trim audio" options. Compress off: WAVs stay WAV in their
    #     own sample format. Trim off: WAVs are kept whole. Both off: audio is copied unchanged.
    #   - "Re-encode video" no longer needs "Trim video": on its own it re-encodes each video whole.
    #   - Manually exclude single files from "Other files" (X) and add single unused audio
    #     files or renders from "Left out of the archive" (+). 
    #   - Handles are at least 0.1 s, so resampled and pitch-preserving takes still null.
    #   - Parallel conversions go up to the CPU's core count; biggest jobs start first.
    # 0.5 - Initial Alpha release for external testing
 * To Do:
    # Optional REAPER-render encoder so ffmpeg isn't required.
    # Re-encoded video: revisit H.265. H.264 is used for now (REAPER shows it right; on
    #   1 min of 1080p GoPro at VMAF ~95: NVENC H.264 qp20 27.7 MB, NVENC HEVC qp20
    #   46.0 MB, x264 fast 24.7 MB, x265 slow 21.7 MB at 6x the time). Untested gains:
    #   NVENC HEVC in constant-quality mode with B-frames and AQ (-rc vbr -cq N -b:v 0
    #   -bf 3 -spatial_aq 1 -temporal_aq 1), matched to the same VMAF; likely larger at
    #   4K/2.7K, where 16-pixel blocks need no padding (1080p HEVC from NVENC is stored
    #   as 1088 + crop, which REAPER ignores; x265 min-cu-size=8 avoids it).
]]


---------------------------------
---------- USER CONFIG ----------
---------------------------------

-- Must be global (no `local`) so the shared Log() in Common Functions can read it.
-- The "Log to console" checkbox in the window overrides this at runtime.
ENABLE_DEBUG_LOG = false

-- Starting values for the options in the window (each is editable there and
-- remembered between launches).
local DEFAULT_HANDLE_SEC     = 2.0   -- audio kept either side of every used region
-- The smallest handle allowed. REAPER reads a little outside a take: when a
-- resampled item starts part-way between two project samples it reads just
-- before the take's offset, and pitch-preserving stretch reads ahead past
-- both edges. With no handle those samples are missing and the archive stops
-- nulling (a whole item, with pitch preservation). Renders measured 0.01 s
-- -> -67 dB, 0.05 s -> -139 dB, 0.1 s -> identical.
local MIN_HANDLE_SEC         = 0.1
local DEFAULT_MERGE_GAP_SEC  = 10.0  -- used regions closer than this share one file
local DEFAULT_WHOLE_PCT      = 90    -- keep the whole file if trimming would save less than this
-- ffmpeg processes at once. The slider goes up to the CPU's core count. On a
-- spinning disk or a network drive 2 is about the most that helps (more readers
-- make the disk seek); on an SSD the CPU is the limit.
local DEFAULT_PARALLEL_JOBS  = 2
-- Re-encoded videos at once, within the setting above: a CPU encoder (x264/x265)
-- already uses every core, a GPU encoder barely uses the CPU. Trimmed (copied)
-- video and audio aren't limited by this.
local VIDEO_ENCODES_AT_ONCE  = { cpu = 1, gpu = 2 }
local DEFAULT_VERIFY         = true  -- decode every output and compare it with the original
local DEFAULT_COPY_OTHER     = true  -- also copy unreferenced non-audio files (docs, photos)
local DEFAULT_INCLUDE_EXTERNAL = false -- archive media that lives outside the source folder
                                       -- (off: it stays where it is and the sessions keep
                                       -- pointing at it with an absolute path)
-- Compress WAV audio losslessly (FLAC, or WavPack for 32-bit). Off: written as
-- WAV in the source's own sample format.
local DEFAULT_COMPRESS_AUDIO = true
-- Trim WAV audio to the parts the sessions use (plus handles). Off: each file is
-- kept whole. With compressing also off, the audio is copied unchanged.
local DEFAULT_TRIM_AUDIO     = true
-- Save 32-bit float audio as 24-bit FLAC when the parts kept never go above 0 dBFS.
-- Only when compressing audio.
-- Not lossless (each sample is rounded to the 24-bit grid, only error below -138 dBFS),
-- unless the float samples already sit on that grid, which is then detected and kept exact.
local DEFAULT_FLOAT_TO_24    = false
-- Poly WAVs: keep only the channels the takes play. A take set to a mono
-- channel or a stereo pair of a poly file plays only those; when every take in
-- a trimmed piece does, the piece leaves the other channels out and each take's
-- channel mode is renumbered to the same channels in the new file. A piece any
-- take plays in normal mode (all channels), mono downmix or reverse stereo keeps
-- every channel; other pieces of the same file still drop theirs.
local DEFAULT_DROP_CHANNELS  = false
-- In an item with several takes, keep only the active one (like REAPER's "Take:
-- Crop to active take in items"). Media only an inactive take uses isn't
-- archived. Items set to play all takes keep them all.
local DEFAULT_DISCARD_INACTIVE_TAKES = false
-- Trim MP4/MOV video to the parts the sessions use, like the audio. The video
-- and its sound are copied, not re-encoded, so a cut can only start on a
-- keyframe: each piece starts at the keyframe before its handle.
local DEFAULT_TRIM_VIDEO     = true
-- Also re-encode the video (H.264, settings below). Smaller,
-- not lossless; worth it for camera originals, not for already-compressed video.
local DEFAULT_REENCODE_VIDEO = false

-- How sample paths are written inside ReaSamplOmatic5000 (RS5K) in the archived
-- sessions. true writes paths relative to the session's folder, so the archive
-- still loads after it is moved (RS5K resolves these; checked in REAPER). false
-- writes absolute paths into the archive folder, the way RS5K saves them itself.
-- Media left in place outside the source folder always keeps an absolute path.
local RS5K_RELATIVE_PATHS = true

-- Encoder settings. Both are lossless at any level; higher = smaller and slower.
local FLAC_COMPRESSION    = 8
local WAVPACK_COMPRESSION = 3

-- Video re-encoding (only with "Re-encode video" on). A GPU encoder when ffmpeg
-- and the machine have one (NVIDIA, then AMD, then Intel; each is tested once
-- per run), else the CPU. 4:2:2 sources, and HEVC sizes a GPU encoder would pad
-- (1080 on NVIDIA/AMD), use another GPU or the CPU.
-- Quality: 18 near-lossless, 23 balanced, 28 aggressive.
local VIDEO_USE_GPU  = true
local VIDEO_H265     = false    -- false: H.264 (REAPER shows it correctly; HEVC from NVENC appears shifted at 1080p)
local VIDEO_QUALITY  = 20       -- NVENC constant QP / x264-x265 CRF
-- Video track timescale for re-encoded video. Without it some sources (GoPro)
-- with NVENC overflow the MP4 muxer's timestamps.
local VIDEO_TRACK_TIMESCALE = 90000

-- Default destination: a sibling of the source folder with this suffix.
local DEST_SUFFIX = "_archive"

-- Rough compressed-to-raw size ratios, used only for the estimate shown before
-- running. Field recordings with a high noise floor compress less.
-- flac24 is measured against the float source, which is 4/3 the size of 24-bit.
local EST_RATIO = { flac = 0.55, wavpack = 0.60, flac24 = 0.55 * 0.75, wav = 1 }

-- Files that are never copied to the archive.
local SKIP_EXTS = { reapeaks = true, ["rpp-bak"] = true, ["rpp-undo"] = true }

-- Uncompressed audio that no selected session references is NOT archived (that
-- is the point of compacting); it is listed in the report instead.
local RAW_AUDIO_EXTS = { wav = true, bwf = true, w64 = true, rf64 = true, aif = true, aiff = true }

-- How media that is copied as-is is grouped in the plan.
local VIDEO_EXTS = { mp4 = true, mov = true, m4v = true, avi = true, mkv = true, mxf = true,
                     wmv = true, webm = true, mpg = true, mpeg = true, mts = true }
-- Video that can be trimmed (the MP4/QuickTime family). Other video is copied.
local VIDEO_TRIM_EXTS = { mp4 = true, m4v = true, mov = true }
-- Extra video kept beyond the handles at each end of a piece. A piece decodes
-- from a keyframe, and its first sound frame and last few pictures can be
-- incomplete; this keeps that outside anything a session plays.
local VIDEO_MARGIN_SEC = 0.5
local IMAGE_EXTS = { jpg = true, jpeg = true, png = true, gif = true, bmp = true, tif = true,
                     tiff = true, webp = true, heic = true }
local COMPRESSED_AUDIO_EXTS = { flac = true, wv = true, mp3 = true, ogg = true, opus = true,
                                m4a = true, aac = true, wma = true }

-- Rows of the plan table, in display order.
local CODEC_ROWS = {
    { key = "flac",    label = "WAV audio: 16/24-bit",        out = "FLAC" },
    { key = "wavpack", label = "WAV audio: 32-bit",           out = "WavPack" },
    { key = "flac24",  label = "WAV audio: 32-bit, no peaks over 0 dBFS", out = "FLAC 24-bit" },
    { key = "wav",     label = "WAV audio",                   out = "WAV" },
}

-- "flac24" is 32-bit float written as 24-bit FLAC (see DEFAULT_FLOAT_TO_24).
-- "wav" is WAV in the source's own sample format (compressing audio is off).
-- The output's extension, ffmpeg format, REAPER source type and name for a codec.
local CODEC_FILE = {
    flac    = { ext = ".flac", fmt = "flac", source = "FLAC",    name = "FLAC" },
    flac24  = { ext = ".flac", fmt = "flac", source = "FLAC",    name = "FLAC 24-bit" },
    wavpack = { ext = ".wv",   fmt = "wv",   source = "WAVPACK", name = "WavPack" },
    wav     = { ext = ".wav",  fmt = "wav",  source = "WAVE",    name = "WAV" },
}

-- A float sample that rounds to 24 bits is off by less than one step: 2^-23.
-- The head/tail check of a 24-bit output allows that much (plus float slack).
local FLOAT24_TOLERANCE = 2 ^ -23 * 1.001

-- Files Compact writes into the destination besides the archive itself. The
-- progress file lists each source once it has converted and verified, so a
-- failed or cancelled run can be resumed; it is deleted when a run finishes OK.
local REPORT_FILE   = "_archive_report.txt"
local OLD_REPORT_FILE = "_compact_report.txt"   -- written by earlier versions; still recognized
local PROGRESS_FILE = "_archive_progress.txt"
local OLD_PROGRESS_FILE = "_compact_progress.txt"   -- written by earlier versions; still resumed from

-- Which part of a source's conversion went wrong, for messages.
local STAGE_LABEL = { convert = "converting", verify = "verifying" }

local CATEGORY_ROWS = {
    { key = "video",      label = "Video used by sessions",    how = "copied as-is (already compressed)" },
    { key = "image",      label = "Images used by sessions",   how = "copied as-is (already compressed)" },
    { key = "audio_comp", label = "Compressed audio used by sessions", how = "copied as-is (already compressed)" },
    { key = "audio_raw",  label = "Audio that can't be converted", how = "copied as-is - see Details" },
    -- Only subprojects that couldn't be read land here; the rest are archived as sessions.
    { key = "subproject", label = "Unreadable subprojects",
      how = "copied as-is - couldn't be read, so the media inside isn't archived (see Warnings)" },
    { key = "other",      label = "Other media used by sessions", how = "copied as-is" },
}
local CATEGORY_LABEL = {}
for _, c in ipairs(CATEGORY_ROWS) do CATEGORY_LABEL[c.key] = c.label end
-- Short type names for file lists.
local CATEGORY_TYPE = { video = "video", image = "image", audio_comp = "compressed audio", audio_raw = "audio",
                        subproject = "subproject", other = "other media" }

-- Milliseconds of work per GUI frame before yielding so the window can repaint.
local FRAME_BUDGET_MS = 30

-- Bytes per read/write while copying files (one chunk per yield).
local COPY_CHUNK_BYTES = 4 * 1024 * 1024

-- Sample frames compared byte-for-byte at the start and end of every output,
-- read straight from the original WAV (independent of ffmpeg's decoding).
local CHECK_FRAMES = 256

-- Segments written per ffmpeg pass. A source with more segments is read once per
-- group, keeping each command line well under Windows' 8191-character limit.
local SEGS_PER_PASS = 6

-- Keyframe lookups per ffprobe command (each is one short read of the file).
local KEYFRAME_PROBES_PER_CMD = 150

local EXT_STATE_SECTION = "JROPE_ProjectArchiver"
local FFMPEG_EXT_KEY    = "ffmpeg_path"
local FFPROBE_EXT_KEY   = "ffprobe_path"


---------------------------------
----------- CONSTANTS -----------
---------------------------------

local r = reaper

-- Set JROPE_COMPACT_HEADLESS = true before loading this file to skip the GUI and
-- get the engine as the global JROPE_COMPACT (used by the offline test harness).
local HEADLESS = JROPE_COMPACT_HEADLESS == true

local SCRIPT_NAME = "Project Archiver"
if not HEADLESS then
    SCRIPT_NAME = ({r.get_action_context()})[2]:match("([^/\\_]+)%.lua$") or SCRIPT_NAME
end

local WIN = (r.GetOS() or ""):find("Win") ~= nil
local SEP = WIN and "\\" or "/"


---------------------------------
----------- FUNCTIONS -----------
---------------------------------

-- Load my common functions. (In a block: this script is near Lua's limit of
-- 200 locals in one scope, so the two paths shouldn't take up places.)
do
    local script_path = debug.getinfo(1, "S").source:match([[^@?(.*[\/])[^\/]-$]])
    local parent_path = script_path:match([[^(.*[\/])[^\/]-[\/]$]])
    package.path = parent_path .. "Functions/?.lua;" .. package.path
    require("jrope__Common Functions")
end

local ImGui
if not HEADLESS then
    if not r.ImGui_GetBuiltinPath then
        r.MB("This script needs ReaImGui. Install it via ReaPack:\n\n" ..
             "Extensions > ReaPack > Browse packages > 'ReaImGui'.", "Missing dependency", 0)
        return
    end
    package.path = r.ImGui_GetBuiltinPath() .. '/?.lua;' .. package.path
    ImGui = require 'imgui' '0.9'
end

-- printf-style convenience around the shared Log() in Common Functions.
-- Log() owns the ENABLE_DEBUG_LOG gate and appends its own newline.
local function log(fmt, ...)
    local s = select('#', ...) > 0 and fmt:format(...) or fmt
    s = s:gsub("\n$", "")  -- drop one trailing newline; Log() adds its own
    Log(s)
end


--==== Paths ====--

-- Normalise separators and resolve "." / ".." so the same file always produces
-- the same string. Keeps a UNC "\\" or POSIX "/" prefix.
local function normPath(p)
    if WIN then p = p:gsub("/", "\\") end
    local prefix = ""
    if WIN and p:sub(1, 2) == "\\\\" then
        prefix, p = "\\\\", p:sub(3)
    elseif p:sub(1, 1) == SEP then
        prefix, p = SEP, p:sub(2)
    end
    local parts = {}
    for part in p:gmatch(WIN and "[^\\]+" or "[^/]+") do
        if part == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then
                parts[#parts] = nil
            else
                parts[#parts + 1] = part
            end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return prefix .. table.concat(parts, SEP)
end

-- Key for comparing paths: Windows file names are case-insensitive.
local function pathKey(p)
    p = normPath(p)
    return WIN and p:lower() or p
end

local function isAbsolute(p)
    if WIN then return p:match("^%a:[\\/]") ~= nil or p:match("^[\\/][\\/]") ~= nil end
    return p:sub(1, 1) == "/"
end

local function joinPath(dir, rel)
    if dir == "" then return rel end
    local last = dir:sub(-1)
    if last == "\\" or last == "/" then return dir .. rel end
    return dir .. SEP .. rel
end

local function dirOf(p)  return p:match("^(.*)[\\/][^\\/]*$") or "" end
local function extOf(p)  return (Basename(p):match("%.([^%.]+)$") or ""):lower() end
local function stemOf(p) local b = Basename(p); return b:match("^(.*)%.[^%.]*$") or b end

-- Which CATEGORY_ROWS key a referenced file belongs to, by extension.
local function mediaCategory(p)
    local ext = extOf(p)
    return VIDEO_EXTS[ext] and "video" or IMAGE_EXTS[ext] and "image"
        or COMPRESSED_AUDIO_EXTS[ext] and "audio_comp" or RAW_AUDIO_EXTS[ext] and "audio_raw"
        or ext == "rpp" and "subproject" or "other"
end

-- The part of 'path' below 'root', or nil if it isn't inside root.
local function relUnder(path, root)
    local kp, kr = pathKey(path), pathKey(root)
    if kp:sub(1, #kr + 1) == kr .. SEP then
        return normPath(path):sub(#kr + 2)
    end
    return nil
end

local function fileExists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return true end
    return false
end

local function fileSize(p)
    local f = io.open(p, "rb")
    if not f then return 0 end
    local s = f:seek("end")
    f:close()
    return s or 0
end

local function readFile(p, mode)
    local f = io.open(p, mode or "rb")
    if not f then return nil end
    local s = f:read("a")
    f:close()
    return s
end

local function writeFile(p, content)
    r.RecursiveCreateDirectory(dirOf(p), 0)
    local f = io.open(p, "wb")
    if not f then return false end
    f:write(content)
    f:close()
    return true
end

local function fmtBytes(n)
    if n >= 1024^3 then return ("%.2f GB"):format(n / 1024^3) end
    if n >= 1024^2 then return ("%.1f MB"):format(n / 1024^2) end
    return ("%.0f KB"):format(n / 1024)
end

local function fmtTime(sec)
    sec = math.max(0, sec)
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then return ("%d:%02d:%05.2f"):format(h, m, s) end
    return ("%d:%05.2f"):format(m, s)
end

-- Number formatting for .rpp values: plenty of precision, no trailing zeros.
local function fmtNum(x)
    local s = ("%.14f"):format(x):gsub("0+$", ""):gsub("%.$", "")
    if s == "-0" then s = "0" end
    return s
end


--==== RPP parsing ====--

-- Split text into lines, remembering the line ending and whether the file ended
-- with one, so a rewritten session is byte-identical apart from the edits.
local function splitLines(content)
    local eol = content:find("\r\n", 1, true) and "\r\n" or "\n"
    local lines = {}
    for line in (content .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = line end
    local trailing = false
    if lines[#lines] == "" then lines[#lines] = nil; trailing = true end
    return lines, eol, trailing
end

-- Parse the argument of a FILE / RECORD_PATH line. REAPER quotes with ", ' or `
-- (whichever the path doesn't contain), or leaves a space-free path bare.
-- Returns path, tail (anything after the path, kept verbatim).
local function parseQuotedArg(rest)
    local q = rest:sub(1, 1)
    if q == '"' or q == "'" or q == "`" then
        local close = rest:find(q, 2, true)
        if close then return rest:sub(2, close - 1), rest:sub(close + 1) end
        return rest:sub(2), ""
    end
    local bare = rest:match("^(%S+)") or ""
    return bare, rest:sub(#bare + 1)
end

local function quotePath(p)
    for _, q in ipairs({ '"', "'", "`" }) do
        if not p:find(q, 1, true) then return q .. p .. q end
    end
    return '"' .. p .. '"'
end

-- Read one .rpp into a structure of:
--   lines, eol, trailing   - the text, for rewriting
--   record_path            - RECORD_PATH, used to resolve relative media paths
--   refs                   - every FILE line inside a <SOURCE block
--   takes                  - every take of every item, with the values that
--                            decide which part of its source it plays
-- A line-based parser with a block stack is enough: every .rpp block opens with
-- a line starting "<" and closes with a line that is just ">".
--==== ReaSamplOmatic5000 state ====--

-- RS5K keeps its samples inside the plugin state, not in a FILE line. In the
-- .rpp the state is base64 between "<VST ... reasamplomatic ..." and ">":
--   line 1      REAPER's VST header: "mosr", 0xFEED5EEE, input/output channel
--               masks, then the byte length of the plugin data, then 8 bytes
--   lines 2..n-1 the plugin data, 96 bytes (128 characters) per line. It starts
--               with one NUL-terminated string: the sample paths joined by "|",
--               then ">0 YOU NEED A NEWER REASAMPLOMATIC..." for old versions
--   line n      program name block
-- Returns the decoded instance, or nil + reason when it doesn't look like that.
local function decodeRS5K(b64lines)
    if #b64lines < 3 then return nil, "too few state lines" end
    local header = Base64Decode(b64lines[1].text)
    if #header < 16 then return nil, "short header" end
    local magic = string.unpack("<I4", header, 5)
    if magic ~= 0xFEED5EEE then return nil, "unknown header" end
    local nIn = string.unpack("<I4", header, 9)
    local nOutPos = 13 + nIn * 8
    if #header < nOutPos + 3 then return nil, "short header" end
    local nOut = string.unpack("<I4", header, nOutPos)
    local sizePos = nOutPos + 4 + nOut * 8
    if #header < sizePos + 3 then return nil, "short header" end
    local size = string.unpack("<I4", header, sizePos)

    local parts = {}
    for k = 2, #b64lines - 1 do parts[#parts + 1] = b64lines[k].text end
    local body = Base64Decode(table.concat(parts))
    if #body ~= size then return nil, ("state length %d, header says %d"):format(#body, size) end
    local nul = body:find("\0", 1, true)
    if not nul then return nil, "no sample list" end

    local str = body:sub(1, nul - 1)
    local list, rest = str:match("^(.-)(>.*)$")
    if not list then list, rest = str, "" end
    local paths = {}
    if list ~= "" then
        for p in (list .. "|"):gmatch("(.-)|") do paths[#paths + 1] = p end
    end
    return { header = header, size_pos = sizePos, body = body, nul = nul,
             rest = rest, paths = paths, lines = b64lines }
end

-- The base64 lines for an RS5K instance with its sample paths replaced, laid out
-- the way REAPER writes them (header line, 128-character data lines). The program
-- name line is left as it was.
local function encodeRS5K(inst, newPaths)
    local body = table.concat(newPaths, "|") .. inst.rest .. inst.body:sub(inst.nul)
    local header = inst.header:sub(1, inst.size_pos - 1) .. string.pack("<I4", #body)
        .. inst.header:sub(inst.size_pos + 4)
    local out = { Base64Encode(header) }
    for i = 1, #body, 96 do out[#out + 1] = Base64Encode(body:sub(i, i + 95)) end
    return out
end

-- Which lines to drop so an item keeps only its active take, the way REAPER's
-- "Take: Crop to active take in items" writes it (checked in REAPER 7). An
-- item's own lines come first; its first take starts at its NAME line and each
-- later take at its TAKE line ("TAKE SEL" marks the active one; none means the
-- first). The first take's VOLPAN holds the item volume as well as the take's
-- pan and volume ("VOLPAN itemvol pan vol law"); a later take has "TAKEVOLPAN
-- pan vol law". So when a later take becomes the only one, its TAKE line goes
-- and its TAKEVOLPAN becomes a VOLPAN that keeps the item volume.
-- Returns nil (keep every take) for an item with one take, one that plays all
-- takes, or anything not laid out as expected.
local function planCropToActive(item, lines)
    local tks = item.takes
    if #tks < 2 or item.alltakes or not item.end_line then return nil end
    local active
    for k, tk in ipairs(tks) do
        if not tk.start_line then return nil end
        if k > 1 then
            for flag in (tk.take_flags or ""):gmatch("%S+") do
                if flag ~= "SEL" then return nil end   -- a TAKE flag REAPER isn't known to write
            end
            if tk.sel then
                if active then return nil end
                active = k
            end
        end
    end
    active = active or 1
    local plan = { drop = {}, set = {}, dropped = {}, kept = tks[active] }
    for k, tk in ipairs(tks) do
        if k ~= active then plan.dropped[#plan.dropped + 1] = tk end
    end
    if active == 1 then
        plan.drop[1] = { tks[2].start_line, item.end_line - 1 }
    else
        local first, tk = tks[1], tks[active]
        if not first.volpan_line or not tk.takevolpan_line then return nil end
        local itemVol = lines[first.volpan_line]:match("^%s*VOLPAN%s+(%S+)")
        local indent, rest = lines[tk.takevolpan_line]:match("^(%s*)TAKEVOLPAN%s+(.-)%s*$")
        if not itemVol or not rest or rest == "" then return nil end
        plan.set[tk.takevolpan_line] = indent .. "VOLPAN " .. itemVol .. " " .. rest
        plan.drop[1] = { first.start_line, tk.start_line }          -- through the active take's TAKE line
        if tks[active + 1] then plan.drop[2] = { tks[active + 1].start_line, item.end_line - 1 } end
    end
    return plan
end

-- opts.discard_inactive: plan to keep only each item's active take (see
-- planCropToActive). The media, subprojects and RS5K instances inside the
-- dropped takes are left out of what the session uses.
local function parseSession(sess, opts)
    local content = readFile(sess.path)
    if not content then return nil, "cannot read file" end
    local lines, eol, trailing = splitLines(content)

    local stack, refs, takes = {}, {}, {}
    local rs5k, rs5k_bad = {}, {}
    local record_path
    local item, take
    local trackName
    local crops = {}

    local function newTake()
        take = { item = item, soffs = 0, rate = 1, sm_lines = {}, tkm_lines = {} }
        item.takes[#item.takes + 1] = take
    end

    for i, line in ipairs(lines) do
        local t = line:match("^%s*(.-)%s*$")
        if t:sub(1, 1) == "<" then
            local name, rest = t:match("^<(%S+)%s*(.*)$")
            local e = { name = name or "", line = i }
            if name == "SOURCE" then
                e.stype = ((rest or ""):match("^(%S+)") or ""):upper()
                if e.stype == "SECTION" then e.sec = {} end   -- MODE, STARTPOS, LENGTH, OVERLAP (below)
            end
            if name == "NAME" and item and take and not take.start_line
                and stack[#stack] and stack[#stack].name == "ITEM" then
                take.start_line = i                   -- a multi-line take name starts the first take
            end
            if name == "ITEM" then
                item = { line = i, length = 0, loop = false, takes = {} }
                newTake()
            elseif name == "TRACK" then
                trackName = ""
            elseif name == "VST" and t:lower():find("reasamplomatic", 1, true) then
                e.rs5k = { vst_line = i, track = trackName or "", lines = {} }
            end
            stack[#stack + 1] = e
        elseif t == ">" then
            local e = table.remove(stack)
            if e and e.rs5k then
                local inst, why = decodeRS5K(e.rs5k.lines)
                if inst then
                    inst.vst_line, inst.track, inst.session = e.rs5k.vst_line, e.rs5k.track, sess
                    inst.refs = {}
                    for k, path in ipairs(inst.paths) do
                        if path ~= "" then
                            local ref = { raw = path, stype = "RS5K", session = sess, rs5k = inst, rs5k_index = k }
                            inst.refs[#inst.refs + 1] = ref
                            refs[#refs + 1] = ref
                        end
                    end
                    rs5k[#rs5k + 1] = inst
                else
                    rs5k_bad[#rs5k_bad + 1] = { line = e.rs5k.vst_line, track = e.rs5k.track, why = why }
                end
            end
            if e and e.name == "ITEM" and item then
                item.end_line = i
                if opts and opts.discard_inactive then
                    local plan = planCropToActive(item, lines)
                    if plan then crops[#crops + 1] = plan end
                end
                for _, tk in ipairs(item.takes) do
                    tk.length, tk.loop = item.length, item.loop
                    takes[#takes + 1] = tk
                end
                item, take = nil, nil
            end
        else
            local top = stack[#stack]
            if top and top.rs5k then
                top.rs5k.lines[#top.rs5k.lines + 1] = { line = i, text = t, indent = line:match("^(%s*)") }
            elseif top and top.name == "TRACK" and trackName == "" and t:match("^NAME%s") then
                trackName = parseQuotedArg(t:match("^NAME%s+(.*)$") or "") or ""
            elseif top and top.name == "ITEM" and item then
                local key, val = t:match("^(%S+)%s*(.*)$")
                if key == "LENGTH" then
                    item.length = tonumber(val:match("^(%S+)")) or 0
                elseif key == "LOOP" then
                    item.loop = val:match("^(%S+)") ~= "0"
                elseif key == "ALLTAKES" then
                    item.alltakes = val:match("^(%S+)") ~= "0"
                elseif key == "TAKE" then
                    newTake()
                    take.start_line, take.take_flags = i, val
                    take.sel = (" " .. val .. " "):find(" SEL ", 1, true) ~= nil
                elseif key == "NAME" then
                    take.name_line = i
                    take.start_line = take.start_line or i     -- the first take starts at its NAME
                elseif key == "VOLPAN" then
                    take.volpan_line = i
                elseif key == "TAKEVOLPAN" then
                    take.takevolpan_line = i
                elseif key == "CHANMODE" then
                    take.chanmode = tonumber(val:match("^(%S+)"))
                    take.chanmode_line = i
                elseif key == "SOFFS" then
                    take.soffs = tonumber(val:match("^(%S+)")) or 0
                    take.soffs_line = i
                elseif key == "PLAYRATE" then
                    take.rate = tonumber(val:match("^(%S+)")) or 1
                elseif key == "SM" then
                    take.sm_lines[#take.sm_lines + 1] = i
                elseif key == "TKM" then
                    take.tkm_lines[#take.tkm_lines + 1] = i
                end
            elseif top and top.name == "SOURCE" then
                local prefix, rest = line:match("^(%s*FILE%s+)(.*)$")
                local key, val = t:match("^(%u+)%s+(%S+)")
                if top.sec and (key == "MODE" or key == "STARTPOS" or key == "LENGTH" or key == "OVERLAP") then
                    top.sec[key:lower()] = tonumber(val)
                    top.sec[key:lower() .. "_line"] = i
                end
                if prefix then
                    local path, tail = parseQuotedArg(rest)
                    local ref = {
                        line = i, prefix = prefix, raw = path, tail = tail,
                        stype = top.stype, src_line = top.line, session = sess,
                    }
                    -- Walk out through nested sources (a reversed/section source
                    -- wraps the real one) to see whether this belongs to a take.
                    -- ref.section is the wrapping SECTION's settings (the same
                    -- table, so lines after the FILE line still fill it in).
                    local j = #stack
                    while j > 1 and stack[j - 1].name == "SOURCE" do
                        if stack[j - 1].stype == "SECTION" then
                            if ref.in_section then ref.section_nested = true end
                            ref.in_section, ref.section = true, stack[j - 1].sec
                        elseif stack[j - 1].stype ~= top.stype then
                            ref.section_nested = true      -- some other wrapper
                        end
                        j = j - 1
                    end
                    if j > 1 and stack[j - 1].name == "ITEM" and take and not take.ref then
                        take.ref, ref.take = ref, take
                    end
                    refs[#refs + 1] = ref
                end
            elseif top and top.name == "REAPER_PROJECT" and not record_path then
                local rest = line:match("^%s*RECORD_PATH%s+(.*)$")
                if rest then record_path = parseQuotedArg(rest) end
            end
        end
    end

    -- Leave out whatever the dropped takes use: their media, subprojects and
    -- the RS5K instances in their take FX.
    local discard
    if #crops > 0 then
        discard = { drop = {}, set = {}, items = #crops, takes = 0 }
        local droppedTake = {}
        for _, plan in ipairs(crops) do
            for _, rg in ipairs(plan.drop) do discard.drop[#discard.drop + 1] = rg end
            for li, text in pairs(plan.set) do discard.set[li] = text end
            for _, tk in ipairs(plan.dropped) do droppedTake[tk] = true end
            discard.takes = discard.takes + #plan.dropped
        end
        local function gone(li)
            for _, rg in ipairs(discard.drop) do
                if li >= rg[1] and li <= rg[2] then return true end
            end
            return false
        end
        local function keep(list, lineOf)
            local out = {}
            for _, x in ipairs(list) do
                if not gone(lineOf(x)) then out[#out + 1] = x end
            end
            return out
        end
        rs5k = keep(rs5k, function(inst) return inst.vst_line end)
        rs5k_bad = keep(rs5k_bad, function(bad) return bad.line end)
        refs = keep(refs, function(ref) return ref.rs5k and ref.rs5k.vst_line or ref.line end)
        local kept = {}
        for _, tk in ipairs(takes) do if not droppedTake[tk] then kept[#kept + 1] = tk end end
        takes = kept
    end

    return {
        lines = lines, eol = eol, trailing = trailing, raw = content,
        record_path = record_path, refs = refs, takes = takes,
        rs5k = rs5k, rs5k_bad = rs5k_bad,
        discard = discard,    -- nil, or { drop = {{first, last}...}, set = {[line] = text}, items, takes }
    }
end

-- Find the file a FILE line points at, the way REAPER does: an absolute path as
-- is; a relative one against the session folder, then its RECORD_PATH; then the
-- bare file name in those folders (REAPER's own fallback for a moved project).
-- Returns the normalised path and how it was found: "rel" | "abs" | "fallback".
--
-- A reference REAPER itself can't find is OFFLINE. As a last resort it is
-- relinked by file name: 'nameIndex' maps every file name in the source folder
-- tree to its paths. Exactly one match returns that path with mode "relinked"
-- (the caller flags it: best practice is to fix it in the session). Otherwise
-- returns nil plus "missing" or "ambiguous" (with the candidate paths).
local function resolveRef(ref, sess, record_path, nameIndex)
    local raw = ref.raw
    if raw == "" then return nil, "missing" end

    local rpDir
    if record_path and record_path ~= "" then
        rpDir = isAbsolute(record_path) and record_path or joinPath(sess.dir, record_path)
    end

    if isAbsolute(raw) then
        if fileExists(raw) then return normPath(raw), "abs" end
    else
        local c = joinPath(sess.dir, raw)
        if fileExists(c) then return normPath(c), "rel" end
        if rpDir then
            c = joinPath(rpDir, raw)
            if fileExists(c) then return normPath(c), "rel" end
        end
    end

    local base = Basename(raw)
    for _, d in ipairs({ sess.dir, rpDir }) do
        if d then
            local c = joinPath(d, base)
            if fileExists(c) then return normPath(c), "fallback" end
        end
    end

    local hits = nameIndex and nameIndex[WIN and base:lower() or base]
    if hits and #hits == 1 then return hits[1], "relinked" end
    if hits and #hits > 1 then return nil, "ambiguous", hits end
    return nil, "missing"
end

-- Collapse per-reference records into one row per session + missing path, so a
-- file used by 12 items is listed once ("x12").
local function groupRefs(list)
    local rows, byKey = {}, {}
    for _, o in ipairs(list) do
        local k = o.session .. "\0" .. o.raw
        local row = byKey[k]
        if not row then
            row = { session = o.session, raw = o.raw, path = o.path,
                    reason = o.reason, candidates = o.candidates, rs5k = o.rs5k, count = 0 }
            byKey[k] = row
            rows[#rows + 1] = row
        end
        row.count = row.count + 1
    end
    table.sort(rows, function(a, b)
        if a.session ~= b.session then return a.session < b.session end
        return a.raw:lower() < b.raw:lower()
    end)
    return rows
end


--==== Source ranges ====--

-- Parse an SM (stretch marker) line into { pos, src, slope } records.
-- Markers are "pos srcpos [slope]" groups separated by " + ".
local function parseSM(line)
    local markers, group = {}, {}
    local function flush()
        if #group >= 2 then
            markers[#markers + 1] = {
                pos = tonumber(group[1]) or 0,
                src = tonumber(group[2]) or 0,
                slope = tonumber(group[3] or "0") or 0,
            }
        end
        group = {}
    end
    local body = line:match("^%s*SM%s+(.*)$") or ""
    for tok in body:gmatch("%S+") do
        if tok == "+" then flush() else group[#group + 1] = tok end
    end
    flush()
    return markers
end

-- The span of source time [s, e] (seconds) a take plays.
-- Without stretch markers: SOFFS .. SOFFS + LENGTH * PLAYRATE.
-- With them: marker 'pos' is in take time at the take's playrate (so the take
-- spans 0 .. LENGTH*PLAYRATE in those units) and 'srcpos' is an absolute source
-- time (verified: SOFFS + pos == srcpos on real sessions). The source position
-- at each end of the take is interpolated between the bracketing markers; when a
-- marker has a slope (curved rate) the two bracketing srcpos values are used
-- instead, which is conservative because the mapping is monotonic. The result is
-- unioned with the plain linear span, so a misread can only keep MORE audio.
local function takeSourceRange(take, lines)
    local T = take.length * take.rate
    local s, e = take.soffs, take.soffs + T

    local markers = {}
    for _, li in ipairs(take.sm_lines) do
        for _, m in ipairs(parseSM(lines[li])) do markers[#markers + 1] = m end
    end
    if #markers == 0 then return s, e end

    table.sort(markers, function(a, b) return a.pos < b.pos end)
    local curved = false
    for _, m in ipairs(markers) do if m.slope ~= 0 then curved = true end end

    local function include(v)
        if v < s then s = v end
        if v > e then e = v end
    end

    local function includeAt(u)
        local first, last = markers[1], markers[#markers]
        if u <= first.pos then include(first.src - (first.pos - u)); return end
        if u >= last.pos then include(last.src + (u - last.pos)); return end
        for k = 1, #markers - 1 do
            local a, b = markers[k], markers[k + 1]
            if u >= a.pos and u <= b.pos then
                if curved or b.pos == a.pos then
                    include(a.src); include(b.src)
                else
                    include(a.src + (b.src - a.src) * (u - a.pos) / (b.pos - a.pos))
                end
                return
            end
        end
    end

    includeAt(0)
    includeAt(T)
    for _, m in ipairs(markers) do
        if m.pos >= 0 and m.pos <= T then include(m.src) end
    end
    return s, e, true
end


--==== Engine state ====--

local state = {
    src_root     = "",
    dest_root    = "",
    handle_sec   = DEFAULT_HANDLE_SEC,
    merge_gap    = DEFAULT_MERGE_GAP_SEC,
    whole_pct    = DEFAULT_WHOLE_PCT,
    jobs_max     = DEFAULT_PARALLEL_JOBS,
    cpu_cores    = GetCPUCoreCount(),   -- the slider's top (asked of the system once, then remembered)
    verify       = DEFAULT_VERIFY,
    copy_other   = DEFAULT_COPY_OTHER,
    include_external = DEFAULT_INCLUDE_EXTERNAL,
    compress_audio = DEFAULT_COMPRESS_AUDIO,
    trim_audio   = DEFAULT_TRIM_AUDIO,
    float_to_24  = DEFAULT_FLOAT_TO_24,
    drop_channels = DEFAULT_DROP_CHANNELS,
    discard_inactive = DEFAULT_DISCARD_INACTIVE_TAKES,
    trim_video   = DEFAULT_TRIM_VIDEO,
    reencode_video = DEFAULT_REENCODE_VIDEO,
    scan_cache   = {},      -- float peak scans, reused while the source and its kept parts are unchanged
    -- Files picked by hand in Details, by path key; kept while the window is open:
    --   skip: other files NOT to copy; include: left-out files to copy as they are.
    manual       = { skip = {}, include = {} },
    logging      = ENABLE_DEBUG_LOG,
    ffmpeg       = "",

    sessions     = {},      -- { path, rel, dir, selected }
    analysis     = nil,     -- result of the last Analyze (see analyzeTask)
    task         = nil,     -- coroutine running Analyze or Compact
    task_name    = "",
    phase        = "",      -- label above the progress bar
    progress     = -1.0,    -- 0..1, or <0 for an indeterminate bounce
    detail       = "",      -- line under the progress bar
    cancel       = false,
    confirming   = false,
    status       = "",
}

local function saveSettings()
    r.SetExtState(EXT_STATE_SECTION, "handle_sec", tostring(state.handle_sec), true)
    r.SetExtState(EXT_STATE_SECTION, "merge_gap",  tostring(state.merge_gap), true)
    r.SetExtState(EXT_STATE_SECTION, "whole_pct",  tostring(state.whole_pct), true)
    r.SetExtState(EXT_STATE_SECTION, "jobs_max",   tostring(state.jobs_max), true)
    r.SetExtState(EXT_STATE_SECTION, "verify",     state.verify and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "copy_other", state.copy_other and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "include_external", state.include_external and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "compress_audio", state.compress_audio and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "trim_audio", state.trim_audio and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "float_to_24", state.float_to_24 and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "drop_channels", state.drop_channels and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "discard_inactive", state.discard_inactive and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "trim_video", state.trim_video and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "reencode_video", state.reencode_video and "1" or "0", true)
    r.SetExtState(EXT_STATE_SECTION, "logging",    state.logging and "1" or "0", true)
end

local function loadSettings()
    local function num(key, fallback)
        if not r.HasExtState(EXT_STATE_SECTION, key) then return fallback end
        return tonumber(r.GetExtState(EXT_STATE_SECTION, key)) or fallback
    end
    local function bool(key, fallback)
        if not r.HasExtState(EXT_STATE_SECTION, key) then return fallback end
        return r.GetExtState(EXT_STATE_SECTION, key) == "1"
    end
    state.handle_sec = math.max(MIN_HANDLE_SEC, num("handle_sec", DEFAULT_HANDLE_SEC))
    state.merge_gap  = num("merge_gap",  DEFAULT_MERGE_GAP_SEC)
    state.whole_pct  = math.floor(num("whole_pct", DEFAULT_WHOLE_PCT))
    state.jobs_max  = math.max(1, math.min(state.cpu_cores, math.floor(num("jobs_max",  DEFAULT_PARALLEL_JOBS))))
    state.verify     = bool("verify",     DEFAULT_VERIFY)
    state.copy_other = bool("copy_other", DEFAULT_COPY_OTHER)
    state.include_external = bool("include_external", DEFAULT_INCLUDE_EXTERNAL)
    state.compress_audio = bool("compress_audio", DEFAULT_COMPRESS_AUDIO)
    state.trim_audio = bool("trim_audio", DEFAULT_TRIM_AUDIO)
    state.float_to_24 = bool("float_to_24", DEFAULT_FLOAT_TO_24)
    state.drop_channels = bool("drop_channels", DEFAULT_DROP_CHANNELS)
    state.discard_inactive = bool("discard_inactive", DEFAULT_DISCARD_INACTIVE_TAKES)
    state.trim_video = bool("trim_video", DEFAULT_TRIM_VIDEO)
    state.reencode_video = bool("reencode_video", DEFAULT_REENCODE_VIDEO)
    state.logging   = bool("logging",    ENABLE_DEBUG_LOG)
    ENABLE_DEBUG_LOG = state.logging
    state.ffmpeg     = r.GetExtState(EXT_STATE_SECTION, FFMPEG_EXT_KEY)
end


--==== Discovery ====--

-- Every .rpp under 'root' (recursively), skipping 'skipDir' if given. Only names
-- ending in .rpp, so backups (.rpp-bak) and proxies (.rpp-PROX) are excluded.
local function findSessions(root, skipDir)
    local out = {}
    local skipKey = skipDir and skipDir ~= "" and pathKey(skipDir) or nil
    local function walk(dir)
        if skipKey and pathKey(dir) == skipKey then return end
        for _, f in ipairs(ListFiles(dir)) do
            if f:lower():match("%.rpp$") then
                local p = normPath(joinPath(dir, f))
                out[#out + 1] = { path = p, dir = dirOf(p), rel = relUnder(p, root) or p, selected = true }
            end
        end
        for _, d in ipairs(ListSubdirs(dir)) do walk(joinPath(dir, d)) end
    end
    r.EnumerateFiles(root, -1)          -- drop REAPER's cached listing
    r.EnumerateSubdirectories(root, -1)
    walk(root)
    table.sort(out, function(a, b) return a.rel:lower() < b.rel:lower() end)
    return out
end

-- Every file under 'root' as normalised paths, skipping folder 'skipDir'.
local function walkAllFiles(root, onFile, skipDir)
    local seen = 0
    local skipKey = skipDir and skipDir ~= "" and pathKey(skipDir) or nil
    local function walk(dir)
        if skipKey and pathKey(dir) == skipKey then return end
        for _, f in ipairs(ListFiles(dir)) do
            onFile(normPath(joinPath(dir, f)))
            seen = seen + 1
            if seen % 200 == 0 then coroutine.yield() end
        end
        for _, d in ipairs(ListSubdirs(dir)) do
            walk(joinPath(dir, d))
            coroutine.yield()
        end
    end
    walk(root)
end


--==== Analyze ====--

-- Where a source-side file lands in the archive: mirrored under the destination,
-- or under "_external\<drive>\..." when it lives outside the source folder.
local function destPathFor(A, P)
    local rel = relUnder(P, A.src_root)
    if rel then return joinPath(A.dest_root, rel) end
    local drive, rest
    if WIN then
        drive = P:match("^(%a):") or "UNC"
        rest = P:match("^%a:[\\/](.*)$") or (P:gsub("^[\\/]+", ""))
    else
        drive, rest = "root", P:sub(2)
    end
    return joinPath(joinPath(A.dest_root, "_external"), drive .. SEP .. rest)
end

-- Claim an output path, adding _2, _3... if something else already claimed it.
local function claimDest(A, p)
    local candidate, n = p, 1
    while A.dest_taken[pathKey(candidate)] do
        n = n + 1
        local dir, stem, ext = dirOf(p), stemOf(p), p:match("(%.[^%.\\/]+)$") or ""
        candidate = joinPath(dir, ("%s_%d%s"):format(stem, n, ext))
    end
    A.dest_taken[pathKey(candidate)] = true
    return candidate
end

-- Pick the encoder for a WAV, or nil (+reason) if it should be copied unchanged.
-- compress false: WAV again, in the same sample format.
local function chooseCodec(info, compress)
    if compress == false then
        if (info.kind == "int" and info.bits <= 32) or (info.kind == "float" and info.bits == 32) then
            return "wav"
        end
    elseif info.kind == "int" and info.bits <= 24 and info.channels <= 8 then
        return "flac"
    elseif info.kind == "int" and info.bits <= 32 then
        return "wavpack"   -- 32-bit int, or more channels than FLAC allows
    elseif info.kind == "float" and info.bits == 32 then
        return "wavpack"   -- FLAC can't store float; WavPack can, losslessly
    end
    return nil, ("unsupported sample format (%s, %d-bit)"):format(info.kind, info.bits)
end

-- Sample format used when comparing original and encoded audio. Both sides are
-- decoded to the same PCM layout, which for 16/24/32-bit equals the WAV's own
-- bytes, so the head/tail check can read the original file directly.
local function pcmFormat(info)
    if info.kind == "float" then return "f32le" end
    if info.bits <= 8 then return "s16le", true end   -- 8-bit: no raw byte compare
    if info.bits <= 16 then return "s16le" end
    if info.bits <= 24 then return "s24le" end
    return "s32le"
end

--==== Reversed and section sources ====--
-- A take's source can be a <SOURCE SECTION> wrapping the file. Its MODE (checked
-- by rendering in REAPER 7):
--   bit 1 (1) set: the whole file is played; STARTPOS and LENGTH are ignored
--                  (they are left over from when the item was made).
--   bit 2 (2) set: played backwards.
-- So MODE 3 is what REAPER writes for a reversed item (the whole file
-- backwards), MODE 0 a section of the file [STARTPOS, STARTPOS + LENGTH], and
-- MODE 2 that section backwards. A section (MODE 0/2) always crossfades its
-- last OVERLAP seconds into its start, looped or not; a looped take loops
-- inside the section; a take that isn't looped is silent outside it. The
-- whole-file modes have no crossfade. The take's SOFFS, stretch marker source
-- positions and take markers count in section time: from the section's start,
-- or from its end when it plays backwards.

local function sectionInfo(sec)
    local mode = sec.mode or 0
    return mode % 2 == 1, (mode // 2) % 2 == 1, mode
end

-- Why a section can't be trimmed, or nil if it can.
local function sectionProblem(sec, dur)
    local wholeFile, _, mode = sectionInfo(sec)
    if mode < 0 or mode > 3 or mode ~= math.floor(mode) then
        return ("a section source has a mode REAPER isn't known to write (%s)"):format(tostring(sec.mode))
    end
    if wholeFile then return nil end
    local S, L = sec.startpos, sec.length
    if not S or not L or not sec.startpos_line or not sec.length_line then
        return "a section source has no STARTPOS or LENGTH"
    end
    if S < -1e-6 or L <= 0 or S + L > dur + 1e-6 then
        return ("a section (%.3f s from %.3f s) reaches outside the file"):format(L, S)
    end
    return nil
end

-- How one take of a section source is trimmed. 's', 'e' is the stretch of
-- section time it plays (takeSourceRange). Returns a plan, or nil and why the
-- file must be kept whole. The plan holds the file times the take plays
-- (fs, fe), the stretch the trimmed file must keep (keep_s, keep_e), and how
-- the session is rewritten:
--   "file"   (whole-file modes): SOFFS, stretch markers and take markers move
--            by what's cut from the start, or from the end when reversed.
--   "full"   (a section the take loops in, or plays into its end crossfade):
--            the whole section (and around it, the crossfade's length) is
--            kept; only STARTPOS moves.
--   "narrow" (any other section): the section shrinks to what the take plays
--            plus the handles, inside the old section; STARTPOS and LENGTH
--            change and the take's times move to match.
local function sectionTakePlan(tk, sec, s, e, dur, sessRel)
    local eps = 1e-6
    local wholeFile, reversed = sectionInfo(sec)
    local lo, hi = 0, dur
    if not wholeFile then lo, hi = sec.startpos, sec.startpos + sec.length end
    local L = hi - lo
    local ov = math.max(0, sec.overlap or 0)
    local plan = { reversed = reversed, lo = lo, hi = hi }
    local function full()
        plan.kind = "full"
        plan.keep_s, plan.keep_e = math.max(0, lo - ov), math.min(dur, hi + ov)
        plan.fs, plan.fe = plan.keep_s, plan.keep_e
        return plan
    end
    if s < -eps or e > L + eps then
        if not tk.loop then
            s, e = math.max(0, s), math.min(L, e)
        elseif wholeFile then
            return nil, ("a looped %s take plays %.3f s past the file's %s (in %s)"):format(
                reversed and "reversed" or "section", (s < -eps) and -s or (e - L),
                (s < -eps) and "start" or "end", sessRel)
        else
            return full()
        end
    end
    if not wholeFile and e > L - ov - eps then return full() end
    if e - s <= eps then return nil, "a take plays only outside its section" end
    if reversed then plan.fs, plan.fe = hi - e, hi - s else plan.fs, plan.fe = lo + s, lo + e end
    plan.kind = wholeFile and "file" or "narrow"
    plan.keep_s, plan.keep_e = plan.fs, plan.fe
    return plan
end

-- The source spans [s, e] (seconds) the takes using 'm' play, clamped to the
-- file's 'dur'. Sets m.whole_reason when the file must not be trimmed (any
-- reference other than a plain take of an 'stype' source, or a looped take
-- that wraps). Each take gets range_s/range_e. Returns the list of spans.
local function takeSpans(A, m, dur, stype)
    local eps = 1e-6
    local spans = {}

    local function keepWhole(reason)
        if not m.whole_reason then m.whole_reason = reason end
    end

    for _, ref in ipairs(m.refs) do
        local tk = ref.take
        if ref.stype == "RS5K" then
            -- RS5K's start/end/loop settings are fractions of the sample's length.
            keepWhole("loaded in RS5K (samples are never trimmed)")
        elseif ref.stype ~= stype then
            keepWhole("referenced by a " .. ref.stype .. " source")
        elseif not tk then
            keepWhole("referenced outside an item")
        elseif ref.in_section and (stype ~= "WAVE" or ref.section_nested) then
            keepWhole(stype ~= "WAVE" and ("used by a reversed or section " .. stype:lower() .. " source")
                or "inside more than one section (or another wrapping source)")
        elseif ref.section and sectionProblem(ref.section, dur) then
            keepWhole(sectionProblem(ref.section, dur))
        elseif not tk.soffs_line then
            keepWhole("a take has no SOFFS line")
        elseif not tk.rate or tk.rate <= 0 then
            keepWhole("a take has an invalid playrate")
        elseif ref.section then
            local s, e = takeSourceRange(tk, ref.session.parsed.lines)
            local plan, why = sectionTakePlan(tk, ref.section, s, e, dur, ref.session.rel)
            if not plan then
                keepWhole(why)
            else
                tk.sec_plan = plan
                tk.range_s, tk.range_e = plan.fs, plan.fe
                spans[#spans + 1] = { plan.keep_s, plan.keep_e }
            end
        else
            local s, e = takeSourceRange(tk, ref.session.parsed.lines)
            if ref.mode == "relinked" and (s < -0.001 or e > dur + 0.001) and not tk.loop then
                -- An item that reaches beyond its file usually means the name
                -- matched a different (shorter) recording.
                A.warnings[#A.warnings + 1] = ("Relinked by name, but a take in %s reads %.3f s outside %s " ..
                    "- the match may be a different recording."):format(ref.session.rel,
                    math.max(-s, e - dur), Basename(m.path))
            end
            if s < -eps or e > dur + eps then
                if tk.loop then
                    -- A looped take wraps to the file's start; a trimmed file
                    -- would wrap to the wrong audio, so keep it whole.
                    keepWhole(("a looped take plays %.3f s past the file's %s (in %s)"):format(
                        (s < -eps) and -s or (e - dur), (s < -eps) and "start" or "end", ref.session.rel))
                end
                s, e = math.max(0, s), math.min(dur, e)
            end
            if e - s <= eps and not m.whole_reason then
                keepWhole("a take plays only outside the file")
            end
            tk.range_s, tk.range_e = s, e
            spans[#spans + 1] = { s, e }
        end
    end
    return spans
end

-- Pad spans by the handles, sort them, and join those closer than the merge gap.
local function mergeSpans(A, spans, dur)
    local H, G = A.handle_sec, A.merge_gap
    local padded = {}
    for _, sp in ipairs(spans) do
        padded[#padded + 1] = { math.max(0, sp[1] - H), math.min(dur, sp[2] + H) }
    end
    table.sort(padded, function(a, b) return a[1] < b[1] end)
    local merged = {}
    for _, p in ipairs(padded) do
        local last = merged[#merged]
        if last and p[1] <= last[2] + G then
            if p[2] > last[2] then last[2] = p[2] end
        else
            merged[#merged + 1] = { p[1], p[2] }
        end
    end
    return merged
end

-- Plan the segments of one convertible source from the takes that play it.
local function planSegments(A, m)
    local info, sr = m.info, m.info.srate
    local dur = info.duration
    local eps = 1e-6
    local spans = takeSpans(A, m, dur, "WAVE")

    local frames = info.frames
    local function wholeSegment()
        return { { sf = 0, ef = frames, whole = true } }
    end

    local segs
    if not A.trim_audio and not m.whole_reason then m.whole_reason = "trimming audio is off" end
    if m.whole_reason or #spans == 0 then
        if not m.whole_reason then m.whole_reason = "no takes play it" end
        segs = wholeSegment()
    else
        local merged = mergeSpans(A, spans, dur)
        segs = {}
        local keptFrames = 0
        for _, mg in ipairs(merged) do
            local sf = math.max(0, math.floor(mg[1] * sr))
            local ef = math.min(frames, math.ceil(mg[2] * sr))
            if ef > sf then
                segs[#segs + 1] = { sf = sf, ef = ef }
                keptFrames = keptFrames + (ef - sf)
            end
        end
        if #segs == 0 or keptFrames >= frames * (A.whole_pct / 100) then
            m.whole_reason = ("trimming would keep %.0f%% of the file"):format(100 * keptFrames / frames)
            segs = wholeSegment()
        end
    end

    -- Every take must sit inside exactly one segment (it always does, because
    -- the segments are padded unions of the takes; this is a safety net).
    for _, ref in ipairs(m.refs) do
        local tk = ref.take
        if tk and tk.range_s then
            tk.seg = nil
            for _, sg in ipairs(segs) do
                if sg.sf / sr <= tk.range_s + eps and tk.range_e <= sg.ef / sr + eps then
                    tk.seg = sg
                    break
                end
            end
            if not tk.seg then
                m.whole_reason = "internal: a take did not fit any segment"
                segs = wholeSegment()
                for _, ref2 in ipairs(m.refs) do if ref2.take then ref2.take.seg = segs[1] end end
                break
            end
        end
    end
    for _, ref in ipairs(m.refs) do
        if ref.take and not ref.take.seg then ref.take.seg = segs[1] end
    end
    m.segs = segs
end

-- The channels (1-based) a take's channel mode plays from an nch-channel file:
-- 3..66 is one channel (mode - 2), 67 and up a stereo pair starting at
-- (mode - 66). nil for normal (0), reverse stereo (1), mono downmix (2), or a
-- mode that points past the file's channels: those may play every channel.
local function chanmodeChannels(mode, nch)
    mode = mode or 0
    if mode >= 3 and mode <= 66 then
        local c = mode - 2
        if c <= nch then return { c } end
    elseif mode >= 67 then
        local c = mode - 66
        if c + 1 <= nch then return { c, c + 1 } end
    end
    return nil
end

-- With "Drop unused channels in poly files" on: each trimmed piece of a poly
-- file keeps only the channels the takes in that piece play (in their original
-- order), so a take in normal mode stops channels being dropped only in its own
-- piece. Sets sg.keep (list of 1-based channels) and sg.chan_index (old channel
-- -> new channel) on each piece that drops channels, and m.poly when any does.
-- The codec is chosen again for the widest piece (FLAC holds up to 8 channels).
local function planChannels(A, m)
    m.poly = nil
    for _, sg in ipairs(m.segs) do sg.keep, sg.chan_index = nil, nil end
    local nch = m.info.channels
    if not A.drop_channels or nch < 2 then return end
    local used, all = {}, {}            -- per piece: channels used / plays every channel
    for _, ref in ipairs(m.refs) do
        local tk = ref.take
        if ref.stype ~= "WAVE" or not tk then return end          -- RS5K, or not in an item
        local sg = tk.seg or m.segs[1]
        local chans = chanmodeChannels(tk.chanmode, nch)
        if chans then
            used[sg] = used[sg] or {}
            for _, c in ipairs(chans) do used[sg][c] = true end
        else
            all[sg] = true                                          -- may play every channel
        end
    end
    local widest = 0
    for _, sg in ipairs(m.segs) do
        local keep, index = {}, {}
        if used[sg] and not all[sg] then
            for c = 1, nch do
                if used[sg][c] then keep[#keep + 1] = c; index[c] = #keep end
            end
        end
        if #keep > 0 and #keep < nch then
            sg.keep, sg.chan_index = keep, index
            m.poly = true
            log("[analyze] %s %d-%d: keeping channels %s of %d", m.path, sg.sf, sg.ef, table.concat(keep, ","), nch)
        end
        widest = math.max(widest, sg.keep and #sg.keep or nch)
    end
    if m.poly and m.codec ~= "flac24" and m.codec ~= "wav" then
        local info = {}
        for k, v in pairs(m.info) do info[k] = v end
        info.channels = widest
        m.codec = chooseCodec(info, A.compress_audio) or m.codec
    end
end

-- ffmpeg filter that keeps a piece's channels (an exact channel copy), or nil.
-- 'width' pads it with silent channels up to that many (for joining pieces).
local function chanFilter(sg, width)
    if not sg.keep then return nil end
    local map = {}
    for i, c in ipairs(sg.keep) do map[#map + 1] = ("c%d=c%d"):format(i - 1, c - 1) end
    width = math.max(width or 0, #sg.keep)
    for i = #sg.keep + 1, width do map[#map + 1] = ("c%d=0*c0"):format(i - 1) end
    return ("pan=%dc|%s"):format(width, table.concat(map, "|"))
end

-- "channels 1, 2, 3 of 6" for messages, or nil.
local function chanText(m, sg)
    if not sg.keep then return nil end
    return ("channel%s %s of %d"):format(#sg.keep > 1 and "s" or "", table.concat(sg.keep, ", "), m.info.channels)
end

-- The codec as recorded in the progress file (with the piece's channels).
local function progressCodec(m, sg)
    return m.codec .. (sg.keep and ("@ch" .. table.concat(sg.keep, ",")) or "")
end

-- Output names, once the codec is final: no suffix when the source becomes a single file.
local function nameSegments(A, m)
    local ext = CODEC_FILE[m.codec].ext
    local base = destPathFor(A, m.path)
    local dir, stem = dirOf(base), stemOf(base)
    for k, sg in ipairs(m.segs) do
        local name = (#m.segs == 1) and (stem .. ext) or ("%s_s%02d%s"):format(stem, k, ext)
        sg.out_path = claimDest(A, joinPath(dir, name))
        sg.part_path = sg.out_path .. ".part"
        sg.index = k
    end
end

--==== Background ffmpeg jobs ====--

local function shQuote(p)   return "'" .. p:gsub("'", "'\\''") .. "'" end
-- A batch file needs a path's percent signs doubled.
local function q(p) return WIN and ('"' .. p:gsub("%%", "%%%%") .. '"') or shQuote(p) end

-- How much a source's job has to read: the kept parts of an audio file (every
-- channel; ffmpeg reads them all), or a video's estimated output. Jobs start
-- biggest first, so a long one doesn't start last and run on alone at the end.
local function jobWeight(m)
    if m.kind == "video" then return m.work_bytes or m.size or 0 end
    local w = 0
    for _, sg in ipairs(m.segs or {}) do
        if sg.sf and sg.ef and m.info and m.info.block_align then w = w + (sg.ef - sg.sf) * m.info.block_align end
    end
    return (w > 0) and w or (m.size or 0)
end

-- Sorts jobs (each with .media) biggest first; equal weights keep their order.
local function sortJobsBiggestFirst(jobs)
    for i, job in ipairs(jobs) do job.order, job.weight = i, jobWeight(job.media) end
    table.sort(jobs, function(a, b)
        if a.weight ~= b.weight then return a.weight > b.weight end
        return a.order < b.order
    end)
end

-- A job runs its commands in order from a script, logging ffmpeg's errors to
-- job.log. When it ends it writes "ok", or "fail <step> <exit code>", to
-- job.done. The status is written to a temporary file that is then renamed, so
-- the poller never sees the file before its content is there.
local function newJob(jobDir, prefix, idx)
    local base = joinPath(jobDir, ("%s%03d"):format(prefix, idx))
    return { idx = idx, script = base .. (WIN and ".bat" or ".sh"), done = base .. ".done", log = base .. ".log",
             steps = {} }
end

-- cmds: { cmd = <command line>, what = <what it does, for messages>, stage = "convert"|"verify" }.
local function jobScript(job, cmds)
    local body, tmp = {}, job.done .. ".tmp"
    job.steps = cmds
    if WIN then
        body[#body + 1] = "@echo off"
        body[#body + 1] = "chcp 65001 >nul"
        for k, c in ipairs(cmds) do
            body[#body + 1] = ("set STEP=%d"):format(k)
            body[#body + 1] = ("%s 2%s %s || goto fail"):format(c.cmd, k == 1 and ">" or ">>", q(job.log))
        end
        body[#body + 1] = ("(echo ok)> %s"):format(q(tmp))
        body[#body + 1] = ("move /y %s %s >nul"):format(q(tmp), q(job.done))
        body[#body + 1] = "exit /b 0"
        body[#body + 1] = ":fail"
        body[#body + 1] = ("(echo fail %%STEP%% %%ERRORLEVEL%%)> %s"):format(q(tmp))
        body[#body + 1] = ("move /y %s %s >nul"):format(q(tmp), q(job.done))
        body[#body + 1] = "exit /b 1"
    else
        body[#body + 1] = "#!/bin/sh"
        for k, c in ipairs(cmds) do
            body[#body + 1] = ('%s 2%s %s || { rc=$?; echo "fail %d $rc" > %s; mv -f %s %s; exit 1; }')
                :format(c.cmd, k == 1 and ">" or ">>", q(job.log), k, q(tmp), q(tmp), q(job.done))
        end
        body[#body + 1] = ("echo ok > %s && mv -f %s %s"):format(q(tmp), q(tmp), q(job.done))
    end
    job.text = table.concat(body, WIN and "\r\n" or "\n") .. (WIN and "\r\n" or "\n")
end

-- A job's status: nil while it runs, else { ok = true } or
-- { ok = false, step = <index into job.steps>, code = <exit code> }.
local function jobResult(job)
    local s = readFile(job.done)
    if not s then return nil end
    if s:find("ok", 1, true) then return { ok = true } end
    if not s:find("fail", 1, true) then return nil end    -- not written yet
    local step, code = s:match("fail%s+(%d+)%s+(%-?%d+)")
    return { ok = false, step = tonumber(step), code = tonumber(code) }
end

-- The last few lines ffmpeg wrote to a job's log, on one line.
local function logExcerpt(path, maxLines)
    local lines = {}
    for l in (readFile(path) or ""):gmatch("[^\r\n]+") do
        if l:find("%S") then lines[#lines + 1] = l end
    end
    if #lines == 0 then return "ffmpeg printed no error message." end
    local first = math.max(1, #lines - (maxLines or 3) + 1)
    return "ffmpeg said: " .. table.concat(lines, " / ", first)
end

-- Why a job's script stopped: which step, its exit code, and ffmpeg's message.
local function stepFailure(job, res)
    local st = res.step and job.steps[res.step]
    return ("%s stopped with exit code %s. %s"):format(st and st.what or "ffmpeg",
        res.code and tostring(res.code) or "?", logExcerpt(job.log)), st and st.stage or "convert"
end

local function startJobScript(job)
    os.remove(job.done)
    os.remove(job.done .. ".tmp")
    if not writeFile(job.script, job.text) then
        return false, "could not write " .. job.script
    end
    -- cmd.exe strips the outermost quote pair, so the quoted path is wrapped again.
    local cmd = WIN and ('cmd.exe /C ""' .. job.script .. '""') or ("/bin/sh " .. shQuote(job.script))
    r.ExecProcess(cmd, -2)    -- -2: don't wait, run minimised
    return true
end

local function newJobDir(prefix)
    local tmp = os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"
    local dir = joinPath(tmp, ("%s_%d"):format(prefix, os.time()))
    r.RecursiveCreateDirectory(dir, 0)
    return dir
end


--==== Float peak scan ====--
-- With "float to 24-bit" on, ffmpeg's astats reads each 32-bit float source once,
-- over only the parts that will be kept (peaks in trimmed-away audio don't count).
-- It reports the peak and the bit depth in use. Measured with ffmpeg: a bit
-- depth of 24 or less means every sample already sits on the 24-bit grid, so
-- 24-bit FLAC holds it exactly.

local function scanKey(m)
    local parts = { m.path, tostring(m.size) }
    for _, sg in ipairs(m.segs) do
        parts[#parts + 1] = sg.sf .. "-" .. sg.ef .. (sg.keep and ("@" .. table.concat(sg.keep, ",")) or "")
    end
    return table.concat(parts, "|")
end

local function buildScanJob(A, m, jobDir, idx)
    local job = newJob(jobDir, "scan", idx)
    job.media = m
    local ff = q(A.ffmpeg) .. " -hide_banner -nostdin -nostats -v info"
    local stats = "astats=measure_perchannel=none:measure_overall=Peak_level+Bit_depth"
    -- Only the channels each piece keeps are measured. Pieces keeping fewer
    -- channels are padded with silence so they can be joined (silence changes
    -- neither the peak nor the bit depth).
    local width = 0
    for _, sg in ipairs(m.segs) do width = math.max(width, sg.keep and #sg.keep or m.info.channels) end
    local cmds = {}
    local what = "measuring the peak of " .. Basename(m.path)
    if #m.segs == 1 and m.segs[1].sf == 0 and m.segs[1].ef >= m.info.frames then
        local pick = chanFilter(m.segs[1])
        cmds[1] = { cmd = ('%s -i %s -af "%s" -f null -'):format(ff, q(m.path), pick and (pick .. "," .. stats) or stats),
            what = what }
    else
        -- The kept parts, cut sample-exactly and joined, as one stream per pass.
        for first = 1, #m.segs, SEGS_PER_PASS do
            local last = math.min(#m.segs, first + SEGS_PER_PASS - 1)
            local n = last - first + 1
            local graph, parts = {}, {}
            if n > 1 then
                local ins = {}
                for k = first, last do ins[#ins + 1] = ("[i%d]"):format(k) end
                graph[#graph + 1] = ("[0:a]asplit=%d%s"):format(n, table.concat(ins))
            end
            for k = first, last do
                local sg = m.segs[k]
                -- (a piece keeping every channel is already the widest)
                local pick = chanFilter(sg, width)
                graph[#graph + 1] = ("%satrim=start_sample=%d:end_sample=%d%s[c%d]")
                    :format(n > 1 and ("[i%d]"):format(k) or "[0:a]", sg.sf, sg.ef, pick and ("," .. pick) or "", k)
                parts[#parts + 1] = ("[c%d]"):format(k)
            end
            graph[#graph + 1] = ("%sconcat=n=%d:v=0:a=1,%s"):format(table.concat(parts), n, stats)
            cmds[#cmds + 1] = { cmd = ('%s -i %s -filter_complex "%s" -f null -')
                :format(ff, q(m.path), table.concat(graph, ";")), what = what }
        end
    end
    jobScript(job, cmds)
    return job
end

-- Peak (dBFS) and bit depth over every pass of a finished scan, or nil + reason.
local function readScan(job, res)
    if not res.ok then return nil, (stepFailure(job, res)) end
    local text = readFile(job.log) or ""
    local peak, depth, nPeak, nDepth = -math.huge, 0, 0, 0
    for v in text:gmatch("Peak level dB:%s*(%S+)") do
        nPeak = nPeak + 1
        local x = tonumber(v)
        if not x then x = v:match("^%-inf") and -math.huge or math.huge end   -- -inf: silence; nan: unsafe
        peak = math.max(peak, x)
    end
    for v in text:gmatch("Bit depth:%s*([%d/]+)") do
        nDepth = nDepth + 1
        for d in v:gmatch("%d+") do depth = math.max(depth, tonumber(d)) end
    end
    if nPeak == 0 or nDepth == 0 then return nil, "no level statistics in ffmpeg's output" end
    return peak, depth
end

local function applyScan(m, peak, depth)
    m.peak_db = peak
    if peak > 0 then
        m.float_note = ("kept as float: peaks reach %+.2f dBFS"):format(peak)
    elseif depth <= 24 and peak < 0 then
        m.codec, m.exact24 = "flac24", true
        m.float_note = "saved as 24-bit, lossless: every sample is already on the 24-bit grid"
    else
        m.codec, m.reduced24 = "flac24", true
        m.float_note = ("saved as 24-bit (peak %.2f dBFS)"):format(peak)
    end
end

-- Scan the float sources and switch the ones that qualify to 24-bit FLAC.
-- Returns false if cancelled.
local function scanFloats(A, floats)
    local todo = {}
    for _, m in ipairs(floats) do
        local c = state.scan_cache[scanKey(m)]
        if c then applyScan(m, c.peak, c.depth) else todo[#todo + 1] = m end
    end
    log("[scan] %d float source(s), %d already scanned", #floats, #floats - #todo)
    if #todo == 0 then return true end

    A.ffmpeg = GetExternalExePath(EXT_STATE_SECTION, FFMPEG_EXT_KEY, "ffmpeg", "Locate ffmpeg", not HEADLESS)
    if not A.ffmpeg then
        A.warnings[#A.warnings + 1] = "ffmpeg wasn't found, so float sources couldn't be checked for " ..
            "peaks over 0 dBFS. They stay 32-bit float."
        return true
    end
    state.ffmpeg = A.ffmpeg

    local jobDir = newJobDir("jrope_compact_scan")
    local jobs = {}
    for i, m in ipairs(todo) do jobs[i] = buildScanJob(A, m, jobDir, i) end
    sortJobsBiggestFirst(jobs)
    local nextJob, running, finished = 1, {}, 0
    state.phase, state.progress = "Checking float sources for peaks over 0 dBFS...", 0
    while finished < #jobs do
        while not state.cancel and #running < math.max(1, state.jobs_max) and nextJob <= #jobs do
            local job = jobs[nextJob]
            nextJob = nextJob + 1
            local ok, err = startJobScript(job)
            if ok then
                running[#running + 1] = job
            else
                A.warnings[#A.warnings + 1] = ("Couldn't check %s (%s). It stays 32-bit float."):format(job.media.path, err)
                finished = finished + 1
            end
        end
        if state.cancel and #running == 0 then break end
        for k = #running, 1, -1 do
            local job = running[k]
            local res = jobResult(job)
            if res then
                table.remove(running, k)
                local peak, depth = readScan(job, res)
                if peak then
                    state.scan_cache[scanKey(job.media)] = { peak = peak, depth = depth }
                    applyScan(job.media, peak, depth)
                    log("[scan] %s: peak %.3f dBFS, bit depth %d -> %s", job.media.path, peak, depth, job.media.codec)
                else
                    A.warnings[#A.warnings + 1] = ("Couldn't check %s for peaks (%s). It stays 32-bit float.")
                        :format(job.media.path, depth)
                end
                for _, p in ipairs({ job.script, job.done, job.log }) do os.remove(p) end
                finished = finished + 1
            end
        end
        state.progress = finished / #jobs
        state.detail = ("%d of %d float sources"):format(finished, #jobs)
        coroutine.yield("frame")
    end
    return not state.cancel
end

--==== Video ====--
-- MP4/MOV sources are trimmed like audio, but their video and sound are copied,
-- not re-encoded (unless "Re-encode video" is on). A copied piece must start on
-- a keyframe, so each piece starts at the keyframe before its handle, and
-- everything in it plays at (source time - that keyframe's time). REAPER reads
-- the piece's timestamps, including the sound's (checked by rendering original
-- and trimmed items and null-testing them), so the takes line up exactly.
-- Analyze reads each file's streams and, for every place a piece could start,
-- the keyframe at or before it (one short read each, with ffprobe).

-- What the report and window call the processed video.
local function videoLabel(A)
    return A.trim_video and "Trimmed video" or "Re-encoded video"
end

-- How video pieces are made, as recorded in the progress file.
local function videoCodecKey(A)
    if not A.reencode_video then return "vcopy" end
    return ("venc-%s-q%d"):format(VIDEO_H265 and "h265" or "h264", VIDEO_QUALITY)
end

-- ffprobe, from beside ffmpeg or found like ffmpeg.
local function findFFprobe(ffmpeg)
    local dir, name = (ffmpeg or ""):match("^(.*[\\/])([^\\/]+)$")
    if dir then
        local p = dir .. (name:gsub("ffmpeg", "ffprobe"))
        if p ~= ffmpeg and fileExists(p) then return p end
    end
    return GetExternalExePath(EXT_STATE_SECTION, FFPROBE_EXT_KEY, "ffprobe", "Locate ffprobe", not HEADLESS)
end

-- Where each piece could start: every take's start, less the handle and the
-- margin, rounded down to 0.1 s. The keyframe at or before each is looked up.
local function videoProbeTargets(A, m)
    local targets, seen = { 0 }, { [0] = true }
    if not A.trim_video then return targets end   -- re-encoded whole: no piece starts to look up
    for _, ref in ipairs(m.refs) do
        local tk = ref.take
        if ref.stype == "VIDEO" and tk and tk.soffs_line and tk.rate and tk.rate > 0 and not ref.in_section then
            local s = takeSourceRange(tk, ref.session.parsed.lines)
            local key = math.floor(math.max(0, s - A.handle_sec - VIDEO_MARGIN_SEC) * 10)
            if not seen[key] then seen[key] = true; targets[#targets + 1] = key end
        end
    end
    table.sort(targets)
    return targets   -- tenths of a second
end

local function buildVideoProbeJob(A, m, jobDir, idx)
    local job = newJob(jobDir, "vprobe", idx)
    job.media = m
    local base = job.script:gsub("%.%a+$", "")
    job.info_out = base .. ".info.txt"
    job.kf_outs = {}
    local fp = q(A.ffprobe) .. " -hide_banner -v error"
    local what = "reading the streams of " .. Basename(m.path)
    local cmds = { {
        cmd = ('%s -show_entries "format=duration,start_time:format_tags=creation_time:' ..
            'stream=index,codec_type,codec_name,pix_fmt,width,height,time_base,start_pts:' ..
            'stream_disposition=attached_pic" -of flat -o %s %s'):format(fp, q(job.info_out), q(m.path)),
        what = what } }
    -- "T%+#1" seeks to the keyframe at or before T and reads that one packet.
    -- A batch file needs its percent signs doubled.
    local pct = WIN and "%%" or "%"
    local targets = videoProbeTargets(A, m)
    for first = 1, #targets, KEYFRAME_PROBES_PER_CMD do
        local parts = {}
        for k = first, math.min(#targets, first + KEYFRAME_PROBES_PER_CMD - 1) do
            parts[#parts + 1] = ("%d.%d"):format(targets[k] // 10, targets[k] % 10) .. pct .. "+#1"
        end
        local out = ("%s.kf%d.txt"):format(base, #job.kf_outs + 1)
        job.kf_outs[#job.kf_outs + 1] = out
        cmds[#cmds + 1] = {
            cmd = ('%s -select_streams v:0 -show_entries packet=pts,size,flags -read_intervals "%s" ' ..
                '-of csv=p=0 -o %s %s'):format(fp, table.concat(parts, ","), q(out), q(m.path)),
            what = "finding the keyframes of " .. Basename(m.path) }
    end
    jobScript(job, cmds)
    return job
end

-- The facts Analyze needs from a finished probe, or nil + reason.
local function readVideoProbe(job, res)
    if not res.ok then return nil, (stepFailure(job, res)) end
    local text = readFile(job.info_out)
    if not text then return nil, "ffprobe wrote no stream information" end
    local kv = {}
    for k, v in text:gmatch("([%w_%.]+)=([^\r\n]*)") do kv[k] = v:gsub('^"(.*)"$', "%1") end
    local P = { duration = tonumber(kv["format.duration"]), start = tonumber(kv["format.start_time"]) or 0,
                creation = kv["format.tags.creation_time"], audio = 0 }
    local i = 0
    while kv[("streams.stream.%d.index"):format(i)] do
        local pre = ("streams.stream.%d."):format(i)
        local ctype = kv[pre .. "codec_type"]
        if ctype == "video" and not P.vcodec then
            if kv[pre .. "disposition.attached_pic"] == "1" then return nil, "its first video stream is a cover picture" end
            P.vcodec, P.pix_fmt = kv[pre .. "codec_name"], kv[pre .. "pix_fmt"] or ""
            P.width, P.height = tonumber(kv[pre .. "width"]), tonumber(kv[pre .. "height"])
            local num, den = (kv[pre .. "time_base"] or ""):match("^(%d+)/(%d+)$")
            P.tb_num, P.tb_den = tonumber(num), tonumber(den)
            P.vstart_pts = tonumber(kv[pre .. "start_pts"]) or 0
        elseif ctype == "audio" then
            P.audio = P.audio + 1
        end
        i = i + 1
    end
    if not P.vcodec then return nil, "no video stream" end
    if not P.duration or P.duration <= 0 then return nil, "no duration" end
    if not P.tb_num or P.tb_den == 0 then return nil, "no video time base" end
    -- A file whose timeline doesn't start at 0 (some camera MOV/MTS) would need
    -- REAPER's offset rules for it; such files are copied whole.
    if math.abs(P.start) > 0.001 then
        return nil, ("its timeline starts at %.3f s, not 0"):format(P.start)
    end
    P.keyframes = {}
    local seen = {}
    for _, out in ipairs(job.kf_outs) do
        for pts, size, flags in (readFile(out) or ""):gmatch("(%-?%d+),(%d+),(%S+)") do
            pts = tonumber(pts)
            if flags:find("K", 1, true) and not seen[pts] then
                seen[pts] = true
                P.keyframes[#P.keyframes + 1] = { pts = pts, size = tonumber(size), t = pts * P.tb_num / P.tb_den }
            end
        end
    end
    table.sort(P.keyframes, function(a, b) return a.pts < b.pts end)
    if #P.keyframes == 0 then return nil, "no keyframes found" end
    if P.creation then P.creation_epoch = IsoUtcToEpoch(P.creation) end
    return P
end

-- Plan the pieces of one video from the takes that play it and its probe P.
-- Returns true, or false + the reason it is copied whole instead.
local function planVideo(A, m, P)
    local dur, eps = P.duration, 1e-6
    m.vinfo = P
    m.codec = videoCodecKey(A)
    local spans = takeSpans(A, m, dur, "VIDEO")
    -- A take that needs the whole file (looped past the end, reversed or a
    -- section): copied as-is, or re-encoded whole on the same timeline.
    local mustWhole = m.whole_reason
    if mustWhole and not A.reencode_video then return false, mustWhole end
    if not mustWhole and #spans == 0 then return false, "no takes play it" end

    local function wholeSegment()
        return { { s = 0, e = dur, sf = 0, ef = -1, to_end = true, whole = true } }
    end

    -- Pieces: each merged span, widened by the margin, starts at the keyframe at
    -- or before it. One that would start at the first keyframe starts at the
    -- file's start instead (no cut, so the sound before that keyframe stays).
    local firstKf = P.keyframes[1]
    local segs = {}
    for _, mg in ipairs(mustWhole and {} or mergeSpans(A, spans, dur)) do
        local target = mg[1] - VIDEO_MARGIN_SEC
        local kf
        for _, k in ipairs(P.keyframes) do
            if k.t <= target + eps then kf = k else break end
        end
        local sg = { s = 0, sf = 0 }
        if kf and kf.pts > firstKf.pts then sg.s, sg.sf, sg.kf_size = kf.t, kf.pts, kf.size end
        sg.e = math.min(dur, mg[2] + VIDEO_MARGIN_SEC)
        sg.to_end = sg.e >= dur - 1e-3
        local last = segs[#segs]
        if last and sg.s <= last.e + eps then
            -- Snapping to keyframes made two pieces overlap: one piece.
            if sg.e > last.e then last.e, last.to_end = sg.e, sg.to_end end
        else
            segs[#segs + 1] = sg
        end
    end
    local kept = 0
    for _, sg in ipairs(segs) do
        sg.ef = sg.to_end and -1 or math.floor(sg.e * 1e6 + 0.5)
        kept = kept + (sg.e - sg.s)
    end
    if mustWhole then
        segs = wholeSegment()
    elseif not A.trim_video then
        -- Re-encoding without trimming: the whole file, on the same timeline,
        -- so no take's offset moves.
        m.whole_reason = "trimming video is off"
        segs = wholeSegment()
    elseif kept >= dur * (A.whole_pct / 100) then
        local why = ("trimming would keep %.0f%% of the file"):format(100 * kept / dur)
        -- Re-encoding still pays off for a file kept whole; copying it doesn't.
        if not A.reencode_video then return false, why end
        m.whole_reason = why
        segs = wholeSegment()
    end

    for _, ref in ipairs(m.refs) do
        local tk = ref.take
        if tk and segs[1].whole then
            tk.seg = segs[1]
        elseif tk then
            tk.seg = nil
            for _, sg in ipairs(segs) do
                if tk.range_s and sg.s <= tk.range_s + eps and tk.range_e <= sg.e + eps then tk.seg = sg; break end
            end
            if not tk.seg then return false, "internal: a take did not fit any piece" end
        end
    end
    for _, sg in ipairs(segs) do
        if P.creation_epoch then sg.date_iso = EpochToIsoUtc(P.creation_epoch + sg.s) end
        sg.est_bytes = m.size * (sg.e - sg.s) / dur
    end
    m.segs = segs
    return true
end

local function nameVideoSegments(A, m)
    local base = destPathFor(A, m.path)
    local dir, stem = dirOf(base), stemOf(base)
    local ext = base:match("(%.[^%.\\/]+)$") or ".mp4"
    for k, sg in ipairs(m.segs) do
        local name = (#m.segs == 1) and (stem .. ext) or ("%s_s%02d%s"):format(stem, k, ext)
        sg.out_path = claimDest(A, joinPath(dir, name))
        sg.part_path = sg.out_path .. ".part"
        sg.index = k
    end
end

-- Probe and plan every trimmable video. A video that can't be read or isn't
-- worth trimming is copied whole. Returns false if cancelled.
local function planVideos(A, videos)
    local function copyWhole(m, why)
        m.kind, m.copy_reason, m.segs, m.codec = "copy", why, nil, nil
        m.dest = claimDest(A, destPathFor(A, m.path))
        log("[video] copied whole: %s (%s)", m.path, why)
    end
    A.ffmpeg = A.ffmpeg or GetExternalExePath(EXT_STATE_SECTION, FFMPEG_EXT_KEY, "ffmpeg", "Locate ffmpeg", not HEADLESS)
    A.ffprobe = A.ffmpeg and findFFprobe(A.ffmpeg)
    if not A.ffprobe then
        A.warnings[#A.warnings + 1] = "ffprobe (part of ffmpeg) wasn't found, so video can't be trimmed: it is copied whole."
        for _, m in ipairs(videos) do copyWhole(m, "ffprobe not found") end
        return true
    end
    if A.ffmpeg then state.ffmpeg = A.ffmpeg end

    local jobDir = newJobDir("jrope_compact_vprobe")
    local jobs = {}
    for i, m in ipairs(videos) do jobs[i] = buildVideoProbeJob(A, m, jobDir, i) end
    local nextJob, running, finished = 1, {}, 0
    state.phase, state.progress = "Reading video files...", 0
    local function finish(job, P, why)
        local m = job.media
        if P then
            local ok, why2 = planVideo(A, m, P)
            if ok then
                nameVideoSegments(A, m)
                log("[video] %s: %d piece(s)%s", m.path, #m.segs, m.whole_reason and (" (whole: " .. m.whole_reason .. ")") or "")
            else
                copyWhole(m, "kept whole: " .. why2)
            end
        else
            A.warnings[#A.warnings + 1] = ("Couldn't read %s as video (%s). It is copied whole."):format(m.path, why)
            copyWhole(m, "couldn't be read as video: " .. why)
        end
        for _, p in ipairs({ job.script, job.done, job.done .. ".tmp", job.log, job.info_out }) do os.remove(p) end
        for _, p in ipairs(job.kf_outs) do os.remove(p) end
        finished = finished + 1
    end
    while finished < #jobs do
        while not state.cancel and #running < math.max(1, state.jobs_max) and nextJob <= #jobs do
            local job = jobs[nextJob]
            nextJob = nextJob + 1
            local ok, err = startJobScript(job)
            if ok then running[#running + 1] = job else finish(job, nil, err) end
        end
        if state.cancel and #running == 0 then break end
        for k = #running, 1, -1 do
            local job = running[k]
            local res = jobResult(job)
            if res then
                table.remove(running, k)
                finish(job, readVideoProbe(job, res))
            end
        end
        state.progress = finished / #jobs
        state.detail = ("%d of %d video files"):format(finished, #jobs)
        coroutine.yield("frame")
    end
    return not state.cancel
end


-- Files copied as they are besides the media the sessions use: the other files
-- in the folder (when copying them is on), less those left out by hand, and the
-- left-out files (unused audio, unused renders) added by hand. Returns the list
-- of { path, size, dest, added } and their total size.
local function extraCopies(A, copyOther)
    local list, bytes = {}, 0
    local function add(f, added)
        list[#list + 1] = { path = f.path, size = f.size, dest = f.dest, added = added }
        bytes = bytes + f.size
    end
    if copyOther then
        for _, o in ipairs(A.other_files) do
            if not state.manual.skip[pathKey(o.path)] then add(o, false) end
        end
    end
    for _, group in ipairs({ A.unref_audio, A.unused_prox }) do
        for _, u in ipairs(group) do
            if state.manual.include[pathKey(u.path)] then add(u, true) end
        end
    end
    return list, bytes
end

-- The Analyze task: parse the selected sessions, resolve and classify every
-- referenced file, plan the segments, and survey the rest of the folder.
-- Read-only: nothing is written anywhere.
local function analyzeTask()
    local A = {
        src_root   = normPath(state.src_root),
        dest_root  = normPath(state.dest_root),
        include_external = state.include_external,
        compress_audio = state.compress_audio,
        trim_audio = state.trim_audio,
        float_to_24 = state.compress_audio and state.float_to_24,   -- 24-bit FLAC: only when compressing
        drop_channels = state.drop_channels,
        discard_inactive = state.discard_inactive,
        trim_video = state.trim_video,
        reencode_video = state.reencode_video,   -- on its own: each video re-encoded whole
        handle_sec = math.max(MIN_HANDLE_SEC, state.handle_sec),
        merge_gap  = math.max(0, state.merge_gap),
        whole_pct  = state.whole_pct,
        sessions   = {},
        media      = {},       -- key -> media record
        media_list = {},
        offline    = {},       -- { session, raw, reason, candidates } - NOT relinked
        relinked   = {},       -- { session, raw, path } - offline, relinked by name
        rs5k       = {},       -- decoded ReaSamplOmatic5000 instances (see decodeRS5K)
        external   = {},       -- media records that live outside the source folder
        warnings   = {},
        unref_audio = {},
        unselected_rpp = {},
        other_files = {},      -- { path, size }
        dest_taken = {},
        totals = {},
    }

    -- 1. List every file in the source folder once: used to relink offline
    --    references by name, and later to survey the files nothing references.
    state.phase, state.progress = "Indexing source folder...", -1
    r.EnumerateFiles(A.src_root, -1)
    r.EnumerateSubdirectories(A.src_root, -1)
    local allFiles, nameIndex = {}, {}
    walkAllFiles(A.src_root, function(p)
        allFiles[#allFiles + 1] = p
        local name = Basename(p)
        if WIN then name = name:lower() end
        local list = nameIndex[name]
        if not list then list = {}; nameIndex[name] = list end
        list[#list + 1] = p
        state.detail = ("%d files"):format(#allFiles)
    end, A.dest_root)

    -- 2. Parse the selected sessions, resolve every FILE reference, and group the
    --    references by the file they reach. A subproject a session uses (a
    --    referenced .rpp) is archived as a session too, wherever it sits and
    --    whether or not it was selected, so the media inside it is archived and
    --    the subprojects it uses in turn are followed. One outside the source
    --    folder is only followed when outside media is included.
    state.phase, state.progress = "Reading sessions...", 0
    local sessionKeys = {}
    A.sessions_by_key = sessionKeys
    local listed = {}
    for _, s in ipairs(state.sessions) do
        s.auto, s.sub_of = nil, nil
        listed[pathKey(s.path)] = s
    end
    local function addSession(s)
        local parsed, err = parseSession(s, { discard_inactive = A.discard_inactive })
        if not parsed then return false, err end
        s.parsed = parsed
        A.sessions[#A.sessions + 1] = s
        sessionKeys[pathKey(s.path)] = s
        for _, inst in ipairs(parsed.rs5k) do A.rs5k[#A.rs5k + 1] = inst end
        for _, bad in ipairs(parsed.rs5k_bad) do
            A.warnings[#A.warnings + 1] = ("Couldn't read an RS5K's sample list in %s (line %d, track \"%s\": %s). " ..
                "Its samples aren't archived and its paths aren't updated."):format(s.rel, bad.line, bad.track, bad.why)
        end
        log("[analyze] %s: %d refs, %d takes, RECORD_PATH=%s%s%s", s.rel, #parsed.refs, #parsed.takes,
            tostring(parsed.record_path), s.auto and (" (subproject of %s)"):format(s.sub_of) or "",
            parsed.discard and (", %d inactive take(s) in %d item(s) to discard"):format(
                parsed.discard.takes, parsed.discard.items) or "")
        return true
    end
    for _, s in ipairs(state.sessions) do
        if s.selected then
            local ok, err = addSession(s)
            if not ok then error(("Could not read %s: %s"):format(s.rel, err), 0) end
        end
    end
    local failedSub = {}
    local function followSubproject(P, parent)
        local key = pathKey(P)
        if sessionKeys[key] or failedSub[key] or extOf(P) ~= "rpp" then return end
        if not relUnder(P, A.src_root) and not A.include_external then return end
        local sub = listed[key] or { path = P, dir = dirOf(P), rel = relUnder(P, A.src_root) or P, selected = false }
        sub.auto, sub.sub_of = true, parent.rel
        local ok, err = addSession(sub)
        if not ok then
            failedSub[key] = true
            sub.auto = nil
            A.warnings[#A.warnings + 1] = ("Couldn't read subproject %s (used by %s): %s. It is copied as-is."):format(
                P, parent.rel, err)
        end
    end

    state.phase = "Resolving media..."
    local qi, done = 1, 0
    while qi <= #A.sessions do
        local s = A.sessions[qi]
        qi = qi + 1
        state.progress = (qi - 1) / #A.sessions
        state.detail = s.rel
        coroutine.yield()
        for _, ref in ipairs(s.parsed.refs) do
            local P, mode, candidates = resolveRef(ref, s, s.parsed.record_path, nameIndex)
            if P and mode == "fallback" and ref.rs5k then
                -- REAPER finds a moved item source by name in the session's media
                -- folder; RS5K may not, so a sample found that way is offline in
                -- RS5K's eyes: count it as relinked by name and flag it.
                mode = "relinked"
            end
            if not P then
                A.offline[#A.offline + 1] = { session = s.rel, raw = ref.raw, reason = mode,
                                              candidates = candidates, rs5k = ref.rs5k ~= nil }
            else
                if mode == "relinked" then
                    A.relinked[#A.relinked + 1] = { session = s.rel, raw = ref.raw, path = P, rs5k = ref.rs5k ~= nil }
                end
                ref.resolved, ref.mode = P, mode
                ref.under_root = relUnder(P, A.src_root) ~= nil
                local key = pathKey(P)
                local m = A.media[key]
                if not m then
                    m = { path = P, key = key, refs = {} }
                    A.media[key] = m
                    A.media_list[#A.media_list + 1] = m
                end
                m.refs[#m.refs + 1] = ref
                if not ref.rs5k then followSubproject(P, s) end
            end
            done = done + 1
            if done % 200 == 0 then coroutine.yield() end
        end
    end
    A.auto_sessions = {}
    for _, s in ipairs(A.sessions) do
        if s.auto then A.auto_sessions[#A.auto_sessions + 1] = s end
    end
    table.sort(A.media_list, function(a, b) return a.key < b.key end)
    A.relinked_rows = groupRefs(A.relinked)
    A.offline_rows  = groupRefs(A.offline)
    for _, row in ipairs(A.relinked_rows) do
        log("[analyze] RELINKED by name [%s] %s -> %s", row.session, row.raw, row.path)
    end
    for _, row in ipairs(A.offline_rows) do
        log("[analyze] OFFLINE (%s) [%s] %s", row.reason, row.session, row.raw)
    end

    -- 4. Classify each file and plan the conversions.
    state.phase, state.progress = "Planning segments...", 0
    -- Files copied unchanged claim their destination first, so a converted
    -- file is the one renamed if two would collide.
    local converts, videos = {}, {}
    for i, m in ipairs(A.media_list) do
        m.size = fileSize(m.path)
        m.outside = relUnder(m.path, A.src_root) == nil
        m.category = mediaCategory(m.path)
        local anyWave, anyOther, allVideo = false, false, true
        for _, ref in ipairs(m.refs) do
            if ref.stype ~= "VIDEO" then allVideo = false end
            if ref.stype == "RS5K" then
                m.rs5k = true
                -- An RS5K sample converts like a WAVE source when it is a WAV.
                if RAW_AUDIO_EXTS[extOf(m.path)] then anyWave = true else anyOther = true end
            elseif ref.stype == "WAVE" then
                anyWave = true
            else
                anyOther = true
            end
        end
        if sessionKeys[m.key] then
            m.kind = "session"
        elseif m.outside and not A.include_external then
            -- Left where it is; the archived sessions point at it.
            m.kind = "external"
        elseif anyWave and not anyOther and not A.trim_audio and not A.compress_audio then
            m.kind = "copy"      -- trimming and compressing audio are off: copied unchanged
        elseif anyWave and not anyOther then
            local info, why = ReadWavInfo(m.path)
            if info then
                local codec, why2 = chooseCodec(info, A.compress_audio)
                if codec then
                    m.kind, m.info, m.codec = "convert", info, codec
                    converts[#converts + 1] = m
                else
                    m.kind, m.copy_reason = "copy", why2
                end
            else
                m.kind, m.copy_reason = "copy", why   -- e.g. AIFF via a WAVE source
            end
        elseif (A.trim_video or A.reencode_video) and m.category == "video" and allVideo
            and VIDEO_TRIM_EXTS[extOf(m.path)] then
            -- Trimmed and/or re-encoded if it can be read as video (planned below; else copied).
            m.kind = "video"
            videos[#videos + 1] = m
        else
            m.kind = "copy"
            if m.category == "video" and (A.trim_video or A.reencode_video) then
                m.copy_reason = not VIDEO_TRIM_EXTS[extOf(m.path)] and "only MP4/MOV video is trimmed or re-encoded"
                    or not allVideo and "not used as a video source" or nil
            end
        end
        if m.kind == "copy" then
            m.dest = claimDest(A, destPathFor(A, m.path))
            if m.copy_reason and anyWave then
                A.warnings[#A.warnings + 1] = ("Copied unchanged (%s): %s"):format(m.copy_reason, m.path)
            end
        elseif m.kind == "session" then
            m.dest = destPathFor(A, m.path)
        end
        if m.outside then
            local seen, users = {}, {}
            for _, ref in ipairs(m.refs) do
                if not seen[ref.session.rel] then
                    seen[ref.session.rel] = true
                    users[#users + 1] = ref.session.rel
                end
            end
            m.used_by = users
            A.external[#A.external + 1] = m
            if m.category == "subproject" and m.kind == "copy" then
                A.warnings[#A.warnings + 1] = ("Subproject outside the source folder is copied as-is, but the " ..
                    "media inside it is not archived and its relative paths may not resolve from the archive: %s")
                    :format(m.path)
            end
        end
        state.progress = i / math.max(1, #A.media_list) * 0.5
    end
    for _, s in ipairs(A.sessions) do
        s.dest = claimDest(A, destPathFor(A, s.path))
    end

    -- Subproject renders. A parent session's item names the subproject's .rpp;
    -- REAPER plays the render saved beside it, "<name>.rpp-PROX". Only the renders
    -- of subprojects an archived session uses are kept (copied as-is next to the
    -- archived subproject); older renders nothing uses are left out.
    local proxOnDisk = {}
    for _, p in ipairs(allFiles) do
        if extOf(p) == "rpp-prox" then proxOnDisk[pathKey(p)] = p end
    end
    A.proxies, A.subprojects, A.used_prox = {}, {}, {}
    for _, s in ipairs(A.sessions) do
        local m = A.media[pathKey(s.path)]
        if m then
            local users, seen = {}, {}
            for _, ref in ipairs(m.refs) do
                if not seen[ref.session.rel] then
                    seen[ref.session.rel] = true
                    users[#users + 1] = ref.session.rel
                end
            end
            local sub = { session = s, used_by = users }
            A.subprojects[#A.subprojects + 1] = sub
            local p = proxOnDisk[pathKey(s.path .. "-PROX")]
            if not p and not relUnder(s.path, A.src_root) and fileExists(s.path .. "-PROX") then
                p = s.path .. "-PROX"
            end
            if p then
                -- Keep the render's own spelling of the suffix (REAPER writes "-PROX").
                local px = { path = p, size = fileSize(p), session = s,
                             dest = s.dest .. p:sub(#s.path + 1), outside = not relUnder(p, A.src_root) }
                A.dest_taken[pathKey(px.dest)] = true
                A.proxies[#A.proxies + 1] = px
                A.used_prox[pathKey(p)] = true
                sub.prox = px
            else
                A.warnings[#A.warnings + 1] = ("No render (.rpp-PROX) beside subproject %s (used by %s). " ..
                    "Its items have nothing to play until the subproject is opened and saved in REAPER.")
                    :format(s.rel, table.concat(users, ", "))
            end
        end
    end
    for i, m in ipairs(converts) do
        planSegments(A, m)
        planChannels(A, m)
        state.progress = 0.5 + i / math.max(1, #converts) * 0.5
        state.detail = Basename(m.path)
        coroutine.yield()
    end
    -- Not compressing: a WAV kept whole with all its channels would be written
    -- again unchanged, so it is copied as it is instead (every chunk kept).
    if not A.compress_audio then
        local keep = {}
        for _, m in ipairs(converts) do
            if #m.segs == 1 and m.segs[1].whole and not m.poly then
                m.kind, m.segs, m.codec, m.info = "copy", nil, nil, nil
                m.dest = claimDest(A, destPathFor(A, m.path))
                for _, ref in ipairs(m.refs) do if ref.take then ref.take.seg = nil end end
            else
                keep[#keep + 1] = m
            end
        end
        converts = keep
    end
    -- Optionally save float sources as 24-bit when their kept parts allow it.
    if A.float_to_24 then
        local floats = {}
        for _, m in ipairs(converts) do if m.info.kind == "float" then floats[#floats + 1] = m end end
        if #floats > 0 and not scanFloats(A, floats) then
            state.status = "Analyze cancelled."
            return
        end
    end
    for _, m in ipairs(converts) do nameSegments(A, m) end
    -- Video: read each file, then plan its pieces (or copy it whole).
    if #videos > 0 and not planVideos(A, videos) then
        state.status = "Analyze cancelled."
        return
    end

    -- 5. Survey everything else in the source folder.
    state.phase, state.progress = "Surveying other files...", 0
    local t = A.totals
    t.folder_n, t.folder_bytes = #allFiles, 0
    t.skip_n, t.skip_bytes, t.unsel_bytes, t.sess_bytes = 0, 0, 0, 0
    t.unused_prox_bytes = 0
    A.unused_prox = {}
    -- Sessions (subprojects outside the folder included) and the renders kept.
    t.sess_out_n, t.sess_out_bytes = 0, 0
    for _, s in ipairs(A.sessions) do
        local size = fileSize(s.path)
        t.sess_bytes = t.sess_bytes + size
        if not relUnder(s.path, A.src_root) then
            t.sess_out_n, t.sess_out_bytes = t.sess_out_n + 1, t.sess_out_bytes + size
        end
    end
    t.prox_n, t.prox_bytes, t.prox_out_n, t.prox_out_bytes = #A.proxies, 0, 0, 0
    for _, px in ipairs(A.proxies) do
        t.prox_bytes = t.prox_bytes + px.size
        if px.outside then t.prox_out_n, t.prox_out_bytes = t.prox_out_n + 1, t.prox_out_bytes + px.size end
    end
    for i, p in ipairs(allFiles) do
        local key = pathKey(p)
        local ext = extOf(p)
        local size = (A.media[key] and A.media[key].size) or fileSize(p)
        t.folder_bytes = t.folder_bytes + size
        if sessionKeys[key] then
            -- archived as a session: counted below
        elseif A.media[key] or A.used_prox[key] then
            -- referenced, or the render of a subproject in use: handled above
        elseif ext == "rpp-prox" then
            A.unused_prox[#A.unused_prox + 1] = { path = p, size = size }
            t.unused_prox_bytes = t.unused_prox_bytes + size
        elseif SKIP_EXTS[ext] then
            t.skip_n, t.skip_bytes = t.skip_n + 1, t.skip_bytes + size
        elseif ext == "rpp" then
            A.unselected_rpp[#A.unselected_rpp + 1] = p
            t.unsel_bytes = t.unsel_bytes + size
        elseif RAW_AUDIO_EXTS[ext] then
            A.unref_audio[#A.unref_audio + 1] = { path = p, size = fileSize(p) }
        else
            A.other_files[#A.other_files + 1] = { path = p, size = fileSize(p) }
        end
        if i % 200 == 0 then
            state.progress = i / #allFiles
            coroutine.yield()
        end
    end
    for _, o in ipairs(A.other_files) do o.dest = claimDest(A, destPathFor(A, o.path)) end
    -- Left-out files get a place too, in case one is added by hand in Details.
    for _, group in ipairs({ A.unref_audio, A.unused_prox }) do
        for _, u in ipairs(group) do u.dest = claimDest(A, destPathFor(A, u.path)) end
    end

    -- 6. Totals for the summary, overall and per codec / per kind of copied media.
    t.convert_n, t.segments, t.whole_n = 0, 0, 0
    t.src_bytes, t.kept_raw, t.est_out = 0, 0, 0
    t.copy_n, t.copy_bytes = 0, 0
    t.other_bytes, t.unref_bytes = 0, 0
    t.codec, t.cat = {}, {}
    t.video = { src_n = 0, src_bytes = 0, out_n = 0, est = 0, whole = 0, exts = {}, ext_list = {} }
    for _, m in ipairs(A.media_list) do
        if m.kind == "video" then
            local v = t.video
            v.src_n, v.src_bytes, v.out_n = v.src_n + 1, v.src_bytes + m.size, v.out_n + #m.segs
            if m.whole_reason then v.whole = v.whole + 1 end
            for _, sg in ipairs(m.segs) do v.est = v.est + sg.est_bytes end
            m.work_bytes = 0
            for _, sg in ipairs(m.segs) do m.work_bytes = m.work_bytes + sg.est_bytes end
            local ext = extOf(m.path)
            if not v.exts[ext] then v.exts[ext] = true; v.ext_list[#v.ext_list + 1] = ext:upper() end
        elseif m.kind == "convert" then
            local c = t.codec[m.codec]
            if not c then
                c = { src_n = 0, src_bytes = 0, out_n = 0, kept_raw = 0, est = 0, whole = 0, rs5k = 0,
                      exact24 = 0, reduced24 = 0, float_over = 0, poly = 0 }
                t.codec[m.codec] = c
            end
            if m.rs5k then c.rs5k = c.rs5k + 1 end
            if m.exact24 then c.exact24 = c.exact24 + 1 end
            if m.reduced24 then c.reduced24 = c.reduced24 + 1 end
            if m.peak_db and m.peak_db > 0 then c.float_over = c.float_over + 1 end
            if m.poly then c.poly = c.poly + 1 end
            t.convert_n, c.src_n = t.convert_n + 1, c.src_n + 1
            t.src_bytes, c.src_bytes = t.src_bytes + m.size, c.src_bytes + m.size
            t.segments, c.out_n = t.segments + #m.segs, c.out_n + #m.segs
            if m.whole_reason then t.whole_n, c.whole = t.whole_n + 1, c.whole + 1 end
            for _, sg in ipairs(m.segs) do
                local raw = (sg.ef - sg.sf) * m.info.block_align
                if sg.keep then raw = raw * #sg.keep // m.info.channels end
                local est = raw * EST_RATIO[m.codec]
                t.kept_raw, c.kept_raw = t.kept_raw + raw, c.kept_raw + raw
                t.est_out, c.est = t.est_out + est, c.est + est
            end
        elseif m.kind == "copy" then
            local ext = extOf(m.path)
            local c = t.cat[m.category]
            if not c then c = { n = 0, bytes = 0, exts = {}, ext_list = {} }; t.cat[m.category] = c end
            c.n, c.bytes = c.n + 1, c.bytes + m.size
            if not c.exts[ext] then c.exts[ext] = true; c.ext_list[#c.ext_list + 1] = ext:upper() end
            t.copy_n = t.copy_n + 1
            t.copy_bytes = t.copy_bytes + m.size
        end
    end
    for _, c in pairs(t.cat) do table.sort(c.ext_list) end
    -- Media outside the source folder, and RS5K samples.
    t.ext_n, t.ext_bytes, t.ext_left_bytes = #A.external, 0, 0
    local byType = {}
    -- Renders of outside subprojects travel with them; count them with the outside media.
    t.ext_n, t.ext_bytes = t.ext_n + t.prox_out_n, t.prox_out_bytes
    if t.prox_out_n > 0 then byType["subproject render"] = t.prox_out_n end
    for _, m in ipairs(A.external) do
        t.ext_bytes = t.ext_bytes + m.size
        if m.kind == "external" then t.ext_left_bytes = t.ext_left_bytes + m.size end
        local k = m.rs5k and "RS5K sample" or CATEGORY_TYPE[m.category] or "media"
        byType[k] = (byType[k] or 0) + 1
    end
    -- e.g. "27 audio, 1 video, 1 image"
    local parts = {}
    for k, n in pairs(byType) do parts[#parts + 1] = ("%d %s"):format(n, k) end
    table.sort(parts, function(a, b)
        local na, nb = tonumber(a:match("^%d+")), tonumber(b:match("^%d+"))
        if na ~= nb then return na > nb end
        return a < b
    end)
    t.ext_types = table.concat(parts, ", ")
    t.rs5k_samples = 0
    for _, m in ipairs(A.media_list) do if m.rs5k then t.rs5k_samples = t.rs5k_samples + 1 end end
    -- What the archive will hold, estimated.
    table.sort(t.video.ext_list)
    t.archive_est = t.est_out + t.video.est + t.copy_bytes + t.sess_bytes + t.prox_bytes
    for _, o in ipairs(A.other_files) do t.other_bytes = t.other_bytes + o.size end
    for _, u in ipairs(A.unref_audio) do t.unref_bytes = t.unref_bytes + u.size end
    -- Offline references, counted per session per missing path.
    t.offline_total = #A.relinked_rows + #A.offline_rows
    local offSess = {}
    for _, o in ipairs(A.relinked_rows) do offSess[o.session] = true end
    for _, o in ipairs(A.offline_rows) do offSess[o.session] = true end
    t.offline_sessions = 0
    for _ in pairs(offSess) do t.offline_sessions = t.offline_sessions + 1 end

    state.analysis = A
    state.progress = 1
    state.status = ("Analyzed %d session(s): %s -> ~%s. Review the plan, then Compact.")
        :format(#A.sessions, fmtBytes(t.folder_bytes),
            fmtBytes(t.archive_est + select(2, extraCopies(A, state.copy_other))))
    if t.offline_total > 0 then
        state.status = state.status .. ("  OFFLINE MEDIA: %d offline file(s), %d relinked by name, %d not relinked.")
            :format(t.offline_total, #A.relinked_rows, #A.offline_rows)
    end
    if t.ext_n > 0 then
        state.status = state.status .. ("  %d file(s) outside the source folder %s.")
            :format(t.ext_n, A.include_external and "will be included" or "will be left in place")
    end
    log("[analyze] %s", state.status)
end


--==== Encode jobs ====--

-- Build the shell script for one source: a single ffmpeg pass reads the WAV once
-- and writes every segment (plus, when verifying, an MD5 of each raw slice), then
-- one decode per segment produces the output's MD5 and its first/last frames.
-- mode "check" (resuming a run): the files are already in the destination, so
-- nothing is encoded; the source slices and those files are only compared.
local function buildJob(A, m, jobDir, idx, mode)
    local check = (mode == "check")
    local job = newJob(jobDir, check and "check" or "job", idx)
    job.media, job.mode = m, check and "check" or "encode"
    local base = job.script:gsub("%.%a+$", "")

    local info, verify = m.info, A.verify or check
    -- fmt: layout of the head/tail dumps (compared with the WAV's own bytes).
    -- pcm: layout both MD5s are taken in. Float saved as 24-bit is compared on
    -- the 24-bit grid (ffmpeg rounds the original slice exactly as the encoder
    -- does), and its head/tail are dumped as float and checked within one step.
    local fmt = pcmFormat(info)
    local pcm = (m.codec == "flac24") and "pcm_s24le" or ("pcm_" .. fmt)
    local codecArgs
    if m.codec == "flac24" then
        codecArgs = ("-c:a flac -compression_level %d -sample_fmt s32 -bits_per_raw_sample 24 -f flac")
            :format(FLAC_COMPRESSION)
    elseif m.codec == "flac" then
        codecArgs = ("-c:a flac -compression_level %d -f flac"):format(FLAC_COMPRESSION)
    elseif m.codec == "wav" then
        -- The source's sample format; RF64 past 4 GB; the BWF chunk when it had one.
        codecArgs = ("-c:a %s -rf64 auto%s -f wav"):format(info.bits <= 8 and info.kind == "int" and "pcm_u8"
            or "pcm_" .. fmt, info.time_reference and " -write_bext 1" or "")
    else
        codecArgs = ("-c:a wavpack -compression_level %d -f wv"):format(WAVPACK_COMPRESSION)
    end
    local ff = q(A.ffmpeg) .. " -hide_banner -nostdin -y -v error"

    -- One encode pass per group of segments (a Windows command line tops out at
    -- 8191 characters). Each pass decodes the WAV once, splits the stream per
    -- segment, trims each sample-exactly, and (when verifying) splits again so
    -- an MD5 of the exact slice is written beside the encoded file.
    local cmds = {}
    for first = 1, #m.segs, SEGS_PER_PASS do
        local last = math.min(#m.segs, first + SEGS_PER_PASS - 1)
        local n = last - first + 1
        local graph, outArgs = {}, {}
        if n > 1 then
            local labels = {}
            for k = first, last do labels[#labels + 1] = ("[i%d]"):format(k) end
            graph[#graph + 1] = ("[0:a]asplit=%d%s"):format(n, table.concat(labels))
        end
        for k = first, last do
            local sg = m.segs[k]
            local input = (n > 1) and ("[i%d]"):format(k) or "[0:a]"
            local chain = ("%satrim=start_sample=%d:end_sample=%d,asetpts=PTS-STARTPTS")
                :format(input, sg.sf, sg.ef)
            if chanFilter(sg) then chain = chain .. "," .. chanFilter(sg) end
            if check then
                chain = chain .. ("[m%d]"):format(k)
            else
                chain = chain .. (verify and (",asplit=2[o%d][m%d]"):format(k, k) or ("[o%d]"):format(k))
            end
            graph[#graph + 1] = chain

            if not check then
                -- Keep a BWF timestamp correct for the trimmed start.
                local meta = ""
                if info.time_reference then
                    meta = (" -metadata time_reference=%d"):format(info.time_reference + sg.sf)
                end
                outArgs[#outArgs + 1] = ('-map "[o%d]" %s%s %s'):format(k, codecArgs, meta, q(sg.part_path))
            end
            if verify then
                sg.src_md5 = ("%s_s%02d.src.md5"):format(base, k)
                sg.out_md5 = ("%s_s%02d.out.md5"):format(base, k)
                sg.head    = ("%s_s%02d.head"):format(base, k)
                sg.tail    = ("%s_s%02d.tail"):format(base, k)
                outArgs[#outArgs + 1] = ('-map "[m%d]" -c:a %s -f md5 %s'):format(k, pcm, q(sg.src_md5))
            end
        end
        local outs = (n == 1) and Basename(m.segs[first].out_path)
            or ("%s ... %s"):format(Basename(m.segs[first].out_path), Basename(m.segs[last].out_path))
        cmds[#cmds + 1] = {
            cmd = ('%s -i %s -filter_complex "%s" %s'):format(
                ff, q(m.path), table.concat(graph, ";"), table.concat(outArgs, " ")),
            what = check and ("Reading the source slices of %s"):format(outs)
                or ("Converting %s to %s"):format(Basename(m.path), outs),
            stage = check and "verify" or "convert",
        }
    end

    if verify then
        local inFmt = CODEC_FILE[m.codec].fmt
        local dump = "pcm_" .. fmt
        for _, sg in ipairs(m.segs) do
            local nf = sg.ef - sg.sf
            local h = math.min(CHECK_FRAMES, nf)
            cmds[#cmds + 1] = {
                cmd = ('%s -f %s -i %s -filter_complex ' ..
                    '"[0:a]asplit=3[x][h][t];[h]atrim=end_sample=%d[h2];[t]atrim=start_sample=%d[t2]" ' ..
                    '-map "[x]" -c:a %s -f md5 %s -map "[h2]" -c:a %s -f %s %s -map "[t2]" -c:a %s -f %s %s')
                    :format(ff, inFmt, q(check and sg.out_path or sg.part_path), h, nf - h,
                            pcm, q(sg.out_md5), dump, fmt, q(sg.head), dump, fmt, q(sg.tail)),
                what = ("Decoding %s to verify it"):format(Basename(sg.out_path)),
                stage = "verify",
            }
        end
    end

    jobScript(job, cmds)
    return job
end

local function launchJob(job)
    for _, sg in ipairs(job.media.segs) do r.RecursiveCreateDirectory(dirOf(sg.part_path), 0) end
    log("[encode] launch %s for %s", job.script, job.media.path)
    return startJobScript(job)
end

local function readMD5(p)
    local s = readFile(p)
    return s and s:match("MD5=(%x+)")
end

-- The original WAV's sample bytes at 'offset' that a dump of 'n' bytes holds:
-- read as they are, or with only the piece's channels (sg.keep) picked out of
-- each frame. nil if the file can't be read.
local function sourceBytes(m, sg, offset, n)
    local f = io.open(m.path, "rb")
    if not f then return nil end
    f:seek("set", offset)
    local keep = sg.keep
    if not keep then
        local s = f:read(n)
        f:close()
        return s
    end
    local ba = m.info.block_align
    local bps = ba // m.info.channels
    local frames = n // (bps * #keep)
    local raw = f:read(frames * ba)
    f:close()
    if not raw then return nil end
    local out = {}
    for fr = 0, frames - 1 do
        for _, c in ipairs(keep) do
            local p = fr * ba + (c - 1) * bps
            out[#out + 1] = raw:sub(p + 1, p + bps)
        end
    end
    return table.concat(out)
end

-- Compare the original WAV's samples at 'offset' with a raw dump.
local function bytesMatch(m, sg, offset, dumpPath)
    local dump = readFile(dumpPath)
    if not dump then return false, "missing " .. Basename(dumpPath) end
    local orig = sourceBytes(m, sg, offset, #dump)
    if not orig then return false, "cannot reopen source" end
    if orig ~= dump then return false, "sample data differs" end
    return true
end

-- Like bytesMatch, for float saved as 24-bit: the decoded output (dumped as
-- 32-bit float) must be within one 24-bit step of the original float samples.
local function floatsClose(m, sg, offset, dumpPath)
    local dump = readFile(dumpPath)
    if not dump then return false, "missing " .. Basename(dumpPath) end
    local orig = sourceBytes(m, sg, offset, #dump)
    if not orig then return false, "cannot reopen source" end
    if not orig or #orig ~= #dump or #dump % 4 ~= 0 then return false, "sample data differs in length" end
    for i = 1, #dump, 4 do
        local a, b = string.unpack("<f", orig, i), string.unpack("<f", dump, i)
        if not (math.abs(a - b) <= FLOAT24_TOLERANCE) then
            return false, ("sample %d off by %.3g (more than one 24-bit step)"):format((i - 1) // 4, a - b)
        end
    end
    return true
end

--==== Video jobs ====--

-- ffmpeg's -ss in whole microseconds, rounded up, so the seek lands on the
-- keyframe itself (the one at or before the time given).
local function seekArg(P, pts)
    local us = (pts * P.tb_num * 1000000 + P.tb_den - 1) // P.tb_den
    return ("%d.%06d"):format(us // 1000000, us % 1000000)
end

-- GPU encoders, tried in this order. align: the block size each codes HEVC in;
-- a picture whose size isn't a multiple of it is padded and cropped (1080 rows
-- stored as 1088), and REAPER ignores the crop, showing it shifted. Intel's
-- (QSV) was seen storing 1080 rows exactly; AMD's (AMF) is assumed to pad
-- like NVIDIA's. None is used for 4:2:2 video.
local GPU_ENCODERS = {
    { name = "NVIDIA", hevc = "hevc_nvenc", h264 = "h264_nvenc", align = 16,
      quality = "-rc constqp -qp %d -preset p4" },
    { name = "AMD", hevc = "hevc_amf", h264 = "h264_amf", align = 16,
      quality = "-rc cqp -qp_i %d -qp_p %d -qp_b %d -quality balanced" },
    { name = "Intel", hevc = "hevc_qsv", h264 = "h264_qsv", align = 8,
      quality = "-global_quality %d -preset medium" },
}

-- The GPU encoders this ffmpeg and machine can use, found once per run with a
-- one-frame test encode each (well under a second each; a missing one fails
-- at once). Returns a list of GPU_ENCODERS entries, in order of preference.
local function findGpuEncoders(A)
    local found = {}
    if not VIDEO_USE_GPU then return found end
    for _, g in ipairs(GPU_ENCODERS) do
        local codec = VIDEO_H265 and g.hevc or g.h264
        local cmd = ('%s -hide_banner -nostdin -v error -f lavfi -i nullsrc=s=256x256 -frames:v 1 -c:v %s -f null -')
            :format(q(A.ffmpeg), codec)
        local out = r.ExecProcess(WIN and ('cmd.exe /C "' .. cmd .. ' 2>&1"') or ("/bin/sh -c " .. shQuote(cmd .. " 2>&1")),
            30000) or ""
        local code, text = out:match("^(%-?%d+)\r?\n(.*)$")
        local ok = code == "0" and not (text or ""):find("%S")
        log("[video] %s (%s): %s", codec, g.name, ok and "available" or "not available")
        if ok then found[#found + 1] = g end
    end
    return found
end

-- The encoder for one video: the first GPU encoder that stores its picture
-- size exactly, else x265/x264 on the CPU (x265 with 8-pixel blocks).
-- Returns { codec, gpu, name, quality, why }.
local function pickVideoEncoder(A, P)
    local cpu = { codec = VIDEO_H265 and "libx265" or "libx264", gpu = false }
    local gpus = A.video_gpus or {}
    if #gpus == 0 then return cpu end
    if P.pix_fmt:find("422", 1, true) then
        cpu.why = "the GPU encoders can't keep its 4:2:2 colour"
        return cpu
    end
    local w, h = P.width or 0, P.height or 0
    for _, g in ipairs(gpus) do
        if not VIDEO_H265 or (w % g.align == 0 and h % g.align == 0) then
            return { codec = VIDEO_H265 and g.hevc or g.h264, gpu = true, name = g.name, quality = g.quality }
        end
    end
    local g = gpus[1]
    cpu.why = ("the %s GPU encoder would pad %dx%d to %dx%d, which REAPER shows shifted"):format(g.name, w, h,
        (w + g.align - 1) // g.align * g.align, (h + g.align - 1) // g.align * g.align)
    return cpu
end

local function videoCodecArgs(A, m)
    if not A.reencode_video then return "-c copy" end
    local enc = pickVideoEncoder(A, m.vinfo)
    local quality
    if enc.gpu then
        quality = enc.quality:gsub("%%d", tostring(VIDEO_QUALITY))
    else
        quality = ("-crf %d -preset " .. (VIDEO_H265 and "slow" or "fast")):format(VIDEO_QUALITY)
        if enc.codec == "libx265" then
            quality = quality .. " -x265-params min-cu-size=8:log-level=error"   -- 8-pixel blocks: no padding for 1080
        end
    end
    return ("-c:v %s %s -c:a copy -video_track_timescale %d"):format(enc.codec, quality, VIDEO_TRACK_TIMESCALE), enc
end

-- One job per video: one ffmpeg pass per piece (it seeks straight to the
-- piece's keyframe), which also writes a packet list (framemd5 of the copied
-- packets) of the same stretch of the source when verifying; then the piece is
-- read back into a packet list of its own. mode "check" (resuming): the piece
-- is already there; only the two packet lists are made and compared.
local function buildVideoJob(A, m, jobDir, idx, mode)
    local check = (mode == "check")
    local job = newJob(jobDir, check and "vcheck" or "vjob", idx)
    job.media, job.mode = m, check and "check" or "encode"
    local base = job.script:gsub("%.%a+$", "")
    local P, verify = m.vinfo, A.verify or check
    local ff = q(A.ffmpeg) .. " -hide_banner -nostdin -y -v error"
    local fmt = (extOf(m.path) == "mov") and "mov" or "mp4"
    local codecArgs, enc = videoCodecArgs(A, m)
    job.encoder = enc and enc.codec
    -- "cpu"/"gpu" when this job re-encodes (limited by VIDEO_ENCODES_AT_ONCE).
    job.enc_kind = (enc and not check) and (enc.gpu and "gpu" or "cpu") or nil
    m.video_enc = enc
    local maps = "-map 0:v:0 -map 0:a?"
    local cmds = {}
    for _, sg in ipairs(m.segs) do
        local input = (sg.sf > 0) and ("-ss %s "):format(seekArg(P, sg.sf)) or ""
        if A.reencode_video and sg.sf > 0 then input = "-noaccurate_seek " .. input end
        local dur = sg.to_end and "" or ("-t %.6f "):format(sg.e - sg.s)
        local meta = "-map_metadata 0"
        if sg.sf > 0 and sg.date_iso then
            meta = meta .. (" -metadata creation_time=%s -metadata:s creation_time=%s"):format(sg.date_iso, sg.date_iso)
        end
        local outs = {}
        if not check then
            outs[#outs + 1] = ("%s%s %s %s -f %s %s"):format(dur, maps, codecArgs, meta, fmt, q(sg.part_path))
        end
        if verify then
            sg.src_fmd5 = ("%s_s%02d.src.fmd5"):format(base, sg.index)
            sg.out_fmd5 = ("%s_s%02d.out.fmd5"):format(base, sg.index)
            outs[#outs + 1] = ("%s%s -c copy -f framemd5 %s"):format(dur, maps, q(sg.src_fmd5))
        end
        cmds[#cmds + 1] = {
            cmd = ("%s %s-i %s %s"):format(ff, input, q(m.path), table.concat(outs, " ")),
            what = check and ("Reading the part of %s that %s holds"):format(Basename(m.path), Basename(sg.out_path))
                or ("%s %s to %s"):format(A.reencode_video and "Re-encoding" or "Trimming", Basename(m.path),
                    Basename(sg.out_path)),
            stage = check and "verify" or "convert",
        }
        if verify then
            cmds[#cmds + 1] = {
                cmd = ("%s -i %s %s -c copy -f framemd5 %s"):format(ff, q(check and sg.out_path or sg.part_path),
                    maps, q(sg.out_fmd5)),
                what = ("Reading back %s to verify it"):format(Basename(sg.out_path)),
                stage = "verify",
            }
        end
    end
    jobScript(job, cmds)
    return job
end

-- A framemd5 packet list: { tb = { [stream] = seconds per tick }, [stream] = { packets } },
-- each packet { dts, pts, dur, size, hash } as strings (pts/dur also as numbers).
local function readFramemd5(path)
    local text = readFile(path)
    if not text then return nil end
    local L = { tb = {} }
    for line in text:gmatch("[^\r\n]+") do
        if line:sub(1, 1) == "#" then
            local st, num, den = line:match("^#tb (%d+): (%d+)/(%d+)")
            if st then L.tb[tonumber(st)] = tonumber(num) / tonumber(den) end
        else
            local f = {}
            for v in line:gmatch("[^,]+") do f[#f + 1] = v:match("^%s*(.-)%s*$") end
            local st = tonumber(f[1])
            if st and #f >= 6 then
                L[st] = L[st] or {}
                local list = L[st]
                list[#list + 1] = { dts = f[2], pts = f[3], dur = f[4], size = f[5], hash = f[6],
                                    npts = tonumber(f[3]), ndur = tonumber(f[4]) }
            end
        end
    end
    return L
end

-- Seconds of a stream covered by a packet list (end of its last packet).
local function streamEnd(L, st)
    local list, tb, e = L[st], L.tb[st] or 0, -math.huge
    for _, pk in ipairs(list or {}) do e = math.max(e, ((pk.npts or 0) + (pk.ndur or 0)) * tb) end
    return e
end

local function checkVideoJob(A, job, res)
    if not res.ok then return false, stepFailure(job, res) end
    local m, check = job.media, job.mode == "check"
    for _, sg in ipairs(m.segs) do
        local name = Basename(sg.out_path)
        local file = check and sg.out_path or sg.part_path
        if not fileExists(file) or fileSize(file) == 0 then
            return false, ("ffmpeg finished but wrote nothing to %s."):format(Basename(file)), "convert"
        end
        if A.verify or check then
            local src, out = readFramemd5(sg.src_fmd5), readFramemd5(sg.out_fmd5)
            if not src or not out then
                return false, ("ffmpeg finished but left no packet list for %s (%s)."):format(name,
                    not src and "the original's stretch" or "the piece"), "verify"
            end
            local function same(a, b)
                return a.dts == b.dts and a.pts == b.pts and a.dur == b.dur and a.size == b.size and a.hash == b.hash
            end
            -- Every sound packet must be the original's, at the same time.
            local st = 1
            while src[st] or out[st] do
                local a, b = src[st] or {}, out[st] or {}
                if #a ~= #b then
                    return false, ("%s has %d sound packets in stream %d; the original's stretch has %d.")
                        :format(name, #b, st, #a), "verify"
                end
                for i = 1, #a do
                    if not same(a[i], b[i]) then
                        return false, ("%s's sound differs from the original at packet %d of stream %d.")
                            :format(name, i, st), "verify"
                    end
                end
                st = st + 1
            end
            local a, b = src[0] or {}, out[0] or {}
            if A.reencode_video then
                -- New pictures: they can't match packet for packet (and a copied
                -- stretch can hold a few packets past the cut), so check that the
                -- picture starts where the original's does (coverage is checked below).
                local function firstTime(L)
                    local t = math.huge
                    for _, pk in ipairs(L[0] or {}) do t = math.min(t, (pk.npts or 0) * (L.tb[0] or 0)) end
                    return t
                end
                if #b == 0 or math.abs(firstTime(out) - firstTime(src)) > 0.05 then
                    return false, ("%s's picture starts at %.3f s; the original's stretch starts at %.3f s.")
                        :format(name, firstTime(out), firstTime(src)), "verify"
                end
                -- A whole file must end where the original does too: a looped take
                -- wraps at the file's end. (Within one frame of the original.)
                if sg.whole then
                    local frame = 0
                    for _, pk in ipairs(a) do frame = math.max(frame, (pk.ndur or 0) * (src.tb[0] or 0)) end
                    local ea, eb = streamEnd(src, 0), streamEnd(out, 0)
                    if math.abs(eb - ea) > math.max(frame, 0.001) + 1e-6 then
                        return false, ("%s's picture ends at %.3f s; the original's ends at %.3f s (a looped take " ..
                            "would wrap at the wrong place)."):format(name, eb, ea), "verify"
                    end
                end
            else
                if #a ~= #b then
                    return false, ("%s has %d video packets; the original's stretch has %d."):format(name, #b, #a), "verify"
                end
                for i = 1, #a do
                    if not same(a[i], b[i]) then
                        return false, ("%s's video differs from the original at packet %d."):format(name, i), "verify"
                    end
                end
                if sg.sf > 0 and b[1] and (b[1].npts ~= 0 or tonumber(b[1].size) ~= sg.kf_size) then
                    return false, ("%s doesn't start on the planned keyframe (first packet at %s, %s bytes; " ..
                        "expected 0, %s bytes)."):format(name, b[1].pts, b[1].size, tostring(sg.kf_size)), "verify"
                end
            end
            -- The piece must reach the end of what the sessions play (handles included).
            if not sg.to_end then
                local need = (sg.e - sg.s) - VIDEO_MARGIN_SEC
                for stn, what in pairs({ [0] = "video", [1] = "sound" }) do
                    if out[stn] and streamEnd(out, stn) < need - 0.05 then
                        return false, ("%s's %s ends at %.3f s; it must reach %.3f s."):format(name, what,
                            streamEnd(out, stn), need), "verify"
                    end
                end
            end
            sg.md5 = A.reencode_video and "sound packets verified" or "packets verified"
        end
    end
    return true
end

-- Check a finished job (res from jobResult). Returns true, or false + reason +
-- stage ("convert" or "verify": which part of the work went wrong).
local function checkJob(A, job, res)
    if job.media and job.media.kind == "video" then return checkVideoJob(A, job, res) end
    if not res.ok then return false, stepFailure(job, res) end
    local m, check = job.media, job.mode == "check"
    for _, sg in ipairs(m.segs) do
        local name = Basename(sg.out_path)
        local file = check and sg.out_path or sg.part_path
        if not fileExists(file) or fileSize(file) == 0 then
            return false, ("ffmpeg finished but wrote nothing to %s."):format(Basename(file)), "convert"
        end
        if A.verify or check then
            local a, b = readMD5(sg.src_md5), readMD5(sg.out_md5)
            if not a or not b then
                return false, ("ffmpeg finished but left no MD5 for %s (%s)."):format(name,
                    not a and "source slice" or "converted file"), "verify"
            end
            if a ~= b then
                return false, ("%s does not decode to the same audio as its slice of the source " ..
                    "(MD5 %s, source %s)."):format(name, b, a), "verify"
            end
            sg.md5 = a
            local _, noRaw = pcmFormat(m.info)
            if not noRaw then
                local ba = m.info.block_align
                local h = math.min(CHECK_FRAMES, sg.ef - sg.sf)
                local same = (m.codec == "flac24") and floatsClose or bytesMatch
                local ok, why = same(m, sg, m.info.data_offset + sg.sf * ba, sg.head)
                if not ok then
                    return false, ("The first samples of %s don't match the source at the cut: %s."):format(name, why), "verify"
                end
                ok, why = same(m, sg, m.info.data_offset + (sg.ef - h) * ba, sg.tail)
                if not ok then
                    return false, ("The last samples of %s don't match the source at the cut: %s."):format(name, why), "verify"
                end
            end
        end
    end
    return true
end

local function cleanupJob(job)
    for _, p in ipairs({ job.script, job.done, job.done .. ".tmp", job.log }) do os.remove(p) end
    for _, sg in ipairs(job.media.segs) do
        for _, k in ipairs({ "src_md5", "out_md5", "head", "tail", "src_fmd5", "out_fmd5" }) do
            if sg[k] then os.remove(sg[k]) end
        end
    end
end


--==== Rewrite sessions ====--

-- Path of 'target' relative to folder 'fromDir', using ".." where needed, or
-- nil when they share no common root (e.g. different drives).
local function relativePath(fromDir, target)
    local function parts(p)
        local t = {}
        for part in normPath(p):gmatch(WIN and "[^\\]+" or "[^/]+") do t[#t + 1] = part end
        return t
    end
    local a, b = parts(fromDir), parts(target)
    local function same(x, y) return WIN and x:lower() == y:lower() or x == y end
    local n = 0
    while n < #a and n < #b - 1 and same(a[n + 1], b[n + 1]) do n = n + 1 end
    if n == 0 then return nil end
    local out = {}
    for _ = n + 1, #a do out[#out + 1] = ".." end
    for k = n + 1, #b do out[#out + 1] = b[k] end
    return table.concat(out, SEP)
end

-- The FILE string to write for a reference now pointing at 'newAbs'. A relative
-- reference keeps its own folder part (the archive mirrors the original tree,
-- so it resolves the same way). Anything else is written relative to the new
-- session (with ".." if needed), so the archive still works after it is moved.
local function newRefString(ref, newAbs, sessDestDir)
    if ref.mode == "rel" and ref.under_root and not isAbsolute(ref.raw) then
        local d = ref.raw:match("^(.*[\\/])") or ""
        return d .. Basename(newAbs)
    end
    return relativePath(sessDestDir, newAbs) or newAbs
end

local function shiftSMLine(line, shift)
    local prefix, body = line:match("^(%s*SM%s+)(.*)$")
    if not prefix then return line end
    local out, inGroup = {}, 0
    for tok in body:gmatch("%S+") do
        if tok == "+" then
            inGroup = 0
            out[#out + 1] = tok
        else
            inGroup = inGroup + 1
            if inGroup == 2 and tonumber(tok) then
                out[#out + 1] = fmtNum(tonumber(tok) - shift)
            else
                out[#out + 1] = tok
            end
        end
    end
    return prefix .. table.concat(out, " ")
end

local function shiftFirstNumber(line, key, shift)
    local prefix, num, rest = line:match("^(%s*" .. key .. "%s+)(%S+)(.*)$")
    if not prefix or not tonumber(num) then return line end
    return prefix .. fmtNum(tonumber(num) - shift) .. rest
end

local function setFirstNumber(line, key, value)
    local prefix, num, rest = line:match("^(%s*" .. key .. "%s+)(%S+)(.*)$")
    if not prefix or not tonumber(num) then return line end
    return prefix .. fmtNum(value) .. rest
end

-- Produce the rewritten text of one session.
local function rewriteSession(A, s)
    local p = s.parsed
    local lines = {}
    for i, l in ipairs(p.lines) do lines[i] = l end
    local sessDestDir = dirOf(s.dest)
    local stats = { remapped = 0, relinked = 0, external = 0, rs5k = 0, renamed = 0, chanmode = 0, sections = 0,
                    discarded = 0 }

    -- Inactive takes dropped (parseSession planned it; their media is already
    -- left out, so nothing below writes to these lines). 'false' drops a line.
    if p.discard then
        for _, rg in ipairs(p.discard.drop) do
            for li = rg[1], rg[2] do lines[li] = false end
        end
        for li, text in pairs(p.discard.set) do lines[li] = text end
        stats.discarded = p.discard.takes
    end

    -- A take named after its file's extension ("sound.WAV") follows the new
    -- file's extension ("sound.flac"), also with the number REAPER adds when an
    -- item is split ("sound.WAV - 2" -> "sound.flac - 2"). Other names are left
    -- as they are.
    local function renameTake(tk, oldPath, newPath)
        local line = tk and tk.name_line and lines[tk.name_line]
        local prefix, rest = (line or ""):match("^(%s*NAME%s+)(.*)$")
        if not prefix then return end
        local name = parseQuotedArg(rest)
        local oldExt, newExt = oldPath:match("(%.[^%.\\/]+)$"), newPath:match("(%.[^%.\\/]+)$")
        if not name or not oldExt or not newExt or oldExt:lower() == newExt:lower() then return end
        local base, split = name:match("^(.-)( %- %d+)$")
        if not base then base, split = name, "" end
        if #base > #oldExt and base:sub(-#oldExt):lower() == oldExt:lower() then
            lines[tk.name_line] = prefix .. quotePath(base:sub(1, -#oldExt - 1) .. newExt .. split)
            stats.renamed = stats.renamed + 1
        end
    end

    local function setFile(ref, newAbs)
        local str = newRefString(ref, newAbs, sessDestDir)
        if str ~= ref.raw then
            lines[ref.line] = ref.prefix .. quotePath(str) .. ref.tail
            stats.relinked = stats.relinked + 1
        end
    end

    -- New sample lists for RS5K instances, filled in below.
    local rs5kPaths = {}
    local function setSample(ref, m)
        local inst = ref.rs5k
        local list = rs5kPaths[inst]
        if not list then
            list = {}
            for k, v in ipairs(inst.paths) do list[k] = v end
            rs5kPaths[inst] = list
        end
        local newAbs
        if m.kind == "convert" then
            newAbs = m.segs[1].out_path            -- samples are always kept whole
        elseif m.kind == "copy" then
            newAbs = m.dest
        elseif m.kind == "external" then
            newAbs = m.path                        -- stays where it is
        end
        if not newAbs then return end
        if RS5K_RELATIVE_PATHS and m.kind ~= "external" then
            newAbs = relativePath(sessDestDir, newAbs) or newAbs
        end
        list[ref.rs5k_index] = newAbs
    end

    for _, ref in ipairs(p.refs) do
        local m = ref.resolved and A.media[pathKey(ref.resolved)]
        if m and ref.rs5k then
            setSample(ref, m)
        elseif m and m.kind == "external" then
            -- Left in place. An absolute reference already works from the
            -- archive; anything else is rewritten to the file's absolute path.
            if ref.mode ~= "abs" then
                lines[ref.line] = ref.prefix .. quotePath(m.path) .. ref.tail
                stats.external = stats.external + 1
            end
        elseif m and m.kind == "convert" then
            local tk = ref.take
            local seg = (tk and tk.seg) or m.segs[1]
            setFile(ref, seg.out_path)
            renameTake(tk, m.path, seg.out_path)
            if seg.chan_index and tk and tk.chanmode_line then
                -- Same channels, numbered as in the new file.
                local chans = chanmodeChannels(tk.chanmode, m.info.channels)
                local new = #chans == 1 and (2 + seg.chan_index[chans[1]]) or (66 + seg.chan_index[chans[1]])
                if new ~= tk.chanmode then
                    lines[tk.chanmode_line] = lines[tk.chanmode_line]:gsub("^(%s*CHANMODE%s+)%-?%d+", "%1" .. new, 1)
                    stats.chanmode = stats.chanmode + 1
                end
            end
            local token = CODEC_FILE[m.codec].source
            lines[ref.src_line] = lines[ref.src_line]:gsub("<SOURCE%s+%S+", "<SOURCE " .. token, 1)
            local shift = (tk and seg.sf > 0) and seg.sf / m.info.srate or 0
            local sp = tk and tk.sec_plan
            if sp then
                -- Reversed or section source (see sectionTakePlan): the take's
                -- times count from the section's start, or its end if reversed.
                local sr = m.info.srate
                local a, b = seg.sf / sr, seg.ef / sr
                local sec = ref.section
                if sp.kind == "file" then
                    shift = sp.reversed and (m.info.frames - seg.ef) / sr or a
                elseif sp.kind == "full" then
                    shift = 0
                    lines[sec.startpos_line] = setFirstNumber(lines[sec.startpos_line], "STARTPOS", sp.lo - a)
                else
                    local H = A.handle_sec
                    local nlo = math.max(sp.lo, sp.fs - H, a)
                    local nhi = math.min(sp.hi, sp.fe + H, b)
                    shift = sp.reversed and (sp.hi - nhi) or (nlo - sp.lo)
                    lines[sec.startpos_line] = setFirstNumber(lines[sec.startpos_line], "STARTPOS", nlo - a)
                    lines[sec.length_line] = setFirstNumber(lines[sec.length_line], "LENGTH", nhi - nlo)
                end
                stats.sections = stats.sections + 1
            end
            if tk and shift ~= 0 then
                lines[tk.soffs_line] = shiftFirstNumber(lines[tk.soffs_line], "SOFFS", shift)
                for _, li in ipairs(tk.sm_lines)  do lines[li] = shiftSMLine(lines[li], shift) end
                for _, li in ipairs(tk.tkm_lines) do lines[li] = shiftFirstNumber(lines[li], "TKM", shift) end
                stats.remapped = stats.remapped + 1
            end
        elseif m and m.kind == "video" then
            -- Still a VIDEO source; a piece plays from its keyframe's time.
            local tk = ref.take
            local seg = (tk and tk.seg) or m.segs[1]
            setFile(ref, seg.out_path)
            if tk and seg.s > 0 then
                lines[tk.soffs_line] = shiftFirstNumber(lines[tk.soffs_line], "SOFFS", seg.s)
                for _, li in ipairs(tk.sm_lines)  do lines[li] = shiftSMLine(lines[li], seg.s) end
                for _, li in ipairs(tk.tkm_lines) do lines[li] = shiftFirstNumber(lines[li], "TKM", seg.s) end
                stats.remapped = stats.remapped + 1
            end
        elseif m and (m.kind == "copy" or m.kind == "session") then
            setFile(ref, m.kind == "session" and A.sessions_by_key[m.key].dest or m.dest)
        end
    end

    -- Re-encode the RS5K states whose sample lists changed. The data lines are
    -- replaced as a block (the count can change); 'false' marks lines to drop.
    for inst, list in pairs(rs5kPaths) do
        local changed = #list ~= #inst.paths
        for k, v in ipairs(list) do if v ~= inst.paths[k] then changed = true end end
        if changed then
            local enc = encodeRS5K(inst, list)
            local L = inst.lines
            lines[L[1].line] = L[1].indent .. enc[1]
            local body = {}
            for k = 2, #enc do body[#body + 1] = L[2].indent .. enc[k] end
            lines[L[2].line] = table.concat(body, p.eol)
            for k = 3, #L - 1 do lines[L[k].line] = false end
            stats.rs5k = stats.rs5k + 1
        end
    end

    local out = {}
    for i = 1, #p.lines do
        if lines[i] ~= false then out[#out + 1] = lines[i] end
    end
    local text = table.concat(out, p.eol) .. (p.trailing and p.eol or "")
    return text, stats
end


--==== Copying ====--

-- Copy a file in chunks, yielding between chunks so the GUI stays live.
-- Returns true or false + reason. Calls onBytes(n) as data is written.
local function copyFileChunked(src, dst, onBytes)
    local fi = io.open(src, "rb")
    if not fi then return false, "cannot open " .. src end
    r.RecursiveCreateDirectory(dirOf(dst), 0)
    local fo = io.open(dst, "wb")
    if not fo then fi:close(); return false, "cannot create " .. dst end
    while true do
        local chunk = fi:read(COPY_CHUNK_BYTES)
        if not chunk then break end
        fo:write(chunk)
        if onBytes then onBytes(#chunk) end
        coroutine.yield()
    end
    fi:close()
    fo:close()
    return true
end


--==== Report ====--

-- Size of what was written, for the before/after table (0 for files not written).
local function writtenBytes(paths)
    local n, bytes = 0, 0
    for _, p in ipairs(paths) do
        if fileExists(p) then n, bytes = n + 1, bytes + fileSize(p) end
    end
    return n, bytes
end

local function writeReport(A, R)
    local t = A.totals
    -- Each detailed section opens with a headline; the headlines are also
    -- gathered into the summary at the top of the report.
    local sections, L = {}, nil
    local function section(fmt, ...)
        local head = select('#', ...) > 0 and fmt:format(...) or fmt
        L = { head }
        sections[#sections + 1] = { head = head, lines = L }
    end
    local function add(fmt, ...) L[#L + 1] = select('#', ...) > 0 and fmt:format(...) or fmt end

    if R.failed and #R.failed > 0 then
        local nConv, nVer = 0, 0
        for _, f in ipairs(R.failed) do
            if f.stage == "verify" then nVer = nVer + 1 else nConv = nConv + 1 end
        end
        section("FAILED sources (%d: %d while converting, %d while verifying) - no sessions were written:",
            #R.failed, nConv, nVer)
        for _, f in ipairs(R.failed) do
            add("  %s", f.media.path)
            add("      Failed while : %s", f.stage == "verify"
                and "verifying (the conversion finished, but the result didn't check out)"
                or "converting")
            add("      What happened: %s", f.reason)
            if f.log then add("      ffmpeg log   : %s", f.log) end
            if f.script then add("      Job script   : %s  (run it in a command prompt to repeat these steps)", f.script) end
        end
        add("  How to recover:")
        add("    Nothing was lost: the sources that converted are kept in the destination, and each is listed")
        add("    in %s there once it has converted and verified. Fix the cause (for example free", PROGRESS_FILE)
        add("    disk space, or a source that can't be read), then press Compact again with the same destination:")
        add("    only the sources that are missing or failed are converted, then the sessions are written.")
        add("    To change settings (handles, merge gaps, float to 24-bit, video), choose a new destination instead,")
        add("    so no files of this plan are left behind in it.")
    end

    section("Sessions (%d, %d of them added because a session uses them as a subproject):",
        #A.sessions, #A.auto_sessions)
    for _, s in ipairs(A.sessions) do
        local st = R.session_stats and R.session_stats[s] or {}
        add("  %s -> %s  (%d takes remapped, %d paths updated, %d outside paths made absolute, %d RS5K(s) updated, " ..
            "%d take name(s) given the new extension, %d take channel mode(s) renumbered, " ..
            "%d reversed/section take(s) trimmed%s)%s",
            s.rel, s.dest, st.remapped or 0, st.relinked or 0, st.external or 0, st.rs5k or 0, st.renamed or 0,
            st.chanmode or 0, st.sections or 0,
            A.discard_inactive and (", %d inactive take(s) discarded"):format(st.discarded or 0) or "",
            s.auto and ("  ADDED: subproject of " .. s.sub_of) or "")
    end
    section("Subprojects in use (%d) and their renders (.rpp-PROX, copied as-is: %d, %s):",
        #A.subprojects, t.prox_n, fmtBytes(t.prox_bytes))
    for _, sub in ipairs(A.subprojects) do
        add("  %s  (used by %s)", sub.session.rel, table.concat(sub.used_by, ", "))
        add("      render: %s", sub.prox and (sub.prox.path .. " -> " .. sub.prox.dest)
            or "NONE FOUND - nothing for the parent sessions to play until it is rendered")
    end
    local function notAdded(list)
        local out, bytes = {}, 0
        for _, u in ipairs(list) do
            if not state.manual.include[pathKey(u.path)] then out[#out + 1] = u; bytes = bytes + u.size end
        end
        return out, bytes
    end
    local proxLeft, proxLeftBytes = notAdded(A.unused_prox)
    section("Subproject renders no archived session uses, NOT archived (%d, %s):", #proxLeft, fmtBytes(proxLeftBytes))
    for _, u in ipairs(proxLeft) do add("  %s", u.path) end
    section("Converted sources (%d -> %d files)  original %s, kept audio %s raw, written %s",
        t.convert_n, t.segments, fmtBytes(t.src_bytes), fmtBytes(t.kept_raw), fmtBytes(R.out_bytes or 0))
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" then
            local i = m.info
            add("  %s  [%s %d-bit %d ch %d Hz, %s, %s]%s", m.path, i.kind, i.bits, i.channels, i.srate,
                fmtTime(i.duration), m.codec, m.whole_reason and ("  WHOLE: " .. m.whole_reason) or "")
            for _, sg in ipairs(m.segs) do
                add("      %s  %s - %s  (%s)%s%s", sg.out_path, fmtTime(sg.sf / i.srate), fmtTime(sg.ef / i.srate),
                    fmtTime((sg.ef - sg.sf) / i.srate), sg.keep and ("  KEEPS " .. chanText(m, sg)) or "",
                    sg.md5 and ("  MD5 " .. sg.md5) or "")
            end
        end
    end
    -- 32-bit float sources, and what the float-to-24-bit setting did with each.
    local floats, nReduced, nExact, nOver = {}, 0, 0, 0
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" and m.info.kind == "float" then
            floats[#floats + 1] = m
            if m.reduced24 then nReduced = nReduced + 1 end
            if m.exact24 then nExact = nExact + 1 end
            if m.peak_db and m.peak_db > 0 then nOver = nOver + 1 end
        end
    end
    if #floats > 0 then
        if A.float_to_24 then
            section("32-bit float sources (%d): %d saved as 24-bit, rounded (NOT lossless); %d saved as 24-bit " ..
                "losslessly; %d kept as float (peaks over 0 dBFS); %d not checked:", #floats, nReduced, nExact,
                nOver, #floats - nReduced - nExact - nOver)
            for _, m in ipairs(floats) do
                add("  %s  -  %s", m.path, m.float_note or "not checked: kept as float (see Warnings)")
            end
        else
            section("32-bit float sources (%d): all kept as float (saving float as 24-bit is off):", #floats)
            for _, m in ipairs(floats) do add("  %s", m.path) end
        end
    end
    local v = t.video
    section("%s (%d -> %d files)  original %s, written %s; %s:", videoLabel(A), v.src_n, v.out_n,
        fmtBytes(v.src_bytes), fmtBytes(R.video_out_bytes or 0), A.reencode_video
        and ("re-encoded%s (%s quality %d, NOT lossless); the sound is copied"):format(
            A.trim_video and "" or " whole, not trimmed", VIDEO_H265 and "HEVC" or "H.264", VIDEO_QUALITY)
        or "copied, not re-encoded: each piece starts on the keyframe before its handle")
    for _, m in ipairs(A.media_list) do
        if m.kind == "video" then
            local P = m.vinfo
            add("  %s  [%s %dx%d, %d sound stream(s), %s%s]%s", m.path, P.vcodec, P.width or 0, P.height or 0, P.audio,
                fmtTime(P.duration), P.creation and (", recorded " .. P.creation) or "",
                m.whole_reason and ("  WHOLE: " .. m.whole_reason) or "")
            if A.reencode_video and m.video_enc then
                add("      encoded with %s%s", m.video_enc.codec,
                    m.video_enc.gpu and (" (%s GPU)"):format(m.video_enc.name)
                    or m.video_enc.why and (" on the CPU: " .. m.video_enc.why) or " on the CPU")
            end
            for _, sg in ipairs(m.segs) do
                add("      %s  %s - %s  (%s)%s%s", sg.out_path, fmtTime(sg.s), fmtTime(sg.e), fmtTime(sg.e - sg.s),
                    (sg.s > 0 and sg.date_iso) and ("  recorded " .. sg.date_iso) or "",
                    sg.md5 and ("  " .. sg.md5) or "")
            end
        end
    end
    section("Media used by the sessions, copied as-is (%d, %s):", t.copy_n, fmtBytes(t.copy_bytes))
    for _, m in ipairs(A.media_list) do
        if m.kind == "copy" then
            add("  %s -> %s  [%s%s]", m.path, m.dest, CATEGORY_LABEL[m.category] or "media",
                m.copy_reason and (": " .. m.copy_reason) or "")
        end
    end
    section("Media outside the source folder (%d: %s; %s): %s", t.ext_n, t.ext_types, fmtBytes(t.ext_bytes),
        A.include_external and "INCLUDED - archived under _external\\"
        or "SKIPPED - not archived; the archived sessions point at the original files with absolute paths")
    for _, m in ipairs(A.external) do
        local where = (m.kind == "convert" or m.kind == "video") and m.segs[1].out_path or m.kind == "copy" and m.dest
            or m.kind == "session" and (A.sessions_by_key[m.key].dest .. " (archived as a session)") or "left in place"
        add("  %s  (%s, %s, used by %s) -> %s", m.path, m.rs5k and "RS5K sample" or CATEGORY_TYPE[m.category] or "media",
            fmtBytes(m.size), table.concat(m.used_by, ", "), where)
    end
    section("RS5K samplers (%d instance(s)): samples are archived whole, and the paths inside each RS5K are " ..
        "rewritten (%s):", #A.rs5k, RS5K_RELATIVE_PATHS and "relative to the session" or "absolute")
    for _, inst in ipairs(A.rs5k) do
        add("  [%s] track \"%s\"", inst.session.rel, inst.track)
        for _, ref in ipairs(inst.refs) do
            local m = ref.resolved and A.media[pathKey(ref.resolved)]
            local where = not m and "OFFLINE - not archived, path not updated"
                or m.kind == "convert" and m.segs[1].out_path or m.kind == "copy" and m.dest
                or m.kind == "external" and "left in place (outside the source folder)" or "?"
            add("      %s -> %s%s", ref.raw, where, ref.mode == "relinked" and "  (relinked by name)" or "")
        end
    end
    section("OFFLINE media RELINKED by file name (%d file reference(s)):", #A.relinked_rows)
    if #A.relinked_rows > 0 then
        add("  These sessions point at files that don't exist. Each was matched to the only file with")
        add("  the same name in the source folder and archived from it. Best practice: relink these")
        add("  inside each session in REAPER before archiving. The original sessions were not changed.")
    end
    for _, o in ipairs(A.relinked_rows) do
        add("  [%s] %s  ->  %s  (x%d)%s", o.session, o.raw, o.path, o.count, o.rs5k and "  RS5K sample" or "")
    end
    section("OFFLINE media NOT relinked (%d file reference(s)):", #A.offline_rows)
    if #A.offline_rows > 0 then
        add("  These files were NOT copied, and their paths in the archived sessions were NOT updated:")
        add("  they are still offline in the archive.")
    end
    for _, o in ipairs(A.offline_rows) do
        if o.reason == "ambiguous" then
            add("  [%s] %s  (x%d) - %d files share this name:", o.session, o.raw, o.count, #o.candidates)
            for _, c in ipairs(o.candidates) do add("        %s", c) end
        else
            add("  [%s] %s  (x%d) - no file with this name in the source folder%s", o.session, o.raw, o.count,
                o.rs5k and "  (RS5K sample)" or "")
        end
    end
    local audioLeft, audioLeftBytes = notAdded(A.unref_audio)
    section("Unreferenced audio, NOT archived (%d, %s):", #audioLeft, fmtBytes(audioLeftBytes))
    for _, u in ipairs(audioLeft) do add("  %s", u.path) end
    section("Sessions not selected, NOT archived (%d, %s):", #A.unselected_rpp, fmtBytes(t.unsel_bytes))
    for _, p in ipairs(A.unselected_rpp) do add("  %s", p) end
    local extras = extraCopies(A, A.copy_other)
    local others, added, skipped = {}, {}, {}
    for _, e in ipairs(extras) do if e.added then added[#added + 1] = e else others[#others + 1] = e end end
    if A.copy_other then
        for _, o in ipairs(A.other_files) do
            if state.manual.skip[pathKey(o.path)] then skipped[#skipped + 1] = o end
        end
        section("Other files copied (%d):", #others)
        for _, o in ipairs(others) do add("  %s -> %s", o.path, o.dest) end
        section("Other files left out by hand, NOT copied (%d):", #skipped)
        for _, o in ipairs(skipped) do add("  %s", o.path) end
    else
        section("Other files NOT copied (%d, %s):", #A.other_files, fmtBytes(t.other_bytes))
        for _, o in ipairs(A.other_files) do add("  %s", o.path) end
    end
    section("Left-out files added by hand, copied as they are (%d):", #added)
    for _, o in ipairs(added) do add("  %s -> %s", o.path, o.dest) end
    section("Warnings (%d):", #A.warnings + #(R.errors or {}))
    for _, w in ipairs(A.warnings) do add("  %s", w) end
    for _, e in ipairs(R.errors or {}) do add("  ERROR: %s", e) end

    -- Before -> after, for everything the archived sessions use.
    local dests = { sessions = {}, audio = {}, video = {}, prox = {}, copy = {}, other = {} }
    for _, s in ipairs(A.sessions) do dests.sessions[#dests.sessions + 1] = s.dest end
    for _, px in ipairs(A.proxies) do dests.prox[#dests.prox + 1] = px.dest end
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" then
            for _, sg in ipairs(m.segs) do dests.audio[#dests.audio + 1] = sg.out_path end
        elseif m.kind == "video" then
            for _, sg in ipairs(m.segs) do dests.video[#dests.video + 1] = sg.out_path end
        elseif m.kind == "copy" then
            dests.copy[#dests.copy + 1] = m.dest
        end
    end
    dests.added = {}
    local nAdded, addedBytes = 0, 0
    for _, e in ipairs((extraCopies(A, A.copy_other))) do
        if e.added then
            dests.added[#dests.added + 1] = e.dest
            nAdded, addedBytes = nAdded + 1, addedBytes + e.size
        else
            dests.other[#dests.other + 1] = e.dest
        end
    end
    local sizeRows = {
        { "Sessions (.rpp)",          #A.sessions,     t.sess_bytes,  dests.sessions },
        { "Audio, converted",         t.convert_n,     t.src_bytes,   dests.audio },
        { A.trim_video and "Video, trimmed" or "Video, re-encoded", t.video.src_n, t.video.src_bytes, dests.video },
        { "Subproject renders",       t.prox_n,        t.prox_bytes,  dests.prox },
        { "Other media, as-is",       t.copy_n,        t.copy_bytes,  dests.copy },
        { "Other files" .. (A.copy_other and "" or " (not copied)"), #A.other_files, t.other_bytes, dests.other },
    }
    if nAdded > 0 then sizeRows[#sizeRows + 1] = { "Left out, added by hand", nAdded, addedBytes, dests.added } end

    local out = {}
    local function put(fmt, ...) out[#out + 1] = select('#', ...) > 0 and fmt:format(...) or fmt end
    local selected = 0
    for _, s in ipairs(A.sessions) do if s.selected then selected = selected + 1 end end

    put("JROPE Project Archiver - report")
    put("Created : %s", os.date("%Y-%m-%d %H:%M:%S"))
    put("")
    put("== Settings ==")
    put("Source              : %s", A.src_root)
    put("Destination         : %s", A.dest_root)
    put("Sessions            : %d selected, %d added as subprojects of those, %d not selected",
        selected, #A.sessions - selected, #A.unselected_rpp)
    put("Handles             : %.3g s%s", A.handle_sec,
        A.handle_sec <= MIN_HANDLE_SEC and " (the minimum: stretched and resampled takes read a little past their edges)" or "")
    put("Merge gaps under    : %.3g s", A.merge_gap)
    put("Keep whole above    : %d%% of the file", A.whole_pct)
    put("Verify              : %s", A.verify and "on" or "off")
    put("Audio (WAV)         : %s", A.compress_audio and A.trim_audio and "trimmed and losslessly compressed"
        or A.compress_audio and "losslessly compressed whole, not trimmed"
        or A.trim_audio and "trimmed, kept as WAV in its own sample format (not compressed)"
        or "copied unchanged (trimming and compressing audio are off)")
    put("Float to 24-bit     : %s", not A.compress_audio and "off - audio is not compressed" or A.float_to_24
        and "on - 32-bit float that never goes above 0 dBFS is saved as 24-bit FLAC (not lossless)"
        or "off - 32-bit float is saved losslessly as WavPack float")
    put("Poly files          : %s", A.drop_channels
        and "each piece drops the channels none of its takes play (when they all pick a mono channel or stereo pair)"
        or "every channel kept")
    put("Inactive takes      : %s", A.discard_inactive
        and "discarded - each item keeps only its active take (items that play all takes keep them all)"
        or "kept")
    put("Video (MP4/MOV)     : %s", not A.trim_video and not A.reencode_video
        and "copied whole (trimming and re-encoding video are off)"
        or not A.trim_video and ("re-encoded whole, not trimmed (%s quality %d, not lossless)"):format(
            VIDEO_H265 and "HEVC" or "H.264", VIDEO_QUALITY)
        or A.reencode_video and ("trimmed and re-encoded (%s quality %d, not lossless)"):format(
            VIDEO_H265 and "HEVC" or "H.264", VIDEO_QUALITY)
        or "trimmed without re-encoding (pieces start on keyframes)")
    put("Outside media       : %s", A.include_external and "included (under _external\\)" or "left in place")
    put("Other files         : %s", A.copy_other and "copied" or "not copied")
    put("RS5K sample paths   : %s", RS5K_RELATIVE_PATHS and "relative to the session" or "absolute")
    put("ffmpeg              : %s", A.ffmpeg or "?")
    put("")
    put("== Result ==")
    put("Result : %s", R.result or "?")
    if R.resumed then
        local z = R.resumed
        put("Resumed: an earlier run into this destination. %d source(s) kept as it converted and verified them; " ..
            "%d already there checked against the original (%d didn't match and were converted again); %d converted now.",
            z.reuse, z.check, z.redone, z.encode)
    end
    if R.dates then
        put("File dates: set on %d file(s)%s.%s", R.dates.set,
            (R.dates.video or 0) > 0 and (": %d trimmed video piece(s) dated to their first frame, the rest given " ..
                "their original's created and modified dates"):format(R.dates.video)
                or ", each given its original's created and modified dates",
            #R.dates.failed > 0 and ("  %d couldn't be set (see Warnings)."):format(#R.dates.failed) or "")
    end
    put("")
    put("Size of what the archived sessions use, before -> after:")
    local bN, bB, aN, aB = 0, 0, 0, 0
    local function sizeLine(label, n1, b1, n2, b2)
        put("  %-30s %5d file(s) %10s  ->  %5d file(s) %10s", label, n1, fmtBytes(b1), n2, fmtBytes(b2))
    end
    for _, row in ipairs(sizeRows) do
        local n2, b2 = writtenBytes(row[4])
        sizeLine(row[1], row[2], row[3], n2, b2)
        bN, bB, aN, aB = bN + row[2], bB + row[3], aN + n2, aB + b2
    end
    sizeLine("Total", bN, bB, aN, aB)
    if bB > 0 then put("  The archive is %d%% of the size before.", math.floor(aB / bB * 100 + 0.5)) end
    put("")
    local leftBytes = { [A.unref_audio] = 0, [A.unused_prox] = 0 }    -- less the files added by hand
    for list in pairs(leftBytes) do
        for _, u in ipairs(list) do
            if not state.manual.include[pathKey(u.path)] then leftBytes[list] = leftBytes[list] + u.size end
        end
    end
    put("Source folder: %s in %d file(s). Left out of the archive: %s of unused audio, %s of unused " ..
        "subproject renders, %s of unselected sessions, %s of peaks and backups.",
        fmtBytes(t.folder_bytes), t.folder_n, fmtBytes(leftBytes[A.unref_audio]), fmtBytes(leftBytes[A.unused_prox]),
        fmtBytes(t.unsel_bytes), fmtBytes(t.skip_bytes))
    if not A.include_external and t.ext_left_bytes > 0 then
        put("Not counted above: %s of media outside the source folder, left in place.", fmtBytes(t.ext_left_bytes))
    end
    put("")
    put("== Summary (each section is detailed below) ==")
    for _, sec in ipairs(sections) do put("  %s", (sec.head:gsub(":$", ""))) end
    put("")
    put("== Details ==")
    for _, sec in ipairs(sections) do
        put("")
        for _, line in ipairs(sec.lines) do out[#out + 1] = line end
    end

    local path = joinPath(A.dest_root, REPORT_FILE)
    writeFile(path, table.concat(out, WIN and "\r\n" or "\n") .. (WIN and "\r\n" or "\n"))
    return path
end


--==== Compact ====--

-- Progress file: one line per converted file, appended as soon as its source
-- has converted and verified, so a failed or cancelled run can be resumed.
-- Deleted when a run finishes OK.
local function progressPath(A) return joinPath(A.dest_root, PROGRESS_FILE) end
local function oldProgressPath(A) return joinPath(A.dest_root, OLD_PROGRESS_FILE) end

local function appendProgress(A, m)
    local path = progressPath(A)
    -- A run started by an earlier version carries on under the new name.
    if not fileExists(path) and fileExists(oldProgressPath(A)) then os.rename(oldProgressPath(A), path) end
    local isNew = not fileExists(path)
    local f = io.open(path, "ab")
    if not f then return end
    if isNew then
        f:write("jrope Project Archiver - progress of an unfinished run. Compact uses it to resume; ",
            "it is deleted when a run finishes OK.\n")
        f:write("source\t", A.src_root, "\n")
    end
    for _, sg in ipairs(m.segs) do
        f:write(table.concat({ "file", m.path, tostring(m.size), progressCodec(m, sg), tostring(sg.sf), tostring(sg.ef),
            sg.out_path, tostring(fileSize(sg.out_path)), sg.md5 or "-" }, "\t"), "\n")
    end
    f:close()
end

local function readProgress(A)
    local text = readFile(progressPath(A)) or readFile(oldProgressPath(A))
    if not text then return nil end
    local P = { entries = {} }
    for line in text:gmatch("[^\r\n]+") do
        local f = {}
        for v in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
        if f[1] == "source" then
            P.source = f[2]
        elseif f[1] == "file" and #f >= 9 then
            P.entries[pathKey(f[7])] = { src = f[2], src_size = tonumber(f[3]), codec = f[4],
                sf = tonumber(f[5]), ef = tonumber(f[6]), out_size = tonumber(f[8]), md5 = f[9] }
        end
    end
    return P
end

-- Whether Compact may write into the destination. A new or empty folder is
-- fine; so is one holding an earlier compact of the same source, which is
-- then resumed. Returns true + (the earlier run's progress, or nil), or
-- false + reason.
local function destIsUsable(A)
    if relUnder(A.dest_root, A.src_root) or pathKey(A.dest_root) == pathKey(A.src_root) then
        return false, "The destination can't be inside the source folder."
    end
    if relUnder(A.src_root, A.dest_root) then
        return false, "The destination can't contain the source folder."
    end
    if not DirExists(A.dest_root) then return true end
    r.EnumerateFiles(A.dest_root, -1)
    r.EnumerateSubdirectories(A.dest_root, -1)
    if not (r.EnumerateFiles(A.dest_root, 0) or r.EnumerateSubdirectories(A.dest_root, 0)) then return true end

    -- Not empty: is it an earlier compact of this source? Runs from before the
    -- progress file existed are recognised by their report.
    local prev = readProgress(A)
    local src = prev and prev.source
    if not src then
        local report = readFile(joinPath(A.dest_root, REPORT_FILE)) or readFile(joinPath(A.dest_root, OLD_REPORT_FILE))
        src = report and report:match("\nSource%s+:%s*([^\r\n]+)")
        if src then prev = { entries = {} } end
    end
    if not src then
        return false, "The destination folder isn't empty and isn't an earlier compact. Choose an empty or new folder."
    end
    if pathKey(normPath(src)) ~= pathKey(A.src_root) then
        return false, ("The destination holds a compact of another folder (%s). Choose an empty or new folder.")
            :format(src)
    end
    return true, prev
end

-- What a resumed run does with each converted source:
--   "reuse"  - the progress file says its files were converted and verified with
--              this exact plan, and they are still there: kept as they are.
--   "check"  - its files are there but not vouched for (an older run, or another
--              plan): compared with the source; converted again if they differ.
--   "encode" - converted as usual.
local function resumeAction(A, m, prev)
    if not prev then return "encode" end
    local vouched = true
    for _, sg in ipairs(m.segs) do
        local size = fileExists(sg.out_path) and fileSize(sg.out_path) or 0
        if size == 0 then return "encode" end
        local e = prev.entries[pathKey(sg.out_path)]
        if not (e and pathKey(e.src) == pathKey(m.path) and e.src_size == m.size and e.codec == progressCodec(m, sg)
                and e.sf == sg.sf and e.ef == sg.ef and e.out_size == size and (e.md5 ~= "-" or not A.verify)) then
            vouched = false
        end
    end
    return vouched and "reuse" or "check"
end

-- Sets m.resume_action on every converted source; returns the counts.
local function planResume(A, prev)
    local n = { reuse = 0, check = 0, encode = 0 }
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" or m.kind == "video" then
            m.resume_action = resumeAction(A, m, prev)
            n[m.resume_action] = n[m.resume_action] + 1
        end
    end
    return n
end


-- File dates. Every media file in the archive gets the created and modified
-- dates of the file it came from. A trimmed video piece is dated to when its
-- first frame was recorded (the original's capture date plus where the piece
-- starts), the same date ffmpeg wrote inside it. Sessions and subproject
-- renders keep the time they were written (a render must stay newer than its
-- session). One script sets them all. Returns { set = n, failed = { msgs } }.
local function stampDates(A, jobDir)
    local items = {}
    local function addCopy(src, dst) items[#items + 1] = { src = src, dst = dst, add = 0 } end
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" then
            for _, sg in ipairs(m.segs) do addCopy(m.path, sg.out_path) end
        elseif m.kind == "video" then
            for _, sg in ipairs(m.segs) do
                if sg.s > 0 and sg.date_iso then
                    items[#items + 1] = { dst = sg.out_path, iso = sg.date_iso }
                else
                    items[#items + 1] = { src = m.path, dst = sg.out_path, add = sg.s }
                end
            end
        elseif m.kind == "copy" then
            addCopy(m.path, m.dest)
        end
    end
    for _, o in ipairs((extraCopies(A, A.copy_other))) do addCopy(o.path, o.dest) end
    local present = {}
    for _, it in ipairs(items) do if fileExists(it.dst) then present[#present + 1] = it end end
    if #present == 0 then return { set = 0, failed = {} } end

    local job = newJob(jobDir, "dates", 1)
    local base = job.script:gsub("%.%a+$", "")
    local out = base .. ".out.txt"
    local lines = {}
    local cmd
    if WIN then
        local function ps(s) return "'" .. s:gsub("'", "''") .. "'" end
        lines[1] = "$ErrorActionPreference = 'Stop'"
        lines[2] = "function C($s, $d, $add) { try { $a = Get-Item -LiteralPath $s; $i = Get-Item -LiteralPath $d; " ..
            "$i.CreationTimeUtc = $a.CreationTimeUtc.AddSeconds($add); $i.LastWriteTimeUtc = $a.LastWriteTimeUtc.AddSeconds($add) } " ..
            "catch { \"FAIL`t$d`t$($_.Exception.Message)\" } }"
        lines[3] = "function T($d, $iso) { try { $t = [DateTime]::Parse($iso, [Globalization.CultureInfo]::InvariantCulture, " ..
            "[Globalization.DateTimeStyles]::AdjustToUniversal); $i = Get-Item -LiteralPath $d; " ..
            "$i.CreationTimeUtc = $t; $i.LastWriteTimeUtc = $t } catch { \"FAIL`t$d`t$($_.Exception.Message)\" } }"
        for _, it in ipairs(present) do
            if it.iso then
                lines[#lines + 1] = ("T %s %s"):format(ps(it.dst), ps(it.iso))
            else
                lines[#lines + 1] = ("C %s %s %s"):format(ps(it.src), ps(it.dst), fmtNum(it.add))
            end
        end
        local ps1 = base .. ".ps1"
        -- With a byte-order mark, Windows PowerShell reads the paths as UTF-8.
        writeFile(ps1, "\239\187\191" .. table.concat(lines, "\r\n") .. "\r\n")
        cmd = ("powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File %s > %s"):format(q(ps1), q(out))
    else
        -- Only the modified date can be set here.
        for _, it in ipairs(present) do
            if it.iso then
                local e = IsoUtcToEpoch(it.iso) or 0
                lines[#lines + 1] = ("TZ=UTC touch -m -t %s %s || echo \"FAIL\t%s\""):format(
                    os.date("!%Y%m%d%H%M.%S", math.floor(e)), shQuote(it.dst), it.dst)
            else
                lines[#lines + 1] = ("touch -m -r %s %s || echo \"FAIL\t%s\""):format(shQuote(it.src), shQuote(it.dst), it.dst)
            end
        end
        local sh = base .. ".dates.sh"
        writeFile(sh, table.concat(lines, "\n") .. "\n")
        cmd = ("/bin/sh %s > %s"):format(q(sh), q(out))
    end
    jobScript(job, { { cmd = cmd, what = "Setting file dates", stage = "convert" } })
    local res
    local ok = startJobScript(job)
    while ok do
        res = jobResult(job)
        if res then break end
        coroutine.yield("frame")
    end
    local result = { set = 0, failed = {} }
    if not res or not res.ok then
        result.failed[1] = res and (stepFailure(job, res)) or "couldn't start the date script"
        return result
    end
    for line in (readFile(out) or ""):gmatch("[^\r\n]+") do
        local d, why = line:match("^FAIL\t([^\t]*)\t?(.*)$")
        if d then result.failed[#result.failed + 1] = ("%s (%s)"):format(d, why ~= "" and why or "?") end
    end
    result.set = #present - #result.failed
    result.video = 0
    for _, it in ipairs(present) do if it.iso then result.video = result.video + 1 end end
    for _, p in ipairs({ job.script, job.done, job.log, out, base .. ".ps1", base .. ".dates.sh" }) do os.remove(p) end
    return result
end

local function compactTask()
    local A = state.analysis
    A.verify = state.verify
    A.copy_other = state.copy_other
    local R = { errors = {}, failed = {}, session_stats = {}, out_bytes = 0, video_out_bytes = 0 }

    local ok, prev = destIsUsable(A)
    if not ok then state.status = prev; return end

    A.ffmpeg = GetExternalExePath(EXT_STATE_SECTION, FFMPEG_EXT_KEY, "ffmpeg", "Locate ffmpeg", not HEADLESS)
    if not A.ffmpeg then state.status = "ffmpeg is needed to convert the audio."; return end
    state.ffmpeg = A.ffmpeg

    r.RecursiveCreateDirectory(A.dest_root, 0)

    local jobDir = newJobDir("jrope_compact")

    -- 1. Encode (and verify) every source, a few at a time. When resuming, the
    --    sources an earlier run finished are kept or checked instead.
    local counts = planResume(A, prev)
    if prev then
        R.resumed = { reuse = counts.reuse, check = counts.check, encode = counts.encode, redone = 0 }
        log("[compact] resuming: %d kept, %d to check, %d to convert", counts.reuse, counts.check, counts.encode)
    end
    local jobs, totalBytes = {}, 0
    local function addOut(m, bytes)
        if m.kind == "video" then R.video_out_bytes = R.video_out_bytes + bytes else R.out_bytes = R.out_bytes + bytes end
    end
    local function makeJob(m, mode)
        if m.kind == "video" then return buildVideoJob(A, m, jobDir, #jobs + 1, mode) end
        return buildJob(A, m, jobDir, #jobs + 1, mode)
    end
    -- Re-encoded video: pick the encoder once, if any video is to be made.
    if A.reencode_video then
        for _, m in ipairs(A.media_list) do
            if m.kind == "video" and m.resume_action ~= "reuse" then A.video_gpus = findGpuEncoders(A); break end
        end
    end
    for _, m in ipairs(A.media_list) do
        if m.kind == "convert" or m.kind == "video" then
            if m.resume_action == "reuse" then
                for _, sg in ipairs(m.segs) do
                    local e = prev.entries[pathKey(sg.out_path)]
                    sg.md5 = (e.md5 ~= "-") and e.md5 or nil
                    addOut(m, fileSize(sg.out_path))
                end
            else
                jobs[#jobs + 1] = makeJob(m, m.resume_action)
                totalBytes = totalBytes + (m.work_bytes or m.size)
            end
        end
    end

    local function fail(m, stage, reason, job)
        R.failed[#R.failed + 1] = { media = m, stage = stage, reason = reason,
                                    script = job and job.script, log = job and job.log }
        log("[encode] FAILED %s while %s: %s", m.path, STAGE_LABEL[stage] or stage, reason)
    end

    -- Jobs wait in 'pending', biggest first. The next to start is the first one
    -- there that fits: a video re-encode waits while VIDEO_ENCODES_AT_ONCE of its
    -- kind (CPU or GPU) are running, and the jobs behind it go ahead meanwhile.
    sortJobsBiggestFirst(jobs)
    local pending = {}
    for i, job in ipairs(jobs) do pending[i] = job end
    local function queue(job)
        job.weight = jobWeight(job.media)
        local at = #pending + 1
        for i, other in ipairs(pending) do
            if job.weight > other.weight then at = i; break end
        end
        table.insert(pending, at, job)
    end
    local encoding = { cpu = 0, gpu = 0 }
    local function takeNext()
        for i, job in ipairs(pending) do
            local kind = job.enc_kind
            if not kind or encoding[kind] < VIDEO_ENCODES_AT_ONCE[kind] then return table.remove(pending, i) end
        end
    end

    local running, finished, doneBytes = {}, 0, 0
    local t0 = r.time_precise()
    state.phase = "Converting audio and video..."
    while finished < #jobs do
        while not state.cancel and #running < math.max(1, state.jobs_max) do
            local job = takeNext()
            if not job then break end
            local launched, err = launchJob(job)
            if launched then
                running[#running + 1] = job
                if job.enc_kind then encoding[job.enc_kind] = encoding[job.enc_kind] + 1 end
                log("[encode] started %s (reads %s)%s", job.media.path, fmtBytes(job.weight or 0),
                    job.enc_kind and (" - " .. job.enc_kind .. " video encode") or "")
            else
                fail(job.media, "convert", err, job)
                finished = finished + 1
            end
        end
        if state.cancel and #running == 0 then break end

        for k = #running, 1, -1 do
            local job = running[k]
            local res = jobResult(job)
            if res then
                table.remove(running, k)
                if job.enc_kind then encoding[job.enc_kind] = encoding[job.enc_kind] - 1 end
                local m = job.media
                local good, reason, stage = checkJob(A, job, res)
                if good and job.mode == "encode" then
                    for _, sg in ipairs(m.segs) do
                        os.remove(sg.out_path)
                        if not os.rename(sg.part_path, sg.out_path) then
                            good, reason, stage = false, ("Could not rename %s to %s."):format(sg.part_path,
                                Basename(sg.out_path)), "convert"
                            break
                        end
                    end
                end
                if good then
                    for _, sg in ipairs(m.segs) do addOut(m, fileSize(sg.out_path)) end
                    appendProgress(A, m)
                    cleanupJob(job)
                    log("[encode] ok (%s) %s", job.mode, m.path)
                elseif job.mode == "check" then
                    -- The file already there isn't what this plan needs: convert it again.
                    log("[encode] existing output of %s doesn't match (%s); converting again", m.path, reason)
                    cleanupJob(job)
                    R.resumed.redone = R.resumed.redone + 1
                    jobs[#jobs + 1] = makeJob(m, "encode")
                    queue(jobs[#jobs])
                    totalBytes = totalBytes + (m.work_bytes or m.size)
                else
                    fail(m, stage, reason, job)
                end
                finished = finished + 1
                doneBytes = doneBytes + (m.work_bytes or m.size)
            end
        end

        state.progress = (totalBytes > 0) and (doneBytes / totalBytes) or 1
        local names = {}
        for _, j in ipairs(running) do names[#names + 1] = Basename(j.media.path) end
        state.detail = ("%d of %d sources, %s elapsed%s"):format(finished, #jobs,
            fmtTime(r.time_precise() - t0), #names > 0 and ("  |  " .. table.concat(names, ", ")) or "")
        coroutine.yield("frame")
    end

    if state.cancel then
        R.result = "CANCELLED during conversion - no sessions written."
        local path = writeReport(A, R)
        state.status = ("Cancelled. The sources converted so far are kept in the destination: press Compact " ..
            "again with the same destination to carry on from there. Report: %s"):format(path)
        return
    end
    if #R.failed > 0 then
        local nDone = 0
        for _, m in ipairs(A.media_list) do
            if (m.kind == "convert" or m.kind == "video") and fileExists(m.segs[1].out_path) then nDone = nDone + 1 end
        end
        R.result = ("FAILED - %d source(s) could not be converted, so no sessions were written. " ..
            "See \"Failed sources\" below."):format(#R.failed)
        local path = writeReport(A, R)
        state.status = ("%d source(s) failed, so no sessions were written. The %d source(s) that converted are kept: " ..
            "fix the cause, then press Compact again with the same destination to redo only the failed ones. " ..
            "Report: %s"):format(#R.failed, nDone, path)
        state.failures = {}
        for _, f in ipairs(R.failed) do
            state.failures[#state.failures + 1] = ("%s - failed while %s: %s"):format(Basename(f.media.path),
                STAGE_LABEL[f.stage] or f.stage, f.reason)
        end
        return
    end

    -- 2. Write the rewritten sessions.
    state.phase, state.progress = "Writing sessions...", 0
    for i, s in ipairs(A.sessions) do
        local text, stats = rewriteSession(A, s)
        if not writeFile(s.dest, text) then
            R.errors[#R.errors + 1] = "could not write " .. s.dest
        end
        R.session_stats[s] = stats
        state.progress = i / #A.sessions
        coroutine.yield()
    end

    -- 3. Copy the renders of the subprojects in use (after the sessions, so each
    --    render is newer than its archived .rpp), referenced non-WAV media, then
    --    (optionally) everything else.
    local copies, copyTotal = {}, 0
    for _, px in ipairs(A.proxies) do
        copies[#copies + 1] = { src = px.path, dst = px.dest, size = px.size }
        copyTotal = copyTotal + px.size
    end
    -- When resuming, media an earlier run already copied (same size) is kept.
    -- Renders are always copied again, so they stay newer than their sessions.
    for _, m in ipairs(A.media_list) do
        if m.kind == "copy" then
            copies[#copies + 1] = { src = m.path, dst = m.dest, size = m.size, keep = prev ~= nil }
            copyTotal = copyTotal + m.size
        end
    end
    for _, o in ipairs((extraCopies(A, A.copy_other))) do
        copies[#copies + 1] = { src = o.path, dst = o.dest, size = o.size, keep = prev ~= nil }
        copyTotal = copyTotal + o.size
    end
    state.phase, state.progress = "Copying other media...", 0
    local copied = 0
    for i, c in ipairs(copies) do
        if state.cancel then break end
        state.detail = ("%d of %d: %s"):format(i, #copies, Basename(c.src))
        if c.keep and fileExists(c.dst) and fileSize(c.dst) == c.size then
            copied = copied + c.size
        else
            local good, err = copyFileChunked(c.src, c.dst, function(n)
                copied = copied + n
                state.progress = (copyTotal > 0) and (copied / copyTotal) or 1
            end)
            if not good then R.errors[#R.errors + 1] = err end
        end
    end

    -- 4. File dates, then the report.
    if not state.cancel then
        state.phase, state.progress, state.detail = "Setting file dates...", -1, ""
        R.dates = stampDates(A, jobDir)
        for _, f in ipairs(R.dates.failed) do
            A.warnings[#A.warnings + 1] = "Couldn't set the file dates of " .. f
        end
    end
    if state.cancel then
        R.result = "CANCELLED while copying - sessions written, some media missing."
    elseif #R.errors > 0 then
        R.result = ("DONE WITH %d ERROR(S) - see below."):format(#R.errors)
    else
        R.result = "OK"
        -- Finished: the progress file and any partial files a failed run left are no longer needed.
        os.remove(progressPath(A))
        os.remove(oldProgressPath(A))
        for _, m in ipairs(A.media_list) do
            if m.kind == "convert" or m.kind == "video" then
                for _, sg in ipairs(m.segs) do os.remove(sg.part_path) end
            end
        end
    end
    local reportPath = writeReport(A, R)
    state.progress = 1
    local v = A.totals.video
    local sizes = {}
    if A.totals.convert_n > 0 then
        sizes[1] = ("audio %s -> %s"):format(fmtBytes(A.totals.src_bytes), fmtBytes(R.out_bytes))
    elseif v.src_n == 0 then
        sizes[1] = "media copied as it is"
    end
    if v.src_n > 0 then sizes[#sizes + 1] = ("video %s -> %s"):format(fmtBytes(v.src_bytes), fmtBytes(R.video_out_bytes)) end
    state.status = ("%s  %d session(s) written, %s. Report: %s")
        :format(R.result, #A.sessions, table.concat(sizes, ", "), reportPath)
    log("[compact] %s", state.status)
    if r.CF_ShellExecute and R.result == "OK" then r.CF_ShellExecute(A.dest_root) end
end


--==== Task driver ====--

local function startTask(name, fn)
    state.task_name = name
    state.cancel = false
    state.confirming = false
    state.failures = nil
    state.phase, state.progress, state.detail = "Starting...", -1, ""
    state.task = coroutine.create(function()
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then error(err, 0) end
    end)
end

-- Resume the running task until this frame's budget is spent, it finishes, or
-- it asks to wait for the next frame (yield "frame").
local function advanceTask()
    local deadline = r.time_precise() + FRAME_BUDGET_MS / 1000
    repeat
        local ok, res = coroutine.resume(state.task)
        if not ok then
            state.task = nil
            state.status = "Error: " .. tostring(res):match("[^\n]+")
            Msg("[Compact] ", tostring(res))
            return
        end
        if coroutine.status(state.task) == "dead" then
            state.task = nil
            return
        end
        if res == "frame" then return end
    until r.time_precise() >= deadline
end


---------------------------------
------------- GUI ---------------
---------------------------------

local ctx

local function currentProjectDir()
    local _, projPath = r.EnumProjects(-1, "")
    if not projPath or projPath == "" then return nil end
    return projPath:match("^(.*)[\\/]")
end

-- Sessions in 'list' (default: those found in the source folder) that are open
-- in REAPER with unsaved changes. Analyze reads the files on disk, so those
-- changes would be missed. Returns a list of { proj, path, rel }.
local function unsavedSessions(list)
    local found = {}
    if not r.IsProjectDirty then return found end
    local listed = {}
    for _, s in ipairs(list or state.sessions) do listed[pathKey(s.path)] = s end
    local i = 0
    while true do
        local proj, path = r.EnumProjects(i, "")
        if not proj then break end
        local s = path and path ~= "" and listed[pathKey(path)]
        if s and r.IsProjectDirty(proj) ~= 0 then
            found[#found + 1] = { proj = proj, path = path, rel = s.rel }
        end
        i = i + 1
    end
    return found
end

local function nameList(list)
    local names = {}
    for _, d in ipairs(list) do names[#names + 1] = "    " .. d.rel end
    return table.concat(names, "\n")
end

-- Save open sessions. Returns true, or false after saying which couldn't be saved.
local function saveSessions(dirty, what)
    local still = {}
    for _, d in ipairs(dirty) do
        r.Main_SaveProject(d.proj, false)
        log("[save] saved %s", d.path)
        if r.IsProjectDirty(d.proj) ~= 0 then still[#still + 1] = d end
    end
    if #still == 0 then return true end
    r.ShowMessageBox(("These sessions could not be saved, so %s:\n\n%s"):format(what, nameList(still)), SCRIPT_NAME, 0)
    return false
end

-- Before Analyze: offer to save open sessions with unsaved changes.
-- Returns true to go ahead with Analyze.
local function confirmUnsaved()
    local dirty = unsavedSessions()
    if #dirty == 0 then return true end
    local answer = r.ShowMessageBox(("%d session(s) to be analyzed are open in REAPER with unsaved changes:\n\n%s\n\n" ..
        "Analyze reads the saved files, so those changes would not be archived.\n\n" ..
        "Yes: save them, then analyze\nNo: analyze the saved files as they are\nCancel: don't analyze")
        :format(#dirty, nameList(dirty)), SCRIPT_NAME, 3)
    if answer == 2 then return false end                                   -- Cancel
    if answer == 6 then return saveSessions(dirty, "Analyze was not started") end   -- Yes
    return true                                                            -- No
end

-- Sessions whose file on disk is no longer what Analyze read (saved again since,
-- or gone). Returns a list of { rel }.
local function sessionsChangedSinceAnalyze(A)
    local changed = {}
    for _, s in ipairs(A.sessions) do
        if s.parsed and readFile(s.path) ~= s.parsed.raw then changed[#changed + 1] = { rel = s.rel } end
    end
    return changed
end

-- Before Compact: the archive holds the sessions as Analyze read them, so
-- changes since then (unsaved, or saved after Analyze) would not be archived.
-- Returns true to compact, "analyze" to analyze again, or false to do nothing.
local function confirmCompact(A)
    local dirty = unsavedSessions(A.sessions)
    if #dirty > 0 then
        local answer = r.ShowMessageBox(("%d session(s) to be archived are open in REAPER with unsaved changes:\n\n%s\n\n" ..
            "Compact writes the sessions as Analyze read them, so those changes would not be archived.\n\n" ..
            "Yes: save them and analyze again (then review the plan and Compact)\n" ..
            "No: compact the sessions as analyzed\nCancel: don't compact")
            :format(#dirty, nameList(dirty)), SCRIPT_NAME, 3)
        if answer == 2 then return false end
        if answer == 6 then return saveSessions(dirty, "nothing was analyzed") and "analyze" or false end
    end
    local changed = sessionsChangedSinceAnalyze(A)
    if #changed > 0 then
        local answer = r.ShowMessageBox(("%d session(s) changed on disk since Analyze:\n\n%s\n\n" ..
            "Compact writes the sessions as Analyze read them, so the changes would not be archived, and the plan " ..
            "may no longer fit them.\n\nYes: analyze again (then review the plan and Compact)\nNo: don't compact")
            :format(#changed, nameList(changed)), SCRIPT_NAME, 4)
        return answer == 6 and "analyze" or false
    end
    return true
end

local function setSourceRoot(dir)
    -- Follow the source with the default destination, unless the user chose one.
    local wasDefault = state.dest_root == "" or state.dest_root == state.src_root .. DEST_SUFFIX
    state.src_root = normPath(dir)
    if wasDefault then state.dest_root = state.src_root .. DEST_SUFFIX end
    state.sessions = findSessions(state.src_root)
    state.analysis = nil
    state.status = ("Found %d session(s) in %s."):format(#state.sessions, state.src_root)
end

local function invalidate() state.analysis = nil; state.confirming = false end

-- Indeterminate-capable progress bar (same idea as the cleaner script's).
local function drawProgressBar(frac)
    local BAR_H, COL_BG, COL_FILL, COL_BORD = 18, 0x333333FF, 0x4DA6FFFF, 0x888888FF
    local dl = ImGui.GetWindowDrawList(ctx)
    local x0, y0 = ImGui.GetCursorScreenPos(ctx)
    local w = ImGui.GetContentRegionAvail(ctx)
    ImGui.DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + BAR_H, COL_BG)
    if frac >= 0 then
        local fx = x0 + w * math.max(0, math.min(1, frac))
        if fx > x0 then ImGui.DrawList_AddRectFilled(dl, x0, y0, fx, y0 + BAR_H, COL_FILL) end
    else
        local chipW = w * 0.3
        local tri = math.abs(((ImGui.GetTime(ctx) * 0.6) % 2) - 1)
        local cx0 = x0 + (w - chipW) * tri
        ImGui.DrawList_AddRectFilled(dl, cx0, y0, cx0 + chipW, y0 + BAR_H, COL_FILL)
    end
    ImGui.DrawList_AddRect(dl, x0, y0, x0 + w, y0 + BAR_H, COL_BORD)
    ImGui.Dummy(ctx, w, BAR_H)
end

local GREY, BLUE, ORANGE, GREEN, RED = 0x909090FF, 0x9090FFFF, 0xFFB050FF, 0x80E080FF, 0xFF6060FF

local function drawFolderRow(label, value, id, browseTitle)
    ImGui.Text(ctx, label)
    ImGui.SetNextItemWidth(ctx, -150)
    local changed, v = ImGui.InputText(ctx, "##" .. id, value)
    ImGui.SameLine(ctx)
    local browsed = ImGui.Button(ctx, "Browse...##" .. id)
    if browsed then
        local picked = BrowseForFolder(browseTitle, value)
        if picked then return true, picked, true end
    end
    return changed, v, false
end

-- A short bordered list of grouped offline-reference rows ('fmt' builds each line).
local function drawRefRows(A, id, rows, fmt)
    local h = ImGui.GetTextLineHeightWithSpacing(ctx) * math.min(6, #rows) + 8
    if ImGui.BeginChild(ctx, id, 0, h, ImGui.ChildFlags_Border) then
        for _, o in ipairs(rows) do
            local line = fmt(o)
            if o.rs5k then line = line .. "  (RS5K sample)" end
            if o.count > 1 then line = line .. ("  (x%d)"):format(o.count) end
            ImGui.Text(ctx, line)
        end
        ImGui.EndChild(ctx)
    end
end

local function planRow(what, before, after, how, colAfter, colHow)
    ImGui.TableNextRow(ctx)
    ImGui.TableNextColumn(ctx); ImGui.Text(ctx, what)
    ImGui.TableNextColumn(ctx); ImGui.Text(ctx, before)
    ImGui.TableNextColumn(ctx)
    if colAfter then ImGui.TextColored(ctx, colAfter, after) else ImGui.Text(ctx, after) end
    ImGui.TableNextColumn(ctx)
    ImGui.PushTextWrapPos(ctx, 0)
    ImGui.TextColored(ctx, colHow or GREY, how)
    ImGui.PopTextWrapPos(ctx)
end

-- A bordered, scrolling list of up to 'maxRows' visible lines.
local function listChild(id, n, maxRows, body)
    local h = ImGui.GetTextLineHeightWithSpacing(ctx) * math.min(maxRows, math.max(1, n)) + 8
    if ImGui.BeginChild(ctx, id, 0, h, ImGui.ChildFlags_Border) then
        body()
        ImGui.EndChild(ctx)
    end
end

local function drawPlanTable(A)
    local t = A.totals
    local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_BordersOuter
        | ImGui.TableFlags_SizingFixedFit
    if not ImGui.BeginTable(ctx, "##plan", 4, flags) then return end
    ImGui.TableSetupColumn(ctx, "")
    ImGui.TableSetupColumn(ctx, "Before (source)")
    ImGui.TableSetupColumn(ctx, "After (archive)")
    ImGui.TableSetupColumn(ctx, "What happens", ImGui.TableColumnFlags_WidthStretch)
    ImGui.TableHeadersRow(ctx)

    for _, row in ipairs(CODEC_ROWS) do
        local c = t.codec[row.key]
        if c then
            local what = row.key == "flac24" and "saved as 24-bit" or row.key == "wav" and "kept as WAV (not compressed)"
                or "losslessly compressed"
            local rs5k = c.rs5k > 0 and (", %d of them RS5K samples"):format(c.rs5k) or ""
            local how, col
            if A.trim_audio then
                how = ("trimmed to the parts the sessions use (+%.3g s handles), then %s%s%s"):format(A.handle_sec,
                    what, c.whole > 0 and (" - %d kept whole"):format(c.whole) or "", rs5k)
            else
                how = ("kept whole (trimming audio is off), %s%s"):format(what, rs5k)
            end
            if row.key == "flac24" then
                how = how .. ("; %d rounded to 24 bits (not technically lossless)%s")
                    :format(c.reduced24, c.exact24 > 0 and
                        ("; %d lossless (the samples already fit 24 bits)"):format(c.exact24) or "")
                col = c.reduced24 > 0 and ORANGE or nil
            elseif c.float_over > 0 then
                how = how .. ("; %d float source(s) kept as float: peaks over 0 dBFS"):format(c.float_over)
            end
            if c.poly > 0 then
                how = how .. ("; %d poly file(s) kept only the channels their takes play"):format(c.poly)
            end
            planRow(row.label,
                ("%d WAV, %s"):format(c.src_n, fmtBytes(c.src_bytes)),
                ("%d %s, ~%s"):format(c.out_n, row.out, fmtBytes(c.est)),
                how, GREEN, col)
        end
    end
    local v = t.video
    if v.src_n > 0 then
        local how = ("trimmed to the parts the sessions use (+%.3g s handles), "):format(A.handle_sec)
        if not A.trim_video then
            how = ("re-encoded whole, not trimmed (%s, not lossless; the size can't be estimated)"):format(
                VIDEO_H265 and "HEVC" or "H.264")
        elseif A.reencode_video then
            how = how .. ("then re-encoded (%s, not lossless; the size can't be estimated)%s"):format(
                VIDEO_H265 and "HEVC" or "H.264", v.whole > 0 and (" - %d re-encoded whole"):format(v.whole) or "")
        else
            how = how .. "cut on keyframes without re-encoding"
        end
        planRow(("Modified Video, %s"):format(table.concat(v.ext_list, "/")),
            ("%d video, %s"):format(v.src_n, fmtBytes(v.src_bytes)),
            ("%d file(s), ~%s"):format(v.out_n, fmtBytes(v.est)),
            how, GREEN, A.reencode_video and ORANGE or nil)
    end
    for _, row in ipairs(CATEGORY_ROWS) do
        local c = t.cat[row.key]
        if c then
            local what = ("%d %s, %s"):format(c.n, table.concat(c.ext_list, "/"), fmtBytes(c.bytes))
            planRow(row.label, what, what, row.how, nil, row.key == "audio_raw" and ORANGE or nil)
        end
    end
    planRow("Sessions", ("%d RPP, %s"):format(#A.sessions, fmtBytes(t.sess_bytes)), ("%d RPP"):format(#A.sessions),
        "media paths, item offsets and stretch markers updated" ..
            (#A.rs5k > 0 and (", and the sample paths in %d RS5K(s)"):format(#A.rs5k) or "") ..
            (#A.auto_sessions > 0 and ("; %d not selected but added, because a session uses them as subprojects")
                :format(#A.auto_sessions) or ""),
        nil, #A.auto_sessions > 0 and BLUE or nil)
    if #A.subprojects > 0 then
        local what = ("%d .rpp-PROX, %s"):format(t.prox_n, fmtBytes(t.prox_bytes))
        local missing = #A.subprojects - t.prox_n
        planRow("Subproject renders", what, what,
            ("renders of the %d subproject(s) the sessions use - copied as-is beside each subproject; REAPER " ..
                "plays these in the parent sessions%s"):format(#A.subprojects,
                missing > 0 and (" - %d subproject(s) have no render, see Warnings"):format(missing) or ""),
            nil, missing > 0 and ORANGE or nil)
    end
    if t.ext_n > 0 then
        local what = ("%d files, %s"):format(t.ext_n, fmtBytes(t.ext_bytes))
        if A.include_external then
            planRow("Outside the source folder", what, "in the rows above",
                ("%s - archived under _external\\ (counted in the rows above)"):format(t.ext_types))
        else
            planRow("Outside the source folder", what, "left in place",
                ("%s - not archived; the archived sessions keep referencing the original files")
                    :format(t.ext_types), ORANGE, ORANGE)
        end
    end
    -- Picked by hand in Details: other files left out, left-out files added.
    local nSkip, skipBytes, nAdd, addBytes = 0, 0, 0, 0
    for _, o in ipairs(A.other_files) do
        if state.manual.skip[pathKey(o.path)] then nSkip, skipBytes = nSkip + 1, skipBytes + o.size end
    end
    for _, group in ipairs({ A.unref_audio, A.unused_prox }) do
        for _, u in ipairs(group) do
            if state.manual.include[pathKey(u.path)] then nAdd, addBytes = nAdd + 1, addBytes + u.size end
        end
    end
    if #A.other_files > 0 then
        local what = ("%d files, %s"):format(#A.other_files, fmtBytes(t.other_bytes))
        if state.copy_other then
            planRow("Other files", what,
                ("%d files, %s"):format(#A.other_files - nSkip, fmtBytes(t.other_bytes - skipBytes)),
                "not used by any session (docs, photos...) - copied as-is; listed under Details" ..
                (nSkip > 0 and ("; %d left out by hand"):format(nSkip) or ""))
        else
            planRow("Other files", what, "not archived", "'Copy other files' is off in Setup", ORANGE, ORANGE)
        end
    end
    local nNot = #A.unref_audio + #A.unselected_rpp + #A.unused_prox + t.skip_n
    if nNot > 0 then
        local parts = {}
        if #A.unref_audio > 0 then parts[#parts + 1] = ("%d audio file(s) no session uses"):format(#A.unref_audio) end
        if #A.unselected_rpp > 0 then parts[#parts + 1] = ("%d unselected session(s)"):format(#A.unselected_rpp) end
        if #A.unused_prox > 0 then
            parts[#parts + 1] = ("%d subproject render(s) no session uses"):format(#A.unused_prox)
        end
        if t.skip_n > 0 then parts[#parts + 1] = ("%d peak/backup file(s)"):format(t.skip_n) end
        if nAdd > 0 then parts[#parts + 1] = ("less %d added by hand (below)"):format(nAdd) end
        local warn = (#A.unref_audio + #A.unselected_rpp + #A.unused_prox - nAdd) > 0
        planRow("Left out", ("%d files, %s"):format(nNot - nAdd,
                fmtBytes(t.unref_bytes + t.unsel_bytes + t.unused_prox_bytes + t.skip_bytes - addBytes)),
            "not archived", table.concat(parts, ", "), warn and ORANGE or nil, warn and ORANGE or nil)
    end
    if nAdd > 0 then
        local what = ("%d files, %s"):format(nAdd, fmtBytes(addBytes))
        planRow("Added by hand", what, what, "left-out files added in Details - copied as they are")
    end
    -- Before: the source folder, plus outside media when it is archived too.
    -- Outside media left in place is in neither column.
    local incN, incBytes = 0, 0
    if A.include_external then incN, incBytes = t.ext_n, t.ext_bytes end   -- includes outside renders
    local before = t.folder_bytes + incBytes
    local after = t.archive_est + select(2, extraCopies(A, state.copy_other))
    local saved = before > 0 and (1 - after / before) * 100 or 0
    planRow("Total", ("%d files, %s"):format(t.folder_n + incN, fmtBytes(before)), "~" .. fmtBytes(after),
        ("about %d%% smaller (audio sizes are estimates)%s"):format(math.floor(saved + 0.5),
            t.ext_left_bytes > 0 and ("; not counting %s outside the folder, left in place")
                :format(fmtBytes(t.ext_left_bytes)) or ""),
        GREEN)
    ImGui.EndTable(ctx)
end

-- Media the sessions use from outside the source folder: included or left in place.
local function drawExternalSection(A)
    local t = A.totals
    if t.ext_n == 0 then return end
    ImGui.Spacing(ctx)
    ImGui.SeparatorText(ctx, ("Media outside the source folder (%d)"):format(t.ext_n))
    ImGui.PushTextWrapPos(ctx, 0)
    if A.include_external then
        ImGui.Text(ctx, ("INCLUDED: %d file(s) (%s), %s, are archived under _external\\, and the archived " ..
            "sessions point at those copies."):format(t.ext_n, t.ext_types, fmtBytes(t.ext_bytes)))
    else
        ImGui.TextColored(ctx, ORANGE, ("SKIPPED: %d file(s) (%s), %s, are not archived. The archived sessions " ..
            "keep pointing at them where they are, with absolute paths.")
            :format(t.ext_n, t.ext_types, fmtBytes(t.ext_bytes)))
        ImGui.TextColored(ctx, GREY, "To archive them too, turn on 'Include media from outside the source folder' " ..
            "in Setup and analyze again.")
    end
    ImGui.PopTextWrapPos(ctx)
    listChild("##external", t.ext_n * 2, 10, function()
        for _, m in ipairs(A.external) do
            ImGui.Text(ctx, m.path)
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, ("%s, %s"):format(fmtBytes(m.size),
                m.rs5k and "RS5K sample" or CATEGORY_TYPE[m.category] or "media"))
            local where
            if m.kind == "convert" or m.kind == "video" then
                where = ("-> %s"):format(relUnder(m.segs[1].out_path, A.dest_root) or m.segs[1].out_path) ..
                    (#m.segs > 1 and (" (+%d more)"):format(#m.segs - 1) or "")
            elseif m.kind == "copy" then
                where = "-> " .. (relUnder(m.dest, A.dest_root) or m.dest)
            elseif m.kind == "session" then
                local d = A.sessions_by_key[m.key].dest
                where = "-> " .. (relUnder(d, A.dest_root) or d) .. " (archived as a session, with its render)"
            else
                where = "left in place"
            end
            ImGui.TextColored(ctx, GREY, ("    used by %s; %s"):format(table.concat(m.used_by, ", "), where))
        end
    end)
end

-- Subprojects the sessions use, who uses them, and whether each has a render.
local function drawSubprojectSection(A)
    if #A.subprojects == 0 then return end
    local t = A.totals
    ImGui.Spacing(ctx)
    ImGui.SeparatorText(ctx, ("Subprojects: %d in use, %d render(s) kept"):format(#A.subprojects, t.prox_n))
    ImGui.PushTextWrapPos(ctx, 0)
    ImGui.Text(ctx, "Every subproject a session uses is archived as a session too (its media is converted the " ..
        "same way), and its render (.rpp-PROX), which REAPER plays in the parent session, is copied beside it.")
    if #A.auto_sessions > 0 then
        ImGui.TextColored(ctx, BLUE, ("%d of them weren't selected and were added automatically."):format(#A.auto_sessions))
    end
    if #A.unused_prox > 0 then
        ImGui.TextColored(ctx, GREY, ("%d render(s), %s, belong to no subproject in use and are left out " ..
            "(listed under Details > Left out)."):format(#A.unused_prox, fmtBytes(t.unused_prox_bytes)))
    end
    ImGui.PopTextWrapPos(ctx)
    listChild("##subprojects", #A.subprojects * 2, 10, function()
        for _, sub in ipairs(A.subprojects) do
            local s = sub.session
            ImGui.Text(ctx, s.rel)
            ImGui.SameLine(ctx)
            if sub.prox then
                ImGui.TextColored(ctx, GREY, ("render %s%s"):format(fmtBytes(sub.prox.size), s.auto and ", added" or ""))
            else
                ImGui.TextColored(ctx, ORANGE, "NO RENDER" .. (s.auto and ", added" or ""))
            end
            ImGui.TextColored(ctx, GREY, "    used by " .. table.concat(sub.used_by, ", "))
        end
    end)
end

-- ReaSamplOmatic5000 instances and what happens to each sample.
local function drawRS5KSection(A)
    if #A.rs5k == 0 then return end
    local nLines = 0
    for _, inst in ipairs(A.rs5k) do nLines = nLines + 1 + #inst.refs end
    ImGui.Spacing(ctx)
    ImGui.SeparatorText(ctx, ("Samplers: %d RS5K instance(s), %d sample file(s)"):format(#A.rs5k, A.totals.rs5k_samples))
    ImGui.TextWrapped(ctx, "Samples loaded in ReaSamplOmatic5000 are archived whole, never trimmed: RS5K's start, " ..
        "end and loop settings are fractions of the sample's length. The sample paths inside each RS5K are " ..
        "rewritten to the archived files" ..
        (RS5K_RELATIVE_PATHS and ", relative to the session." or ", as absolute paths into the archive folder."))
    listChild("##rs5k", nLines, 12, function()
        for _, inst in ipairs(A.rs5k) do
            ImGui.Text(ctx, ("[%s] track \"%s\": %d sample(s)"):format(inst.session.rel, inst.track, #inst.refs))
            for _, ref in ipairs(inst.refs) do
                local m = ref.resolved and A.media[pathKey(ref.resolved)]
                local status, col = "", GREY
                if not m then
                    status, col = "OFFLINE - path not updated", RED
                elseif m.kind == "convert" then
                    status = "-> " .. Basename(m.segs[1].out_path)
                elseif m.kind == "copy" then
                    status = "copied as-is"
                elseif m.kind == "external" then
                    status, col = "left in place (outside the source folder)", ORANGE
                end
                if ref.mode == "relinked" then status, col = status .. "  (relinked by name)", ORANGE end
                ImGui.TextColored(ctx, col, ("    %s  %s"):format(Basename(ref.raw), status))
            end
        end
    end)
end

local function drawAnalysis(A)
    local t = A.totals
    ImGui.SeparatorText(ctx, "Plan")
    drawPlanTable(A)
    if t.convert_n > 0 then
        ImGui.PushTextWrapPos(ctx, 0)
        ImGui.TextColored(ctx, GREY, ("Audio: %s of WAV. Trimming drops %s that no session plays, leaving %s; " ..
            "lossless compression then brings that to about %s. Compression depends on the recordings, so " ..
            "audio sizes are estimates.")
            :format(fmtBytes(t.src_bytes), fmtBytes(t.src_bytes - t.kept_raw), fmtBytes(t.kept_raw), fmtBytes(t.est_out)))
        ImGui.PopTextWrapPos(ctx)
    end

    drawSubprojectSection(A)
    drawExternalSection(A)
    drawRS5KSection(A)

    if t.offline_total > 0 then
        ImGui.Spacing(ctx)
        ImGui.SeparatorText(ctx, ("Offline media (%d)"):format(t.offline_total))
        ImGui.Text(ctx, ("%d offline file(s) in %d session(s): %d relinked by name, %d not relinked.")
            :format(t.offline_total, t.offline_sessions, #A.relinked_rows, #A.offline_rows))
        ImGui.TextColored(ctx, GREY, "Counted per session: a file missing from two sessions counts twice.")
        ImGui.TextWrapped(ctx, "These sessions reference files that don't exist at their saved paths. " ..
            "Best practice is to relink every file inside each session in REAPER before archiving.")
    end
    if #A.relinked_rows > 0 then
        ImGui.Spacing(ctx)
        ImGui.TextColored(ctx, ORANGE, ("RELINKED by name: %d of %d offline file(s) - check each match:")
            :format(#A.relinked_rows, t.offline_total))
        ImGui.TextWrapped(ctx, "Each was matched to the only file with that name in the source folder. " ..
            "The archive uses these matches; the original sessions are not changed.")
        drawRefRows(A, "##relinked", A.relinked_rows, function(o)
            return ("[%s] %s  ->  %s"):format(o.session, o.raw, relUnder(o.path, A.src_root) or o.path)
        end)
    end
    if #A.offline_rows > 0 then
        ImGui.Spacing(ctx)
        ImGui.TextColored(ctx, RED, ("NOT relinked: %d of %d offline file(s):"):format(#A.offline_rows, t.offline_total))
        ImGui.TextWrapped(ctx, "These files won't be copied, and their paths in the archived sessions " ..
            "won't be updated - they stay offline in the archive.")
        drawRefRows(A, "##offline", A.offline_rows, function(o)
            if o.reason == "ambiguous" then
                local c = {}
                for _, p in ipairs(o.candidates) do c[#c + 1] = relUnder(p, A.src_root) or p end
                return ("[%s] %s  -  %d files share this name: %s"):format(o.session, o.raw, #c, table.concat(c, "; "))
            end
            return ("[%s] %s  -  not found in the source folder"):format(o.session, o.raw)
        end)
    end
    if #A.warnings > 0 then
        ImGui.Spacing(ctx)
        ImGui.TextColored(ctx, ORANGE, ("%d warning(s) - see Details > Warnings."):format(#A.warnings))
    end

    ImGui.Spacing(ctx)
    if ImGui.CollapsingHeader(ctx, "Details") then
        local rel = function(p) return relUnder(p, A.src_root) or p end

        if ImGui.TreeNode(ctx, ("Converted audio: %d WAV -> %d file(s)###d_conv"):format(t.convert_n, t.segments)) then
            listChild("##d_conv", 999, 14, function()
                for _, m in ipairs(A.media_list) do
                    if m.kind == "convert" then
                        local i = m.info
                        ImGui.Text(ctx, rel(m.path))
                        ImGui.SameLine(ctx)
                        ImGui.TextColored(ctx, GREY, ("%s %d-bit %dch, %s -> %s"):format(i.kind, i.bits, i.channels,
                            fmtBytes(m.size), (CODEC_FILE[m.codec] or {}).name or m.codec))
                        if m.float_note then
                            ImGui.TextColored(ctx, m.reduced24 and ORANGE or BLUE, "    " .. m.float_note)
                        end
                        if m.whole_reason then
                            ImGui.TextColored(ctx, BLUE, "    kept whole: " .. m.whole_reason)
                            if m.segs[1].keep then
                                ImGui.TextColored(ctx, BLUE, ("    keeps %s (the channels its takes play)")
                                    :format(chanText(m, m.segs[1])))
                            end
                        else
                            for _, sg in ipairs(m.segs) do
                                ImGui.TextColored(ctx, GREY, ("    %s  %s - %s"):format(Basename(sg.out_path),
                                    fmtTime(sg.sf / i.srate), fmtTime(sg.ef / i.srate)))
                                if sg.keep then
                                    ImGui.SameLine(ctx)
                                    ImGui.TextColored(ctx, BLUE, "  keeps " .. chanText(m, sg))
                                end
                            end
                        end
                    end
                end
            end)
            ImGui.TreePop(ctx)
        end

        if t.video.src_n > 0 and ImGui.TreeNode(ctx, ("%s: %d -> %d file(s)###d_video")
                :format(videoLabel(A), t.video.src_n, t.video.out_n)) then
            listChild("##d_video", 999, 12, function()
                for _, m in ipairs(A.media_list) do
                    if m.kind == "video" then
                        local P = m.vinfo
                        ImGui.Text(ctx, rel(m.path))
                        ImGui.SameLine(ctx)
                        ImGui.TextColored(ctx, GREY, ("%s %dx%d, %s, %s"):format(P.vcodec, P.width or 0, P.height or 0,
                            fmtTime(P.duration), fmtBytes(m.size)))
                        if m.whole_reason then ImGui.TextColored(ctx, BLUE, "    re-encoded whole: " .. m.whole_reason) end
                        for _, sg in ipairs(m.segs) do
                            ImGui.TextColored(ctx, GREY, ("    %s  %s - %s"):format(Basename(sg.out_path),
                                fmtTime(sg.s), fmtTime(sg.e)))
                        end
                    end
                end
            end)
            ImGui.TreePop(ctx)
        end

        if t.copy_n > 0 and ImGui.TreeNode(ctx, ("Media used by sessions, copied as-is: %d file(s), %s###d_copy")
                :format(t.copy_n, fmtBytes(t.copy_bytes))) then
            listChild("##d_copy", t.copy_n, 12, function()
                for _, m in ipairs(A.media_list) do
                    if m.kind == "copy" then
                        ImGui.Text(ctx, rel(m.path))
                        ImGui.SameLine(ctx)
                        ImGui.TextColored(ctx, GREY, fmtBytes(m.size))
                        if m.copy_reason then ImGui.TextColored(ctx, ORANGE, "    not converted: " .. m.copy_reason) end
                    end
                end
            end)
            ImGui.TreePop(ctx)
        end

        local skip, include = state.manual.skip, state.manual.include
        local nSkipped = 0
        for _, o in ipairs(A.other_files) do if skip[pathKey(o.path)] then nSkipped = nSkipped + 1 end end
        if #A.other_files > 0 and ImGui.TreeNode(ctx, ("Other files %s: %d, %s###d_other")
                :format(state.copy_other and "to be copied" or "(NOT copied)", #A.other_files - nSkipped,
                    fmtBytes(t.other_bytes))) then
            if state.copy_other then
                ImGui.TextColored(ctx, GREY, "Click X to leave a file out of the archive, + to copy it again.")
            end
            listChild("##d_other", #A.other_files, 12, function()
                for i, o in ipairs(A.other_files) do
                    local key = pathKey(o.path)
                    if state.copy_other then
                        if ImGui.SmallButton(ctx, (skip[key] and "+" or "X") .. "##o" .. i) then
                            skip[key] = not skip[key] or nil
                        end
                        ImGui.SameLine(ctx)
                    end
                    if state.copy_other and skip[key] then
                        ImGui.TextColored(ctx, GREY, rel(o.path) .. "  (left out by hand)")
                    else
                        ImGui.Text(ctx, rel(o.path))
                    end
                    ImGui.SameLine(ctx)
                    ImGui.TextColored(ctx, GREY, fmtBytes(o.size))
                end
            end)
            ImGui.TreePop(ctx)
        end

        local nLeft = #A.unref_audio + #A.unselected_rpp + #A.unused_prox
        if nLeft > 0 and ImGui.TreeNode(ctx, ("Left out of the archive: %d###d_left"):format(nLeft)) then
            ImGui.TextColored(ctx, GREY, "Click + to copy a file into the archive as it is, X to leave it out again.")
            listChild("##d_left", nLeft, 12, function()
                local function row(u, i, what)
                    local key = pathKey(u.path)
                    if ImGui.SmallButton(ctx, (include[key] and "X" or "+") .. "##l" .. i) then
                        include[key] = not include[key] or nil
                    end
                    ImGui.SameLine(ctx)
                    if include[key] then
                        ImGui.TextColored(ctx, GREEN, ("%s: %s  (%s) - added by hand, copied as it is")
                            :format(what, rel(u.path), fmtBytes(u.size)))
                    else
                        ImGui.TextColored(ctx, ORANGE, ("%s: %s  (%s)"):format(what, rel(u.path), fmtBytes(u.size)))
                    end
                end
                for i, u in ipairs(A.unref_audio) do row(u, i, "audio no session uses") end
                for i, u in ipairs(A.unused_prox) do row(u, #A.unref_audio + i, "subproject render no session uses") end
                for _, p in ipairs(A.unselected_rpp) do
                    ImGui.TextColored(ctx, ORANGE, "unselected session: " .. rel(p))
                    ImGui.SameLine(ctx)
                    ImGui.TextColored(ctx, GREY, "(select it under Sessions to archive it)")
                end
            end)
            ImGui.TreePop(ctx)
        end

        if #A.warnings > 0 and ImGui.TreeNode(ctx, ("Warnings: %d###d_warn"):format(#A.warnings)) then
            listChild("##d_warn", #A.warnings, 10, function()
                for _, w in ipairs(A.warnings) do ImGui.TextColored(ctx, ORANGE, w) end
            end)
            ImGui.TreePop(ctx)
        end
    end
end

local function drawWindow()
    ImGui.SetNextWindowSize(ctx, 640, 760, ImGui.Cond_FirstUseEver)
    local visible, open = ImGui.Begin(ctx, SCRIPT_NAME, true)
    if not visible then return open end

    local busy = state.task ~= nil

    if ImGui.CollapsingHeader(ctx, "About...") then
        ImGui.TextWrapped(ctx,
            "Archives several sessions that share source files. Every uncompressed audio source is cut down " ..
            "to the sections any selected session utilizes (plus handles) and saved as lossless FLAC " ..
            "(16/24-bit) or WavPack (32-bit float). Each take's offset, stretch markers and take " ..
            "markers are moved so playback is unchanged.")
        ImGui.BulletText(ctx, "The source folder is never modified; everything goes to the destination.")
        ImGui.BulletText(ctx, "Samples of each compacted audio file are MD5 compared with the original.")
        ImGui.BulletText(ctx, "Analyze first: it only reads, and shows what will happen.")
        ImGui.BulletText(ctx, "Relink all offline media in each session before archiving. Offline files " ..
            "with a single same-named match in the folder are relinked and flagged; the rest stay offline.")
        ImGui.BulletText(ctx, "RS5K samples are archived whole and the paths inside each RS5K are updated.")
        ImGui.BulletText(ctx, "Subprojects the sessions use are archived too, selected or not, with their " ..
            "renders (.rpp-PROX). Renders no archived session uses are left out.")
        ImGui.BulletText(ctx, "Media outside the source folder stays where it is unless you include it in Setup.")
        ImGui.BulletText(ctx, "MP4/MOV video is trimmed the same way, without re-encoding: each piece starts on " ..
            "the keyframe before its handle, and is checked packet by packet against the original. Optionally " ..
            "(Setup) it is re-encoded too, which is smaller but not lossless.")
        ImGui.BulletText(ctx, "Archived media keeps its original's created and modified dates; a trimmed video " ..
            "piece is dated to when its first frame was recorded.")
        ImGui.BulletText(ctx, "Optional, not lossless: 32-bit float that never goes above 0 dBFS can be saved " ..
            "as 24-bit FLAC (Setup). Float with louder peaks always stays float.")
        ImGui.BulletText(ctx, "If a run fails or is cancelled, press Compact again with the same destination: " ..
            "it resumes, keeping what was already converted.")
        ImGui.TextWrapped(ctx, "Open the new sessions and check them before deleting the originals. " ..
            "Samples loaded inside other plugins aren't seen or copied.")
        ImGui.Spacing(ctx)
    end

    if busy then ImGui.BeginDisabled(ctx) end

    local nSel = 0
    for _, s in ipairs(state.sessions) do if s.selected then nSel = nSel + 1 end end

    -- Setup folds away once there is a plan, so the next decisions are in view,
    -- and reopens when a change discards the plan.
    local hasPlan = state.analysis ~= nil
    if state.setup_had_plan ~= hasPlan then
        ImGui.SetNextItemOpen(ctx, not hasPlan, ImGui.Cond_Always)
        state.setup_had_plan = hasPlan
    end
    local setupLabel = "Setup###setup"
    if hasPlan then
        setupLabel = ("Setup: %s, %d of %d session(s) - click to change###setup")
            :format(Basename(state.src_root), nSel, #state.sessions)
    end
    if ImGui.CollapsingHeader(ctx, setupLabel) then

        --==== Folders ====--
        ImGui.SeparatorText(ctx, "Folders")
        local c, v, browsed = drawFolderRow("Source folder (contains the sessions)", state.src_root, "src", "Source folder")
        if c then
            if browsed then setSourceRoot(v) else state.src_root = v; invalidate() end
        end
        if ImGui.SmallButton(ctx, "Use current project's folder") then
            local d = currentProjectDir()
            if d then setSourceRoot(d) else state.status = "The current project hasn't been saved." end
        end
        ImGui.SameLine(ctx)
        if ImGui.SmallButton(ctx, "Find sessions") then setSourceRoot(state.src_root) end

        c, v = drawFolderRow("Destination folder (new or empty)", state.dest_root, "dest", "Destination folder")
        if c then state.dest_root = v; invalidate() end

        --==== Sessions ====--
        ImGui.SeparatorText(ctx, ("Sessions (%d)"):format(#state.sessions))
        if #state.sessions == 0 then
            ImGui.TextColored(ctx, GREY, "No sessions found. Pick a source folder.")
        else
            local h = ImGui.GetTextLineHeightWithSpacing(ctx) * math.min(6, #state.sessions) + 8
            if ImGui.BeginChild(ctx, "##sessions", 0, h, ImGui.ChildFlags_Border) then
                for i, s in ipairs(state.sessions) do
                    local rv, sel = ImGui.Checkbox(ctx, s.rel .. "##s" .. i, s.selected)
                    if rv then s.selected = sel; invalidate() end
                    if hasPlan and s.auto and not s.selected then
                        ImGui.SameLine(ctx)
                        ImGui.TextColored(ctx, BLUE, "(included anyway: subproject of " .. s.sub_of .. ")")
                    end
                end
                ImGui.EndChild(ctx)
            end
        end

        --==== Options ====--
        ImGui.SeparatorText(ctx, "Options")
        -- A heading for each group of options, with the group indented under it.
        local function optionGroup(title, draw)
            ImGui.Spacing(ctx)
            ImGui.TextColored(ctx, BLUE, title)
            ImGui.Indent(ctx)
            draw()
            ImGui.Unindent(ctx)
        end
        local rv, val

        optionGroup("Global", function()
            ImGui.SetNextItemWidth(ctx, 120)
            rv, val = ImGui.InputDouble(ctx, "Handles (seconds)", state.handle_sec, 0.5, 5, "%.2f")
            if rv then state.handle_sec = math.max(MIN_HANDLE_SEC, val); saveSettings(); invalidate() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, ("(at least %.1f s: stretched and resampled takes read a little past their edges)")
                :format(MIN_HANDLE_SEC))
            ImGui.SetNextItemWidth(ctx, 120)
            rv, val = ImGui.InputDouble(ctx, "Join used regions closer than (seconds)", state.merge_gap, 1, 10, "%.1f")
            if rv then state.merge_gap = math.max(0, val); saveSettings(); invalidate() end
            ImGui.SetNextItemWidth(ctx, 120)
            rv, val = ImGui.SliderInt(ctx, "Keep whole file if trimming keeps at least (%)", state.whole_pct, 50, 100)
            if rv then state.whole_pct = val; saveSettings(); invalidate() end
            ImGui.SetNextItemWidth(ctx, 120)
            rv, val = ImGui.SliderInt(ctx, "Parallel conversions", state.jobs_max, 1, math.max(state.cpu_cores, 1))
            if rv then state.jobs_max = val; saveSettings() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, ("(up to %d CPU cores; recommended 1-2 on a spinning or network drive; " ..
                "re-encoded video: 1 at a time on the CPU, 2 on a GPU)"):format(state.cpu_cores))
            rv, val = ImGui.Checkbox(ctx, "Verify every output against the original", state.verify)
            if rv then state.verify = val; saveSettings() end
            rv, val = ImGui.Checkbox(ctx, "Copy other files in session folder (docs, photos, video)", state.copy_other)
            if rv then state.copy_other = val; saveSettings() end
            rv, val = ImGui.Checkbox(ctx, "Include media from outside the source folder", state.include_external)
            if rv then state.include_external = val; saveSettings(); invalidate() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, state.include_external
                and "(all referenced media - audio, video, images... - archived under _external)"
                or "(off: left in place, sessions continue referencing in place)")
            rv, val = ImGui.Checkbox(ctx, "Discard inactive takes", state.discard_inactive)
            if rv then state.discard_inactive = val; saveSettings(); invalidate() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, state.discard_inactive
                and "(each item keeps only its active take, and media only inactive takes use isn't archived; " ..
                    "items set to play all takes keep them all)"
                or "(off: every take is kept)")
            rv, val = ImGui.Checkbox(ctx, "Log to console", state.logging)
            if rv then state.logging = val; ENABLE_DEBUG_LOG = val; saveSettings() end
            ImGui.SetNextItemWidth(ctx, -150)
            rv, val = ImGui.InputText(ctx, "##ffmpeg", state.ffmpeg)
            if rv then
                state.ffmpeg = val
                r.SetExtState(EXT_STATE_SECTION, FFMPEG_EXT_KEY, val, true)
            end
            ImGui.SameLine(ctx)
            if ImGui.Button(ctx, "Find ffmpeg") then
                r.DeleteExtState(EXT_STATE_SECTION, FFMPEG_EXT_KEY, true)
                state.ffmpeg = GetExternalExePath(EXT_STATE_SECTION, FFMPEG_EXT_KEY, "ffmpeg", "Locate ffmpeg") or ""
            end
            if state.ffmpeg == "" then ImGui.TextColored(ctx, GREY, "ffmpeg: will be looked up on PATH when compacting.") end
        end)

        optionGroup("Audio", function()
            rv, val = ImGui.Checkbox(ctx, "Compress audio", state.compress_audio)
            if rv then state.compress_audio = val; saveSettings(); invalidate() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, state.compress_audio
                and "(WAV files become lossless FLAC, or WavPack for 32-bit)"
                or "(off: WAV files stay WAV, in their own sample format)")
            rv, val = ImGui.Checkbox(ctx, "Trim audio", state.trim_audio)
            if rv then state.trim_audio = val; saveSettings(); invalidate() end
            ImGui.SameLine(ctx)
            ImGui.TextColored(ctx, GREY, state.trim_audio
                and "(WAV files are cut to the parts the sessions use, plus the handles)"
                or "(off: WAV files are kept whole)")
            ImGui.TextColored(ctx, GREY, "Only WAV files are compressed or trimmed. Other audio (FLAC, MP3, AIFF...) " ..
                "is always copied as it is.")
            if not state.compress_audio and not state.trim_audio then
                ImGui.TextColored(ctx, BLUE, "Both off: WAV files are copied unchanged too.")
            end
            local noFloat24 = not state.compress_audio
            if noFloat24 then ImGui.BeginDisabled(ctx) end
            rv, val = ImGui.Checkbox(ctx, "Save 32-bit float as 24-bit when peaks stay below 0 dBFS", state.float_to_24)
            if rv then state.float_to_24 = val; saveSettings(); invalidate() end
            ImGui.Indent(ctx)
            ImGui.PushTextWrapPos(ctx, 0)
            ImGui.TextColored(ctx, GREY, state.float_to_24
                and ("The Analyze process reads the kept pieces of 32-bit sources to measure peaks. 32-bit that goes over 0 dBFS stays 32-bit and losslessly compresses to WavPack. 32-bit whose samples peak blow 0 dBFS are converted to 24-bit flac: not lossless, but inaudible in a null test below a +138 dB boost). ")
                or "(off: 32-bit float files are compressed losslessly to WavPack)")
            ImGui.PopTextWrapPos(ctx)
            ImGui.Unindent(ctx)
            if noFloat24 then ImGui.EndDisabled(ctx) end
            local noDrop = not state.compress_audio and not state.trim_audio
            if noDrop then ImGui.BeginDisabled(ctx) end
            rv, val = ImGui.Checkbox(ctx, "Drop unused channels in poly files", state.drop_channels)
            if rv then state.drop_channels = val; saveSettings(); invalidate() end
            ImGui.Indent(ctx)
            ImGui.PushTextWrapPos(ctx, 0)
            ImGui.TextColored(ctx, GREY, state.drop_channels
                and "(Each piece of a poly WAV keeps only the channels its takes play, when they all pick a mono channel or stereo pair)"
                or "(off: every channel of a poly WAV is kept)")
            ImGui.PopTextWrapPos(ctx)
            ImGui.Unindent(ctx)
            if noDrop then ImGui.EndDisabled(ctx) end
        end)

        optionGroup("Video (MP4/MOV)", function()            
            rv, val = ImGui.Checkbox(ctx, ("Compress video (%s, smaller, not lossless)"):format(VIDEO_H265 and "HEVC" or "H.264"),
                state.reencode_video)
            if rv then state.reencode_video = val; saveSettings(); invalidate() end
            rv, val = ImGui.Checkbox(ctx, "Trim to used pieces", state.trim_video)
            if rv then state.trim_video = val; saveSettings(); invalidate() end
            ImGui.Indent(ctx)
            ImGui.PushTextWrapPos(ctx, 0)
            ImGui.TextColored(ctx, GREY,
                not state.trim_video and not state.reencode_video and "(both off: video is copied whole)"
                or not state.trim_video and ("Each video is re-encoded whole (%s, quality %d) and its audio streams copied; " ..
                    "Nearly indistinguishable quality. Recommended for camera originals."):format(VIDEO_H265 and "HEVC" or "H.264", VIDEO_QUALITY)
                or state.reencode_video and ("Each video is trimmed to used sections, re-encoded (%s, quality %d), and its sound copied. " ..
                    "Nearly indistinguishable quality. Recommended for long running camera originals."):format(VIDEO_H265 and "HEVC" or "H.264", VIDEO_QUALITY)
                or "Export uncompressed trims of the video and audio. Not re-encoded so no quality is lost. ")
            ImGui.PopTextWrapPos(ctx)
            ImGui.Unindent(ctx)            
        end)

    end -- Setup

    ImGui.Spacing(ctx)
    local canAnalyze = nSel > 0 and state.src_root ~= "" and state.dest_root ~= ""
    if not canAnalyze then ImGui.BeginDisabled(ctx) end
    if ImGui.Button(ctx, (hasPlan and "Analyze again" or "Analyze %d session(s)"):format(nSel))
        and confirmUnsaved() then
        startTask("Analyze", analyzeTask)
    end
    if not canAnalyze then ImGui.EndDisabled(ctx) end

    if busy then ImGui.EndDisabled(ctx) end

    --==== Progress ====--
    if busy then
        ImGui.Spacing(ctx)
        ImGui.Text(ctx, state.task_name .. ": " .. state.phase)
        drawProgressBar(state.progress)
        if state.detail ~= "" then ImGui.TextColored(ctx, GREY, state.detail) end
        if state.task_name == "Compact" then
            if state.cancel then
                ImGui.TextColored(ctx, ORANGE, "Cancelling - waiting for running conversions to finish...")
            elseif ImGui.Button(ctx, "Cancel") then
                state.cancel = true
            end
        end
    end

    --==== Plan + Compact ====--
    local A = state.analysis
    if A and not busy then
        drawAnalysis(A)
        ImGui.Spacing(ctx)
        if not state.confirming then
            if ImGui.Button(ctx, ("Compact into %s"):format(Basename(A.dest_root))) then
                state.confirming = true
                -- Look at the destination once, as the confirmation opens.
                local ok, prev = destIsUsable(A)
                state.dest_check = { ok = ok, why = not ok and prev or nil, prev = ok and prev or nil }
                if ok and prev then state.dest_check.counts = planResume(A, prev) end
            end
        elseif state.dest_check and not state.dest_check.ok then
            ImGui.TextColored(ctx, RED, state.dest_check.why)
            if ImGui.Button(ctx, "OK##destbad") then state.confirming = false end
        else
            local dc = state.dest_check or {}
            ImGui.TextWrapped(ctx, ("Write %d session(s) and about %s into:\n%s\n\nThe source folder is not changed.")
                :format(#A.sessions, fmtBytes(A.totals.archive_est + select(2, extraCopies(A, state.copy_other))),
                    A.dest_root))
            if dc.counts then
                local c = dc.counts
                ImGui.PushTextWrapPos(ctx, 0)
                ImGui.TextColored(ctx, ORANGE, ("RESUME: this folder holds an earlier compact of this source. " ..
                    "%d source(s) it finished are kept, %d file set(s) already there are compared with the original " ..
                    "first (and converted again if they differ), and %d source(s) are converted. The sessions are " ..
                    "then written again."):format(c.reuse, c.check, c.encode))
                ImGui.PopTextWrapPos(ctx)
            end
            if #A.relinked_rows > 0 then
                ImGui.TextColored(ctx, ORANGE, ("%d of %d offline file(s) will be archived from files matched by name.")
                    :format(#A.relinked_rows, A.totals.offline_total))
            end
            if #A.offline_rows > 0 then
                ImGui.TextColored(ctx, RED, ("%d of %d offline file(s) will stay offline: not copied, paths not updated.")
                    :format(#A.offline_rows, A.totals.offline_total))
            end
            if A.totals.ext_n > 0 and not A.include_external then
                ImGui.TextColored(ctx, ORANGE, ("%d file(s) outside the source folder will NOT be archived; " ..
                    "the sessions will keep pointing at them."):format(A.totals.ext_n))
            end
            if ImGui.Button(ctx, dc.counts and "Yes, resume" or "Yes, compact") then
                local go = confirmCompact(A)
                if go == "analyze" then
                    startTask("Analyze", analyzeTask)
                elseif go then
                    startTask("Compact", compactTask)
                end
            end
            ImGui.SameLine(ctx)
            if ImGui.Button(ctx, "Cancel##confirm") then state.confirming = false end
        end
    end

    --==== Status ====--
    if state.status ~= "" then
        ImGui.Spacing(ctx)
        ImGui.Separator(ctx)
        if state.status:find("^OK") then
            ImGui.TextColored(ctx, GREEN, "Done.")
        end
        ImGui.TextWrapped(ctx, state.status)
        if state.failures and #state.failures > 0 then
            ImGui.PushTextWrapPos(ctx, 0)
            for _, f in ipairs(state.failures) do ImGui.TextColored(ctx, RED, f) end
            ImGui.PopTextWrapPos(ctx)
        end
    end

    ImGui.End(ctx)
    return open
end

local function loop()
    if state.task then advanceTask() end
    local open = drawWindow()
    -- Keep the window open while a task runs so its coroutine isn't orphaned.
    if open or state.task then
        r.defer(loop)
    end
end


---------------------------------
-------------- MAIN -------------
---------------------------------

if HEADLESS then
    -- Expose the engine to the test harness instead of opening a window.
    JROPE_COMPACT = {
        state = state,
        normPath = normPath, pathKey = pathKey, parseSession = parseSession,
        unsavedSessions = unsavedSessions, confirmUnsaved = confirmUnsaved, confirmCompact = confirmCompact,
        takeSourceRange = takeSourceRange, parseSM = parseSM, shiftSMLine = shiftSMLine,
        findSessions = findSessions, analyzeTask = analyzeTask, compactTask = compactTask,
        rewriteSession = rewriteSession, buildJob = buildJob,
        jobResult = jobResult, checkJob = checkJob, destIsUsable = destIsUsable, readProgress = readProgress,
        decodeRS5K = decodeRS5K, encodeRS5K = encodeRS5K,
        startTask = startTask, advanceTask = advanceTask,
        -- GUI smoke test: draw one frame with a stand-in ImGui module.
        drawWindow = function(im, c) ImGui, ctx = im, c; return drawWindow() end,
    }
    return
end

loadSettings()
ctx = ImGui.CreateContext(SCRIPT_NAME)
local projDir = currentProjectDir()
if projDir then setSourceRoot(projDir) end
loop()
