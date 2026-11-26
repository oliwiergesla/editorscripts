local SCRIPT_INFO = {
    NAME = "Time Tracker",
    VERSION = "0.1.0",
    MIN_RESOLVE = "21.1",
}

-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[

    Time Tracker

    Logs the time spent in DaVinci Resolve to daily CSV files, in the
    background, with no window open. This script is the control panel:
    it shows the hours, holds the options and turns the automatic
    logger on or off.

    Features:
        - One CSV row per continuous span of work: state, project,
          timeline, page, start, end and seconds
        - States: active, idle (no input or playback), away (another app
          is in front) and render
        - A second CSV with one row per render job and its duration
        - Hours page: the logged time for a day, a week, a month or all
          time, grouped by project, by day or by page, and sorted by time
          worked, by the day a project was started or by name. Projects
          under a chosen number of minutes can be left out of the table
        - Export page: for the same periods, one small summary file (hours
          per day, project, timeline and page) and one file of every row,
          written to a folder chosen at export. The page shows what the
          period holds before anything is written
        - The window can be resized, and opens at the size it was left at
        - Crash safe: the open span is journaled every few seconds and
          recovered on the next start
        - Automatic start: Enable Automatic Logging writes a small startup
          hook (time_tracker.scriptlib) into Resolve's Scripts folder.
          Resolve loads it at launch, and it starts the logger as its own
          background process (a loop inside Resolve would freeze it)
        - The logger never holds up a quit: it reads Resolve's own log
          before every script call and makes none for a few seconds once
          a project closes. Script calls that land while Resolve is
          shutting down stop it from exiting

    How it runs:
        - No arguments (Workspace > Scripts): opens the control dialog
        - "run":      headless logger, started by the hook or when
                      logging is enabled
        - "status":   prints whether logging is on and what the logger is
                      doing
        - "export":   writes the export files without the dialog. Takes a
                      period: today, this_week, last_week, this_month,
                      last_month or all (this_month when left out), then
                      a folder (an Exports folder inside the log folder
                      when left out)
        - "selftest": runs the built-in checks, no Resolve needed

    Files:
        - Logs go to Documents/Resolve Time Tracker unless another folder
          is chosen on the Settings page: YYYY-MM-DD_time.csv,
          YYYY-MM-DD_renders.csv and a README.md describing the columns
        - Exports go to the folder chosen at export
        - Internal state lives in .data/ next to this script
          (time_tracker_state.json, _heartbeat, _session, .lock, .log,
          _boot.log)

    Limitations:
        - macOS only for now
        - Quick Export renders are not in the render queue, so they are
          logged as one "Unlisted" render row
        - Time with no project open is not logged, and up to 15 seconds
          are missed after switching projects
        - After the computer wakes, logging resumes at the first keyboard
          or mouse input

    Usage:
        1. Run the script from Workspace > Scripts > EditorScripts
        2. Click Enable Automatic Logging. This is done once: logging
           then starts with Resolve every time
        3. Open it again whenever the hours are needed: read them on the
           Hours page, or get the files from the Export page

--]]

local utils = require("ResolveKit")
local STYLES, COLORS = utils.STYLES, utils.COLORS

-- ============================================================================
-- CONFIG
-- ============================================================================

local CONFIG = {
    DIALOG_WIDTH = 800,             -- the width the window opens at, and its minimum
    DIALOG_FALLBACK_HEIGHT = 520,   -- only used if the page heights cannot be read
    DIALOG_MAX_EXTRA_WIDTH = 120,   -- how much wider than that the window can be dragged
    DIALOG_MAX_EXTRA_HEIGHT = 300,  -- and how much taller
    REPORT_TREE_HEIGHT = 300,       -- Hours page: height of the table when the window opens
    REPORT_TREE_MIN_HEIGHT = 240,   -- ...and the least it gives up to the logging banner above it
    REPORT_VALUE_WIDTH = 68,        -- Hours page: width of each of the five hours columns
    REPORT_STARTED_WIDTH = 86,      -- Hours page: width of the Started column, when it shows
    REPORT_MAX_ROWS = 200,          -- Hours page: rows listed before the rest is folded into one

    POLL_S = 5,                     -- logger sample interval
    CHECKPOINT_S = 900,             -- flush an unchanged span to the CSV this often
    GAP_S = 120,                    -- unexplained hole between polls: credit nothing
    WAKE_INPUT_SLACK_S = 2,         -- input this close before a wake counts as "since the wake"
    QUIET_S = 15,                   -- no API calls this long after a project closes or a quit begins
    HEARTBEAT_FRESH_S = 20,         -- heartbeat younger than this = logger alive
    HUNG_AFTER_S = 90,              -- heartbeat older than this = kill before respawn
    LOG_MAX_BYTES = 262144,
    MAX_PENDING_ROWS = 5000,        -- rows held while the log folder is unavailable
    TAIL_BYTES = 8192,              -- CSV tail scanned to avoid duplicate recovery rows
    LOG_SCAN_BYTES = 262144,        -- most of Resolve's log read per poll

    DEFAULT_IDLE_MINUTES = 5,
    MIN_IDLE_MINUTES = 1,
    MAX_IDLE_MINUTES = 240,
    MAX_HIDE_MINUTES = 600,         -- the most "Hide projects under" accepts

    RESOLVE_BUNDLE_PREFIX = "com.blackmagic-design.DaVinciResolve",
    HOOK_NAME = "time_tracker.scriptlib",
    NO_PROJECT_NAME = "Untitled Project",   -- Resolve's empty placeholder project
    DEFAULT_LOG_FOLDER = "Resolve Time Tracker",    -- inside Documents, until another folder is chosen
    EXPORT_FOLDER = "Exports",              -- inside the log folder: where "export" writes without a folder
}

local SETTINGS_KEY = "timeTracker"

local TIME_HEADER = "date,start,end,seconds,state,project,timeline,page,session_id,end_reason"
local RENDER_HEADER = "date,start,end,seconds,status,project,timeline,job_name,output_path,"
    .. "preset,format,codec,resolution,frame_rate,render_ms_reported,note,session_id"

local SUMMARY_HEADER = "date,project,timeline,page,active_hours,render_hours,idle_hours,away_hours"

local STATE_ORDER = { "active", "render", "idle", "away" }

local README_TEXT = [==[
# Resolve time logs

Written by the Time Tracker script for DaVinci Resolve. Each file covers one
calendar day in local time. The script rewrites this file, so notes added
here are lost.

## YYYY-MM-DD_time.csv

One row per continuous span in which state, project, timeline and page all
stayed the same.

| Column | Meaning |
|---|---|
| date | Local date of the span start |
| start, end | Local ISO 8601 timestamps with UTC offset |
| seconds | Length of the span |
| state | active, idle, away or render (see below) |
| project | Resolve project name, empty when no project was open |
| timeline | Current timeline name, empty when none was open |
| page | media, cut, edit, fusion, color, fairlight, deliver or photo |
| session_id | One value per Resolve launch (start time and process ID) |
| end_reason | Why the row was closed (see below) |

States, by priority:

- render: a render was in progress, wherever the user was
- away: Resolve was not the frontmost app, or the screen was locked
- idle: Resolve was in front but there was no keyboard or mouse input and no
  playhead movement for the idle threshold. Idle starts at the last input.
- active: Resolve was in front and in use, including hands-off playback

End reasons: change (state, timeline or page changed), checkpoint (periodic
flush of a long span), midnight (span split at 00:00), project_closed (the
project was closed or switched), resolve_exit (Resolve quit or crashed),
sleep (the computer slept), gap (the logger was not sampling), stopped
(logging was turned off), recovered (the logger itself died and the span was
restored from its journal).

Rules that always hold:

- Rows never overlap.
- Summing seconds over any group of rows is valid.
- Consecutive rows with the same state, project, timeline and page are one
  stretch of work that was split by a checkpoint or by midnight.
- Time during sleep or after Resolve quit is not logged at all.
- After the computer wakes, logging resumes at the first keyboard or mouse
  input. macOS also wakes a sleeping computer briefly for background work;
  those wakes are not logged.
- Time with no project open (the Project Manager) is not logged.
- Up to 15 seconds are not logged after switching projects.

Typical totals: working time is active, optionally plus render. Idle and away
are recorded so they can be excluded or reviewed.

## YYYY-MM-DD_renders.csv

One row per render job, filed under the day the job started. Only present on
days with renders.

| Column | Meaning |
|---|---|
| start, end, seconds | Observed wall-clock times, accurate to about 5 seconds |
| status | Complete, Cancelled, Failed, Interrupted or Unlisted |
| render_ms_reported | Resolve's own render time in milliseconds, when available. Prefer it over seconds. |
| note | estimated (start derived from the reported time), partial (logging began mid-render) or the error text of a failed job |

Interrupted means the render ended without a final status, for example
because Resolve or the logger stopped during it. Unlisted means a render ran
with no matching job in the render queue, for example a Quick Export.

Render time is also present in the time file as state render. Do not add the
two files together.

## Exported files

Written by Export CSV on the Export page of the Time Tracker window, into a
folder chosen at export. An export covers one period (a day, a week, a month
or all time) and replaces an earlier export of that period in the same
folder. The file names end in the period, for example
2026-11-01_to_2026-11-30.

### time_summary

One row per day, project, timeline and page, with the hours spent in each
state. This is the file to open in a spreadsheet and the one to give an AI
assistant: it is small and already added up. For hours per project or per
day, add up the rows that share the project or the date.

| Column | Meaning |
|---|---|
| date | Local date |
| project, timeline, page | As in the time file |
| active_hours, render_hours, idle_hours, away_hours | Decimal hours in each state, rounded to three places: 1.500 is 1 hour 30 minutes |

Only rows already written to the daily files are included. The stretch of
work in progress is written within 15 minutes.

### time_rows and render_rows

Every row of the daily time files, and of the daily render files, for the
period in one file. Same columns as the daily files.
]==]

-- ============================================================================
-- PLATFORM & PATHS
-- ============================================================================

local FUSCRIPT_MAC = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript"
local MODULES_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Modules/Lua/?.lua"
local RESOLVE_LOG_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/logs/davinci_resolve.log"
local SCRIPTS_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/"

-- FuPLATFORM_* globals (behind utils.IS_*) are not guaranteed under bare
-- fuscript, so fall back to sniffing the filesystem.
local function detectOS()
    if utils.IS_MACOS then return "mac" end
    if utils.IS_WINDOWS then return "windows" end
    if utils.IS_LINUX then return "linux" end
    if package.config:sub(1, 1) == "\\" then return "windows" end
    if utils.fileExists(FUSCRIPT_MAC) then return "mac" end
    return "unknown"
end

-- fuscript's LuaJIT is built with 5.2 compat, so os.execute returns
-- (true|nil, "exit", code) - never the plain 5.1 integer status.
local function execSucceeded(code)
    return code == true or code == 0
end

-- All internal file locations. TIME_TRACKER_DATA_DIR redirects them for
-- test runs so a test logger never touches the real journal or settings;
-- TIME_TRACKER_RESOLVE_LOG points the shutdown check at a stand-in log.
local function buildPaths()
    local scriptPath, err = utils.getScriptPath()
    if not scriptPath then
        return nil, err
    end
    local scriptDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
    local dataDir = os.getenv("TIME_TRACKER_DATA_DIR")
    if not dataDir or dataDir == "" then
        dataDir = scriptDir .. "/.data"
    end
    local resolveLog = os.getenv("TIME_TRACKER_RESOLVE_LOG")
    if not resolveLog or resolveLog == "" then
        resolveLog = (os.getenv("HOME") or "") .. RESOLVE_LOG_SUFFIX
    end
    return {
        scriptPath = scriptPath,
        dataDir = dataDir,
        resolveLog = resolveLog,
        session = dataDir .. "/time_tracker_session",
        settings = dataDir .. "/user_preferences.json",
        journal = dataDir .. "/time_tracker_state.json",
        heartbeat = dataDir .. "/time_tracker_heartbeat",
        lock = dataDir .. "/time_tracker.lock",
        stop = dataDir .. "/time_tracker_stop",
        log = dataDir .. "/time_tracker.log",
        bootLog = dataDir .. "/time_tracker_boot.log",
    }, nil
end

-- ============================================================================
-- FILE & TEXT HELPERS
-- ============================================================================

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    return content
end

-- Write via a temp file and rename so a reader (or a crash) never sees a
-- half-written file. Returns true or nil, error.
local function writeFileAtomic(path, content)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then
        return nil, "Could not write " .. tmp
    end
    local ok = f:write(content)
    f:close()
    if not ok then
        os.remove(tmp)
        return nil, "Could not write " .. tmp
    end
    if not os.rename(tmp, path) then
        os.remove(path)  -- Windows rename does not replace
        if not os.rename(tmp, path) then
            return nil, "Could not replace " .. path
        end
    end
    return true, nil
end

-- Write content to path only when the existing bytes differ.
-- Returns true if written, false if already up to date, nil, error on failure.
local function writeFileIfChanged(path, content)
    if readFile(path) == content then
        return false, nil
    end
    local out = io.open(path, "wb")
    if not out then
        return nil, "Could not write " .. path
    end
    out:write(content)
    out:close()
    return true, nil
end

local function parentDir(path)
    return path:match("^(.*)[/\\][^/\\]+[/\\]?$")
end

-- Run a shell command and return its stdout (nil if it could not start)
local function shellCapture(command)
    local handle = io.popen(command)
    if not handle then
        return nil
    end
    local output = handle:read("*a")
    handle:close()
    return output
end

-- Local ISO 8601 timestamp with UTC offset, e.g. 2026-10-01T09:14:05+10:00
local function isoTime(t)
    local offset = os.date("%z", t) or ""
    local sign, hh, mm = offset:match("^([+-])(%d%d)(%d%d)$")
    local suffix = sign and (sign .. hh .. ":" .. mm) or ""
    return os.date("%Y-%m-%dT%H:%M:%S", t) .. suffix
end

local function dayOf(t)
    return os.date("%Y-%m-%d", t)
end

-- Epoch of the first midnight after t (isdst left unset so the C library
-- resolves daylight saving for that date)
local function nextMidnight(t)
    local d = os.date("*t", t)
    return os.time({ year = d.year, month = d.month, day = d.day + 1, hour = 0, min = 0, sec = 0 })
end

-- One CSV field: control characters flattened so a record is always one
-- physical line, then RFC 4180 quoting when needed.
local function csvField(value)
    local s = tostring(value == nil and "" or value)
    s = s:gsub("[\r\n\t]", " ")
    if s:find('[,"]') or s:find("^%s") or s:find("%s$") then
        s = '"' .. s:gsub('"', '""') .. '"'
    end
    return s
end

local function csvLine(fields)
    local out = {}
    for i = 1, #fields do
        out[i] = csvField(fields[i])
    end
    return table.concat(out, ",")
end

-- Parse one CSV line (RFC 4180 quoting) into an array of fields
local function parseCsvLine(line)
    local fields, pos, len = {}, 1, #line
    while pos <= len + 1 do
        if line:sub(pos, pos) == '"' then
            local value, i = {}, pos + 1
            while i <= len do
                local c = line:sub(i, i)
                if c == '"' then
                    if line:sub(i + 1, i + 1) == '"' then
                        value[#value + 1] = '"'
                        i = i + 2
                    else
                        i = i + 1
                        break
                    end
                else
                    value[#value + 1] = c
                    i = i + 1
                end
            end
            fields[#fields + 1] = table.concat(value)
            pos = i + 1  -- skip the comma after the closing quote
        else
            local comma = line:find(",", pos, true)
            if comma then
                fields[#fields + 1] = line:sub(pos, comma - 1)
                pos = comma + 1
            else
                fields[#fields + 1] = line:sub(pos)
                break
            end
        end
    end
    return fields
end

-- Cut the middle out of a long name or path. A path has no break
-- opportunities for a wrapping label, so it would widen the dialog instead.
local function shortenMiddle(text, maxChars)
    if #text <= maxChars then
        return text
    end
    local keep = math.floor((maxChars - 3) / 2)
    return text:sub(1, keep) .. "..." .. text:sub(-keep)
end

-- "3h 12m", "45m", "under 1m"
local function formatDuration(seconds)
    local minutes = math.floor((seconds or 0) / 60)
    if minutes < 1 then
        return "under 1m"
    end
    local hours = math.floor(minutes / 60)
    if hours > 0 then
        return string.format("%dh %02dm", hours, minutes % 60)
    end
    return string.format("%dm", minutes)
end

-- ============================================================================
-- SETTINGS
-- The dialog is the only writer (through the shared preferences file). The
-- logger only reads, so it can never clobber another script's settings.
-- ============================================================================

local function normalizeSettings(raw)
    raw = type(raw) == "table" and raw or {}
    local idle = tonumber(raw.idleMinutes) or CONFIG.DEFAULT_IDLE_MINUTES
    idle = math.max(CONFIG.MIN_IDLE_MINUTES, math.min(CONFIG.MAX_IDLE_MINUTES, idle))
    local hide = math.floor(tonumber(raw.hideUnderMinutes) or 0)
    hide = math.max(0, math.min(CONFIG.MAX_HIDE_MINUTES, hide))
    local function text(value)
        return type(value) == "string" and value or ""
    end
    local function pixels(value)
        return math.max(0, math.floor(tonumber(value) or 0))
    end
    local sorts = type(raw.reportSort) == "table" and raw.reportSort or {}
    return {
        outputDir = text(raw.outputDir),            -- empty: the default folder, see logDir
        idleMinutes = idle,
        trackFocus = raw.trackFocus ~= false,
        reportPeriod = text(raw.reportPeriod),      -- Hours page: the period and grouping last shown
        reportGroup = text(raw.reportGroup),
        hideUnderMinutes = hide,                    -- Hours page: projects with less working time are left out
        exportDir = text(raw.exportDir),            -- the folder the last export went to
        exportPeriod = text(raw.exportPeriod),      -- Export page: the period last chosen there
        reportSort = {                              -- Hours page: the sort last used, one per grouping
            project = text(sorts.project), day = text(sorts.day), page = text(sorts.page),
        },
        windowWidth = pixels(raw.windowWidth),      -- the size the window was left at; 0: its normal size
        windowHeight = pixels(raw.windowHeight),
    }
end

-- The log folder used until another one is chosen on the Settings page
local function defaultLogDir(home)
    return (home or os.getenv("HOME") or "") .. "/Documents/" .. CONFIG.DEFAULT_LOG_FOLDER
end

-- Where the logs go. An empty outputDir means the default folder, and the
-- default is never written into the settings: a full path saved there would
-- still point at the old home folder after an account is renamed or moved.
local function logDir(settings)
    if settings.outputDir ~= "" then
        return settings.outputDir
    end
    return defaultLogDir()
end

local function loadPrefs()
    local settings = utils.loadSettings() or {}
    return normalizeSettings(settings[SETTINGS_KEY])
end

local function savePrefs(prefs)
    local settings = utils.loadSettings() or {}
    settings[SETTINGS_KEY] = prefs
    utils.saveSettings(settings)
end

-- Logger-side read: straight from the file so the test data dir applies.
-- Returns settings, rawText - or nil when the file is missing or mid-write.
local function readSettingsFile(P)
    local text = readFile(P.settings)
    if not text or text == "" then
        return nil, text
    end
    local decoded = utils.decodeJSON(text)
    if type(decoded) ~= "table" then
        return nil, text
    end
    return normalizeSettings(decoded[SETTINGS_KEY]), text
end

-- ============================================================================
-- SPAN ENGINE
-- Pure function of samples: no Resolve, no files. A sample is
--   { t, front, idle, wake, rendering, tc, project, timeline, page }
-- and each step returns the rows that just closed.
-- ============================================================================

local function newEngine()
    return {
        span = nil, lastT = nil, lastActivity = nil, lastTc = nil, lastTcTimeline = nil,
        asleep = false,     -- woke from sleep and nobody has touched the computer yet
        wakes = 0,          -- wakes since someone was last there
        wokeAfter = nil,    -- set for one step when logging resumes: the wakes it took
    }
end

local function closedRow(span, startT, endT, reason)
    return {
        start = startT, finish = endT, reason = reason,
        state = span.state, project = span.project, timeline = span.timeline, page = span.page,
    }
end

local function engineStep(E, s, cfg)
    local rows = {}
    local t = s.t

    local function emit(startT, endT, reason)
        if endT > startT then
            rows[#rows + 1] = closedRow(E.span, startT, endT, reason)
        end
    end

    -- 1. Holes in sampling: close at the last good sample, credit nothing
    if E.lastT then
        local gapReason = nil
        if t < E.lastT then
            gapReason = "gap"                                   -- clock moved backwards
        elseif s.wake and s.wake > E.lastT then
            gapReason = "sleep"                                 -- computer slept between polls
        elseif t - E.lastT > cfg.gapSeconds then
            gapReason = "gap"                                   -- logger was not sampling
        end
        if gapReason then
            if E.span then
                emit(E.span.start, E.lastT, gapReason)
            end
            E.span, E.lastActivity, E.lastTc, E.lastTcTimeline = nil, nil, nil, nil
            if gapReason == "sleep" then
                E.asleep = true
                E.wakes = (E.wakes or 0) + 1
            end
        end
    end

    -- 2. After a wake nothing is logged until someone is there. macOS wakes
    -- a sleeping computer briefly, and often, for background work; those
    -- wakes bring no keyboard or mouse input. A render counts as someone
    -- being there. Without an idle reading there is no way to tell, so
    -- logging resumes at once.
    if E.asleep then
        local lastInput = t - (s.idle or 0)
        if s.rendering or not s.wake or lastInput >= s.wake - CONFIG.WAKE_INPUT_SLACK_S then
            E.asleep = false
            E.wokeAfter, E.wakes = E.wakes, 0
        else
            E.lastT = t
            return rows
        end
    end

    -- 3. Last activity: system input, or playhead movement on the same timeline
    local activity = t - (s.idle or 0)
    if s.tc and E.lastTc and s.tc ~= E.lastTc and s.timeline == E.lastTcTimeline then
        activity = t
    end
    if not E.lastActivity or activity > E.lastActivity then
        E.lastActivity = activity
    end
    if E.lastActivity > t then
        E.lastActivity = t
    end

    -- 4. State by priority
    local state
    if s.rendering then
        state = "render"
    elseif cfg.trackFocus and s.front == false then
        state = "away"
    elseif t - E.lastActivity >= cfg.idleSeconds then
        state = "idle"
    else
        state = "active"
    end
    local project = s.project or ""
    local timeline = s.timeline or ""
    local page = s.page or ""

    -- 5. Midnight: every daily file stands alone
    if E.span then
        local midnight = nextMidnight(E.span.start)
        while midnight <= t do
            emit(E.span.start, midnight, "midnight")
            E.span.start = midnight
            midnight = nextMidnight(midnight)
        end
    end

    -- 6. Change of state, project, timeline or page
    if E.span and (E.span.state ~= state or E.span.project ~= project
            or E.span.timeline ~= timeline or E.span.page ~= page) then
        local cut = t
        if state == "idle" and E.span.state == "active" then
            -- Idle is backdated: the active span ends at the last input
            cut = math.min(t, math.max(E.span.start, E.lastActivity))
        end
        emit(E.span.start, cut, "change")
        E.span = { start = cut, state = state, project = project, timeline = timeline, page = page }
    elseif not E.span then
        E.span = { start = t, state = state, project = project, timeline = timeline, page = page }
    end

    -- 7. Checkpoint: keep the CSV current during long unchanged spans. An
    -- active span is only committed up to the last input, so a later idle
    -- backdate can never overlap a row that is already written.
    if t - E.span.start >= cfg.checkpointSeconds then
        local cut = t
        if E.span.state == "active" then
            cut = math.min(t, math.max(E.span.start, E.lastActivity))
        end
        if cut > E.span.start then
            emit(E.span.start, cut, "checkpoint")
            E.span.start = cut
        end
    end

    E.lastT, E.lastTc, E.lastTcTimeline = t, s.tc, s.timeline
    return rows
end

-- Close the open span at endT (splitting at midnight) and return its rows
local function engineClose(E, endT, reason)
    local rows = {}
    if not E.span then
        return rows
    end
    local startT = E.span.start
    local midnight = nextMidnight(startT)
    while midnight < endT do
        rows[#rows + 1] = closedRow(E.span, startT, midnight, "midnight")
        startT = midnight
        midnight = nextMidnight(midnight)
    end
    if endT > startT then
        rows[#rows + 1] = closedRow(E.span, startT, endT, reason)
    end
    E.span = nil
    return rows
end

-- ============================================================================
-- CSV OUTPUT
-- Rows are queued as ready-made lines, journaled, then appended. A row only
-- leaves the queue once its append succeeded, so an unavailable log folder
-- delays rows instead of losing them.
-- ============================================================================

local function timeEntry(row, session)
    return {
        kind = "time",
        date = dayOf(row.start),
        line = csvLine({
            dayOf(row.start), isoTime(row.start), isoTime(row.finish), row.finish - row.start,
            row.state, row.project, row.timeline, row.page, session, row.reason,
        }),
    }
end

local function renderEntry(r, session)
    return {
        kind = "renders",
        date = dayOf(r.start),
        line = csvLine({
            dayOf(r.start), isoTime(r.start), isoTime(r.finish), math.max(0, r.finish - r.start),
            r.status, r.project, r.timeline, r.jobName, r.outputPath, r.preset, r.format, r.codec,
            r.resolution, r.frameRate, r.ms or "", r.note or "", session,
        }),
    }
end

-- The log folder is only created when its parent exists: creating the whole
-- chain would silently make a local folder in place of an unmounted volume.
local function ensureOutputDir(dir)
    if not dir or dir == "" then
        return nil, "No log folder chosen"
    end
    if utils.directoryExists(dir) then
        return true, nil
    end
    local parent = parentDir(dir)
    if parent and utils.directoryExists(parent) then
        utils.createDirectory(dir)
        if utils.directoryExists(dir) then
            return true, nil
        end
    end
    return nil, "Log folder is not available: " .. dir
end

local function tailContainsLine(path, line)
    local f = io.open(path, "rb")
    if not f then
        return false
    end
    local size = f:seek("end") or 0
    f:seek("set", math.max(0, size - CONFIG.TAIL_BYTES - #line))
    local tail = f:read("*a") or ""
    f:close()
    return ("\n" .. tail):find("\n" .. line .. "\n", 1, true) ~= nil
end

-- Append one line, writing the header for a new file and repairing a torn
-- last line left by a crash mid-write.
local function appendCsv(path, header, line)
    local needHeader, needNewline = true, false
    local f = io.open(path, "rb")
    if f then
        local size = f:seek("end") or 0
        if size > 0 then
            needHeader = false
            f:seek("set", size - 1)
            needNewline = f:read(1) ~= "\n"
        end
        f:close()
    end
    local out = io.open(path, "ab")
    if not out then
        return nil, "Could not open " .. path
    end
    local ok = out:write((needNewline and "\n" or "") .. (needHeader and (header .. "\n") or "") .. line .. "\n")
    out:close()
    if not ok then
        return nil, "Could not write " .. path
    end
    return true, nil
end

-- Keep the README in step with this version of the script. Opening it for
-- append first proves the folder is writable. Returns true or nil, error.
local function ensureReadme(dir)
    local path = utils.joinPath(dir, "README.md")
    local f = io.open(path, "ab")
    if not f then
        return nil, "Cannot write to the log folder: " .. dir
    end
    f:close()
    local _, err = writeFileIfChanged(path, README_TEXT)
    if err then
        return nil, "Cannot write to the log folder: " .. dir
    end
    return true, nil
end

-- Append queued rows in order. Stops at the first failure and keeps the
-- rest queued. Returns true when the queue is empty afterwards.
local function flushPending(pending, outputDir)
    if #pending == 0 then
        return true, nil
    end
    local ok, err = ensureOutputDir(outputDir)
    if not ok then
        return false, err
    end
    ensureReadme(outputDir)
    while #pending > 0 do
        local entry = pending[1]
        local path = utils.joinPath(outputDir, entry.date .. "_" .. entry.kind .. ".csv")
        -- Rows restored from the journal may already be on disk
        if not (entry.recovered and tailContainsLine(path, entry.line)) then
            local header = entry.kind == "time" and TIME_HEADER or RENDER_HEADER
            local wrote, writeErr = appendCsv(path, header, entry.line)
            if not wrote then
                return false, writeErr
            end
        end
        table.remove(pending, 1)
    end
    return true, nil
end

-- ============================================================================
-- LOGGER: SAMPLERS
-- ============================================================================

-- One shell call per poll: frontmost app bundle ID, seconds since the last
-- keyboard/mouse input, the Resolve process ID and the last wake time. None
-- of these need a macOS privacy permission.
local SAMPLER_MAC = [[f=$(/usr/bin/lsappinfo front 2>/dev/null); /usr/bin/lsappinfo info -only bundleid "$f" 2>/dev/null | /usr/bin/sed -n 's/.*bundleID="\([^"]*\)".*/B=\1/p'; /usr/sbin/ioreg -c IOHIDSystem -d 4 2>/dev/null | /usr/bin/awk '/HIDIdleTime/ {print "I=" int($NF/1000000000); exit}'; echo "P=$(/usr/bin/pgrep -x Resolve | /usr/bin/head -1)"; /usr/sbin/sysctl -n kern.waketime 2>/dev/null | /usr/bin/sed -n 's/^{ sec = \([0-9]*\).*/W=\1/p']]

-- Returns { sampled, front, idle, pid, wake }. sampled is false when the
-- shell call itself failed, so "no Resolve process" is never inferred from
-- a broken sampler.
local function sampleOS()
    local output = shellCapture(SAMPLER_MAC)
    local sample = { sampled = false }
    if not output then
        return sample
    end
    local pidText = output:match("P=(%d*)")
    if pidText == nil then
        return sample
    end
    sample.sampled = true
    sample.pid = pidText ~= "" and pidText or nil
    local bundle = output:match("B=([^\n]*)")
    if bundle then
        sample.front = bundle:sub(1, #CONFIG.RESOLVE_BUNDLE_PREFIX) == CONFIG.RESOLVE_BUNDLE_PREFIX
    end
    sample.idle = tonumber(output:match("I=(%d+)"))
    sample.wake = tonumber(output:match("W=(%d+)"))
    return sample
end

-- pcall: the Resolve() global is missing or fails while Resolve is starting
local function connectResolve()
    if type(Resolve) ~= "function" then
        return nil
    end
    local ok, resolve = pcall(Resolve)
    if not ok or not resolve then
        return nil
    end
    if type(resolve) == "function" then
        local ok2, inner = pcall(resolve)
        resolve = ok2 and inner or nil
    end
    return resolve
end

-- Read page, project, timeline, playhead and render flag. Handles are
-- re-fetched every poll (about 2 ms in total) so nothing stale is held
-- across a project switch. Returns nil when the API is not answering.
local function sampleResolve(conn)
    local ok, result = pcall(function()
        if not conn.resolve then
            conn.resolve = connectResolve()
        end
        local resolve = conn.resolve
        if not resolve then
            return nil
        end
        if not resolve:GetProductName() then  -- documented lost-connection signal
            conn.resolve = nil
            return nil
        end
        local out = { page = resolve:GetCurrentPage(), rendering = false }
        local projectManager = resolve:GetProjectManager()
        local project = projectManager and projectManager:GetCurrentProject()
        if project then
            out.projectHandle = project
            out.project = project:GetName()
            out.rendering = project:IsRenderingInProgress() and true or false
            local timeline = project:GetCurrentTimeline()
            if timeline then
                out.timeline = timeline:GetName()
                out.tc = timeline:GetCurrentTimecode()
            end
        end
        return out
    end)
    if not ok then
        conn.resolve = nil
        return nil
    end
    return result
end

-- ============================================================================
-- LOGGER: RENDER TRACKER
-- GetRenderJobList costs about 69 ms, so it is called only when a render
-- window opens and closes. Per-job status reads are about 0.2 ms each.
-- ============================================================================

local TERMINAL_STATUS = { Complete = true, Cancelled = true, Failed = true }

local function jobFields(info)
    local dir, file = info.TargetDir or "", info.OutputFilename or ""
    local outputPath = dir
    if file ~= "" then
        outputPath = dir ~= "" and (dir:gsub("[/\\]$", "") .. "/" .. file) or file
    end
    local resolution = ""
    if info.FormatWidth and info.FormatHeight then
        resolution = tostring(info.FormatWidth) .. "x" .. tostring(info.FormatHeight)
    end
    return {
        timeline = info.TimelineName or "",
        jobName = info.RenderJobName or "",
        outputPath = outputPath,
        preset = info.PresetName or "",
        format = info.VideoFormat or "",
        codec = info.VideoCodec or "",
        resolution = resolution,
        frameRate = info.FrameRate or "",
    }
end

local function jobStatus(project, jobId)
    local ok, status = pcall(function() return project:GetRenderJobStatus(jobId) end)
    if ok and type(status) == "table" then
        return status
    end
    return {}
end

local function renderRow(job, RT, startT, endT, status, ms, note)
    local row = { start = startT, finish = endT, status = status, project = RT.project, ms = ms, note = note }
    for key, value in pairs(job.fields) do
        row[key] = value
    end
    return row
end

-- Add every job in the queue that is not tracked yet. baseline = the job's
-- state when first seen, used to tell which jobs this window actually ran.
local function loadRenderJobs(RT, project, t)
    local ok, list = pcall(function() return project:GetRenderJobList() end)
    if not ok or type(list) ~= "table" then
        return
    end
    for _, info in ipairs(list) do
        local id = info.JobId
        if id and not RT.jobs[id] then
            local status = jobStatus(project, id)
            local job = {
                id = id, fields = jobFields(info), isNew = not RT.opening,
                baseStatus = status.JobStatus, baseMs = status.TimeTakenToRenderInMs,
            }
            if status.JobStatus == "Rendering" then
                job.start = t
                job.partial = RT.joinedMid
            end
            RT.jobs[id] = job
            RT.order[#RT.order + 1] = id
        end
    end
end

local function newRenderTracker()
    return { active = false, jobs = {}, order = {} }
end

-- Returns the render rows that closed on this poll
local function renderStep(RT, t, api, firstSample)
    local rows = {}
    if not api or not api.projectHandle then
        return rows  -- API not answering: keep the window open, try next poll
    end
    local project = api.projectHandle

    if api.rendering and not RT.active then
        RT.active, RT.windowStart, RT.project = true, t, api.project or ""
        RT.jobs, RT.order, RT.rowCount = {}, {}, 0
        RT.joinedMid = firstSample
        RT.opening = true
        loadRenderJobs(RT, project, t)
        RT.opening = false
    end
    if not RT.active then
        return rows
    end

    local function finish(job, endT, status, ms, note)
        rows[#rows + 1] = renderRow(job, RT, job.start, endT, status, ms, note)
        job.emitted = true
        RT.rowCount = RT.rowCount + 1
    end

    for _, id in ipairs(RT.order) do
        local job = RT.jobs[id]
        if not job.emitted then
            local status = jobStatus(project, id)
            job.lastStatus, job.lastMs, job.lastError = status.JobStatus, status.TimeTakenToRenderInMs, status.Error
            if status.JobStatus == "Rendering" then
                job.start = job.start or t
            elseif job.start and TERMINAL_STATUS[status.JobStatus] then
                local note = job.partial and "partial" or nil
                if status.JobStatus == "Failed" and status.Error and status.Error ~= "" then
                    note = status.Error
                end
                finish(job, t, status.JobStatus, status.TimeTakenToRenderInMs, note)
            end
        end
    end

    if not api.rendering then
        -- Window closed: pick up jobs added mid-render, then account for
        -- jobs that finished between two polls without being seen rendering
        loadRenderJobs(RT, project, t)
        for _, id in ipairs(RT.order) do
            local job = RT.jobs[id]
            if not job.emitted then
                local status, ms = job.lastStatus or job.baseStatus, job.lastMs or job.baseMs
                if job.start then
                    -- Seen rendering, but the render ended before the job
                    -- said how: ask once more, then call it Interrupted
                    local note = job.partial and "partial" or nil
                    if not TERMINAL_STATUS[status] then
                        local fresh = jobStatus(project, id)
                        if TERMINAL_STATUS[fresh.JobStatus] then
                            status, ms = fresh.JobStatus, fresh.TimeTakenToRenderInMs
                            if status == "Failed" and fresh.Error and fresh.Error ~= "" then
                                note = fresh.Error
                            end
                        else
                            status = "Interrupted"
                        end
                    end
                    finish(job, t, status, ms, note)
                elseif TERMINAL_STATUS[status] and (job.isNew or status ~= job.baseStatus or ms ~= job.baseMs) then
                    local seconds = math.floor((tonumber(ms) or 0) / 1000 + 0.5)
                    job.start = math.max(RT.windowStart, t - seconds)
                    finish(job, t, status, ms, "estimated")
                end
            end
        end
        if RT.rowCount == 0 then
            rows[#rows + 1] = {
                start = RT.windowStart, finish = t, status = "Unlisted", project = RT.project,
                timeline = api.timeline or "", jobName = "", outputPath = "", preset = "", format = "",
                codec = "", resolution = "", frameRate = "",
            }
        end
        RT.active, RT.jobs, RT.order = false, {}, {}
    end
    return rows
end

-- Jobs rendering right now, journaled so a crash still yields their rows
local function renderJournal(RT)
    if not RT.active then
        return nil
    end
    local jobs = {}
    for _, id in ipairs(RT.order) do
        local job = RT.jobs[id]
        if job.start and not job.emitted then
            jobs[#jobs + 1] = renderRow(job, RT, job.start, job.start, "Interrupted", nil, nil)
        end
    end
    return { start = RT.windowStart, project = RT.project, jobs = jobs }
end

-- ============================================================================
-- STARTUP HOOK & LOGGER PROCESS
-- Resolve loads every *.scriptlib in its Scripts root when it starts its
-- script server at launch (about 5 s in, before a project opens) and again
-- whenever a script runs. Install writes one that starts the logger as a
-- separate fuscript process: a loop inside Resolve would freeze it.
-- ============================================================================

-- Heartbeat line, rewritten by the logger every poll:
--   "<epoch> run <session>"   tracking a project
--   "<epoch> wait <session>"  alive, but no project is open
local function readHeartbeat(P)
    local text = readFile(P.heartbeat)
    if not text then
        return nil
    end
    local stamp, marker, extra = text:match("^(%d+) (%a+) ?([^\n]*)")
    if not stamp then
        return nil
    end
    return { stamp = tonumber(stamp), marker = marker, extra = extra }
end

local function writeHeartbeat(P, marker, extra)
    local f = io.open(P.heartbeat, "wb")
    if f then
        f:write(tostring(os.time()), " ", marker, " ", extra or "", "\n")
        f:close()
    end
end

-- "run" or "wait" while a logger is alive, nil otherwise. Second value:
-- the session ID.
local function loggerState(P)
    local beat = readHeartbeat(P)
    if not beat then
        return nil, nil
    end
    local age = os.time() - beat.stamp
    if age >= 0 and age < CONFIG.HEARTBEAT_FRESH_S and (beat.marker == "run" or beat.marker == "wait") then
        return beat.marker, beat.extra
    end
    return nil, nil
end

-- Shell command that force-quits this copy's logger. pkill -f takes a
-- regular expression matched against the whole command line, so the full
-- script path is used with its special characters escaped: the installed
-- file is not named like the source file, and two copies of the script on
-- one machine must never kill each other's logger. "run" has to be the last
-- argument, which is true of the logger and its lockf wrapper only.
local function killCommand(P)
    local pattern = P.scriptPath:gsub("[%^%$%.%[%]|%(%)%?%*%+{}\\]", "\\%0") .. " run$"
    return "/usr/bin/pkill -9 -f " .. utils.shellQuote(pattern)
end

-- Detached logger start. lockf holds a kernel lock for the logger's whole
-- life, so the lock - not the heartbeat - decides whether one is running:
-- a second spawn simply fails. lockWait is how long to wait for a logger
-- that is still shutting down; killHung first removes one that stopped
-- responding. The logger starts in / because the folder Resolve was
-- launched from can disappear when Resolve quits.
local function spawnCommand(P, lockWait, killHung)
    local home = os.getenv("HOME") or ""
    local env = "LUA_PATH=" .. utils.shellQuote(MODULES_SUFFIX .. ";" .. home .. MODULES_SUFFIX .. ";;")
        .. " TIME_TRACKER_CHILD=1"
    for _, name in ipairs({ "TIME_TRACKER_DATA_DIR", "TIME_TRACKER_RESOLVE_LOG" }) do
        local value = os.getenv(name)
        if value and value ~= "" then
            env = env .. " " .. name .. "=" .. utils.shellQuote(value)
        end
    end
    local command = string.format(
        "cd / && /bin/mkdir -p %s && %s /usr/bin/nohup /usr/bin/lockf -k -s -t %d %s %s %s run </dev/null >>%s 2>&1 &",
        utils.shellQuote(P.dataDir), env, lockWait, utils.shellQuote(P.lock),
        utils.shellQuote(FUSCRIPT_MAC), utils.shellQuote(P.scriptPath), utils.shellQuote(P.bootLog))
    if killHung then
        command = killCommand(P) .. " ; " .. command
    end
    return command
end

-- The generated hook. It runs on every script start inside Resolve, so it
-- stays silent and dependency-free. It always tries to start the logger and
-- lets the lock decide; the heartbeat only picks how patient to be. (A
-- heartbeat can look fresh after its logger was killed, so it must never be
-- the reason to skip.) When the script it was generated for is gone it
-- removes itself, so deleting the scripts folder is a complete uninstall.
local function buildHookContent(P, hookPath)
    return table.concat({
        "-- Generated by " .. SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION .. " - do not edit.",
        "-- Starts the Time Tracker logger when Resolve launches or runs a script.",
        "-- Remove it with Disable Automatic Logging in the Time Tracker window, or delete this file.",
        "pcall(function()",
        '    if os.getenv("TIME_TRACKER_CHILD") == "1" then return end',
        "    local script = io.open(" .. string.format("%q", P.scriptPath) .. ', "rb")',
        "    if not script then",
        "        -- The script was deleted or moved: nothing is left to start",
        "        os.remove(" .. string.format("%q", hookPath) .. ")",
        "        return",
        "    end",
        "    script:close()",
        "    local age = nil",
        "    local f = io.open(" .. string.format("%q", P.heartbeat) .. ', "r")',
        "    if f then",
        '        local stamp = tonumber((f:read("*l") or ""):match("^(%d+)"))',
        "        f:close()",
        "        if stamp then age = os.time() - stamp end",
        "    end",
        "    if age and age >= 0 and age < " .. CONFIG.HEARTBEAT_FRESH_S .. " then",
        "        -- Probably running: one instant lock test settles it",
        "        os.execute(" .. string.format("%q", spawnCommand(P, 0, false)) .. ")",
        "    elseif age and age > " .. CONFIG.HUNG_AFTER_S .. " then",
        "        -- Silent for a long time: clear out a stuck logger first",
        "        os.execute(" .. string.format("%q", spawnCommand(P, 10, true)) .. ")",
        "    else",
        "        os.execute(" .. string.format("%q", spawnCommand(P, 10, false)) .. ")",
        "    end",
        "end)",
        "",
    }, "\n")
end

-- Resolve's user-level Scripts root (the first Scripts: path segment)
local function hookFilePath(fusion)
    local root = nil
    if fusion then
        local ok, mapped = pcall(function() return fusion:MapPath("Scripts:/") end)
        if ok and type(mapped) == "string" and mapped ~= "" and utils.directoryExists(mapped) then
            root = mapped
        end
    end
    if not root then
        root = (os.getenv("HOME") or "") .. SCRIPTS_SUFFIX
    end
    if not root:match("[/\\]$") then
        root = root .. "/"
    end
    return root .. CONFIG.HOOK_NAME
end

-- The data folder a hook was generated for, read back from the heartbeat
-- path baked into it (nil when the text is not one of our hooks)
local function hookDataDir(hookText)
    return hookText:match('io%.open%("([^"\n]-)/time_tracker_heartbeat", "r"%)')
end

-- Who an installed hook belongs to. Two copies of this script on one
-- machine share the one hook file but keep separate data folders, so the
-- data folder baked into the hook names its owner:
--   "none"   no hook is installed
--   "this"   this copy's hook
--   "other"  another copy's hook (second value: that copy's data folder)
local function hookOwnerOf(hookText, P)
    if not hookText then
        return "none", nil
    end
    local dataDir = hookDataDir(hookText)
    if dataDir == P.dataDir then
        return "this", nil
    end
    return "other", dataDir
end

-- hookOwnerOf for the hook on disk, plus "stale": the copy it belonged to
-- was moved or deleted, so nothing owns it any more
local function hookOwner(P, hookPath)
    local owner, otherDataDir = hookOwnerOf(readFile(hookPath), P)
    if owner == "other" and otherDataDir and not utils.directoryExists(otherDataDir) then
        return "stale", nil
    end
    return owner, otherDataDir
end

-- ============================================================================
-- LOGGER: MAIN LOOP
-- ============================================================================

local function openLog(P)
    local function open()
        local f = io.open(P.log, "ab")
        if f and (f:seek("end") or 0) > CONFIG.LOG_MAX_BYTES then
            f:close()
            f = io.open(P.log, "wb")
        end
        return f
    end
    local file = open()
    local log = {}
    function log.write(message)
        if file then
            file:write(os.date("%Y-%m-%d %H:%M:%S"), "  ", message, "\n")
            file:flush()
        end
    end
    function log.rotate()
        if file then
            file:close()
        end
        file = open()
    end
    return log
end

-- Keep the boot log (fuscript banners and Lua errors) from growing forever
local function capBootLog(P)
    local boot = io.open(P.bootLog, "rb")
    if boot then
        local size = boot:seek("end") or 0
        boot:close()
        if size > CONFIG.LOG_MAX_BYTES then
            local truncate = io.open(P.bootLog, "wb")
            if truncate then truncate:close() end
        end
    end
end

local function saveJournal(P, journal)
    return writeFileAtomic(P.journal, utils.encodeJSON(journal))
end

-- Turn whatever the previous logger left in its journal into queued rows.
-- The kernel lock guarantees that logger is dead, so each row lands once.
local function recoverJournal(P, pending, log)
    local previous = utils.readJSONFile(P.journal)
    if type(previous) ~= "table" then
        return
    end
    local recovered = 0
    if type(previous.pending) == "table" then
        for _, entry in ipairs(previous.pending) do
            if type(entry) == "table" and entry.line and entry.kind and entry.date then
                pending[#pending + 1] = { kind = entry.kind, date = entry.date, line = entry.line, recovered = true }
                recovered = recovered + 1
            end
        end
    end
    local session = previous.session or "unknown"
    if type(previous.span) == "table" and tonumber(previous.lastT) and tonumber(previous.span.start) then
        local engine = { span = previous.span }
        for _, row in ipairs(engineClose(engine, previous.lastT, "recovered")) do
            local entry = timeEntry(row, session)
            entry.recovered = true
            pending[#pending + 1] = entry
            recovered = recovered + 1
        end
    end
    if type(previous.render) == "table" and type(previous.render.jobs) == "table" and tonumber(previous.lastT) then
        for _, job in ipairs(previous.render.jobs) do
            if type(job) == "table" and tonumber(job.start) then
                job.finish = math.max(job.start, previous.lastT)
                job.status = "Interrupted"
                local entry = renderEntry(job, session)
                entry.recovered = true
                pending[#pending + 1] = entry
                recovered = recovered + 1
            end
        end
    end
    if recovered > 0 then
        log.write("Recovered " .. recovered .. " row(s) from the previous session " .. session)
    end
end

-- Write a dead logger's journal out to the CSVs (used when logging is disabled; a
-- starting logger does the same for its predecessor)
local function recoverNow(P, log)
    local settings = readSettingsFile(P) or normalizeSettings(nil)
    local pending = {}
    recoverJournal(P, pending, log)
    local ok, err = flushPending(pending, logDir(settings))
    if #pending == 0 then
        os.remove(P.journal)
    else
        saveJournal(P, { version = 1, pending = pending })
        log.write("Rows held back: " .. tostring(err))
    end
    return ok
end

-- One session ID per Resolve launch, kept across logger restarts
local function sessionFor(P, resolvePid, startT)
    local pid, session = (readFile(P.session) or ""):match("^(%d+) (%S+)")
    if pid == resolvePid and session then
        return session
    end
    session = os.date("%Y%m%dT%H%M%S", startT) .. "-" .. resolvePid
    local f = io.open(P.session, "wb")
    if f then
        f:write(resolvePid, " ", session, "\n")
        f:close()
    end
    return session
end

-- Resolve writes these lines to its own log the moment a project closes or
-- a quit begins. Reading that log costs nothing, and it is checked BEFORE
-- every API call: script calls that land while Resolve is shutting down
-- stop it from exiting (seen live: a 1 s quit became a 40 s hang).
local SHUTDOWN_MARKERS = {
    "| Unlock project ",                    -- project closed: switch or quit
    "| Exit LS data handler",               -- quit, with or without a project
    "Starting terminate sequence",
    "triggering termination routine",
}

local function newLogCursor(P)
    local size = 0
    local f = io.open(P.resolveLog, "rb")
    if f then
        size = f:seek("end") or 0
        f:close()
    end
    return { offset = size }
end

local function shutdownMarkerInLog(P, cursor)
    local f = io.open(P.resolveLog, "rb")
    if not f then
        return false
    end
    local size = f:seek("end") or 0
    if size < cursor.offset then
        cursor.offset = 0  -- Resolve rotated its log
    end
    local from = math.max(cursor.offset, size - CONFIG.LOG_SCAN_BYTES)
    local chunk = ""
    if size > from then
        f:seek("set", from)
        chunk = f:read(size - from) or ""
    end
    f:close()
    cursor.offset = size
    for _, marker in ipairs(SHUTDOWN_MARKERS) do
        if chunk:find(marker, 1, true) then
            return true
        end
    end
    return false
end

-- No real project: nothing loaded, or the empty placeholder Resolve keeps
-- behind the Project Manager and during shutdown
local function isNoProject(api)
    if not api.project or api.project == "" then
        return true
    end
    return api.project == CONFIG.NO_PROJECT_NAME and not api.timeline
end

local function runLogger(P)
    utils.createDirectory(P.dataDir)
    local log = openLog(P)
    local isChild = os.getenv("TIME_TRACKER_CHILD") == "1"

    local function finish(message)
        log.write(message)
        os.remove(P.heartbeat)
        if isChild then
            os.exit(0)  -- skip fuscript's slow teardown; never reached inside Resolve's host
        end
    end

    capBootLog(P)

    if utils.fileExists(P.stop) then
        return finish("Logging is switched off; logger not started")
    end

    -- The logger is bound to one Resolve process. A failed sampler must not
    -- be mistaken for "Resolve is gone", so retry before giving up.
    local first = sampleOS()
    for _ = 1, 3 do
        if first.sampled then break end
        utils.sleep(1)
        first = sampleOS()
    end
    if not first.sampled then
        return finish("Could not read system state; logger not started")
    end
    if not first.pid then
        return finish("Resolve is not running; logger not started")
    end
    local startT = os.time()
    local resolvePid = first.pid
    local session = sessionFor(P, resolvePid, startT)

    local settings, settingsText = readSettingsFile(P)
    settings = settings or normalizeSettings(nil)
    local function engineConfig()
        return {
            idleSeconds = settings.idleMinutes * 60,
            trackFocus = settings.trackFocus,
            checkpointSeconds = CONFIG.CHECKPOINT_S,
            gapSeconds = CONFIG.GAP_S,
        }
    end
    local cfg = engineConfig()

    local pending = {}
    recoverJournal(P, pending, log)

    local engine = newEngine()
    local renders = newRenderTracker()
    local conn = { resolve = nil }
    local cursor = newLogCursor(P)
    local carried = { page = "", project = "", timeline = nil, rendering = false }
    local tracking = false          -- true while a real project is being logged
    local quietUntil = 0            -- no API calls before this time
    local apiUp, everSampledApi, lastFlushError = nil, false, nil
    local pollCount = 0

    -- Surface an unwritable log folder (missing volume, macOS privacy
    -- refusal) right away instead of at the first row
    local folderOk, folderErr = ensureOutputDir(logDir(settings))
    if folderOk then
        folderOk, folderErr = ensureReadme(logDir(settings))
    end
    if not folderOk then
        lastFlushError = folderErr
        log.write("Log folder problem: " .. tostring(folderErr))
    end

    local function queueTime(rows)
        for _, row in ipairs(rows) do
            pending[#pending + 1] = timeEntry(row, session)
        end
    end

    local function journalNow(t)
        while #pending > CONFIG.MAX_PENDING_ROWS do
            table.remove(pending, 1)
        end
        saveJournal(P, {
            version = 1, session = session, resolvePid = resolvePid, lastT = t,
            span = engine.span, pending = pending,
            render = renderJournal(renders),
            status = { apiUp = apiUp and true or false, outputError = lastFlushError },
        })
    end

    -- Journal first, then append: a crash between the two leaves the row in
    -- the journal, and recovery skips it if it already reached the CSV.
    local function commit(t)
        if #pending > 0 then
            journalNow(t)
            local ok, err = flushPending(pending, logDir(settings))
            if not ok and err ~= lastFlushError then
        os.remove(P.journal .. ".tmp")
                log.write("Rows held back: " .. tostring(err))
            elseif ok and lastFlushError then
                log.write("Log folder available again; held rows written")
            end
            lastFlushError = (not ok) and err or nil
        end
        journalNow(t)
    end

    -- Close the open span, write everything out and exit. With nothing
    -- held back there is nothing to recover, so the journal goes too.
    local function closeAndLeave(endT, reason, message)
        queueTime(engineClose(engine, endT, reason))
        commit(endT)
        if #pending == 0 then
            os.remove(P.journal)
        end
        return finish(message)
    end

    -- Stop logging the current project and let go of Resolve: close the
    -- span, drop the API connection, and (after a shutdown marker) make no
    -- script calls at all for QUIET_S so a quitting Resolve can exit.
    local function stepBack(t, message, quiet)
        if tracking then
            queueTime(engineClose(engine, t, "project_closed"))
            log.write(message)
        end
        engine, renders = newEngine(), newRenderTracker()
        conn.resolve = nil
        collectgarbage()
        tracking = false
        if quiet then
            quietUntil = t + CONFIG.QUIET_S
        end
    end

    log.write(string.format("%s v%s logger started, session %s, log folder: %s",
        SCRIPT_INFO.NAME, SCRIPT_INFO.VERSION, session, logDir(settings)))

    while true do
        local t = os.time()
        local osSample = sampleOS()
        local wasTracking = tracking
        writeHeartbeat(P, tracking and "run" or "wait", session)

        -- Resolve gone (quit, crash or force quit): the span ends at the
        -- last sample taken while it was still alive
        if osSample.sampled and osSample.pid ~= resolvePid then
            return closeAndLeave(engine.lastT or t, "resolve_exit",
                "Resolve exited; session " .. session .. " closed")
        end

        -- Switched off from the dialog
        if utils.fileExists(P.stop) then
            return closeAndLeave(t, "stopped", "Stopped on request; session " .. session .. " closed")
        end

        -- A project closed or a quit began: step back before any API call
        if shutdownMarkerInLog(P, cursor) then
            stepBack(t, "Project closed or Resolve is quitting; no script calls for "
                .. CONFIG.QUIET_S .. " s", true)
        end

        -- Settings changed in the dialog: apply without a restart
        local newSettings, newText = readSettingsFile(P)
        if newSettings and newText ~= settingsText then
            settingsText = newText
            if logDir(newSettings) ~= logDir(settings) then
                -- Finish the open span in the old folder before switching
                queueTime(engineClose(engine, t, "change"))
                commit(t)
                log.write("Log folder changed to: " .. logDir(newSettings))
            end
            settings = newSettings
            cfg = engineConfig()
        end

        local api = nil
        if t >= quietUntil then
            api = sampleResolve(conn)
            if (api ~= nil) ~= apiUp then
                apiUp = api ~= nil
                log.write(apiUp and "Connected to Resolve" or
                    "Resolve is not answering scripts (starting up, busy, or Preferences > System > General > External scripting is not Local)")
            end
            if api and isNoProject(api) then
                stepBack(t, "No project open; waiting", false)
                api = nil
            elseif api then
                carried.page, carried.project = api.page or "", api.project or ""
                carried.timeline, carried.rendering = api.timeline, api.rendering
                if not tracking then
                    tracking = true
                    log.write("Tracking project: " .. carried.project)
                end
            end
        end

        -- Nothing is logged while no project is open. While tracking, a
        -- silent API (modal dialog, heavy load) carries the last values.
        if tracking then
            local sample = {
                t = t, front = osSample.front, idle = osSample.idle, wake = osSample.wake,
                rendering = carried.rendering, tc = api and api.tc or nil,
                project = carried.project, timeline = carried.timeline, page = carried.page,
            }
            queueTime(engineStep(engine, sample, cfg))
            if engine.wokeAfter then
                if engine.wokeAfter > 1 then
                    log.write("Logging resumed after sleep; " .. (engine.wokeAfter - 1)
                        .. " wake(s) without input were not logged")
                end
                engine.wokeAfter = nil
            end

            for _, row in ipairs(renderStep(renders, t, api, not everSampledApi)) do
                pending[#pending + 1] = renderEntry(row, session)
            end
        end
        if api then
            everSampledApi = true
        end
        if tracking ~= wasTracking then
            writeHeartbeat(P, tracking and "run" or "wait", session)  -- keep the dialog's status current
        end

        commit(t)

        pollCount = pollCount + 1
        if pollCount % 120 == 0 then
            collectgarbage()
        end
        if pollCount % 720 == 0 then
            log.rotate()
        end
        utils.sleep(CONFIG.POLL_S)
    end
end

-- ============================================================================
-- REPORT & EXPORT
-- The daily files are the store. A report adds them up for a period: the
-- Hours page shows it, and an export writes it out as one small summary file
-- next to one file of every row. Picking the period, adding up and grouping
-- are pure functions.
-- ============================================================================

local PERIODS = {
    { id = "today", label = "Today" },
    { id = "this_week", label = "This week" },
    { id = "last_week", label = "Last week" },
    { id = "this_month", label = "This month" },
    { id = "last_month", label = "Last month" },
    { id = "all", label = "All time" },
}
local DEFAULT_PERIOD = "this_month"

-- How the Hours page groups a report. Each row has a second level
-- underneath: a project its timelines, a day or a page its projects.
local REPORT_GROUPS = {
    { id = "project", label = "Project", rest = "More projects" },
    { id = "day", label = "Day", rest = "Earlier days" },
    { id = "page", label = "Page", rest = "More pages" },
}
local DEFAULT_GROUP = "project"

-- How the rows of the Hours page are ordered. Newest and oldest go by the
-- day a row started: for a project the first day it was worked on, for a
-- day the day itself.
local REPORT_SORTS = {
    { id = "work", label = "Most worked" },
    { id = "newest", label = "Newest first" },
    { id = "oldest", label = "Oldest first" },
    { id = "name", label = "Name" },
}
-- The sort each grouping opens with
local DEFAULT_SORT = { project = "work", day = "newest", page = "work" }

-- Position of an entry in PERIODS or REPORT_GROUPS; nil for an unknown ID
local function indexOfId(list, id)
    for i, entry in ipairs(list) do
        if entry.id == id then
            return i
        end
    end
    return nil
end

-- First and last day (YYYY-MM-DD) of a period around now. Weeks run Monday
-- to Sunday. "all" has no bounds and returns nil, nil.
local function periodRange(id, now)
    local d = os.date("*t", now)
    -- os.time normalizes out-of-range days and months (day 0 is the last
    -- day of the month before); noon keeps clear of daylight saving shifts
    local function day(month, dayOfMonth)
        return os.date("%Y-%m-%d", os.time({ year = d.year, month = month, day = dayOfMonth, hour = 12 }))
    end
    if id == "today" then
        return day(d.month, d.day), day(d.month, d.day)
    elseif id == "this_week" or id == "last_week" then
        local monday = d.day - (d.wday + 5) % 7  -- wday: 1 is Sunday
        if id == "last_week" then
            monday = monday - 7
        end
        return day(d.month, monday), day(d.month, monday + 6)
    elseif id == "this_month" then
        return day(d.month, 1), day(d.month + 1, 0)
    elseif id == "last_month" then
        return day(d.month - 1, 1), day(d.month, 0)
    end
    return nil, nil
end

-- Daily log files of one kind ("time" or "renders") inside a range of
-- days, oldest first. Returns { { date, path } } or nil, error.
local function listLogFiles(outputDir, kind, fromDay, toDay)
    local entries, err = utils.walkDirectory(outputDir, { recursive = false, extension = "csv" })
    if not entries then
        return nil, err
    end
    local files = {}
    for _, entry in ipairs(entries) do
        local day = entry.name:match("^(%d%d%d%d%-%d%d%-%d%d)_" .. kind .. "%.csv$")
        if day and (not fromDay or day >= fromDay) and (not toDay or day <= toDay) then
            files[#files + 1] = { date = day, path = entry.path }
        end
    end
    table.sort(files, function(a, b) return a.date < b.date end)
    return files, nil
end

-- Every data line of daily files, oldest file first. Each daily file opens
-- with its own header line, which is skipped. Returns the number of lines.
local function eachLogRow(files, onLine)
    local count = 0
    for _, file in ipairs(files) do
        local isFirstLine = true
        for line in (readFile(file.path) or ""):gmatch("[^\r\n]+") do
            local isHeader = isFirstLine and line:sub(1, 5) == "date,"
            isFirstLine = false
            if not isHeader then
                count = count + 1
                onLine(line)
            end
        end
    end
    return count
end

-- A report holds seconds per state in one cell per day, project, timeline
-- and page: the finest grain a view or an export needs, and small enough to
-- regroup at once.
local function newReport()
    return {
        cells = {}, byKey = {}, total = {},
        rows = 0,           -- time rows added
        days = 0,           -- daily files read
        openSeconds = 0,    -- part of the total that is not in a daily file yet
    }
end

local function addSeconds(report, date, project, timeline, page, state, seconds)
    local key = date .. "\n" .. project .. "\n" .. timeline .. "\n" .. page  -- fields never hold a line break
    local cell = report.byKey[key]
    if not cell then
        cell = { date = date, project = project, timeline = timeline, page = page, seconds = {} }
        report.byKey[key] = cell
        report.cells[#report.cells + 1] = cell
    end
    cell.seconds[state] = (cell.seconds[state] or 0) + seconds
    report.total[state] = (report.total[state] or 0) + seconds
end

-- Add one time row (parsed fields) to a report. Seconds stay whole here and
-- are only rounded once, when a summary row is written as hours.
local function addToReport(report, fields)
    local date, seconds, state = fields[1], tonumber(fields[4]), fields[5]
    if not date or not seconds or not state or state == "" then
        return
    end
    addSeconds(report, date, fields[6] or "", fields[7] or "", fields[8] or "", state, seconds)
    report.rows = report.rows + 1
end

-- The span a running logger still has open, from its journal: time that is
-- not in a daily file yet. The engine splits spans at midnight, so the span
-- lies inside one day. Returns nil when there is none.
local function openSpan(journal)
    if type(journal) ~= "table" or type(journal.span) ~= "table" then
        return nil
    end
    local span = journal.span
    local start, lastT = tonumber(span.start), tonumber(journal.lastT)
    if not start or not lastT or lastT <= start or type(span.state) ~= "string" or span.state == "" then
        return nil
    end
    return {
        date = dayOf(start), seconds = lastT - start, state = span.state,
        project = span.project or "", timeline = span.timeline or "", page = span.page or "",
    }
end

-- Add up the daily time files of a range of days (nil, nil: all of them),
-- plus the span still open when it falls inside the range. A log folder
-- that does not exist yet gives an empty report. Returns the report or
-- nil, error.
local function loadReport(outputDir, fromDay, toDay, journal)
    local report = newReport()
    if utils.directoryExists(outputDir) then
        local files, err = listLogFiles(outputDir, "time", fromDay, toDay)
        if not files then
            return nil, err
        end
        report.days = #files
        eachLogRow(files, function(line)
            addToReport(report, parseCsvLine(line))
        end)
    end
    local open = openSpan(journal)
    if open and (not fromDay or open.date >= fromDay) and (not toDay or open.date <= toDay) then
        addSeconds(report, open.date, open.project, open.timeline, open.page, open.state, open.seconds)
        report.openSeconds = open.seconds
    end
    return report, nil
end

-- The day each project was started: the first day it has working time in
-- any daily file, or its first day with any time when it never has. One
-- pass over the whole log folder, whatever period is on screen. Returns
-- { [project] = "YYYY-MM-DD" }, empty when there are no logs.
local function projectStartDays(outputDir)
    local worked, seen = {}, {}
    if not utils.directoryExists(outputDir) then
        return worked
    end
    -- Files come oldest first, so the first date met is the earliest
    eachLogRow(listLogFiles(outputDir, "time", nil, nil) or {}, function(line)
        local fields = parseCsvLine(line)
        local date, state, project = fields[1], fields[5], fields[6] or ""
        if date and date ~= "" then
            seen[project] = seen[project] or date
            if not worked[project] and (state == "active" or state == "render") then
                worked[project] = date
            end
        end
    end)
    for project, date in pairs(seen) do
        worked[project] = worked[project] or date
    end
    return worked
end

-- Working time: active plus render. Idle and away are never counted.
local function workSeconds(seconds)
    return (seconds.active or 0) + (seconds.render or 0)
end

-- A report without the projects that have less than minSeconds of working
-- time in it. Returns the report to show and what was left out:
-- { projects = count, seconds = { state = seconds } }. The report given is
-- returned as it is when nothing is hidden, and is never changed.
local function hideSmallProjects(report, minSeconds)
    local hidden = { projects = 0, seconds = {} }
    if (minSeconds or 0) <= 0 then
        return report, hidden
    end

    local work = {}
    for _, cell in ipairs(report.cells) do
        work[cell.project] = (work[cell.project] or 0) + workSeconds(cell.seconds)
    end
    local small = {}
    for project, seconds in pairs(work) do
        if seconds < minSeconds then
            small[project] = true
            hidden.projects = hidden.projects + 1
        end
    end
    if hidden.projects == 0 then
        return report, hidden
    end

    local shown = newReport()
    shown.rows, shown.days, shown.openSeconds = report.rows, report.days, report.openSeconds
    for _, cell in ipairs(report.cells) do
        for state, seconds in pairs(cell.seconds) do
            if small[cell.project] then
                hidden.seconds[state] = (hidden.seconds[state] or 0) + seconds
            else
                addSeconds(shown, cell.date, cell.project, cell.timeline, cell.page, state, seconds)
            end
        end
    end
    return shown, hidden
end

-- "2026-11-23" as "Mon 23 Nov 2026"
local function dayLabel(date)
    local year, month, day = date:match("^(%d+)-(%d+)-(%d+)$")
    if not year then
        return date
    end
    return os.date("%a %d %b %Y", os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = 12,
    }))
end

-- "2026-11-03" as "03 Nov 2026"
local function shortDayLabel(date)
    local year, month, day = date:match("^(%d+)-(%d+)-(%d+)$")
    if not year then
        return date
    end
    return os.date("%d %b %Y", os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = 12,
    }))
end

local EMPTY_NAMES = { project = "(no project)", timeline = "(no timeline)", page = "(no page)" }

-- A report regrouped for the Hours page. groupBy is a REPORT_GROUPS ID,
-- sortId a REPORT_SORTS ID (left out: the grouping's own, DEFAULT_SORT).
-- startDays, from projectStartDays, gives the projects their real start;
-- without it a row starts on its first day in the report.
-- Returns { rows = { { key, label, seconds, first, last, started,
-- children = { { key, label, seconds } } } }, total = seconds }. The level
-- underneath always comes most worked first.
local function reportView(report, groupBy, sortId, startDays)
    local childKind = groupBy == "project" and "timeline" or "project"
    local function keysOf(cell)
        if groupBy == "day" then
            return cell.date, cell.project
        elseif groupBy == "page" then
            return cell.page, cell.project
        end
        return cell.project, cell.timeline
    end

    local rows, byKey = {}, {}
    for _, cell in ipairs(report.cells) do
        local key, childKey = keysOf(cell)
        local row = byKey[key]
        if not row then
            row = { key = key, seconds = {}, children = {}, childByKey = {} }
            byKey[key] = row
            rows[#rows + 1] = row
        end
        local child = row.childByKey[childKey]
        if not child then
            child = { key = childKey, seconds = {} }
            row.childByKey[childKey] = child
            row.children[#row.children + 1] = child
        end
        for state, seconds in pairs(cell.seconds) do
            row.seconds[state] = (row.seconds[state] or 0) + seconds
            child.seconds[state] = (child.seconds[state] or 0) + seconds
        end
        if not row.first or cell.date < row.first then
            row.first = cell.date
        end
        if not row.last or cell.date > row.last then
            row.last = cell.date
        end
    end

    local function mostWorkedFirst(a, b)
        local workA, workB = workSeconds(a.seconds), workSeconds(b.seconds)
        if workA ~= workB then
            return workA > workB
        end
        return a.key < b.key
    end
    for _, row in ipairs(rows) do
        row.childByKey = nil
        table.sort(row.children, mostWorkedFirst)
        if groupBy == "day" then
            row.label = dayLabel(row.key)
        else
            row.label = row.key ~= "" and row.key or EMPTY_NAMES[groupBy]
        end
        for _, child in ipairs(row.children) do
            child.label = child.key ~= "" and child.key or EMPTY_NAMES[childKind]
        end
        row.started = groupBy == "project" and startDays and startDays[row.key] or row.first
        -- Days sort by date, not by the name of their weekday
        row.sortName = groupBy == "day" and row.key or row.label:lower()
    end

    -- Equal rows fall back to most worked first, then to their key
    sortId = sortId or DEFAULT_SORT[groupBy] or "work"
    if sortId == "newest" or sortId == "oldest" then
        table.sort(rows, function(a, b)
            if a.started ~= b.started then
                if sortId == "newest" then
                    return a.started > b.started
                end
                return a.started < b.started
            end
            return mostWorkedFirst(a, b)
        end)
    elseif sortId == "name" then
        table.sort(rows, function(a, b)
            if a.sortName ~= b.sortName then
                return a.sortName < b.sortName
            end
            return mostWorkedFirst(a, b)
        end)
    else
        table.sort(rows, mostWorkedFirst)
    end
    return { rows = rows, total = report.total }
end

-- The first maxRows rows of a view, with every row after them folded into
-- one closing row ("Earlier days (163)"), so the length of the history never
-- decides how long the table takes to fill. Returns the rows to show.
local function foldRows(rows, maxRows, restLabel)
    if #rows <= maxRows then
        return rows
    end
    local kept = {}
    local rest = { label = string.format("%s (%d)", restLabel, #rows - maxRows), seconds = {}, children = {} }
    for index, row in ipairs(rows) do
        if index <= maxRows then
            kept[index] = row
        else
            for state, seconds in pairs(row.seconds) do
                rest.seconds[state] = (rest.seconds[state] or 0) + seconds
            end
        end
    end
    kept[#kept + 1] = rest
    return kept
end

-- Copy the rows of daily files into one file under a single header. onRow,
-- when given, sees every row as parsed fields. Returns the row count or
-- nil, error.
local function mergeLogFiles(files, header, outPath, onRow)
    local tmp = outPath .. ".tmp"
    local out = io.open(tmp, "wb")
    if not out then
        return nil, "Could not write " .. outPath
    end
    out:write(header, "\n")
    local count = eachLogRow(files, function(line)
        out:write(line, "\n")
        if onRow then
            onRow(parseCsvLine(line))
        end
    end)
    out:close()
    os.remove(outPath)  -- Windows rename does not replace
    if not os.rename(tmp, outPath) then
        os.remove(tmp)
        return nil, "Could not write " .. outPath
    end
    return count, nil
end

local function hoursText(seconds)
    return string.format("%.3f", (seconds or 0) / 3600)
end

-- A report as the summary CSV: one row per day, project, timeline and page
local function summaryCsv(report)
    table.sort(report.cells, function(a, b)
        if a.date ~= b.date then return a.date < b.date end
        if a.project ~= b.project then return a.project < b.project end
        if a.timeline ~= b.timeline then return a.timeline < b.timeline end
        return a.page < b.page
    end)
    local lines = { SUMMARY_HEADER }
    for _, cell in ipairs(report.cells) do
        local s = cell.seconds
        lines[#lines + 1] = csvLine({
            cell.date, cell.project, cell.timeline, cell.page,
            hoursText(s.active), hoursText(s.render), hoursText(s.idle), hoursText(s.away),
        })
    end
    return table.concat(lines, "\n") .. "\n"
end

-- The daily files an export of one period reads. Returns { fromDay, toDay,
-- time = files, renders = files }, or nil, error when there is nothing to
-- export. The window asks this before it asks for a folder.
local function exportSources(outputDir, periodId, now)
    if not utils.directoryExists(outputDir) then
        return nil, "No time has been logged yet."
    end
    local fromDay, toDay = periodRange(periodId, now)
    local timeFiles, err = listLogFiles(outputDir, "time", fromDay, toDay)
    if not timeFiles then
        return nil, err
    end
    if #timeFiles == 0 then
        return nil, "No time was logged in that period."
    end
    return {
        fromDay = fromDay, toDay = toDay, time = timeFiles,
        renders = listLogFiles(outputDir, "renders", fromDay, toDay) or {},
    }, nil
end

-- What an export of one period would hold, for the Export page: { from,
-- to, days, projects, total = { state = seconds }, renders = <daily render
-- files> }, or nil, error when there is nothing to export. Read from the
-- daily files only, as the export is, so it matches the exported files.
local function exportPreview(outputDir, periodId, now)
    local sources, err = exportSources(outputDir, periodId, now)
    if not sources then
        return nil, err
    end
    local report = newReport()
    eachLogRow(sources.time, function(line)
        addToReport(report, parseCsvLine(line))
    end)
    local projects, count = {}, 0
    for _, cell in ipairs(report.cells) do
        if not projects[cell.project] then
            projects[cell.project] = true
            count = count + 1
        end
    end
    return {
        from = sources.fromDay or sources.time[1].date,
        to = sources.toDay or sources.time[#sources.time].date,
        days = #sources.time,
        projects = count,
        total = report.total,
        renders = #sources.renders,
    }, nil
end

-- Where the "export" argument writes when it is given no folder
local function defaultExportDir(outputDir)
    return utils.joinPath(outputDir, CONFIG.EXPORT_FOLDER)
end

-- Write the export files for one period into exportDir; a later export of
-- the same period into the same folder replaces them. Only rows already in
-- the daily files are exported, so the summary always adds up to the rows
-- file. Returns { dir, from, to, days, files, summary, timeRows,
-- renderRows } or nil, error.
local function runExport(outputDir, exportDir, periodId, now)
    local sources, err = exportSources(outputDir, periodId, now)
    if not sources then
        return nil, err
    end
    local fromDay, toDay = sources.fromDay, sources.toDay
    local timeFiles, renderFiles = sources.time, sources.renders

    utils.createDirectory(exportDir)
    if not utils.directoryExists(exportDir) then
        return nil, "Could not create " .. exportDir
    end

    local suffix = fromDay and (fromDay == toDay and fromDay or (fromDay .. "_to_" .. toDay)) or "all"
    local names = {
        summary = "time_summary_" .. suffix .. ".csv",
        timeRows = "time_rows_" .. suffix .. ".csv",
        renderRows = "render_rows_" .. suffix .. ".csv",
    }
    local result = {
        dir = exportDir,
        from = fromDay or timeFiles[1].date,
        to = toDay or timeFiles[#timeFiles].date,
        days = #timeFiles,
        files = { names.summary, names.timeRows },
        summary = newReport(),
        renderRows = 0,
    }

    local rows, writeErr = mergeLogFiles(timeFiles, TIME_HEADER, utils.joinPath(exportDir, names.timeRows),
        function(fields) addToReport(result.summary, fields) end)
    if not rows then
        return nil, writeErr
    end
    result.timeRows = rows

    local ok
    ok, writeErr = writeFileAtomic(utils.joinPath(exportDir, names.summary), summaryCsv(result.summary))
    if not ok then
        return nil, writeErr
    end

    if #renderFiles > 0 then
        rows, writeErr = mergeLogFiles(renderFiles, RENDER_HEADER, utils.joinPath(exportDir, names.renderRows))
        if not rows then
            return nil, writeErr
        end
        result.renderRows = rows
        result.files[#result.files + 1] = names.renderRows
    end
    return result, nil
end

-- Hours per project for the console, the most worked-on project first
local function printExportResult(period, result)
    local function duration(seconds)
        return (seconds or 0) > 0 and formatDuration(seconds) or "-"
    end
    local view = reportView(result.summary, "project")

    print(string.format("%s: %s to %s, %d day(s) with logged time",
        period.label, result.from, result.to, result.days))
    local rowFormat = "  %-36s %10s active %10s render"
    for _, row in ipairs(view.rows) do
        print(string.format(rowFormat, shortenMiddle(row.label, 36),
            duration(row.seconds.active), duration(row.seconds.render)))
    end
    print(string.format(rowFormat, "Total", duration(view.total.active), duration(view.total.render)))
    utils.printSuccess(#result.files .. " files written to " .. result.dir)
    for _, name in ipairs(result.files) do
        print("  " .. name)
    end
end

-- ============================================================================
-- STATUS (shared by the dialog and the "status" argument)
-- ============================================================================

-- "Today: 3h 12m active, 20m render", including the span still open
local function totalsText(totals)
    local parts = {}
    for _, state in ipairs(STATE_ORDER) do
        if (totals[state] or 0) > 0 then
            parts[#parts + 1] = formatDuration(totals[state]) .. " " .. state
        end
    end
    return "Today: " .. (#parts > 0 and table.concat(parts, ", ") or "no time logged yet")
end

local function getStatus(P, hookPath, prefs)
    local state, session = loggerState(P)
    local alive = state ~= nil
    -- Only a running logger's journal describes time that is being logged
    -- now; a dead logger's journal is written out by the next one
    local journal = alive and utils.readJSONFile(P.journal) or nil
    local live = type(journal) == "table" and type(journal.status) == "table" and journal.status or {}
    -- The session ID starts with the logger's start time: YYYYMMDDTHHMMSS-pid
    local hh, mm = (session or ""):match("^%d%d%d%d%d%d%d%dT(%d%d)(%d%d)")
    local today = dayOf(os.time())
    local report = loadReport(logDir(prefs), today, today, journal)
    local owner, otherDataDir = hookOwner(P, hookPath)
    return {
        installed = owner == "this",
        otherCopy = owner == "other",                   -- another copy of the script owns the hook
        otherDir = otherDataDir and parentDir(otherDataDir) or nil,
        running = state == "run",
        waiting = state == "wait",
        since = hh and (hh .. ":" .. mm) or nil,
        apiDown = alive and live.apiUp == false,
        outputError = alive and live.outputError or nil,
        totals = totalsText(report and report.total or {}),
    }
end

-- One line describing what the logger is doing right now
local function loggerLine(status)
    if status.running then
        return status.since and ("Logger running since " .. status.since) or "Logger running"
    end
    if status.waiting then
        if status.apiDown then
            return "Logger running, waiting for Resolve to answer scripts"
        end
        return "Logger running, waiting for a project to open"
    end
    return "Logger is not running"
end

-- One line saying whether automatic logging is installed, for the console
local function installLine(status)
    if status.otherCopy then
        return "Automatic logging: on, from another copy of Time Tracker"
            .. (status.otherDir and (" (" .. status.otherDir .. ")") or "")
    end
    return status.installed and "Automatic logging: on" or "Automatic logging: off"
end

-- ============================================================================
-- INSTALL / UNINSTALL
-- ============================================================================

-- Sleep in half-second steps until check() is true or time is up
local function waitFor(seconds, check)
    local waited = 0
    while waited < seconds do
        if check() then
            return true
        end
        utils.sleep(0.5)
        waited = waited + 0.5
    end
    return check()
end

-- Ask a running logger to close its span and exit. The stop file is left
-- in place; callers remove it once they are done.
local function stopLogger(P)
    local f = io.open(P.stop, "wb")
    if f then
        f:write(tostring(os.time()), "\n")
        f:close()
    end
    if not loggerState(P) then
        return
    end
    if waitFor(CONFIG.POLL_S + 5, function() return not loggerState(P) end) then
        return
    end
    -- Not answering: it is stuck in a call. Its journal is at most one poll
    -- old and is recovered by the caller or by the next logger.
    os.execute(killCommand(P) .. " >/dev/null 2>&1")
    os.remove(P.heartbeat)
end

-- Start a fresh logger now (enabling does not wait for the next launch)
local function startLogger(P)
    stopLogger(P)  -- a logger left running from before runs old code
    os.remove(P.stop)
    local code = os.execute(spawnCommand(P, 10, false))
    if not execSucceeded(code) then
        return nil, "Could not start the logger process."
    end
    if waitFor(15, function() return loggerState(P) ~= nil end) then
        waitFor(3, function() return loggerState(P) == "run" end)  -- let it pick up the open project
        return true, nil
    end
    return nil, "The logger did not start. See " .. P.log .. " and " .. P.bootLog
end

local function installHook(P, hookPath)
    utils.createDirectory(P.dataDir)
    local _, err = writeFileIfChanged(hookPath, buildHookContent(P, hookPath))
    if err then
        return nil, err
    end
    return true, nil
end

local function uninstall(P, hookPath)
    os.remove(hookPath)  -- first, so a script run cannot restart the logger
    stopLogger(P)
    recoverNow(P, openLog(P))  -- anything a killed logger left behind
    os.remove(P.stop)
    os.remove(P.heartbeat)
    return not utils.fileExists(hookPath)
end

-- ============================================================================
-- CONTROL DIALOG
-- Four pages behind a sidebar: Hours (the report), Export (what a period
-- holds, and Export CSV), Status (the logger, and turning automatic logging
-- on or off) and Settings (the options and the log folder). One window size
-- for all of them, which the user can drag larger and which is remembered:
-- the Hours table takes the extra room.
-- ============================================================================

local PAGE_HOURS, PAGE_EXPORT, PAGE_STATUS = 1, 2, 3  -- positions in the sidebar; Settings is fourth

local UNBOUNDED = 16777215  -- largest size Qt accepts; "no maximum" in a MaximumSize pair

local WARNING_COLOR = "rgb(220, 170, 90)"  -- amber: something for the user to act on

local SECTION_HEADER_STYLE = "color: " .. COLORS.textSubtle .. ";"
local TOTAL_STYLE = "color: " .. COLORS.textPrimary .. ";"
local HINT_STYLE = "color: " .. COLORS.textHint .. ";"
local CARD_STYLE = [[
    QLabel {
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. COLORS.btn2Border .. [[;
        border-radius: 6px;
        padding: 10px 14px;
    }
]]
-- The status card while automatic logging is off
local ALERT_CARD_STYLE = [[
    QLabel {
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 6px;
        padding: 10px 14px;
    }
]]
-- The same alert as one line above the other pages
local BANNER_STYLE = [[
    QLabel {
        color: ]] .. WARNING_COLOR .. [[;
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 6px;
        padding: 0px 12px;
    }
]]

local function escapeHtml(text)
    return (tostring(text):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

local function folderCardHtml(prefs)
    local dir = logDir(prefs)
    local name = dir:match("([^/\\]+)[/\\]?$") or dir
    return string.format(
        '<span style="font-size:14px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span>',
        COLORS.textPrimary, escapeHtml(shortenMiddle(name, 60)),
        COLORS.textHint, escapeHtml(shortenMiddle(dir, 84)))
end

-- Nothing is logging and nothing will start: automatic logging is not
-- enabled here, and no other copy of the script has it on
local function isLoggingOff(status)
    return not status.installed and not status.otherCopy
end

local function statusCardHtml(status)
    local line1, line1Color = "Automatic logging is on", COLORS.textPrimary
    local line2, line2Color = loggerLine(status), COLORS.textHint
    local line3, line3Color = status.totals, COLORS.textHint
    if status.otherCopy then
        line1 = "Automatic logging runs from another copy"
        line2 = shortenMiddle(status.otherDir or "of Time Tracker", 84)
        line3, line3Color = "Disable it there before enabling it here", WARNING_COLOR
    else
        if status.running then
            line2Color = COLORS.accentSuccess
        elseif status.waiting then
            line2Color = status.apiDown and WARNING_COLOR or COLORS.textDim
        end
        if isLoggingOff(status) then
            -- The alert. A logger left running from before keeps its own line.
            line1, line1Color = "Automatic logging is off", WARNING_COLOR
            if not status.running and not status.waiting then
                line2, line2Color = "Time in Resolve is not being recorded.", COLORS.textDim
            end
            line3 = "Enable it once and it starts with Resolve every time."
        elseif status.outputError then
            -- A problem the user can fix matters more than today's totals
            line3, line3Color = "The logger cannot write to the log folder", WARNING_COLOR
        elseif status.apiDown then
            line3, line3Color = "Set External scripting to Local in Preferences > System", WARNING_COLOR
        end
    end
    return string.format(
        '<span style="font-size:14px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span>',
        line1Color, escapeHtml(line1),
        line2Color, escapeHtml(line2),
        line3Color, escapeHtml(line3))
end

-- A table cell: "3h 12m", "45m", "<1m", or "-" for nothing
local function cellDuration(seconds)
    seconds = seconds or 0
    if seconds <= 0 then
        return "-"
    elseif seconds < 60 then
        return "<1m"
    end
    return formatDuration(seconds)
end

-- The two lines under the Hours table: the working time of the whole
-- period, then what the table and that number leave out. hidden is what
-- hideSmallProjects took off the table.
local function totalLines(report, hidden, hideMinutes)
    local total = report.total
    local active, render = total.active or 0, total.render or 0
    local idle, away = total.idle or 0, total.away or 0
    if active + render + idle + away <= 0 then
        return "No time logged in this period", ""
    end

    local line = "No working time in this period"
    if active + render > 0 then
        line = "Work " .. formatDuration(active + render)
        if active > 0 and render > 0 then
            line = line .. string.format("   (active %s + render %s)", formatDuration(active), formatDuration(render))
        end
    end

    local notes = {}
    if hidden and hidden.projects > 0 then
        local work = workSeconds(hidden.seconds)
        notes[#notes + 1] = string.format("%d project%s under %dm hidden (%s).",
            hidden.projects, hidden.projects == 1 and "" or "s", hideMinutes or 0,
            work > 0 and (formatDuration(work) .. " of work") or "no working time")
    end
    local left = {}
    if idle > 0 then
        left[#left + 1] = "idle " .. formatDuration(idle)
    end
    if away > 0 then
        left[#left + 1] = "away " .. formatDuration(away)
    end
    if #left > 0 then
        notes[#notes + 1] = "Not counted: " .. table.concat(left, ", ") .. "."
    end
    if report.openSeconds > 0 then
        notes[#notes + 1] = formatDuration(report.openSeconds) .. " still in progress, not in exports yet."
    end
    return line, table.concat(notes, " ")
end

-- The card on the Export page: what the chosen period holds (from
-- exportPreview), or why there is nothing to export
local function exportCardHtml(preview, reason)
    local line1, line2, line3 = "Nothing to export", reason or "No time was logged in that period.", ""
    if preview then
        line1 = dayLabel(preview.from)
        if preview.to ~= preview.from then
            line1 = line1 .. " to " .. dayLabel(preview.to)
        end
        line2 = string.format("%d day%s with logged time, %d project%s",
            preview.days, preview.days == 1 and "" or "s", preview.projects, preview.projects == 1 and "" or "s")
        line3 = totalLines({ total = preview.total, openSeconds = 0 })  -- its first line: the working time
    end
    return string.format(
        '<span style="font-size:14px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span>',
        COLORS.textPrimary, escapeHtml(line1),
        COLORS.textHint, escapeHtml(line2),
        COLORS.textHint, escapeHtml(line3))
end

-- The files an export writes, one line each
local function exportFilesHtml(preview)
    local renders = "Every render job in the period."
    if preview and preview.renders == 0 then
        renders = "Not written: no renders in this period."
    end
    local files = {
        { "time_summary", "Hours per day, project, timeline and page, for a spreadsheet." },
        { "time_rows", "Every logged stretch of time, as in the daily files." },
        { "render_rows", renders },
    }
    local lines = {}
    for _, file in ipairs(files) do
        lines[#lines + 1] = string.format('<span style="color:%s;">%s</span>&nbsp;&nbsp;&nbsp;<span style="color:%s;">%s</span>',
            COLORS.textBody, file[1], COLORS.textHint, escapeHtml(file[2]))
    end
    return '<span style="font-size:11px;">' .. table.concat(lines, "<br/>") .. "</span>"
end

-- A palette color ("rgb(120, 120, 120)") as the table a tree row takes
local function treeColor(cssColor)
    local r, g, b = tostring(cssColor):match("rgb%(%s*(%d+)%s*,%s*(%d+)%s*,%s*(%d+)%s*%)")
    if not r then
        return nil
    end
    return { R = r / 255, G = g / 255, B = b / 255, A = 1 }
end

-- Seconds on a clock that keeps running while Resolve works, for timing
local function clockNow()
    if bmd and bmd.gettime then
        return bmd.gettime()
    end
    return os.clock()
end

local function sectionLabel(ui, text)
    return ui:Label{
        Text = text,
        Font = ui:Font{ PixelSize = 12 },
        StyleSheet = SECTION_HEADER_STYLE,
        Weight = 0,
    }
end

-- One line of text with a fixed height. A label normally demands room for
-- its whole text; the explicit minimum width lifts that, so a line that is
-- too long is cut off at the right edge instead of widening the window.
local function lineLabel(ui, id, pixelSize, style)
    return ui:Label{
        ID = id,
        Text = "",
        Font = ui:Font{ PixelSize = pixelSize },
        MinimumSize = {100, 20},
        MaximumSize = {UNBOUNDED, 20},
        StyleSheet = style,
        Weight = 0,
    }
end

-- A menu with its label in front
local function menuWithLabel(ui, text, id, width)
    return ui:HGroup{
        Weight = 0,
        Spacing = 6,
        ui:Label{
            Text = text,
            Font = ui:Font{ PixelSize = 12 },
            Weight = 0,
        },
        ui:ComboBox{
            ID = id,
            MinimumSize = {width, 33},
            MaximumSize = {width, 33},
            Weight = 0,
        },
    }
end

local function hoursPage(ui)
    return {
        ui:HGroup{
            Weight = 0,
            Spacing = 12,
            menuWithLabel(ui, "Period", "PeriodCombo", 120),
            menuWithLabel(ui, "Group by", "GroupCombo", 92),
            menuWithLabel(ui, "Sort by", "SortCombo", 132),
            ui:HGap(0, 1),
        },

        ui:VGap(12),

        ui:Tree{
            ID = "ReportTree",
            Weight = 1,              -- the page's stretch element: the table grows with the window
            SortingEnabled = false,  -- rows are sorted before they are added: Tree sorting compares text
            Font = ui:Font{ PixelSize = 12 },
            MinimumSize = {300, CONFIG.REPORT_TREE_MIN_HEIGHT},
            StyleSheet = STYLES.TREE,
            Events = {
                ItemExpanded = true,
            },
        },

        ui:VGap(10),

        lineLabel(ui, "TotalLabel", 13, TOTAL_STYLE),
        lineLabel(ui, "TotalNote", 11, HINT_STYLE),
    }
end

-- Kept shorter than the Hours page by the height of the logging banner,
-- which shows above it too and must not make the window grow
local function exportPage(ui)
    return {
        ui:HGroup{
            Weight = 0,
            Spacing = 12,
            menuWithLabel(ui, "Period", "ExportPeriodCombo", 120),
            ui:HGap(0, 1),
        },

        ui:VGap(12),

        ui:Label{
            ID = "ExportCard",
            Text = "",
            WordWrap = true,
            MinimumSize = {330, 76},
            StyleSheet = CARD_STYLE,
            Weight = 0,
        },

        ui:VGap(14),

        sectionLabel(ui, "Files"),

        ui:VGap(6),

        ui:Label{
            ID = "ExportFiles",
            Text = "",
            MinimumSize = {330, 54},
            Weight = 0,
        },

        ui:VGap(14),

        ui:HGroup{
            Weight = 0,
            ui:Button{
                ID = "ExportButton",
                Text = "Export CSV",
                MinimumSize = {325, 45},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_PRIMARY,
            },
        },

        ui:VGap(8),

        lineLabel(ui, "ExportHint", 11, HINT_STYLE),
        lineLabel(ui, "ExportNote", 11, HINT_STYLE),
    }
end

local function statusPage(ui)
    return {
        sectionLabel(ui, "Automatic Logging"),

        ui:VGap(8),

        ui:Label{
            ID = "StatusCard",
            Text = "",
            WordWrap = true,
            MinimumSize = {330, 76},
            StyleSheet = CARD_STYLE,
            Weight = 0,
        },

        ui:VGap(12),

        ui:HGroup{
            Weight = 0,
            ui:Button{
                ID = "InstallButton",
                Text = "Enable Automatic Logging",
                MinimumSize = {325, 45},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_PRIMARY,
            },
        },

        ui:VGap(8),

        lineLabel(ui, "InstallHint", 11, HINT_STYLE),
    }
end

local function settingsPage(ui, prefs)
    return {
        sectionLabel(ui, "Options"),

        ui:VGap(8),

        ui:HGroup{
            Weight = 0,
            ui:Label{
                Text = "Count as idle after",
                Font = ui:Font{ PixelSize = 12 },
                Weight = 0,
            },
            ui:LineEdit{
                ID = "IdleEdit",
                Text = tostring(prefs.idleMinutes),
                MinimumSize = {56, 33},
                MaximumSize = {56, 33},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.INPUT,
                Weight = 0,
            },
            ui:Label{
                Text = "minutes without input",
                Font = ui:Font{ PixelSize = 12 },
                Weight = 1,
            },
        },

        ui:VGap(8),

        ui:VGroup{
            Weight = 0,
            ui:CheckBox{
                ID = "FocusCheck",
                Text = "Mark time in other apps as away",
                Checked = prefs.trackFocus,
                Font = ui:Font{ PixelSize = 11 },
            },
        },

        ui:VGap(12),

        ui:HGroup{
            Weight = 0,
            ui:Label{
                Text = "Hide projects under",
                Font = ui:Font{ PixelSize = 12 },
                Weight = 0,
            },
            ui:LineEdit{
                ID = "HideEdit",
                Text = tostring(prefs.hideUnderMinutes),
                MinimumSize = {56, 33},
                MaximumSize = {56, 33},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.INPUT,
                Weight = 0,
            },
            ui:Label{
                Text = "minutes of work on the Hours page (0 shows every project)",
                Font = ui:Font{ PixelSize = 12 },
                Weight = 1,
            },
        },

        ui:VGap(20),

        sectionLabel(ui, "Log Folder"),

        ui:VGap(8),

        ui:Label{
            ID = "FolderCard",
            Text = folderCardHtml(prefs),
            MinimumSize = {330, 58},
            StyleSheet = CARD_STYLE,
            Weight = 0,
        },

        ui:VGap(8),

        ui:HGroup{
            Weight = 0,
            ui:Button{
                ID = "ChooseButton",
                Text = "Change Folder",
                MinimumSize = {155, 40},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_SECONDARY,
            },
            ui:HGap(3),
            ui:Button{
                ID = "OpenButton",
                Text = "Open Folder",
                MinimumSize = {155, 40},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_TERTIARY,
            },
        },
    }
end

-- Shown above every page but Status while automatic logging is off. The
-- gap underneath belongs to it, so both go when it is hidden.
local function loggingBanner(ui)
    return ui:VGroup{
        ID = "LoggingBanner",
        Weight = 0,
        Spacing = 0,
        Hidden = true,
        ui:HGroup{
            Weight = 0,
            Spacing = 8,
            ui:Label{
                Text = "Automatic logging is off. Nothing is being recorded.",
                Font = ui:Font{ PixelSize = 12 },
                MinimumSize = {100, 34},
                MaximumSize = {UNBOUNDED, 34},
                StyleSheet = BANNER_STYLE,
                Weight = 1,
            },
            ui:Button{
                ID = "BannerEnableButton",
                Text = "Enable Automatic Logging",
                MinimumSize = {186, 34},
                MaximumSize = {186, 34},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_PRIMARY,
                Weight = 0,
            },
        },
        ui:VGap(20),
    }
end

local function runDialog(ctx, P)
    local ui, dispatcher, fusion = ctx.ui, ctx.dispatcher, ctx.fusion
    local prefs = loadPrefs()
    local hookPath = hookFilePath(fusion)

    -- Keep this copy's hook in step with the script's version, and clear
    -- away one left behind by a copy that no longer exists. A hook that
    -- belongs to another copy of the script is left alone.
    local owner = hookOwner(P, hookPath)
    if owner == "this" then
        installHook(P, hookPath)
    elseif owner == "stale" then
        os.remove(hookPath)
    end

    local pages = {
        { id = "PageHours", nav = "Hours", content = hoursPage(ui),
            stretch = { id = "ReportTree", height = CONFIG.REPORT_TREE_HEIGHT } },
        { id = "PageExport", nav = "Export", content = exportPage(ui) },
        { id = "PageStatus", nav = "Status", content = statusPage(ui) },
        { id = "PageSettings", nav = "Settings", content = settingsPage(ui, prefs) },
    }

    local dialog = dispatcher:AddWindow({
        ID = 'TimeTrackerDialog',
        WindowTitle = SCRIPT_INFO.NAME,
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
        Events = {
            Close = true,
            Resize = true,      -- the table's name column follows the window's width
            MousePress = true,  -- a click on the window itself lets go of the selected rows
        },
    }, ui:VGroup{
        ID = 'DialogContent',
        MinimumSize = {CONFIG.DIALOG_WIDTH, 0},
        MaximumSize = {CONFIG.DIALOG_WIDTH, UNBOUNDED},  -- sized and locked by wireSidebarPages
        Spacing = 0,

        -- The dialog's MainContent. One window size for every page, so it
        -- takes all the height above the footer and no stretch gap follows.
        utils.createSidebarLayout(ui, { pages = pages, header = loggingBanner(ui), fixedSize = true }),

        utils.createFooter(ui, {
            scriptName = SCRIPT_INFO.NAME,
            version = SCRIPT_INFO.VERSION,
        }),
    })  -- closes DialogContent VGroup

    utils.applyDialogPlatformAttributes(dialog)

    local periodCombo = dialog:Find("PeriodCombo")
    local groupCombo = dialog:Find("GroupCombo")
    local sortCombo = dialog:Find("SortCombo")
    local exportPeriodCombo = dialog:Find("ExportPeriodCombo")
    local exportCard = dialog:Find("ExportCard")
    local exportFiles = dialog:Find("ExportFiles")
    local exportButton = dialog:Find("ExportButton")
    local exportHint = dialog:Find("ExportHint")
    local exportNote = dialog:Find("ExportNote")
    local reportTree = dialog:Find("ReportTree")
    local totalLabel = dialog:Find("TotalLabel")
    local totalNote = dialog:Find("TotalNote")
    local statusCard = dialog:Find("StatusCard")
    local installButton = dialog:Find("InstallButton")
    local installHint = dialog:Find("InstallHint")
    local banner = dialog:Find("LoggingBanner")
    local idleEdit = dialog:Find("IdleEdit")
    local focusCheck = dialog:Find("FocusCheck")
    local hideEdit = dialog:Find("HideEdit")
    local folderCard = dialog:Find("FolderCard")

    for _, period in ipairs(PERIODS) do
        periodCombo:AddItem(period.label)
    end
    periodCombo.CurrentIndex = (indexOfId(PERIODS, prefs.reportPeriod)
        or indexOfId(PERIODS, DEFAULT_PERIOD)) - 1  -- CurrentIndex is 0-based
    for _, group in ipairs(REPORT_GROUPS) do
        groupCombo:AddItem(group.label)
    end
    groupCombo.CurrentIndex = (indexOfId(REPORT_GROUPS, prefs.reportGroup)
        or indexOfId(REPORT_GROUPS, DEFAULT_GROUP)) - 1
    for _, period in ipairs(PERIODS) do
        exportPeriodCombo:AddItem(period.label)
    end
    exportPeriodCombo.CurrentIndex = (indexOfId(PERIODS, prefs.exportPeriod)
        or indexOfId(PERIODS, DEFAULT_PERIOD)) - 1

    local function selectedPeriod()
        return PERIODS[(tonumber(periodCombo.CurrentIndex) or 0) + 1] or PERIODS[1]
    end

    local function selectedGroup()
        return REPORT_GROUPS[(tonumber(groupCombo.CurrentIndex) or 0) + 1] or REPORT_GROUPS[1]
    end

    local function selectedExportPeriod()
        return PERIODS[(tonumber(exportPeriodCombo.CurrentIndex) or 0) + 1] or PERIODS[1]
    end

    -- Each grouping keeps its own sort: the one last used with it, or its default
    local function sortFor(groupId)
        local saved = prefs.reportSort[groupId]
        return indexOfId(REPORT_SORTS, saved) and saved or DEFAULT_SORT[groupId]
    end

    for _, sort in ipairs(REPORT_SORTS) do
        sortCombo:AddItem(sort.label)
    end
    sortCombo.CurrentIndex = indexOfId(REPORT_SORTS, sortFor(selectedGroup().id)) - 1

    local function selectedSort()
        return REPORT_SORTS[(tonumber(sortCombo.CurrentIndex) or 0) + 1] or REPORT_SORTS[1]
    end

    -- Every option is saved the moment it changes: the running logger
    -- re-reads the settings file on its next poll
    local function collectAndSave()
        local minutes = tonumber(idleEdit.Text)
        if minutes and minutes >= CONFIG.MIN_IDLE_MINUTES and minutes <= CONFIG.MAX_IDLE_MINUTES then
            prefs.idleMinutes = minutes
        end
        prefs.trackFocus = focusCheck.Checked and true or false
        local hide = tonumber(hideEdit.Text)
        if hide and hide >= 0 and hide <= CONFIG.MAX_HIDE_MINUTES then
            prefs.hideUnderMinutes = math.floor(hide)
        end
        prefs.reportPeriod = selectedPeriod().id
        prefs.reportGroup = selectedGroup().id
        prefs.reportSort[prefs.reportGroup] = selectedSort().id
        prefs.exportPeriod = selectedExportPeriod().id
        savePrefs(prefs)
    end

    -- ------------------------------------------------------------------
    -- Hours page
    -- ------------------------------------------------------------------

    local startedShown = false  -- the table has its Started column now
    local columnCount = nil     -- how many columns the table was last given

    -- The name column takes what the other columns, the frame and the
    -- scroll bar leave of the table's width, which follows the window
    local function nameColumnWidth()
        local ok, size = pcall(function() return reportTree:Size() end)
        local width = ok and type(size) == "table" and tonumber(size[1]) or nil
        if not width or width < 300 then    -- not laid out yet
            width = utils.getSidebarContentWidth(CONFIG.DIALOG_WIDTH)
        end
        return math.floor(width - 5 * CONFIG.REPORT_VALUE_WIDTH - 24
            - (startedShown and CONFIG.REPORT_STARTED_WIDTH or 0))
    end
    local nameWidthSet = nil    -- the width the name column has now
    local dimColor = treeColor(COLORS.textHint)
    reportTree.AlternatingRowColors = true
    -- In this mode a click on the table's empty area clears the selection,
    -- as in a Finder list
    reportTree.SelectionMode = "ExtendedSelection"

    -- What the table shows now. A combo box echoes a change made from code
    -- as an event, so the handlers compare against this before working.
    local shown = { period = nil, group = nil, sort = nil, report = nil, startDays = nil }

    -- The script runs in its own process, so every cell written is a round
    -- trip to Resolve. The table therefore starts with as little as it can:
    -- each row gets only the first line underneath it, enough to make it
    -- openable, and the rest are added when the row is opened.
    local unopened = {}  -- row label -> { item, children } still waiting to be added

    -- Text goes on before the line joins the tree
    local function addReportLine(row, parent)
        local item = reportTree:NewItem()
        local column = 1    -- the first of the five hours columns
        item.Text[0] = row.label
        if startedShown then
            -- The day a project was started; the lines underneath have none
            item.Text[1] = (not parent and row.started) and shortDayLabel(row.started) or ""
            column = 2
        end
        item.Text[column] = cellDuration(workSeconds(row.seconds))
        item.Text[column + 1] = cellDuration(row.seconds.active)
        item.Text[column + 2] = cellDuration(row.seconds.render)
        item.Text[column + 3] = cellDuration(row.seconds.idle)
        item.Text[column + 4] = cellDuration(row.seconds.away)
        if parent then
            parent:AddChild(item)
        else
            reportTree:AddTopLevelItem(item)
        end
        return item
    end

    -- withStarted adds the Started column after the names. Returns the
    -- number of lines added.
    local function fillReportTree(view, group, withStarted)
        reportTree:Clear()
        startedShown = withStarted and true or false
        local labels = { group.label, "Work", "Active", "Render", "Idle", "Away" }
        if startedShown then
            table.insert(labels, 2, "Started")
        end
        -- Header labels add the columns they need but never take one away
        if columnCount and #labels < columnCount then
            pcall(function() reportTree.ColumnCount = #labels end)
        end
        columnCount = #labels
        reportTree:SetHeaderLabels(labels)

        local firstHours = startedShown and 2 or 1
        nameWidthSet = nameColumnWidth()
        reportTree.ColumnWidth[0] = nameWidthSet
        if startedShown then
            reportTree.ColumnWidth[1] = CONFIG.REPORT_STARTED_WIDTH
        end
        for column = firstHours, firstHours + 3 do
            reportTree.ColumnWidth[column] = CONFIG.REPORT_VALUE_WIDTH
        end

        unopened = {}
        local lines = 0
        for _, row in ipairs(foldRows(view.rows, CONFIG.REPORT_MAX_ROWS, group.rest)) do
            local item = addReportLine(row, nil)
            lines = lines + 1
            if dimColor then
                -- Idle and away are not working time
                item.TextColor[firstHours + 3] = dimColor
                item.TextColor[firstHours + 4] = dimColor
            end
            if row.children[1] then
                addReportLine(row.children[1], item)
                lines = lines + 1
            end
            if #row.children > 1 then
                unopened[row.label] = { item = item, children = row.children }
            end
        end
        return lines
    end

    -- A row is opened for the first time: add the lines that were left out
    function dialog.On.ReportTree.ItemExpanded(ev)
        local label = ev.item and tostring(ev.item.Text[0])
        local waiting = label and unopened[label]
        if not waiting then
            return
        end
        unopened[label] = nil
        for index = 2, #waiting.children do
            addReportLine(waiting.children[index], waiting.item)
        end
    end

    -- The window was resized: extra width goes to the names
    function dialog.On.TimeTrackerDialog.Resize(ev)
        local width = nameColumnWidth()
        if width ~= nameWidthSet then
            nameWidthSet = width
            reportTree.ColumnWidth[0] = width
        end
    end

    -- A click on the window itself (its background or its plain text) lets
    -- go of the selected rows. Clicks on rows, buttons and menus are taken
    -- by those and never get here.
    function dialog.On.TimeTrackerDialog.MousePress(ev)
        local ok, selected = pcall(function() return reportTree:SelectedItems() end)
        if not ok or type(selected) ~= "table" then
            return
        end
        for _, item in pairs(selected) do   -- pairs: how the table is indexed is not known
            if type(item) == "table" or type(item) == "userdata" then
                pcall(function() item.Selected = false end)
            end
        end
    end

    -- Fill the table for the chosen period, grouping and sort. reload reads
    -- the daily files again; without it the report in memory is regrouped.
    local function showReport(reload)
        local period, group = selectedPeriod(), selectedGroup()
        local started = clockNow()
        local wasRead = false
        if reload or not shown.report or shown.period ~= period.id then
            local fromDay, toDay = periodRange(period.id, os.time())
            local journal = loggerState(P) and utils.readJSONFile(P.journal) or nil
            local report, err = loadReport(logDir(prefs), fromDay, toDay, journal)
            if not report then
                utils.printWarning("Could not read the log folder: " .. tostring(err))
                report = newReport()
            end
            shown.report = report
            wasRead = true
        end
        local readDone = clockNow()

        -- Small projects leave the table; the total line stays the whole period
        local report = shown.report
        local sort = selectedSort()
        local visible, hidden = hideSmallProjects(report, prefs.hideUnderMinutes * 60)
        -- Newest and oldest go by the day a project was started, which can
        -- lie before the period shown: one more pass, over every daily file
        local byStart = group.id == "project" and (sort.id == "newest" or sort.id == "oldest")
        if byStart and (wasRead or not shown.startDays) then
            shown.startDays = projectStartDays(logDir(prefs))
        end
        local view = reportView(visible, group.id, sort.id, byStart and shown.startDays or nil)
        local lines = fillReportTree(view, group, byStart)
        shown.period, shown.group, shown.sort = period.id, group.id, sort.id
        totalLabel.Text, totalNote.Text = totalLines(report, hidden, prefs.hideUnderMinutes)

        print(string.format("Hours: %s by %s, %s. %d day(s), %d row(s)%s; %d line(s) shown in %.0f ms%s",
            period.label, group.label:lower(), sort.label:lower(), report.days, report.rows,
            wasRead and string.format(" read in %.0f ms", (readDone - started) * 1000) or "",
            lines, (clockNow() - readDone) * 1000,
            hidden.projects > 0 and string.format("; %d project(s) hidden", hidden.projects) or ""))
    end

    -- ------------------------------------------------------------------
    -- Export page
    -- ------------------------------------------------------------------

    local shownExportPeriod = nil   -- the period the page describes now

    -- Say what the chosen period holds before anything is written
    local function refreshExportPage()
        local period = selectedExportPeriod()
        local preview, reason = exportPreview(logDir(prefs), period.id, os.time())
        shownExportPeriod = period.id
        exportCard.Text = exportCardHtml(preview, reason)
        exportFiles.Text = exportFilesHtml(preview)
        exportButton.Enabled = preview ~= nil
        exportButton.StyleSheet = preview and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
        local hint = "Asks where to save."
        if prefs.exportDir ~= "" then
            hint = hint .. " Last time: " .. shortenMiddle(prefs.exportDir, 64)
        end
        exportHint.Text = hint
        exportNote.Text = prefs.hideUnderMinutes > 0 and "Projects hidden on the Hours page are exported too." or ""
    end

    -- Nothing to export is said before a folder is asked for
    local function exportLogs()
        collectAndSave()
        local period = selectedExportPeriod()
        local sources, err = exportSources(logDir(prefs), period.id, os.time())
        if not sources then
            utils.printWarning(err)
            utils.showWarningDialog(ui, dispatcher, err, SCRIPT_INFO.NAME)
            return
        end

        local lastFolder = prefs.exportDir ~= "" and utils.directoryExists(prefs.exportDir) and prefs.exportDir or nil
        local folder = utils.promptForOutputDirectory(fusion, lastFolder)
        if not folder then
            print("Export cancelled: no folder chosen")
            return
        end
        prefs.exportDir = folder
        savePrefs(prefs)

        local result, exportErr = runExport(logDir(prefs), folder, period.id, os.time())
        if not result then
            utils.printWarning(exportErr)
            utils.showWarningDialog(ui, dispatcher, exportErr, SCRIPT_INFO.NAME)
            return
        end
        printExportResult(period, result)
        utils.openFolder(result.dir)
        refreshExportPage()  -- the hint names the folder just used
    end

    function dialog.On.ExportPeriodCombo.CurrentIndexChanged(ev)
        if selectedExportPeriod().id ~= shownExportPeriod then
            refreshExportPage()
            collectAndSave()
        end
    end

    function dialog.On.ExportButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, exportLogs)
    end

    function dialog.On.PeriodCombo.CurrentIndexChanged(ev)
        if selectedPeriod().id ~= shown.period then
            showReport(true)
            collectAndSave()
        end
    end

    function dialog.On.GroupCombo.CurrentIndexChanged(ev)
        local group = selectedGroup()
        if group.id ~= shown.group then
            -- The Sort menu moves to this grouping's own choice. That change
            -- echoes as an event, which finds the sort already shown.
            sortCombo.CurrentIndex = indexOfId(REPORT_SORTS, sortFor(group.id)) - 1
            showReport(false)
            collectAndSave()
        end
    end

    function dialog.On.SortCombo.CurrentIndexChanged(ev)
        if selectedSort().id ~= shown.sort then
            showReport(false)
            collectAndSave()
        end
    end

    -- ------------------------------------------------------------------
    -- Status page
    -- ------------------------------------------------------------------

    local sidebar = nil         -- the page switcher, set once the pages are wired
    local loggingOff = false    -- as of the last status read
    local bannerShown = false

    -- The banner asks for logging to be enabled on the pages that do not
    -- show the status card. It takes its height from the Hours table; the
    -- window keeps its size.
    local function updateBanner()
        local wanted = loggingOff and sidebar ~= nil and sidebar.current() ~= PAGE_STATUS
        if wanted ~= bannerShown then
            bannerShown = wanted
            banner.Hidden = not wanted
            dialog:RecalcLayout()
        end
    end

    local function refreshStatus()
        local status = getStatus(P, hookPath, prefs)
        loggingOff = isLoggingOff(status)
        statusCard.Text = statusCardHtml(status)
        statusCard.StyleSheet = loggingOff and ALERT_CARD_STYLE or CARD_STYLE
        if status.installed then
            installButton.Text = "Disable Automatic Logging"
            installButton.Enabled = true
            installButton.StyleSheet = STYLES.BUTTON_SECONDARY
            installHint.Text = "Starts with Resolve every time. Disabling it keeps your logs."
        else
            local canEnable = not status.otherCopy
            installButton.Text = "Enable Automatic Logging"
            installButton.Enabled = canEnable
            installButton.StyleSheet = canEnable and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
            installHint.Text = ""
        end
        updateBanner()
        return status
    end

    -- enableOnly: from the banner, which never turns logging off
    local function toggleInstall(enableOnly)
        local hookOwnedBy = hookOwner(P, hookPath)
        if hookOwnedBy == "other" or (enableOnly and hookOwnedBy == "this") then
            refreshStatus()  -- the hook changed hands while this dialog was open
            return
        end
        if hookOwnedBy == "this" then
            uninstall(P, hookPath)
            utils.printSuccess("Automatic logging disabled")
        else
            collectAndSave()  -- the logger reads the options from the settings file
            local ok, err = ensureOutputDir(logDir(prefs))
            if ok then
                ok, err = installHook(P, hookPath)
            end
            if ok then
                utils.printSuccess("Startup hook installed: " .. hookPath)
                ok, err = startLogger(P)
            end
            if not ok then
                utils.printError(err)
                refreshStatus()
                utils.showErrorDialog(ui, dispatcher, err, SCRIPT_INFO.NAME)
                return
            end
            utils.printSuccess("Automatic logging enabled, logger started")
            print("Log folder: " .. logDir(prefs))
        end
        local status = refreshStatus()
        if status.outputError then
            utils.showWarningDialog(ui, dispatcher,
                "The logger cannot write to the log folder. Check that the folder exists and that macOS allows "
                .. "DaVinci Resolve to access it (System Settings > Privacy & Security > Files and Folders).",
                SCRIPT_INFO.NAME)
        end
    end

    function dialog.On.InstallButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, toggleInstall)
    end

    function dialog.On.BannerEnableButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, function()
            toggleInstall(true)
            if sidebar.current() == PAGE_HOURS then
                showReport(true)  -- the logger's first minutes show from here on
            end
        end)
    end

    -- ------------------------------------------------------------------
    -- Settings page
    -- ------------------------------------------------------------------

    local function chooseFolder()
        local path = utils.promptForOutputDirectory(fusion)
        if not path then
            return
        end
        -- The default folder is stored as "no choice", see logDir
        prefs.outputDir = path ~= defaultLogDir() and path or ""
        collectAndSave()
        print("Log folder: " .. logDir(prefs))
        folderCard.Text = folderCardHtml(prefs)
        shown.report, shown.startDays = nil, nil  -- the Hours page reads the new folder
    end

    local function openLogFolder()
        local dir = logDir(prefs)
        local ok, err = ensureOutputDir(dir)  -- the folder may not exist before logging is first enabled
        if not ok then
            utils.printWarning(err)
            utils.showWarningDialog(ui, dispatcher, err, SCRIPT_INFO.NAME)
            return
        end
        utils.openFolder(dir)
    end

    function dialog.On.IdleEdit.TextChanged(ev) collectAndSave() end
    function dialog.On.FocusCheck.Clicked(ev) collectAndSave() end
    function dialog.On.HideEdit.TextChanged(ev) collectAndSave() end  -- the Hours page applies it on its next visit

    function dialog.On.ChooseButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, chooseFolder)
    end

    function dialog.On.OpenButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, openLogFolder)
    end

    -- ------------------------------------------------------------------

    function dialog.On.TimeTrackerDialog.Close(ev)
        -- The next open starts at the size the window has now
        local width, height = sidebar.size()
        if width and height then
            prefs.windowWidth, prefs.windowHeight = math.floor(width), math.floor(height)
        end
        collectAndSave()
        dispatcher:ExitLoop()
    end

    local status = refreshStatus()
    print(installLine(status))
    print(loggerLine(status))
    print(status.totals)

    -- Opens on the hours once logging is on, on the Enable button before.
    -- The window gets one size for every page: the Hours page's, or the
    -- size it was left at last time.
    local leftAt = nil
    if prefs.windowWidth > 0 and prefs.windowHeight > 0 then
        leftAt = { prefs.windowWidth, prefs.windowHeight }
    end
    sidebar = utils.wireSidebarPages(dialog, CONFIG.DIALOG_WIDTH, pages, {
        fixedSize = true,
        fallbackHeight = CONFIG.DIALOG_FALLBACK_HEIGHT,
        maxExtraWidth = CONFIG.DIALOG_MAX_EXTRA_WIDTH,
        maxExtraHeight = CONFIG.DIALOG_MAX_EXTRA_HEIGHT,
        openSize = leftAt,
        initial = status.installed and PAGE_HOURS or PAGE_STATUS,
        onShow = function(index)
            updateBanner()
            -- Every visit shows current numbers
            if index == PAGE_HOURS then
                showReport(true)
            elseif index == PAGE_EXPORT then
                refreshExportPage()
            elseif index == PAGE_STATUS then
                refreshStatus()
            end
        end,
    })
    utils.prewarmDialogSections(dialog, { banner })  -- hidden until now: laid out once before it can show
    updateBanner()
    showReport(true)
    refreshExportPage()

    utils.centerDialogOnScreen(dialog, ui, dispatcher)
    dialog:Show()
    -- From here the edges can be dragged, between the window's natural size
    -- and the limits above
    sidebar.allowResize()

    dispatcher:RunLoop()
    dialog:Hide()
end

-- ============================================================================
-- SELF TEST (span engine, CSV helpers and reports; needs no Resolve)
-- ============================================================================

local function runSelfTest()
    local failures, checks = 0, 0
    local function check(name, condition, detail)
        checks = checks + 1
        if condition then
            utils.printStatus("OK", name)
        else
            failures = failures + 1
            utils.printStatus("ERROR", name .. (detail and (" - " .. tostring(detail)) or ""))
        end
    end

    local cfg = { idleSeconds = 300, trackFocus = true, checkpointSeconds = 900, gapSeconds = 120 }
    -- Noon on a fixed local date keeps most cases clear of midnight
    local base = os.time({ year = 2026, month = 3, day = 10, hour = 12, min = 0, sec = 0 })

    -- Drive an engine with samples every 5 s; shape(i, t) returns overrides
    local function drive(fromT, toT, shape, engine, config)
        local E, rows = engine or newEngine(), {}
        for t = fromT, toT, 5 do
            local s = { t = t, front = true, idle = 0, rendering = false, project = "P", timeline = "T1", page = "edit" }
            for k, v in pairs(shape(t) or {}) do
                if v == "NIL" then s[k] = nil else s[k] = v end
            end
            for _, row in ipairs(engineStep(E, s, config or cfg)) do
                rows[#rows + 1] = row
            end
        end
        return E, rows
    end

    -- Page change
    local E, rows = drive(base, base + 200, function(t) return { page = t < base + 100 and "edit" or "color" } end)
    check("page change closes one row", #rows == 1 and rows[1].finish - rows[1].start == 100
        and rows[1].page == "edit" and rows[1].reason == "change", #rows)
    check("new span continues on the new page", E.span.page == "color" and E.span.start == base + 100)

    -- Idle backdating: last input at base+50
    E, rows = drive(base, base + 400, function(t) return { idle = math.max(0, t - (base + 50)) } end)
    check("idle is backdated to the last input", #rows == 1 and rows[1].state == "active"
        and rows[1].finish == base + 50, rows[1] and (rows[1].finish - base))
    check("idle span starts at the last input", E.span.state == "idle" and E.span.start == base + 50)

    -- Hands-off playback: no input, but the playhead keeps moving
    E, rows = drive(base, base + 600, function(t) return { idle = t - base, tc = tostring(t) } end)
    check("playback keeps the span active", #rows == 0 and E.span.state == "active")

    -- Priority: render beats away beats idle
    E, rows = drive(base, base + 10, function() return { rendering = true, front = false, idle = 999 } end)
    check("render outranks away and idle", E.span.state == "render")
    E, rows = drive(base, base + 10, function() return { front = false, idle = 999 } end)
    check("away outranks idle", E.span.state == "away")
    E, rows = drive(base, base + 10, function() return { front = false } end, nil,
        { idleSeconds = 300, trackFocus = false, checkpointSeconds = 900, gapSeconds = 120 })
    check("focus tracking off: other apps count as active", E.span.state == "active")

    -- A timeline change always splits the span
    E, rows = drive(base, base + 100, function(t) return { timeline = t < base + 50 and "T1" or "T2" } end)
    check("timeline change closes one row", #rows == 1 and rows[1].timeline == "T1" and E.span.timeline == "T2")

    -- Checkpoint
    E, rows = drive(base, base + 1000, function() return {} end)
    check("checkpoint flushes a long span", #rows == 1 and rows[1].reason == "checkpoint"
        and rows[1].start == base and rows[1].finish == base + 900)

    -- Checkpoint never commits past the last input
    E, rows = drive(base, base + 1000, function(t) return { idle = math.max(0, t - (base + 700)) } end)
    check("checkpoint stops at the last input", rows[1] and rows[1].reason == "checkpoint"
        and rows[1].finish == base + 700, rows[1] and (rows[1].finish - base))
    local overlap = false
    for i = 2, #rows do
        if rows[i].start < rows[i - 1].finish then overlap = true end
    end
    check("later idle backdate does not overlap the checkpoint", not overlap and E.span.start >= rows[#rows].finish)

    -- Midnight split
    local late = os.time({ year = 2026, month = 3, day = 10, hour = 23, min = 59, sec = 0 })
    local midnight = nextMidnight(late)
    E, rows = drive(late, late + 120, function() return {} end)
    check("midnight splits the span", #rows == 1 and rows[1].reason == "midnight"
        and rows[1].finish == midnight and E.span.start == midnight)
    check("midnight is 00:00:00 the next day", os.date("%H:%M:%S", midnight) == "00:00:00"
        and dayOf(midnight) == "2026-03-11")

    -- Sleep: wake time lands between two polls
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = engineStep(E, { t = base + 3600, front = true, idle = 0, wake = base + 3590, project = "P", page = "edit" }, cfg)
    check("sleep closes at the last sample", #rows == 1 and rows[1].reason == "sleep" and rows[1].finish == base + 5)
    check("nothing is credited across sleep", E.span.start == base + 3600)

    -- Background wakes: the computer wakes three times with nobody there
    -- (the last input stays at base + 5), then someone comes back
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = {}
    for wakeNumber = 1, 3 do
        local wake = base + wakeNumber * 1000
        for _, t in ipairs({ wake + 2, wake + 7, wake + 12 }) do
            local sample = { t = t, front = false, idle = t - (base + 5), wake = wake, project = "P", page = "edit" }
            for _, row in ipairs(engineStep(E, sample, cfg)) do
                rows[#rows + 1] = row
            end
        end
    end
    check("wakes without input log nothing", #rows == 1 and rows[1].reason == "sleep"
        and rows[1].finish == base + 5 and E.span == nil, #rows)
    rows = engineStep(E, { t = base + 5000, front = true, idle = 1, wake = base + 4990, project = "P", page = "edit" }, cfg)
    check("input after a wake resumes logging", #rows == 0 and E.span ~= nil and E.span.start == base + 5000
        and E.span.state == "active" and E.wokeAfter == 4)

    -- A render counts as someone being there
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    engineStep(E, { t = base + 2000, front = false, idle = 2000, wake = base + 1990, rendering = true,
        project = "P", page = "deliver" }, cfg)
    check("a render after a wake is logged", E.span ~= nil and E.span.state == "render")

    -- No idle reading: there is no way to tell, so nothing is held back
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    engineStep(E, { t = base + 2000, front = false, wake = base + 1990, project = "P", page = "edit" }, cfg)
    check("no idle reading: logging resumes at once", E.span ~= nil and E.span.start == base + 2000)

    -- Unexplained gap
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = engineStep(E, { t = base + 500, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    check("long unexplained hole is a gap", #rows == 1 and rows[1].reason == "gap"
        and rows[1].finish == base + 5 and E.span.start == base + 500)

    -- Short stall (blocked API call) is bridged
    E = newEngine()
    engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = engineStep(E, { t = base + 60, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    check("short stall is bridged", #rows == 0 and E.span.start == base)

    -- engineClose across midnight
    E = newEngine()
    engineStep(E, { t = late, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = engineClose(E, late + 120, "recovered")
    check("close splits at midnight", #rows == 2 and rows[1].reason == "midnight" and rows[2].reason == "recovered"
        and rows[2].start == midnight)

    -- Invariant: no overlap, and seconds add up to elapsed time
    E, rows = drive(base, base + 7200, function(t)
        local phase = math.floor((t - base) / 400) % 4
        return {
            page = (phase % 2 == 0) and "edit" or "color",
            front = phase ~= 3,
            idle = (phase == 2) and ((t - base) % 400) or 0,
            rendering = (t - base) > 6800,
        }
    end)
    for _, row in ipairs(engineClose(E, base + 7200, "stopped")) do rows[#rows + 1] = row end
    local total, clean = 0, true
    for i, row in ipairs(rows) do
        total = total + (row.finish - row.start)
        if i > 1 and row.start ~= rows[i - 1].finish then clean = false end
    end
    check("rows are contiguous and never overlap", clean)
    check("seconds sum to the elapsed time", total == 7200, total)

    -- CSV round trip
    local tricky = { 'Acme, "Spring" Campaign', "line\nbreak", " padded ", "plain", "" }
    local parsed = parseCsvLine(csvLine(tricky))
    check("CSV quoting round trip", #parsed == 5 and parsed[1] == tricky[1] and parsed[2] == "line break"
        and parsed[3] == " padded " and parsed[4] == "plain" and parsed[5] == "")
    check("CSV record is one physical line", not csvLine(tricky):find("\n"))

    -- Timestamps
    local iso = isoTime(base)
    check("ISO timestamp carries the UTC offset", iso:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$") ~= nil, iso)

    -- Journal round trip through the JSON helpers
    local journal = utils.decodeJSON(utils.encodeJSON({
        version = 1, lastT = base + 10, span = { start = base, state = "active", project = "P", timeline = "", page = "edit" },
        pending = { { kind = "time", date = "2026-03-10", line = 'a,"b,c",d' } },
    }))
    check("journal survives a JSON round trip", type(journal) == "table" and journal.span.start == base
        and journal.pending[1].line == 'a,"b,c",d' and journal.lastT == base + 10)

    -- Formatting
    check("durations format", formatDuration(59) == "under 1m" and formatDuration(2700) == "45m"
        and formatDuration(11520) == "3h 12m")

    -- Startup hook: an installed copy has spaces and brackets in its path
    local copy = {
        scriptPath = "/Scripts/Edit (v2)/Time Tracker.lua",
        dataDir = "/Scripts/Edit (v2)/.data",
        heartbeat = "/Scripts/Edit (v2)/.data/time_tracker_heartbeat",
        lock = "/Scripts/Edit (v2)/.data/time_tracker.lock",
        bootLog = "/Scripts/Edit (v2)/.data/time_tracker_boot.log",
    }
    local hook = buildHookContent(copy, "/Scripts/time_tracker.scriptlib")
    check("generated hook is valid Lua", loadstring(hook) ~= nil)
    check("a hook names the copy it belongs to", hookOwnerOf(hook, copy) == "this")
    local owner, ownerDataDir = hookOwnerOf(hook, { dataDir = "/Elsewhere/.data" })
    check("another copy's hook is recognised", owner == "other" and ownerDataDir == copy.dataDir, ownerDataDir)
    check("no hook has no owner", hookOwnerOf(nil, copy) == "none")
    check("kill pattern is this copy's full path, escaped",
        killCommand(copy) == [[/usr/bin/pkill -9 -f '/Scripts/Edit \(v2\)/Time Tracker\.lua run$']], killCommand(copy))

    -- A hook whose script is gone removes itself and starts nothing
    local hookFile = os.tmpname()
    local orphan = {
        scriptPath = hookFile .. "_missing.lua", dataDir = hookFile .. "_data",
        heartbeat = hookFile .. "_data/time_tracker_heartbeat", lock = hookFile .. "_data/time_tracker.lock",
        bootLog = hookFile .. "_data/time_tracker_boot.log",
    }
    local orphanHook = buildHookContent(orphan, hookFile)
    writeFileAtomic(hookFile, orphanHook)
    local runHook = loadstring(orphanHook)
    if runHook then
        runHook()
    end
    check("a hook removes itself when its script is gone",
        readFile(hookFile) == nil and not utils.directoryExists(orphan.dataDir))
    os.remove(hookFile)

    -- Periods (21 November 2026 is a Saturday)
    local function range(id, year, month, dayOfMonth)
        local from, to = periodRange(id, os.time({ year = year, month = month, day = dayOfMonth, hour = 9 }))
        return tostring(from) .. ".." .. tostring(to)
    end
    check("this week runs Monday to Sunday", range("this_week", 2026, 11, 21) == "2026-11-16..2026-11-22",
        range("this_week", 2026, 11, 21))
    check("a Sunday closes its own week", range("this_week", 2026, 11, 22) == "2026-11-16..2026-11-22")
    check("last week, asked on a Monday", range("last_week", 2026, 11, 16) == "2026-11-09..2026-11-15")
    check("a week can cross the year", range("this_week", 2027, 1, 1) == "2026-12-28..2027-01-03",
        range("this_week", 2027, 1, 1))
    check("this month ends on its last day", range("this_month", 2028, 2, 10) == "2028-02-01..2028-02-29")
    check("last month can cross the year", range("last_month", 2027, 1, 1) == "2026-12-01..2026-12-31",
        range("last_month", 2027, 1, 1))
    check("all time has no bounds", range("all", 2026, 11, 21) == "nil..nil")
    check("today is a single day", range("today", 2026, 11, 21) == "2026-11-21..2026-11-21")

    -- Log folder: the default until another one is chosen
    check("no folder chosen means the default folder", logDir(normalizeSettings(nil)) == defaultLogDir()
        and defaultLogDir("/Users/x") == "/Users/x/Documents/Resolve Time Tracker", defaultLogDir("/Users/x"))
    check("a chosen folder is used as it is",
        logDir(normalizeSettings({ outputDir = "/Volumes/Work/Logs" })) == "/Volumes/Work/Logs")
    local tidy = normalizeSettings({ hideUnderMinutes = "7.9", exportDir = 5 })
    check("hide setting: off by default, whole minutes, within its limits",
        normalizeSettings(nil).hideUnderMinutes == 0 and tidy.hideUnderMinutes == 7
        and normalizeSettings({ hideUnderMinutes = -3 }).hideUnderMinutes == 0
        and normalizeSettings({ hideUnderMinutes = 99999 }).hideUnderMinutes == CONFIG.MAX_HIDE_MINUTES,
        tidy.hideUnderMinutes)
    check("the last export folder is kept as text", tidy.exportDir == ""
        and normalizeSettings({ exportDir = "/Volumes/Out" }).exportDir == "/Volumes/Out")
    local sized = normalizeSettings({ windowWidth = "912.6", windowHeight = -4, reportSort = { day = "work", page = 7 },
        exportPeriod = "last_month" })
    check("window size: none by default, whole pixels, never negative",
        normalizeSettings(nil).windowWidth == 0 and normalizeSettings(nil).windowHeight == 0
        and sized.windowWidth == 912 and sized.windowHeight == 0, sized.windowWidth)
    check("a sort is kept per grouping, and the export period on its own", sized.reportSort.day == "work"
        and sized.reportSort.page == "" and sized.reportSort.project == ""
        and normalizeSettings({ reportSort = "work" }).reportSort.project == ""
        and sized.exportPeriod == "last_month" and sized.reportPeriod == "")

    -- Report: one cell per day, project, timeline and page
    local timeLines = {
        csvLine({ "2026-03-10", "s", "e", 1800, "active", "Acme, Spring", "Cut 1", "edit", "id", "change" }),
        csvLine({ "2026-03-10", "s", "e", 5400, "active", "Acme, Spring", "Cut 1", "color", "id", "change" }),
        csvLine({ "2026-03-10", "s", "e", 3600, "active", "Acme, Spring", "Cut 1", "edit", "id", "checkpoint" }),
        csvLine({ "2026-03-10", "s", "e", 900, "render", "Acme, Spring", "Cut 1", "deliver", "id", "change" }),
        csvLine({ "2026-03-10", "s", "e", 600, "away", "Acme, Spring", "Cut 2", "edit", "id", "change" }),
        csvLine({ "2026-03-11", "s", "e", 3600, "idle", "Other", "", "edit", "id", "stopped" }),
        csvLine({ "2026-03-11", "s", "e", 7200, "active", "Other", "", "edit", "id", "stopped" }),
    }
    local report = newReport()
    for _, line in ipairs(timeLines) do
        addToReport(report, parseCsvLine(line))
    end
    check("report keeps one cell per day, project, timeline and page", #report.cells == 5 and report.rows == 7,
        #report.cells)
    check("report totals hold every second", report.total.active == 18000 and report.total.render == 900
        and report.total.away == 600 and report.total.idle == 3600)

    local summaryText = summaryCsv(report)
    check("summary carries the page",
        summaryText:find(SUMMARY_HEADER .. "\n", 1, true) == 1
        and summaryText:find('2026-03-10,"Acme, Spring",Cut 1,edit,1.500,0.000,0.000,0.000\n', 1, true) ~= nil
        and summaryText:find('2026-03-10,"Acme, Spring",Cut 1,deliver,0.000,0.250,0.000,0.000\n', 1, true) ~= nil,
        summaryText)

    -- Views of the same report
    local function addsUp(view)
        local sums = {}
        for _, row in ipairs(view.rows) do
            local childSums = {}
            for _, child in ipairs(row.children) do
                for state, seconds in pairs(child.seconds) do
                    childSums[state] = (childSums[state] or 0) + seconds
                end
            end
            for state, seconds in pairs(row.seconds) do
                sums[state] = (sums[state] or 0) + seconds
                if childSums[state] ~= seconds then
                    return false
                end
            end
        end
        for _, state in ipairs(STATE_ORDER) do
            if (sums[state] or 0) ~= (report.total[state] or 0) then
                return false
            end
        end
        return true
    end

    local byProject = reportView(report, "project")
    check("by project: most worked first, timelines underneath", #byProject.rows == 2
        and byProject.rows[1].label == "Acme, Spring" and workSeconds(byProject.rows[1].seconds) == 11700
        and #byProject.rows[1].children == 2 and byProject.rows[1].children[1].label == "Cut 1"
        and byProject.rows[1].children[2].seconds.away == 600)
    check("a row without a timeline is named", byProject.rows[2].children[1].label == "(no timeline)",
        byProject.rows[2].children[1].label)

    local byDay = reportView(report, "day")
    check("by day: newest first, projects underneath", #byDay.rows == 2 and byDay.rows[1].key == "2026-03-11"
        and byDay.rows[1].label:match("^%a+ 11 %a+ 2026$") ~= nil and #byDay.rows[2].children == 1
        and byDay.rows[2].children[1].label == "Acme, Spring", byDay.rows[1].label)

    local byPage = reportView(report, "page")
    check("by page: most worked first, projects underneath", #byPage.rows == 3 and byPage.rows[1].label == "edit"
        and workSeconds(byPage.rows[1].seconds) == 12600 and byPage.rows[2].label == "color"
        and byPage.rows[3].label == "deliver" and byPage.rows[1].children[1].label == "Other")
    check("every view adds up to the report total", addsUp(byProject) and addsUp(byDay) and addsUp(byPage))
    local folded = foldRows(byPage.rows, 1, "More pages")
    check("a long view folds its tail into one row", #folded == 2 and folded[1].label == "edit"
        and folded[2].label == "More pages (2)" and folded[2].seconds.active == 5400
        and folded[2].seconds.render == 900 and #folded[2].children == 0
        and foldRows(byPage.rows, 3, "More pages") == byPage.rows, folded[2] and folded[2].label)

    -- Sorting. "Acme, Spring" was worked on 10 March, "Other" on 11 March.
    local function order(view)
        local keys = {}
        for _, row in ipairs(view.rows) do
            keys[#keys + 1] = row.key
        end
        return table.concat(keys, " > ")
    end
    check("a view left to itself keeps each grouping's own order",
        order(reportView(report, "project", "work")) == order(byProject)
        and order(reportView(report, "day", "newest")) == order(byDay)
        and order(reportView(report, "page", "work")) == order(byPage))
    check("a row knows its first and last day", byProject.rows[1].first == "2026-03-10"
        and byProject.rows[1].last == "2026-03-10" and byProject.rows[2].first == "2026-03-11"
        and byPage.rows[1].first == "2026-03-10" and byPage.rows[1].last == "2026-03-11")
    check("projects, newest first: by the day they started",
        order(reportView(report, "project", "newest")) == "Other > Acme, Spring"
        and order(reportView(report, "project", "oldest")) == "Acme, Spring > Other",
        order(reportView(report, "project", "newest")))
    local earlier = reportView(report, "project", "newest", { Other = "2026-01-05" })
    check("a start day from the whole log beats the first day in the period",
        order(earlier) == "Acme, Spring > Other" and earlier.rows[2].started == "2026-01-05"
        and earlier.rows[1].started == "2026-03-10", order(earlier))
    check("by name ignores how much was worked",
        order(reportView(report, "page", "name")) == "color > deliver > edit"
        and order(reportView(report, "project", "name")) == "Acme, Spring > Other",
        order(reportView(report, "page", "name")))
    check("days: oldest first, most worked first, and by name means by date",
        order(reportView(report, "day", "oldest")) == "2026-03-10 > 2026-03-11"
        and order(reportView(report, "day", "work")) == "2026-03-10 > 2026-03-11"
        and order(reportView(report, "day", "name")) == "2026-03-10 > 2026-03-11"
        and order(reportView(report, "day", "newest")) == "2026-03-11 > 2026-03-10")
    check("the short day label", shortDayLabel("2026-03-05"):match("^05 %a+ 2026$") ~= nil
        and shortDayLabel("soon") == "soon", shortDayLabel("2026-03-05"))

    -- Hiding projects with little working time: "Acme, Spring" has 3h 15m
    -- of it here, "Other" exactly 2h
    local everything, nothingHidden = hideSmallProjects(report, 0)
    check("a hide setting of 0 shows every project", everything == report and nothingHidden.projects == 0)
    local atLimit, noneSmall = hideSmallProjects(report, 120 * 60)
    check("a project at the limit stays", atLimit == report and noneSmall.projects == 0)
    local kept, hidden = hideSmallProjects(report, 121 * 60)
    check("a project under the limit leaves the report", hidden.projects == 1 and #kept.cells == 4
        and kept.total.active == 10800 and kept.total.render == 900 and kept.total.idle == nil
        and hidden.seconds.active == 7200 and hidden.seconds.idle == 3600, hidden.projects)
    local function shownPlusHidden(groupBy)
        local sums = {}
        for _, row in ipairs(reportView(kept, groupBy).rows) do
            for state, seconds in pairs(row.seconds) do
                sums[state] = (sums[state] or 0) + seconds
            end
        end
        for _, state in ipairs(STATE_ORDER) do
            if (sums[state] or 0) + (hidden.seconds[state] or 0) ~= (report.total[state] or 0) then
                return false
            end
        end
        return true
    end
    check("shown plus hidden is the whole period in every view",
        shownPlusHidden("project") and shownPlusHidden("day") and shownPlusHidden("page"))
    check("a day with only hidden projects leaves the day view", #reportView(kept, "day").rows == 1
        and #reportView(kept, "project").rows == 1)
    check("hiding leaves the full report as it was", #report.cells == 5 and report.total.active == 18000
        and report.total.idle == 3600)
    local nothingLeft, allHidden = hideSmallProjects(report, 24 * 3600)
    check("every project can be hidden", #nothingLeft.cells == 0 and allHidden.projects == 2
        and workSeconds(allHidden.seconds) == 18900)
    local workLine, noteLine = totalLines(report, hidden, 121)
    check("the total stays the whole period and the note names what is hidden",
        workLine:find("Work 5h 15m", 1, true) == 1
        and noteLine:find("1 project under 121m hidden (2h 00m of work).", 1, true) == 1,
        workLine .. " // " .. noteLine)
    check("nothing hidden, nothing said about it",
        select(2, totalLines(report, nothingHidden, 0)):find("hidden", 1, true) == nil)

    -- The span a running logger still has open
    local openJournal = {
        lastT = base + 600,
        span = { start = base, state = "active", project = "P", timeline = "T", page = "edit" },
    }
    local open = openSpan(openJournal)
    check("the open span is read from the journal", open ~= nil and open.seconds == 600
        and open.date == "2026-03-10" and open.project == "P" and open.page == "edit")
    check("no open span, nothing to add", openSpan(nil) == nil and openSpan({ lastT = base }) == nil
        and openSpan({ lastT = base, span = { start = base, state = "active" } }) == nil)

    -- Daily files on disk: report, open span and export
    local logFolder = os.tmpname()
    os.remove(logFolder)
    utils.createDirectory(logFolder)
    local dayOne, dayTwo = { TIME_HEADER }, { TIME_HEADER }
    for index, line in ipairs(timeLines) do
        local target = index <= 5 and dayOne or dayTwo
        target[#target + 1] = line
    end
    writeFileAtomic(utils.joinPath(logFolder, "2026-03-10_time.csv"), table.concat(dayOne, "\n") .. "\n")
    writeFileAtomic(utils.joinPath(logFolder, "2026-03-11_time.csv"), table.concat(dayTwo, "\n") .. "\n")

    local fromDisk = loadReport(logFolder, nil, nil, nil)
    check("report from daily files", fromDisk ~= nil and fromDisk.days == 2 and fromDisk.rows == 7
        and fromDisk.total.active == 18000 and fromDisk.openSeconds == 0, fromDisk and fromDisk.rows)
    local oneDay = loadReport(logFolder, "2026-03-10", "2026-03-10", openJournal)
    check("a range reads its own days, plus the open span inside it", oneDay ~= nil and oneDay.days == 1
        and oneDay.total.active == 10800 + 600 and oneDay.openSeconds == 600, oneDay and oneDay.total.active)
    local otherDay = loadReport(logFolder, "2026-03-11", "2026-03-11", openJournal)
    check("an open span outside the range is left out", otherDay ~= nil and otherDay.total.active == 7200
        and otherDay.openSeconds == 0)
    local nowhere = loadReport(logFolder .. "_missing", nil, nil, nil)
    check("a log folder that does not exist yet is an empty report", nowhere ~= nil and nowhere.rows == 0
        and #nowhere.cells == 0)

    -- The day each project was started, from the whole log folder
    local starts = projectStartDays(logFolder)
    check("start days come from the daily files", starts["Acme, Spring"] == "2026-03-10"
        and starts["Other"] == "2026-03-11", tostring(starts["Other"]))
    check("no log folder, no start days", next(projectStartDays(logFolder .. "_missing")) == nil)
    local startFolder = logFolder .. "_starts"
    utils.createDirectory(startFolder)
    writeFileAtomic(utils.joinPath(startFolder, "2026-02-01_time.csv"), table.concat({ TIME_HEADER,
        csvLine({ "2026-02-01", "s", "e", 600, "away", "Late", "", "edit", "id", "change" }),
        csvLine({ "2026-02-01", "s", "e", 600, "idle", "Never", "", "edit", "id", "change" }),
    }, "\n") .. "\n")
    writeFileAtomic(utils.joinPath(startFolder, "2026-02-03_time.csv"), table.concat({ TIME_HEADER,
        csvLine({ "2026-02-03", "s", "e", 600, "render", "Late", "", "deliver", "id", "change" }),
        csvLine({ "2026-02-03", "s", "e", 600, "away", "Never", "", "edit", "id", "change" }),
    }, "\n") .. "\n")
    local lateStarts = projectStartDays(startFolder)
    check("a project starts on its first day of work, not the day it was first opened",
        lateStarts["Late"] == "2026-02-03", tostring(lateStarts["Late"]))
    check("a project never worked on starts on its first logged day", lateStarts["Never"] == "2026-02-01",
        tostring(lateStarts["Never"]))
    os.remove(utils.joinPath(startFolder, "2026-02-01_time.csv"))
    os.remove(utils.joinPath(startFolder, "2026-02-03_time.csv"))
    os.remove(startFolder)

    -- What the Export page says a period holds
    local preview = exportPreview(logFolder, "all", base)
    check("the export preview: range, days, projects and hours", preview ~= nil and preview.from == "2026-03-10"
        and preview.to == "2026-03-11" and preview.days == 2 and preview.projects == 2
        and preview.total.active == 18000 and preview.total.render == 900 and preview.renders == 0,
        preview and preview.days)
    local monthPreview = exportPreview(logFolder, "this_month", base)
    check("a bounded period previews its own range", monthPreview ~= nil and monthPreview.from == "2026-03-01"
        and monthPreview.to == "2026-03-31" and monthPreview.days == 2, monthPreview and monthPreview.from)
    check("an empty period has no preview", exportPreview(logFolder, "today", base + 30 * 86400) == nil)

    -- Export into a chosen folder, outside the log folder
    local exportDir = logFolder .. "_export"
    check("nothing to export is known before a folder is chosen",
        exportSources(logFolder, "today", base + 30 * 86400) == nil
        and exportSources(logFolder .. "_missing", "all", base) == nil
        and exportSources(logFolder, "all", base) ~= nil)
    check("export of a period without logs writes nothing",
        runExport(logFolder, exportDir, "today", base + 30 * 86400) == nil
        and not utils.directoryExists(exportDir))
    local exported, exportErr = runExport(logFolder, exportDir, "all", base)
    local exportedSummary = readFile(utils.joinPath(exportDir, "time_summary_all.csv")) or ""
    local exportedRows = readFile(utils.joinPath(exportDir, "time_rows_all.csv")) or ""
    check("export writes the summary and the rows into the chosen folder", exported ~= nil
        and exported.dir == exportDir and exported.timeRows == 7
        and exported.days == 2 and #exported.files == 2 and exportedSummary == summaryText
        and exportedRows == TIME_HEADER .. "\n" .. table.concat(timeLines, "\n") .. "\n", exportErr)
    check("export leaves the log folder alone",
        not utils.directoryExists(utils.joinPath(logFolder, CONFIG.EXPORT_FOLDER))
        and loadReport(logFolder, nil, nil, nil).rows == 7)

    for _, name in ipairs({ "time_summary_all.csv", "time_rows_all.csv" }) do
        os.remove(utils.joinPath(exportDir, name))
    end
    os.remove(exportDir)
    os.remove(utils.joinPath(logFolder, "2026-03-10_time.csv"))
    os.remove(utils.joinPath(logFolder, "2026-03-11_time.csv"))
    os.remove(logFolder)
    check("the test folders are cleaned up", not utils.directoryExists(logFolder)
        and not utils.directoryExists(exportDir) and not utils.directoryExists(startFolder))

    print()
    if failures == 0 then
        utils.printSuccess(string.format("All %d checks passed", checks))
    else
        utils.printError(string.format("%d of %d checks failed", failures, checks))
    end
    return failures == 0
end

-- ============================================================================
-- MAIN SCRIPT
-- ============================================================================

local MAC_ONLY_MESSAGE = "Time Tracker works on macOS only for now."

local mode = (type(arg) == "table" and type(arg[1]) == "string") and arg[1] or ""

local PATHS, pathErr = buildPaths()
local osName = detectOS()

if mode == "run" then
    -- Headless logger: no console header, everything goes to the log file
    if not PATHS or osName ~= "mac" then
        print(utils.STATUS.ERROR .. " " .. (pathErr or MAC_ONLY_MESSAGE))
        return
    end
    runLogger(PATHS)
    return
end

print("\n")
utils.printHeader(SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION)

if mode == "selftest" then
    runSelfTest()
    return
end

-- Console modes: no dialog, and no connection to Resolve
if mode == "status" or mode == "export" then
    if not PATHS then
        utils.printError(pathErr or "Could not locate this script on disk.")
        return
    end
    if osName ~= "mac" then
        utils.printError(MAC_ONLY_MESSAGE)
        return
    end
    local prefs = readSettingsFile(PATHS) or normalizeSettings(nil)

    if mode == "export" then
        local wanted = type(arg[2]) == "string" and arg[2] or DEFAULT_PERIOD
        local period = PERIODS[indexOfId(PERIODS, wanted) or 0]
        if not period then
            utils.printError("Unknown period: " .. wanted
                .. ". Use today, this_week, last_week, this_month, last_month or all.")
            return
        end
        local folder = type(arg[3]) == "string" and arg[3] ~= "" and arg[3] or defaultExportDir(logDir(prefs))
        local result, exportErr = runExport(logDir(prefs), folder, period.id, os.time())
        if not result then
            utils.printError(exportErr)
            return
        end
        printExportResult(period, result)
        return
    end

    local status = getStatus(PATHS, hookFilePath(nil), prefs)
    print(installLine(status))
    print(loggerLine(status))
    if status.outputError then
        utils.printWarning("The logger cannot write to the log folder: " .. tostring(status.outputError))
    end
    print("Log folder: " .. logDir(prefs))
    print(status.totals)
    return
end

local ctx, err = utils.initializeWithUI(SCRIPT_INFO)
if not ctx then
    utils.printError(err or "Could not initialize Resolve UI.")
    return
end

-- The toolkit installer puts every script on every platform, so say this on
-- screen: a console line alone looks like a script that does nothing
if osName ~= "mac" then
    utils.printError(MAC_ONLY_MESSAGE)
    utils.showErrorDialog(ctx.ui, ctx.dispatcher, MAC_ONLY_MESSAGE, SCRIPT_INFO.NAME)
    return
end

if not PATHS then
    utils.printError(pathErr or "Could not locate this script on disk.")
    return
end

runDialog(ctx, PATHS)
