local SCRIPT_INFO = {
    NAME = "Time Tracker",
    VERSION = "0.1.0",
    MIN_RESOLVE = "21.0",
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
          worked, by the day a project was started or by name. Under a
          project the Show menu lists its timelines or its pages, each page
          with its share of the project's working time. Projects under a
          chosen number of minutes can be left out of the table
        - Deleting time: grouped by project, select projects or the
          timelines under them and press Command-Delete (Ctrl-Delete on
          Windows). Their time in the period shown leaves the logs and is
          kept in a Deleted folder inside the log folder
        - Merging projects: select two or more projects and click Merge to
          put all their time under one name, for a project that was renamed
          along the way. The rows as they were are kept in a Merged folder
        - Export page: for the same periods, one small summary file (hours
          per day, project, timeline and page) and one file of every row,
          written to a folder chosen at export. The page shows what the
          period holds before anything is written
        - The window can be resized and the columns of its table dragged
          wider or narrower: it opens with the size and the column widths
          it was left with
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
          _boot.log). The lock file is the Mac's; on Windows a named
          mutex does its job

    Limitations:
        - macOS and Windows. Linux is not supported
        - On Windows a logger that stops answering is never ended by this
          script. The window says so, and the user ends it in Task Manager;
          the next logger then picks up what it left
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
    DIALOG_WIDTH = 920,             -- the width the window opens at, and its minimum: four menus in the Hours page's row
    DIALOG_FALLBACK_HEIGHT = 520,   -- only used if the page heights cannot be read
    DIALOG_MAX_EXTRA_WIDTH = 280,   -- how much wider than that the window can be dragged
    DIALOG_MAX_EXTRA_HEIGHT = 300,  -- and how much taller
    REPORT_TREE_HEIGHT = 300,       -- Hours page: height of the table when the window opens
    REPORT_TREE_MIN_HEIGHT = 240,   -- ...and the least it gives up to the logging banner above it
    REPORT_VALUE_WIDTH = 68,        -- Hours page: width of each of the five hours columns
    REPORT_STARTED_WIDTH = 86,      -- Hours page: width of the Started column, when it shows
    REPORT_EDGE_WIDTH = 24,         -- Hours page: what the table's frame and scroll bar take of its width
    REPORT_NAME_MIN_WIDTH = 80,     -- Hours page: the least the name column is given
    REPORT_COLUMN_MIN_WIDTH = 24,   -- Hours page: a remembered column width is kept between these two
    REPORT_COLUMN_MAX_WIDTH = 2000,
    REPORT_MAX_ROWS = 200,          -- Hours page: rows listed before the rest is folded into one
    REPORT_ROW_HEIGHT = 22,         -- Hours page: height of a row of the table, set through its style sheet
    REPORT_HEADER_HEIGHT = 25,      -- ...and of its headings
    REPORT_FRAME_HEIGHT = 2,        -- ...and what its border takes, top and bottom together
    MERGE_BUTTON_WIDTH = 96,        -- Hours page: the Merge button beside the total, while it shows

    POLL_S = 5,                     -- logger sample interval
    STOP_CHECK_S = 0.1,             -- between samples the logger looks for a stop or a pause this often
    PAUSE_CHECK_S = 0.05,           -- ...and while a pause lasts, both sides look this often
    SILENT_WAIT_S = 2,              -- Windows: a logger with no fresh heartbeat gets this long to answer
    CHECKPOINT_S = 900,             -- flush an unchanged span to the CSV this often
    GAP_S = 120,                    -- unexplained hole between polls: credit nothing
    WAKE_INPUT_SLACK_S = 2,         -- input this close before a wake counts as "since the wake"
    QUIET_S = 15,                   -- no API calls this long after a project closes or a quit begins
    HEARTBEAT_FRESH_S = 20,         -- heartbeat younger than this = logger alive
    HUNG_AFTER_S = 90,              -- heartbeat older than this = kill before respawn
    PAUSE_EXPIRES_S = 120,          -- a pause older than this was left by a window that died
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
    DELETED_FOLDER = "Deleted",             -- inside the log folder: where deleted rows are kept
    MERGED_FOLDER = "Merged",               -- inside the log folder: merged rows as they were before
    DIALOG_MAX_NAMES = 6,                   -- names in the log line of a delete or a merge before "and N more"

    -- macOS, and Windows when its side of this script loaded (WIN)
    UNSUPPORTED_MESSAGE = "Time Tracker works on macOS and Windows only.",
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
| page | media, cut, edit, fusion, color, fairlight, deliver or photo. Empty where Resolve named none (rows from before this was carried over, mostly renders): such a row counts on the page of the row before it |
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
(logging was turned off, or paused while time was deleted), recovered (the
logger itself died and the span was restored from its journal).

Rules that always hold:

- Rows never overlap.
- Summing seconds over any group of rows is valid.
- Consecutive rows with the same state, project, timeline and page are one
  stretch of work that was split by a checkpoint or by midnight.
- Time during sleep or after Resolve quit is not logged at all.
- After the computer wakes, logging resumes at the first keyboard or mouse
  input. A sleeping computer also wakes briefly by itself for background
  work; those wakes are not logged.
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
| project, timeline, page | As in the time file. The page starts with a capital, and a row without one takes the page before it |
| active_hours, render_hours, idle_hours, away_hours | Decimal hours in each state, rounded to three places: 1.500 is 1 hour 30 minutes |

Only rows already written to the daily files are included. The stretch of
work in progress is written within 15 minutes.

### time_rows and render_rows

Every row of the daily time files, and of the daily render files, for the
period in one file. Same columns as the daily files.

## Deleted

Time deleted on the Hours page of the Time Tracker window is moved here, into
files named like the daily files it came from. Nothing reads this folder: the
Hours page and exports leave it out. To put time back, quit Resolve and move
the lines into the daily file of the same name. The folder can be emptied at
any time.

## Merged

When projects are merged on the Hours page of the Time Tracker window, their
rows take one project name. The rows as they were before are copied here
first, into files named like the daily files. Nothing reads this folder. It
is there so a merge can be put right by hand, and it can be emptied at any
time.
]==]

-- ============================================================================
-- PLATFORM & PATHS
-- ============================================================================

local FUSCRIPT_MAC = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript"
local MODULES_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Modules/Lua/?.lua"
local RESOLVE_LOG_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/logs/davinci_resolve.log"
local SCRIPTS_SUFFIX = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/"
-- (This file's main chunk sits at Lua's limit of 200 local variables. The
-- built script wraps it in a function with four parameters of its own, so
-- 196 top-level names are the most the source can have at its busiest
-- point, near the end of the file; it has 195. That is why the Windows side
-- lives in one table, WIN, and its paths are written out where they are
-- used. A name too many and the built script does not load, although the
-- source still does.)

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
    local onWindows = detectOS() == "windows"
    local scriptDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
    local dataDir = os.getenv("TIME_TRACKER_DATA_DIR")
    if not dataDir or dataDir == "" then
        dataDir = scriptDir .. "/.data"
    end
    if onWindows then
        -- Forward slashes only: the startup hook carries this folder as
        -- text and the window reads it back (hookDataDir), which a
        -- backslash, doubled by %q, would break. Windows takes either.
        dataDir = dataDir:gsub("\\", "/")
    end
    local resolveLog = os.getenv("TIME_TRACKER_RESOLVE_LOG")
    if not resolveLog or resolveLog == "" then
        if onWindows then
            resolveLog = (os.getenv("APPDATA") or "")
                .. "\\Blackmagic Design\\DaVinci Resolve\\Support\\logs\\davinci_resolve.log"
        else
            resolveLog = (os.getenv("HOME") or "") .. RESOLVE_LOG_SUFFIX
        end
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
local writeFileAtomic = utils.writeFileAtomic

-- Write content to path only when the existing bytes differ.
-- Returns true if written, false if already up to date, nil, error on failure.
local function writeFileIfChanged(path, content)
    if readFile(path) == content then
        return false, nil
    end
    return writeFileAtomic(path, content)
end

local function parentDir(path)
    return path:match("^(.*)[/\\][^/\\]+[/\\]?$")
end

-- Seconds on a clock that keeps running while Resolve works, for timing
local function clockNow()
    if bmd and bmd.gettime then
        return bmd.gettime()
    end
    return os.clock()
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

-- ============================================================================
-- WINDOWS
-- Everything the logger asks of the operating system, for Windows, through
-- LuaJIT's ffi. No command is run for any of it: a console command started
-- from a script shows a console window for a second and takes the focus,
-- which the logger would then record as time away from Resolve.
-- WIN is nil on every other platform.
--
-- "One logger at a time" is a named mutex. The logger takes it when it
-- starts, and Windows lets go of it when that process ends, however it ends.
-- The window uses the same mutex to tell a logger that is gone from one that
-- is only silent, and holds it for as long as it changes the daily files.
-- Nothing here ever ends a logger: one that stops answering is reported, and
-- ending it is left to the user.
-- ============================================================================

local WIN = nil
if detectOS() == "windows" then
    local loaded, ffi = pcall(require, "ffi")
    if loaded then
        WIN = {}
        local C = ffi.C
        -- One declaration per call: a repeat in the same Lua state (the
        -- startup hook declares two of these as well) then fails alone
        for _, declaration in ipairs({
            "typedef struct { unsigned int cbSize; unsigned long dwTime; } TT_LASTINPUTINFO;",
            "typedef struct { unsigned long dwSize; unsigned long cntUsage; unsigned long th32ProcessID; "
                .. "uintptr_t th32DefaultHeapID; unsigned long th32ModuleID; unsigned long cntThreads; "
                .. "unsigned long th32ParentProcessID; long pcPriClassBase; unsigned long dwFlags; "
                .. "char szExeFile[260]; } TT_PROCESSENTRY32;",
            "int CreateProcessA(const char*, char*, void*, void*, int, unsigned long, void*, const char*, void*, void*);",
            "int CloseHandle(void*);",
            "unsigned long GetCurrentProcessId(void);",
            "int ProcessIdToSessionId(unsigned long, unsigned long*);",
            "void* CreateToolhelp32Snapshot(unsigned long, unsigned long);",
            "int Process32First(void*, void*);",
            "int Process32Next(void*, void*);",
            "void* OpenProcess(unsigned long, int, unsigned long);",
            "void* CreateMutexA(void*, int, const char*);",
            "void* OpenMutexA(unsigned long, int, const char*);",
            "int ReleaseMutex(void*);",
            "unsigned long WaitForSingleObject(void*, unsigned long);",
            "int GetLastInputInfo(void*);",
            "unsigned long GetTickCount(void);",
            "unsigned long long GetTickCount64(void);",
            "int QueryUnbiasedInterruptTime(unsigned long long*);",
            "void* GetForegroundWindow(void);",
            "unsigned long GetWindowThreadProcessId(void*, unsigned long*);",
            "int MoveFileExA(const char*, const char*, unsigned long);",
            "int SetEnvironmentVariableA(const char*, const char*);",
            "int RemoveDirectoryA(const char*);",
            "int SHGetFolderPathA(void*, int, void*, unsigned long, char*);",
        }) do
            pcall(ffi.cdef, declaration)
        end

        function WIN.pid()
            return tonumber(C.GetCurrentProcessId())
        end

        -- Set (or with nil, take away) an environment variable for the
        -- processes this one starts. os.getenv here does not see it.
        function WIN.setEnv(name, value)
            C.SetEnvironmentVariableA(name, value)
        end

        -- Where fuscript.exe is, or nil when Resolve is not in its usual place
        function WIN.fuscript()
            for _, candidate in ipairs({
                (os.getenv("PROGRAMFILES") or "C:\\Program Files") .. "\\Blackmagic Design\\DaVinci Resolve\\fuscript.exe",
                "C:\\Program Files\\Blackmagic Design\\DaVinci Resolve\\fuscript.exe",
            }) do
                if utils.fileExists(candidate) then
                    return candidate
                end
            end
            return nil
        end

        -- The user's Documents folder, wherever Windows keeps it (OneDrive
        -- can move it out of the profile folder)
        function WIN.documents()
            local ok, path = pcall(function()
                local buffer = ffi.new("char[260]")
                if ffi.load("shell32").SHGetFolderPathA(nil, 5, nil, 0, buffer) == 0 then  -- 5: CSIDL_PERSONAL
                    return ffi.string(buffer)
                end
            end)
            if ok and path and path ~= "" then
                return path
            end
            return (os.getenv("USERPROFILE") or "") .. "\\Documents"
        end

        -- Put tmp in dest's place in one step. Unlike remove-then-rename, a
        -- process ended halfway through leaves dest as it was or as it is to
        -- be, never missing. While another program has dest open the call
        -- fails and dest stays as it was. A reader of our own lets go within
        -- milliseconds, so it is tried for a fifth of a second.
        function WIN.replace(tmp, dest)
            for attempt = 1, 10 do
                if C.MoveFileExA(tmp, dest, 0x1 + 0x8) ~= 0 then  -- REPLACE_EXISTING, WRITE_THROUGH
                    return true
                end
                if attempt < 10 then
                    utils.sleep(0.02)
                end
            end
            return false
        end

        -- utils.writeFileAtomic with WIN.replace as its last step: same
        -- arguments, same results. Local to this script: the journal is
        -- rewritten every few seconds for as long as Resolve is open, and the
        -- daily files are the user's hours.
        function WIN.writeFileAtomic(path, content)
            local tmp = path .. ".editorscripts-tmp"
            local file, openErr = io.open(tmp, "wb")
            if not file then
                return nil, openErr or ("Could not write " .. tmp)
            end
            local called, wrote, writeErr
            if type(content) == "function" then
                called, wrote, writeErr = pcall(content, file)
            else
                called, wrote, writeErr = pcall(file.write, file, content)
            end
            local closed, closeErr = file:close()
            local err
            if called and wrote and closed then
                if WIN.replace(tmp, path) then
                    return true
                end
                err = "Could not replace " .. path .. ": it is open in another program"
            else
                err = (not called and wrote) or writeErr or closeErr or "Incomplete write"
            end
            os.remove(tmp)
            return nil, tostring(err)
        end

        -- os.remove, tried again for a moment: Windows refuses to remove a
        -- file while the other side (logger or window) has it open
        function WIN.remove(path)
            for attempt = 1, 10 do
                if os.remove(path) or not utils.fileExists(path) then
                    return true
                end
                if attempt < 10 then
                    utils.sleep(0.02)
                end
            end
            return false
        end

        -- Remove an empty folder, which os.remove does on the Mac and not on
        -- Windows (the self-test tidies up after itself with it)
        function WIN.removeDir(path)
            return C.RemoveDirectoryA(path) ~= 0
        end

        -- This copy's mutex. One per data folder, as the Mac has one lock
        -- file per data folder, so two copies of the script never block each
        -- other. "Local\": for this Windows session only.
        function WIN.mutexName(P)
            local text, hash = P.dataDir:lower():gsub("\\", "/"), 5381
            for i = 1, #text do
                hash = (hash * 33 + text:byte(i)) % 4294967296
            end
            return string.format("Local\\EditorScripts.TimeTracker.%08x", hash)
        end

        local owned = {}    -- mutex name -> its handle, while this process owns it

        -- Take this copy's mutex, waiting up to waitSeconds for it (not at
        -- all when left out). True when this process owns it afterwards: no
        -- logger is alive then, and none can start until WIN.letGo.
        function WIN.claim(P, waitSeconds)
            local name = WIN.mutexName(P)
            if owned[name] then
                return true
            end
            local handle = C.CreateMutexA(nil, 0, name)
            if handle == nil then
                return false
            end
            local result = tonumber(C.WaitForSingleObject(handle, math.floor((waitSeconds or 0) * 1000)))
            if result == 0 or result == 0x80 then   -- 0x80: its last owner ended without letting go
                owned[name] = handle
                return true
            end
            C.CloseHandle(handle)
            return false
        end

        function WIN.letGo(P)
            local name = WIN.mutexName(P)
            if owned[name] then
                C.ReleaseMutex(owned[name])
                C.CloseHandle(owned[name])
                owned[name] = nil
            end
        end

        -- True while another process has this copy's mutex open: a logger
        -- that is alive, whatever its heartbeat says. A look only: nothing
        -- is taken, so it never gets in a starting logger's way.
        function WIN.taken(P)
            local name = WIN.mutexName(P)
            if owned[name] then
                return false
            end
            local handle = C.OpenMutexA(0x00100000, 0, name)    -- SYNCHRONIZE
            if handle == nil then
                return false
            end
            C.CloseHandle(handle)
            return true
        end

        -- Start a command line as a process of its own, with no window.
        -- The new process keeps this one's environment.
        function WIN.start(commandLine)
            local startup = ffi.new("char[104]")                 -- STARTUPINFOA, all zero
            local sizeField = ffi.cast("unsigned long*", startup)
            sizeField[0] = 104                                   -- but for its size, which comes first
            local started = ffi.new("void*[3]")                  -- PROCESS_INFORMATION: two handles, two IDs
            local buffer = ffi.new("char[?]", #commandLine + 1, commandLine)
            if C.CreateProcessA(nil, buffer, nil, nil, 0, 0x08000000,  -- CREATE_NO_WINDOW
                    nil, os.getenv("SystemRoot") or "C:\\", startup, started) == 0 then
                return false
            end
            C.CloseHandle(started[1])
            C.CloseHandle(started[0])
            return true
        end

        -- The logger's command line, up to the seconds it may wait for the
        -- mutex, which the caller adds. "child" stands for the Mac's
        -- TIME_TRACKER_CHILD.
        function WIN.loggerCommand(P, fuscriptPath)
            return '"' .. fuscriptPath .. '" "' .. (P.scriptPath:gsub("/", "\\")) .. '" run child '
        end

        -- Seconds since the last keyboard or mouse input, from two readings
        -- of Windows' millisecond tick, which is 32 bits wide and starts
        -- again from zero every 49.7 days
        function WIN.idleSeconds(tickNow, tickAtInput)
            return math.floor(((tickNow - tickAtInput) % 4294967296) / 1000)
        end

        -- When the computer last woke, from two clocks that both count from
        -- startup: tickSeconds runs through sleep, awakeSeconds does not, so
        -- the gap between them grows by every sleep. state carries the
        -- reading before. The computer was awake for the part of the time
        -- since then that awakeSeconds counted, which places the wake.
        -- (Measured on Modern Standby: the gap grew by each sleep to within a
        -- second, and drifted under a second in minutes awake. Hence 2.)
        function WIN.wakeTime(state, now, tickSeconds, awakeSeconds)
            local slept = tickSeconds - awakeSeconds
            if state.slept and slept - state.slept >= 2 then
                state.wake = math.floor(now - (awakeSeconds - state.awake))
            end
            state.slept, state.awake = slept, awakeSeconds
            return state.wake
        end

        -- The first Resolve.exe of this Windows session, and a handle that
        -- tells when it has ended (nil when Windows gives none)
        local function findResolve()
            local session = ffi.new("unsigned long[1]")
            local mine = C.ProcessIdToSessionId(C.GetCurrentProcessId(), session) ~= 0 and tonumber(session[0]) or nil
            local snapshot = C.CreateToolhelp32Snapshot(2, 0)    -- TH32CS_SNAPPROCESS
            if snapshot == nil or tonumber(ffi.cast("intptr_t", snapshot)) == -1 then
                return nil, nil
            end
            local entry = ffi.new("TT_PROCESSENTRY32")
            entry.dwSize = ffi.sizeof(entry)
            local found = nil
            local more = C.Process32First(snapshot, entry)
            while more ~= 0 do
                if ffi.string(entry.szExeFile):lower() == "resolve.exe" then
                    local pid = tonumber(entry.th32ProcessID)
                    local sameSession = true
                    if mine and C.ProcessIdToSessionId(pid, session) ~= 0 then
                        sameSession = tonumber(session[0]) == mine
                    end
                    if sameSession and (not found or pid < found) then
                        found = pid
                    end
                end
                more = C.Process32Next(snapshot, entry)
            end
            C.CloseHandle(snapshot)
            if not found then
                return nil, nil
            end
            local handle = C.OpenProcess(0x00100000, 0, found)   -- SYNCHRONIZE: enough to see it end
            return found, handle ~= nil and handle or nil
        end

        local resolvePid, resolveHandle, lastFront = nil, nil, nil
        local clocks = {}
        local input = ffi.new("TT_LASTINPUTINFO")
        local pidBox = ffi.new("unsigned long[1]")
        local awakeBox = ffi.new("unsigned long long[1]")

        -- What sampleOS returns, for Windows
        function WIN.sample()
            local sample = { sampled = true }
            if resolveHandle and tonumber(C.WaitForSingleObject(resolveHandle, 0)) ~= 0x102 then  -- no longer running
                C.CloseHandle(resolveHandle)
                resolvePid, resolveHandle = nil, nil
            elseif resolvePid and not resolveHandle then
                resolvePid = nil    -- no handle to watch it by: look it up again every time
            end
            if not resolvePid then
                resolvePid, resolveHandle = findResolve()
            end
            sample.pid = resolvePid and tostring(resolvePid) or nil

            -- Every window of Resolve's counts: the Project Manager, a
            -- floating panel, a script's dialog. A locked computer shows the
            -- lock screen and then, for long stretches, no window at all:
            -- the last answer stands then, so that it stays "away".
            local window = C.GetForegroundWindow()
            if window ~= nil then
                pidBox[0] = 0
                C.GetWindowThreadProcessId(window, pidBox)
                lastFront = resolvePid ~= nil and tonumber(pidBox[0]) == resolvePid
            end
            sample.front = lastFront

            input.cbSize = ffi.sizeof(input)
            if C.GetLastInputInfo(input) ~= 0 then
                sample.idle = WIN.idleSeconds(tonumber(C.GetTickCount()), tonumber(input.dwTime))
            end
            if C.QueryUnbiasedInterruptTime(awakeBox) ~= 0 then
                sample.wake = WIN.wakeTime(clocks, os.time(),
                    tonumber(C.GetTickCount64()) / 1000, tonumber(awakeBox[0]) / 10000000)
            end
            return sample
        end
    end
end

-- Write via a temp file and replace, see writeFileAtomic above: on Windows
-- the replacement is one step
if WIN then
    writeFileAtomic = WIN.writeFileAtomic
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
    local widths = type(raw.columnWidths) == "table" and raw.columnWidths or {}
    local function columnWidth(value)
        local width = pixels(value)
        if width == 0 then
            return 0
        end
        return math.max(CONFIG.REPORT_COLUMN_MIN_WIDTH, math.min(CONFIG.REPORT_COLUMN_MAX_WIDTH, width))
    end
    return {
        outputDir = text(raw.outputDir),            -- empty: the default folder, see logDir
        idleMinutes = idle,
        trackFocus = raw.trackFocus ~= false,
        reportPeriod = text(raw.reportPeriod),      -- Hours page: the period and grouping last shown
        reportGroup = text(raw.reportGroup),
        reportDetail = text(raw.reportDetail),      -- ...and what the lines under a project show (empty: timelines)
        hideUnderMinutes = hide,                    -- Hours page: projects with less working time are left out
        exportDir = text(raw.exportDir),            -- the folder the last export went to
        exportPeriod = text(raw.exportPeriod),      -- Export page: the period last chosen there
        reportSort = {                              -- Hours page: the sort last used, one per grouping
            project = text(sorts.project), day = text(sorts.day), page = text(sorts.page),
        },
        windowWidth = pixels(raw.windowWidth),      -- the size the window was left at; 0: its normal size
        windowHeight = pixels(raw.windowHeight),
        columnWidths = {                            -- Hours page: the column widths the table was left with
            afterName = columnWidth(widths.afterName),  -- (see reportLayout); 0: the normal width
            started = columnWidth(widths.started),
            work = columnWidth(widths.work), active = columnWidth(widths.active),
            render = columnWidth(widths.render), idle = columnWidth(widths.idle),
        },
    }
end

-- The log folder used until another one is chosen on the Settings page
local function defaultLogDir(home)
    if WIN and not home then
        return WIN.documents() .. "\\" .. CONFIG.DEFAULT_LOG_FOLDER
    end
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
    local saved, err = utils.saveSettings(settings)
    if not saved then
        utils.printWarning("Could not save preferences: " .. tostring(err))
    end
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
    -- a sleeping computer briefly, and often, for background work (and so
    -- does Windows in Modern Standby); those wakes bring no keyboard or
    -- mouse input. A render counts as someone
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
    local ok, writeErr = out:write((needNewline and "\n" or "") .. (needHeader and (header .. "\n") or "") .. line .. "\n")
    local closed, closeErr = out:close()
    if not ok or not closed then
        return nil, "Could not write " .. path .. ": " .. tostring(writeErr or closeErr)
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
                entry.recovered = true  -- A failed flush can still have reached the volume.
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
-- a broken sampler. On Windows the same five come from WIN.sample.
local function sampleOS()
    if WIN then
        local ok, sample = pcall(WIN.sample)
        return ok and sample or { sampled = false }
    end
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
        local separator = dir:find("\\", 1, true) and "\\" or "/"
        outputPath = dir ~= "" and (dir:gsub("[/\\]$", "") .. separator .. file) or file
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
--   "<epoch> run <session>"     tracking a project
--   "<epoch> wait <session>"    alive, but no project is open
--   "<epoch> paused <session>"  alive, its open time written, waiting for
--                               the window to be done with the daily files
-- A second line, when there is one, is the logger's note for the Status
-- page (P.beatNote, set in runLogger): "pid=<its process ID>" on Windows,
-- and "journal=<error>" while it cannot save its journal. Everything that
-- reads a heartbeat for its time or its marker reads the first line only.
local function readHeartbeat(P)
    local text = readFile(P.heartbeat)
    if not text then
        return nil
    end
    local stamp, marker, extra = text:match("^(%d+) (%a+) ?([^\n]*)")
    if not stamp then
        return nil
    end
    local note = text:match("^[^\n]*\n([^\n]+)") or ""
    return { stamp = tonumber(stamp), marker = marker, extra = extra,
        pid = note:match("pid=(%d+)"), journalError = note:match("journal=(.+)$") }
end

local function writeHeartbeat(P, marker, extra)
    local f = io.open(P.heartbeat, "wb")
    if f then
        f:write(tostring(os.time()), " ", marker, " ", extra or "", "\n", P.beatNote and (P.beatNote .. "\n") or "")
        f:close()
    end
end

if WIN then
    -- What the window says about a logger that is alive (it holds the
    -- mutex) but does not answer. lead says what was not done because of it.
    -- Windows never ends a logger itself, so the way out is named.
    function WIN.stuckText(P, lead)
        local beat = readHeartbeat(P)
        local which = beat and beat.pid and (" (process " .. beat.pid .. ")") or ""
        return lead .. " The logger is not responding. If it stays that way, end fuscript.exe" .. which
            .. " in Task Manager."
    end
end

-- "run", "wait" or "paused" while a logger is alive, nil otherwise. Second
-- value: the session ID.
local function loggerState(P)
    local beat = readHeartbeat(P)
    if not beat then
        return nil, nil
    end
    local age = os.time() - beat.stamp
    if age >= 0 and age < CONFIG.HEARTBEAT_FRESH_S
        and (beat.marker == "run" or beat.marker == "wait" or beat.marker == "paused") then
        return beat.marker, beat.extra
    end
    return nil, nil
end

-- What the stop file asks for: "stop" (logging is switched off), "pause"
-- (the window wants the daily files to itself for a moment, to delete rows)
-- or nil when there is none. The file's one line is the time it was written,
-- then the word "pause" for a pause. Either one makes a running logger close
-- its span and write it; on a stop it then exits, on a pause it waits (see
-- sitOutPause). A pause older than PAUSE_EXPIRES_S was left behind by a
-- window that died before it could end it: it is cleared here, because
-- nothing else would ever switch logging back on.
local function stopRequest(P)
    local text = readFile(P.stop)
    if not text then
        return nil
    end
    local stamp, kind = text:match("^(%d+) ?(%a*)")
    if kind ~= "pause" then
        return "stop"
    end
    if os.time() - tonumber(stamp) > CONFIG.PAUSE_EXPIRES_S then
        os.remove(P.stop)
        return nil
    end
    return "pause"
end

-- The logger's side of a pause. Its open time is written by now. It says so
-- in the heartbeat, which is what the window waits for, and stays alive
-- until the stop file is gone (taken away by the window, or run out, see
-- stopRequest) or has become a stop. Nothing here touches the daily files or
-- Resolve. Returns what the stop file asks for after that: nil to go on
-- logging, "stop" to exit.
local function sitOutPause(P, session)
    local beatEvery = math.max(1, math.floor(1 / CONFIG.PAUSE_CHECK_S + 0.5))  -- about once a second
    local request, steps = "pause", 0
    while request == "pause" do
        if steps % beatEvery == 0 then
            writeHeartbeat(P, "paused", session)    -- kept fresh: a silent logger counts as stuck
        end
        steps = steps + 1
        utils.sleep(CONFIG.PAUSE_CHECK_S)
        request = stopRequest(P)
    end
    return request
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
    if WIN then
        -- Two cases where the Mac has three: Windows never force-quits a
        -- logger, and one start too many simply ends on the mutex. At
        -- launch this runs inside Resolve's own process, so it is kept to
        -- one call. Never os.execute here: it shows a console window.
        return table.concat({
            "-- Generated by " .. SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION .. " - do not edit.",
            "-- Starts the Time Tracker logger when Resolve launches or runs a script.",
            "-- Remove it with Disable Automatic Logging in the Time Tracker window, or delete this file.",
            "pcall(function()",
            '    if type(arg) == "table" and arg[2] == "child" then return end',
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
            "    -- Probably running: no waiting for the lock. Otherwise up to 10 s, for one that is shutting down.",
            "    local wait = (age and age >= 0 and age < " .. CONFIG.HEARTBEAT_FRESH_S .. ") and 0 or 10",
            "    local command = " .. string.format("%q", WIN.loggerCommand(P, WIN.fuscript() or "fuscript.exe")) .. " .. wait",
            '    local ffi = require("ffi")',
            '    pcall(ffi.cdef, "int CreateProcessA(const char*, char*, void*, void*, int, unsigned long, void*, const char*, void*, void*);")',
            '    pcall(ffi.cdef, "int CloseHandle(void*);")',
            '    local startup = ffi.new("char[104]")',
            '    local sizeField = ffi.cast("unsigned long*", startup)',
            "    sizeField[0] = 104",
            '    local started = ffi.new("void*[3]")',
            '    if ffi.C.CreateProcessA(nil, ffi.new("char[?]", #command + 1, command), nil, nil, 0, 0x08000000,',
            "            nil, " .. string.format("%q", os.getenv("SystemRoot") or "C:\\") .. ", startup, started) ~= 0 then",
            "        ffi.C.CloseHandle(started[1])",
            "        ffi.C.CloseHandle(started[0])",
            "    end",
            "end)",
            "",
        }, "\n")
    end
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
        if WIN then
            root = (os.getenv("APPDATA") or "") .. "\\Blackmagic Design\\DaVinci Resolve\\Support\\Fusion\\Scripts\\"
        else
            root = (os.getenv("HOME") or "") .. SCRIPTS_SUFFIX
        end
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

-- A value Resolve gave, or the one from before when it gave none. Resolve
-- names no page for as long as a render runs, and for the odd single sample
-- in between: that time belongs to the page it was last on.
local function namedOr(value, before)
    if type(value) == "string" and value ~= "" then
        return value
    end
    return before
end

local function runLogger(P)
    utils.createDirectory(P.dataDir)
    local log = openLog(P)
    -- Started by the hook or the window, as a process of its own: the Mac
    -- says so in the environment, Windows in the arguments
    local isChild = os.getenv("TIME_TRACKER_CHILD") == "1" or (type(arg) == "table" and arg[2] == "child")

    -- The second line of the heartbeat (see readHeartbeat): nil when there
    -- is nothing to say
    local function heartbeatNote(journalError)
        local parts = {}
        if WIN then
            parts[#parts + 1] = "pid=" .. WIN.pid()
        end
        if journalError then
            parts[#parts + 1] = "journal=" .. tostring(journalError):gsub("%c", " ")
        end
        return #parts > 0 and table.concat(parts, " ") or nil
    end
    P.beatNote = heartbeatNote(nil)

    local function finish(message)
        log.write(message)
        os.remove(P.heartbeat)
        if isChild then
            P.leaving = true    -- os.exit unwinds as an error inside fuscript: this tells the two apart
            os.exit(0)  -- skip fuscript's slow teardown; never reached inside Resolve's host
        end
    end

    capBootLog(P)

    -- A pause is short: wait it out, so that logging comes back by itself
    -- even when the window that asked for it is gone
    local request = stopRequest(P)
    while request == "pause" do
        utils.sleep(CONFIG.STOP_CHECK_S)
        request = stopRequest(P)
    end
    if request then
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

    -- The journal is what a crash is recovered from. When it cannot be
    -- saved, the rows stay in memory and the next poll tries again; the log
    -- says so once, and the heartbeat carries it to the Status page.
    local journalError = nil
    local function journalNow(t)
        while #pending > CONFIG.MAX_PENDING_ROWS do
            table.remove(pending, 1)
        end
        local saved, saveErr = saveJournal(P, {
            version = 1, session = session, resolvePid = resolvePid, lastT = t,
            span = engine.span, pending = pending,
            render = renderJournal(renders),
            status = { apiUp = apiUp and true or false, outputError = lastFlushError },
        })
        local failure = (not saved) and tostring(saveErr or "unknown error") or nil
        if failure and not journalError then
            log.write("Could not save the journal: " .. failure)
        elseif journalError and not failure then
            log.write("The journal is being saved again")
        end
        if failure ~= journalError then
            journalError = failure
            P.beatNote = heartbeatNote(journalError)
        end
    end

    -- Journal first, then append: a crash between the two leaves the row in
    -- the journal, and recovery skips it if it already reached the CSV.
    local function commit(t)
        if #pending > 0 then
            journalNow(t)
            local ok, err = flushPending(pending, logDir(settings))
            if not ok and err ~= lastFlushError then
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
        -- Paused by the window while it changes rows in the daily files:
        -- write the open time out, say so and wait, without exiting. The
        -- engine, the render jobs and the connection to Resolve are kept,
        -- and the next sample opens a new span.
        if stopRequest(P) == "pause" then
            local pausedAt = os.time()
            queueTime(engineClose(engine, pausedAt, "stopped"))
            commit(pausedAt)
            log.write("Paused on request")
            if sitOutPause(P, session) == "stop" then
                return closeAndLeave(os.time(), "stopped", "Stopped on request; session " .. session .. " closed")
            end
            writeHeartbeat(P, tracking and "run" or "wait", session)  -- the window waits for this
            log.write("Logging again")
        end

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

        -- Switched off from the dialog. (A pause that arrives here is taken
        -- at the top of the next round, which the sleep below goes to at once.)
        if stopRequest(P) == "stop" then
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
                carried.page, carried.project = namedOr(api.page, carried.page), api.project or ""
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
        -- Short steps, so a stop or a pause is answered at once
        for _ = 1, math.floor(CONFIG.POLL_S / CONFIG.STOP_CHECK_S + 0.5) do
            if utils.fileExists(P.stop) then
                break
            end
            utils.sleep(CONFIG.STOP_CHECK_S)
        end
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
-- details, where a grouping has them, are what that second level can show
-- instead (the Show menu), the first being the usual one. They sit in here
-- so that runDialog reaches them through the grouping it already has.
local REPORT_GROUPS = {
    { id = "project", label = "Project", rest = "More projects", details = {
        { id = "timeline", label = "Timelines" },
        { id = "page", label = "Pages" },
    } },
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

-- Rows without a page: Resolve named none while a render ran, and now and
-- then for a single sample, and a logger from before namedOr wrote that
-- down as it came. Such a row belongs to the page of the row before it.
-- Returns a function for the rows of daily time files, fed oldest first: it
-- gives the parsed fields of a row back, an empty page (field 8) filled in
-- with the last one named in the same session (field 9). A row with no page
-- named before it in its session stays as it is. The files are not changed.
local function pageCarrier()
    local last = {}     -- session -> the page last named in it
    return function(fields)
        local session = fields[9] or ""
        if fields[8] and fields[8] ~= "" then
            last[session] = fields[8]
        elseif last[session] and #fields >= 7 then
            fields[8] = last[session]
        end
        return fields
    end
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
        local carryPage = pageCarrier()
        eachLogRow(files, function(line)
            addToReport(report, carryPage(parseCsvLine(line)))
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

-- A page as Resolve writes it on its own buttons: "edit" as "Edit". The
-- logs keep what the API reports, which is all lower case.
local function pageLabel(page)
    if not page or page == "" then
        return EMPTY_NAMES.page
    end
    return page:sub(1, 1):upper() .. page:sub(2)
end

-- A part of a whole as text, for a line of the Hours table: "62%", "<1%".
-- Empty when there is no whole to be a part of.
local function shareText(part, whole)
    if (whole or 0) <= 0 then
        return ""
    end
    local percent = math.floor((part or 0) / whole * 100 + 0.5)
    if percent < 1 then
        return (part or 0) > 0 and "<1%" or "0%"
    end
    return percent .. "%"
end

-- A report regrouped for the Hours page. groupBy is a REPORT_GROUPS ID,
-- sortId a REPORT_SORTS ID (left out: the grouping's own, DEFAULT_SORT).
-- startDays, from projectStartDays, gives the projects their real start;
-- without it a row starts on its first day in the report. detail is one of
-- the grouping's details (left out: the usual one): "page" puts a project's
-- pages underneath it in place of its timelines, each with its share of the
-- project's working time in its label ("Edit  62%").
-- Returns { rows = { { key, label, seconds, first, last, started,
-- children = { { key, label, seconds, kind } } } }, total = seconds }. kind
-- says what a line underneath stands for: "timeline", "page" or "project".
-- The level underneath always comes most worked first.
local function reportView(report, groupBy, sortId, startDays, detail)
    local childKind = "project"
    if groupBy == "project" then
        childKind = detail == "page" and "page" or "timeline"
    end
    local function keysOf(cell)
        if groupBy == "day" then
            return cell.date, cell.project
        elseif groupBy == "page" then
            return cell.page, cell.project
        end
        return cell.project, childKind == "page" and cell.page or cell.timeline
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
        elseif groupBy == "page" then
            row.label = pageLabel(row.key)
        else
            row.label = row.key ~= "" and row.key or EMPTY_NAMES[groupBy]
        end
        local rowWork = workSeconds(row.seconds)
        for _, child in ipairs(row.children) do
            child.kind = childKind
            if childKind == "page" then
                local share = shareText(workSeconds(child.seconds), rowWork)
                child.label = pageLabel(child.key) .. (share ~= "" and ("  " .. share) or "")
            else
                child.label = child.key ~= "" and child.key or EMPTY_NAMES[childKind]
            end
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
    local count
    local ok, err = writeFileAtomic(outPath, function(out)
        -- A failed write has to stop the merge, and eachLogRow has no early
        -- exit: raise, and writeFileAtomic catches it, discards the temp
        -- file and leaves an earlier export in place. Level 0 keeps the
        -- source position out of the message.
        local function put(line)
            local wrote, writeErr = out:write(line, "\n")
            if not wrote then
                error(writeErr, 0)
            end
        end
        put(header)
        count = eachLogRow(files, function(line)
            put(line)
            if onRow then
                onRow(parseCsvLine(line))
            end
        end)
        return true
    end)
    if not ok then
        return nil, "Could not write " .. outPath .. ": " .. tostring(err)
    end
    return count, nil
end

-- Where deleted rows are kept, inside the log folder. Daily files are only
-- ever looked for in the log folder itself, so nothing reads it.
local function deletedDir(outputDir)
    return utils.joinPath(outputDir, CONFIG.DELETED_FOLDER)
end

-- True when a line of a daily file (kind "time" or "renders") is a row of
-- one of the targets:
-- { projects = { [project] = true }, timelines = { [project] = { [timeline] = true } } }.
-- Both kinds carry the project in field 6 and the timeline in field 7. A
-- time line is a row exactly when addToReport counts it, so what the Hours
-- page shows is what can be deleted; anything less (a line torn by a crash)
-- is never a target and stays where it is.
local function isDeleteTarget(targets, fields, kind)
    if kind == "time" then
        if not fields[1] or not tonumber(fields[4]) or not fields[5] or fields[5] == "" then
            return false
        end
    elseif #fields < 7 then
        return false
    end
    local project, timeline = fields[6] or "", fields[7] or ""
    if targets.projects[project] then
        return true
    end
    local timelines = targets.timelines[project]
    return timelines ~= nil and timelines[timeline] == true
end

-- Where the rows as they were before a merge are kept, inside the log folder
local function mergedDir(outputDir)
    return utils.joinPath(outputDir, CONFIG.MERGED_FOLDER)
end

-- Change the rows of some projects, or of single timelines inside a project
-- (targets, see isDeleteTarget), in the daily files of a range of days (nil,
-- nil: all of them): time rows and render rows alike. change says what
-- happens to a row:
--   { folder = <name> }                    it leaves the daily file
--   { folder = <name>, project = <new> }   it takes another project name
-- folder names a folder inside the log folder. Every row is appended to the
-- file of the same name in there first, as the text it was, and only then
-- does the daily file change, so a failure in between leaves a row in both
-- places and never in neither. Rows that are not targets keep their exact
-- text and their place. A daily file left without rows is removed: a file
-- with only its header would still count as a logged day.
-- Nothing else may write to the daily files meanwhile; the window pauses the
-- logger around this call.
-- Returns { rows, renderRows, seconds = { state = seconds }, files, dir },
-- and an error as second value when it had to stop early: the counts then
-- say how far it got.
local function rewriteLoggedTime(outputDir, fromDay, toDay, targets, change)
    local result = { rows = 0, renderRows = 0, seconds = {}, files = 0,
        dir = utils.joinPath(outputDir, change.folder) }
    for _, kind in ipairs({ "time", "renders" }) do
        local files, listErr = listLogFiles(outputDir, kind, fromDay, toDay)
        if not files then
            return result, listErr
        end
        for _, file in ipairs(files) do
            local header = kind == "time" and TIME_HEADER or RENDER_HEADER
            local lines, taken, takenSeconds = {}, {}, {}
            local isFirstLine = true
            for line in (readFile(file.path) or ""):gmatch("[^\r\n]+") do
                if isFirstLine and line:sub(1, 5) == "date," then
                    header = line   -- the file's own header goes back as it was
                else
                    local fields = parseCsvLine(line)
                    if isDeleteTarget(targets, fields, kind) then
                        taken[#taken + 1] = line
                        takenSeconds[#takenSeconds + 1] = { state = fields[5], seconds = tonumber(fields[4]) or 0 }
                        if change.project then
                            fields[6] = change.project
                            lines[#lines + 1] = csvLine(fields)
                        end
                    else
                        lines[#lines + 1] = line
                    end
                end
                isFirstLine = false
            end

            if #taken > 0 then
                utils.createDirectory(result.dir)
                local keptPath = utils.joinPath(result.dir, file.date .. "_" .. kind .. ".csv")
                local copied, copyErr = appendCsv(keptPath, header, table.concat(taken, "\n"))
                if not copied then
                    return result, copyErr
                end
                local rewritten, rewriteErr
                if #lines == 0 then
                    rewritten, rewriteErr = os.remove(file.path)
                else
                    rewritten, rewriteErr = writeFileAtomic(file.path,
                        header .. "\n" .. table.concat(lines, "\n") .. "\n")
                end
                if not rewritten then
                    -- Said once: some of these errors name the file themselves
                    local why = tostring(rewriteErr)
                    return result, why:find(file.path, 1, true) and why
                        or ("Could not rewrite " .. file.path .. ": " .. why)
                end

                result.files = result.files + 1
                if kind == "time" then
                    result.rows = result.rows + #taken
                    for _, row in ipairs(takenSeconds) do
                        result.seconds[row.state] = (result.seconds[row.state] or 0) + row.seconds
                    end
                else
                    result.renderRows = result.renderRows + #taken
                end
            end
        end
    end
    return result, nil
end

-- Take rows out of the daily files of a range of days. They are kept in the
-- Deleted folder.
local function deleteLoggedTime(outputDir, fromDay, toDay, targets)
    return rewriteLoggedTime(outputDir, fromDay, toDay, targets, { folder = CONFIG.DELETED_FOLDER })
end

-- Put every row of some projects under one project name, in all daily
-- files. Rows that already carry the name are left alone; the others are
-- kept, as they were, in the Merged folder.
local function mergeLoggedTime(outputDir, projects, name)
    local targets = { projects = {}, timelines = {} }
    for _, project in ipairs(projects) do
        if project ~= name then
            targets.projects[project] = true
        end
    end
    return rewriteLoggedTime(outputDir, nil, nil, targets, { folder = CONFIG.MERGED_FOLDER, project = name })
end

-- Of some project names, the one that was logged last: the project the
-- logger is in right now (journal, from a running logger) when it is one of
-- them, else the one with the last row in the daily files. One pass over the
-- whole log folder. Falls back to the first name given.
local function latestProject(outputDir, projects, journal)
    local wanted = {}
    for _, project in ipairs(projects) do
        wanted[project] = true
    end
    local open = openSpan(journal)
    if open and wanted[open.project] then
        return open.project
    end
    local latest = nil
    if utils.directoryExists(outputDir) then
        -- Files come oldest first and rows in the order they were written
        eachLogRow(listLogFiles(outputDir, "time", nil, nil) or {}, function(line)
            local fields = parseCsvLine(line)
            local project = fields[6] or ""
            if fields[1] and fields[1] ~= "" and wanted[project] then
                latest = project
            end
        end)
    end
    return latest or projects[1]
end

-- Every state of a seconds table added up: all the time that was logged
local function loggedSeconds(seconds)
    local total = 0
    for _, value in pairs(seconds) do
        total = total + value
    end
    return total
end

local function hoursText(seconds)
    return string.format("%.3f", (seconds or 0) / 3600)
end

-- A report as the summary CSV: one row per day, project, timeline and page.
-- The page is written as the Hours page shows it ("Edit"); none stays empty.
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
            cell.date, cell.project, cell.timeline, cell.page ~= "" and pageLabel(cell.page) or "",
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

    -- The rows file holds the rows as they were logged; the summary counts
    -- a row without a page on the page before it, as the Hours page does
    local carryPage = pageCarrier()
    local rows, writeErr = mergeLogFiles(timeFiles, TIME_HEADER, utils.joinPath(exportDir, names.timeRows),
        function(fields) addToReport(result.summary, carryPage(fields)) end)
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
    local beat = readHeartbeat(P)
    return {
        installed = owner == "this",
        otherCopy = owner == "other",                   -- another copy of the script owns the hook
        otherDir = otherDataDir and parentDir(otherDataDir) or nil,
        running = state == "run",
        waiting = state == "wait" or state == "paused",   -- paused: for a moment, by a window changing rows
        since = hh and (hh .. ":" .. mm) or nil,
        apiDown = alive and live.apiUp == false,
        outputError = alive and live.outputError or nil,
        journalError = alive and beat and beat.journalError or nil,
        -- Windows: its heartbeat has stopped, yet its process is alive
        stuck = WIN ~= nil and not alive and WIN.taken(P),
        loggerPid = beat and beat.pid or nil,
        totals = totalsText(report and report.total or {}),
    }
end

-- One line describing what the logger is doing right now
local function loggerLine(status)
    if status.stuck then
        return "Logger is not responding" .. (status.loggerPid and (" (process " .. status.loggerPid .. ")") or "")
    end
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

-- Sleep in short steps (step seconds, a tenth when left out) until check()
-- is true or time is up
local function waitFor(seconds, check, step)
    step = step or 0.1
    local waited = 0
    while waited < seconds do
        if check() then
            return true
        end
        utils.sleep(step)
        waited = waited + step
    end
    return check()
end

-- Write the stop file (see stopRequest): a stop, or with marker "pause" a
-- pause, which runs out by itself
local function writeStopFile(P, marker)
    local f = io.open(P.stop, "wb")
    if f then
        f:write(tostring(os.time()), marker and (" " .. marker) or "", "\n")
        f:close()
    end
end

-- Force-quit a logger that does not answer: it is stuck in a call. Its
-- journal is at most one poll old and is recovered by the caller or by the
-- next logger.
local function killLogger(P)
    os.execute(killCommand(P) .. " >/dev/null 2>&1")
    os.remove(P.heartbeat)
end

-- Ask a running logger to close its span and exit. The stop file is left
-- in place; callers remove it once they are done.
-- Windows returns whether the logger is gone, and "gone" is when its mutex
-- can be taken: a heartbeat cannot tell a stuck logger from one that has
-- ended. A logger that stays is left alone. When this returns true the
-- window owns the mutex, and the caller lets go of it (WIN.letGo).
local function stopLogger(P)
    writeStopFile(P)
    if WIN then
        -- As in pauseLogger: without a fresh heartbeat it gets SILENT_WAIT_S, not the whole wait
        local gone, silentSince = false, nil
        waitFor(CONFIG.POLL_S + 5, function()
            gone = WIN.claim(P)
            if gone then
                return true
            end
            if loggerState(P) ~= nil then
                silentSince = nil
                return false
            end
            silentSince = silentSince or clockNow()
            return clockNow() - silentSince >= CONFIG.SILENT_WAIT_S
        end)
        return gone
    end
    if not loggerState(P) then
        return
    end
    if not waitFor(CONFIG.POLL_S + 5, function() return not loggerState(P) end) then
        killLogger(P)
    end
end

-- Ask the logger to step aside while the daily files change: it writes its
-- open time and waits (see sitOutPause). The pause file is left in place;
-- resumeLogger or startLogger takes it away. Returns
--   "paused"  the logger has stepped aside and is still running
--   "gone"    no logger is running now: there was none, it was one from
--             before pauses were sat out (those exit instead), or it did
--             not answer and was killed
--   "stuck"   Windows only, where no logger is ever killed: one is alive
--             and did not step aside. The pause is taken back, and the
--             caller must leave the daily files and the journal alone.
-- On Windows "gone" also means that the window owns the mutex from here on
-- (see WIN.claim), until the caller lets go of it.
local function pauseLogger(P)
    writeStopFile(P, "pause")
    if WIN then
        -- A logger that was heard from lately gets the whole wait. One with
        -- no fresh heartbeat is stuck, only just starting or on its way
        -- out: it gets SILENT_WAIT_S to show which, and no longer.
        local reply, silentSince = nil, nil
        waitFor(CONFIG.POLL_S + 5, function()
            if WIN.claim(P) then
                reply = "gone"
            else
                local state = loggerState(P)
                if state == "paused" then
                    reply = "paused"
                elseif state ~= nil then
                    silentSince = nil
                else
                    silentSince = silentSince or clockNow()
                    if clockNow() - silentSince >= CONFIG.SILENT_WAIT_S then
                        reply = "stuck"
                    end
                end
            end
            return reply ~= nil
        end, CONFIG.PAUSE_CHECK_S)
        if reply == nil or reply == "stuck" then
            WIN.remove(P.stop)
            reply = "stuck"
        end
        return reply
    end
    local answer = nil
    local answered = waitFor(CONFIG.POLL_S + 5, function()
        local state = loggerState(P)
        if state == "paused" then
            answer = "paused"
        elseif not state then
            answer = "gone"
        end
        return answer ~= nil
    end, CONFIG.PAUSE_CHECK_S)
    if not answered then
        killLogger(P)
        answer = "gone"
    end
    return answer
end

-- End a pause that the logger sat out. True once it is logging again.
local function resumeLogger(P)
    if WIN then WIN.remove(P.stop) else os.remove(P.stop) end
    return waitFor(2, function()
        local state = loggerState(P)
        return state == "run" or state == "wait"
    end, CONFIG.PAUSE_CHECK_S)
end

-- Start a fresh logger now (enabling does not wait for the next launch)
local function startLogger(P)
    local stopped = stopLogger(P)  -- a logger left running from before runs old code
    if WIN then WIN.remove(P.stop) else os.remove(P.stop) end
    if WIN then
        if not stopped then
            -- Alive and silent: with the stop request gone it goes on
            -- logging when it comes back
            return nil, WIN.stuckText(P, "A logger from before is still running, so a new one was not started.")
        end
        WIN.letGo(P)    -- for the new logger to take
        local fuscriptPath = WIN.fuscript()
        if not fuscriptPath or not WIN.start(WIN.loggerCommand(P, fuscriptPath) .. "10") then
            return nil, "Could not start the logger process."
        end
    else
        local code = os.execute(spawnCommand(P, 10, false))
        if not execSucceeded(code) then
            return nil, "Could not start the logger process."
        end
    end
    local function running()
        local state = loggerState(P)
        return state == "run" or state == "wait"
    end
    if waitFor(15, running) then
        waitFor(3, function() return loggerState(P) == "run" end)  -- let it pick up the open project
        return true, nil
    end
    return nil, "The logger did not start. See " .. P.log .. " and " .. P.bootLog
end

local function installHook(P, hookPath)
    if WIN and not WIN.fuscript() then
        return nil, "Could not find fuscript.exe under Program Files\\Blackmagic Design\\DaVinci Resolve. "
            .. "Is DaVinci Resolve installed in its usual place?"
    end
    utils.createDirectory(P.dataDir)
    local _, err = writeFileIfChanged(hookPath, buildHookContent(P, hookPath))
    if err then
        return nil, err
    end
    return true, nil
end

-- Returns whether the hook is gone, and on Windows a second value when the
-- logger could not be stopped: what to tell the user.
local function uninstall(P, hookPath)
    os.remove(hookPath)  -- first, so a script run cannot restart the logger
    local stopped = stopLogger(P)
    if WIN and not stopped then
        -- Alive and silent. Its journal is its own, so nothing is replayed.
        -- The stop request stays: it exits by itself when it comes back.
        return not utils.fileExists(hookPath),
            WIN.stuckText(P, "Automatic logging is switched off, but the logger that was running has not stopped.")
    end
    recoverNow(P, openLog(P))  -- anything a killed logger left behind
    if WIN then WIN.remove(P.stop) else os.remove(P.stop) end
    if WIN then WIN.remove(P.heartbeat) else os.remove(P.heartbeat) end
    if WIN then
        WIN.letGo(P)
    end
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

-- What the window raises an alert about, nil when there is nothing:
--   "off"    nothing is logging and nothing will start: automatic logging
--            is not enabled here, and no other copy of the script has it on
--   "stuck"  Windows: logging is enabled here, but the logger has stopped
--            answering, so nothing is being recorded either
local function statusAlert(status)
    if not status.installed and not status.otherCopy then
        return "off"
    end
    return status.installed and status.stuck and "stuck" or nil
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
        local alert = statusAlert(status)
        if alert == "off" then
            -- The alert. A logger left running from before keeps its own line.
            line1, line1Color = "Automatic logging is off", WARNING_COLOR
            if not status.running and not status.waiting then
                line2, line2Color = "Time in Resolve is not being recorded.", COLORS.textDim
            end
            line3 = "Enable it once and it starts with Resolve every time."
        elseif alert == "stuck" then
            -- The same alert: logging is on, yet nothing is being recorded.
            -- Windows never ends a logger itself, so the way out is named.
            line1, line1Color = "The logger is not responding", WARNING_COLOR
            line2, line2Color = "Time in Resolve is not being recorded.", COLORS.textDim
            line3, line3Color = "If it stays that way, end fuscript.exe"
                .. (status.loggerPid and (" (process " .. status.loggerPid .. ")") or "")
                .. " in Task Manager.", WARNING_COLOR
        elseif status.journalError then
            line3, line3Color = "The logger cannot save its journal in the script's .data folder", WARNING_COLOR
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

-- One line in the logger's log, written by the window: what was asked to be
-- deleted, by which way in, and what came of it. Time leaving the logs is
-- worth a record, and the Console is gone once Resolve quits.
local function logFromWindow(P, message)
    local file = P.log and io.open(P.log, "ab")
    if file then
        file:write(os.date("%Y-%m-%d %H:%M:%S"), "  Window: ", message, "\n")
        file:close()
    end
end

-- The warning shown before time is deleted. list is what goes, in table
-- order: { { label, seconds, timeline = <set for a timeline> } }. isOpen
-- says the logger is working in one of the entries right now.
-- One entry is named, cut to fit a line of the dialog (which breaks any
-- word over 33 characters in two). Several are only counted: the rows are
-- selected in the table behind the dialog, and a list of long names makes
-- the dialog outgrow its height and lose its buttons.
-- Returns the text and the seconds it speaks of.
local function deleteWarningText(list, periodLabel, isOpen)
    local projects, timelines, seconds = 0, 0, {}
    for _, entry in ipairs(list) do
        if entry.timeline ~= nil then
            timelines = timelines + 1
        else
            projects = projects + 1
        end
        for state, value in pairs(entry.seconds) do
            seconds[state] = (seconds[state] or 0) + value
        end
    end

    local logged, work = loggedSeconds(seconds), workSeconds(seconds)
    local workText = formatDuration(work) .. " of it work"
    if work <= 0 then
        workText = "none of it work"
    elseif work >= logged then
        workText = "all of it work"
    end
    local hours = string.format("%s logged, %s.", formatDuration(logged), workText)

    local lines = {}
    if #list > 1 then
        local counts = {}
        if projects > 0 then
            counts[#counts + 1] = projects .. (projects == 1 and " project" or " projects")
        end
        if timelines > 0 then
            counts[#counts + 1] = timelines .. (timelines == 1 and " timeline" or " timelines")
        end
        lines[#lines + 1] = table.concat(counts, " and ") .. ", " .. periodLabel:lower()
        lines[#lines + 1] = hours
    else
        lines[#lines + 1] = shortenMiddle(list[1] and list[1].label or "", 32)
        lines[#lines + 1] = periodLabel .. ": " .. hours
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Kept in the Deleted folder."
    if isOpen then
        lines[#lines + 1] = (#list > 1 and "One of them is" or "It is")
            .. " open in Resolve and starts logging again from zero."
    end
    return table.concat(lines, "\n"), logged
end

-- What a delete takes, from the lines selected in the Hours table. placed
-- holds one { row, rowIndex, child, childIndex } per line: row is the
-- project's row of the view, child the timeline under it (nil when the
-- project itself is selected). Returns
-- { targets, list = { { label, seconds, project, timeline } }, folded, pages }:
-- targets is what deleteLoggedTime takes, list what the warning names, in
-- table order. A selected project covers its own timelines. folded counts
-- the rows that stand for several projects, which are left alone. pages
-- counts the lines underneath that are not timelines (the Show menu put a
-- project's pages there): none of them is ever a target, because a page
-- taken for a timeline of that name would delete the wrong time.
local function pickDeleteTargets(placed)
    local ordered = {}
    for index, place in ipairs(placed) do
        ordered[index] = place
    end
    table.sort(ordered, function(a, b)
        if a.rowIndex ~= b.rowIndex then
            return a.rowIndex < b.rowIndex
        end
        return (a.childIndex or 0) < (b.childIndex or 0)
    end)

    local picked = { targets = { projects = {}, timelines = {} }, list = {}, folded = 0, pages = 0 }
    local projects, timelines = picked.targets.projects, picked.targets.timelines
    for _, place in ipairs(ordered) do
        if place.row.key == nil then
            picked.folded = picked.folded + 1
        elseif not place.child then
            projects[place.row.key] = true
        end
    end
    local listed = {}   -- a project once, however often it was selected
    for _, place in ipairs(ordered) do
        local project, child = place.row.key, place.child
        if project == nil then
            -- a folded row: nothing to take
        elseif child and child.kind ~= "timeline" then
            -- only a line that says it is a timeline is taken for one
            picked.pages = picked.pages + 1
        elseif not child then
            if not listed[project] then
                listed[project] = true
                picked.list[#picked.list + 1] = { label = place.row.label, seconds = place.row.seconds,
                    project = project }
            end
        elseif not projects[project] then
            timelines[project] = timelines[project] or {}
            if not timelines[project][child.key] then
                timelines[project][child.key] = true
                picked.list[#picked.list + 1] = { label = place.row.label .. " / " .. child.label,
                    seconds = child.seconds, project = project, timeline = child.key }
            end
        end
    end
    return picked
end

-- Names for a line in the log: the first few, then how many more
local function listedNames(labels)
    local names = {}
    for index, label in ipairs(labels) do
        if index > CONFIG.DIALOG_MAX_NAMES then
            names[#names + 1] = "and " .. (#labels - CONFIG.DIALOG_MAX_NAMES) .. " more"
            break
        end
        names[#names + 1] = label
    end
    return table.concat(names, ", ")
end

-- Run a change to the daily files with the logger out of the way. The
-- logger appends to those files, so it steps aside meanwhile: it closes its
-- span, writes it and waits, and goes on logging afterwards whatever
-- happened in between (see pauseLogger). A logger that is gone by then is
-- started again instead. logging says whether there is a logger to step
-- aside. Returns the change's result and error, then why the logger did not
-- come back (nil when it did, or when there was none), then how long it all
-- took: { held = "paused" or "gone" (nil without a logger), pause, change,
-- back }, the last three in seconds.
--
-- Windows is stricter about who may touch the files. The daily files and the
-- journal change only with the logger's "paused" in hand, or with its mutex
-- in the window's: then no logger is alive, and the mutex is kept until the
-- change has finished, so the startup hook cannot start one halfway. That
-- holds without a hook too (logging false), for a logger that outlived a
-- Disable. A logger that is alive and does not step aside is never ended:
-- nothing is changed, and timing.refused carries what to tell the user.
local function withLoggerPaused(P, logging, change, ...)
    local timing = { pause = 0, change = 0, back = 0 }
    local mark = clockNow()
    local ownMutex = false
    if WIN then
        local held
        if logging then
            held = pauseLogger(P)
        else
            held = WIN.claim(P) and "gone" or "stuck"
        end
        if held == "stuck" then
            timing.pause = clockNow() - mark
            timing.refused = WIN.stuckText(P, "Nothing was changed.")
            return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil, nil, timing
        end
        ownMutex = held == "gone"
        if ownMutex and utils.fileExists(P.journal) then
            recoverNow(P, openLog(P))
        end
        timing.held = logging and held or nil
    elseif logging then
        timing.held = pauseLogger(P)
        -- Rows left by a logger that had to be killed. Never while the
        -- logger sits the pause out: its journal is its own, and reading it
        -- back would write its running render jobs out as interrupted.
        if timing.held == "gone" and utils.fileExists(P.journal) then
            recoverNow(P, openLog(P))
        end
    end
    timing.pause, mark = clockNow() - mark, clockNow()

    local ran, result, changeErr = pcall(change, ...)
    timing.change, mark = clockNow() - mark, clockNow()

    if ownMutex then
        WIN.letGo(P)    -- the change is done: only now can a logger start
    end
    local started, startErr = true, nil
    if logging and not (timing.held == "paused" and resumeLogger(P)) then
        started, startErr = startLogger(P)
    end
    timing.back = clockNow() - mark

    if not ran then
        result, changeErr = { rows = 0, renderRows = 0, seconds = {}, files = 0 }, tostring(result)
    end
    return result, changeErr, (not started) and (startErr or "The logger did not start again.") or nil, timing
end

-- A line for the log: how long a change to the daily files took (timing
-- from withLoggerPaused), and where the time went
local function timingLine(timing)
    local total = timing.pause + timing.change + timing.back
    if timing.held == "paused" then
        return string.format("took %.2f s: logger paused in place %.2f s, files %.2f s, logger back %.2f s",
            total, timing.pause, timing.change, timing.back)
    elseif timing.held == "gone" then
        return string.format("took %.2f s: logger out of the way %.2f s, files %.2f s, a new logger started %.2f s",
            total, timing.pause, timing.change, timing.back)
    end
    return string.format("took %.2f s: no logger to pause, files %.2f s", total, timing.change)
end

-- Delete the time of the placed lines (see pickDeleteTargets) from the daily
-- files of a range of days, after ask(warning text) returned true. The span
-- the logger had open is deleted with the rest when it belongs to a deleted
-- row (see withLoggerPaused).
-- Returns what the window has to do: { changed = the logs were touched,
-- note = a line for under the table, refused = a warning to show,
-- problems = { errors to show } }, each only when it applies.
local function deletePlaced(P, hookPath, outputDir, fromDay, toDay, periodLabel, placed, ask)
    local picked = pickDeleteTargets(placed)
    if picked.pages > 0 then
        -- A page of a project is among the selected lines, and a delete
        -- takes whole projects and timelines only. Nothing of the selection
        -- is deleted, the projects selected with it included.
        logFromWindow(P, "delete refused, " .. picked.pages .. " of the selected line(s) are pages of a project")
        return { note = "Set Show to Timelines to delete a single timeline." }
    end
    if #picked.list == 0 then
        return { note = picked.folded > 0
            and "That row stands for several projects and cannot be deleted as one." or nil }
    end
    local labels = {}
    for index, entry in ipairs(picked.list) do
        labels[index] = entry.label
    end
    local names = listedNames(labels)

    -- Another copy's logger writes to the logs and cannot be paused from here
    local owner = hookOwner(P, hookPath)
    if owner == "other" then
        local refused = "Automatic logging runs from another copy of Time Tracker. "
            .. "Delete the time from that copy's window."
        utils.printWarning(refused)
        logFromWindow(P, "delete refused, logging runs from another copy: " .. names)
        return { refused = refused }
    end

    local alive = loggerState(P) ~= nil
    local open = alive and openSpan(utils.readJSONFile(P.journal)) or nil
    local isOpen = false
    for _, entry in ipairs(picked.list) do
        if open and entry.project == open.project
            and (entry.timeline == nil or entry.timeline == open.timeline) then
            isOpen = true
            break
        end
    end
    local warning = deleteWarningText(picked.list, periodLabel, isOpen)
    if not ask(warning) then
        print("Delete cancelled")
        logFromWindow(P, "delete cancelled: " .. names)
        return {}
    end

    local result, deleteErr, startErr, timing = withLoggerPaused(P, owner == "this" or alive, deleteLoggedTime,
        outputDir, fromDay, toDay, picked.targets)
    if timing.refused then
        utils.printWarning(timing.refused)
        logFromWindow(P, "delete refused, the logger did not step aside: " .. names)
        return { refused = timing.refused }
    end

    local outcome = { changed = true, problems = {} }
    local rows = result.rows + result.renderRows
    local deleted = formatDuration(loggedSeconds(result.seconds))
    if rows > 0 then
        utils.printSuccess(string.format("Deleted %s from %s: %d time row(s) and %d render row(s) in %d file(s)",
            deleted, periodLabel:lower(), result.rows, result.renderRows, result.files))
        print("The rows are kept in: " .. tostring(result.dir))
        outcome.note = "Deleted " .. deleted .. ". The rows are in the Deleted folder."
    else
        outcome.note = "Nothing was deleted: that time was not in the log files."
    end
    if deleteErr then
        outcome.note = nil
        outcome.problems[#outcome.problems + 1] = "The delete stopped early: "
            .. (tostring(deleteErr):gsub("[%.%s]*$", "")) .. "."
            .. (rows > 0 and (" " .. deleted .. " was deleted before that.") or "")
    end
    if startErr then
        outcome.problems[#outcome.problems + 1] = startErr
    end
    logFromWindow(P, string.format("deleted %s from %s, %d time row(s) and %d render row(s) in %d file(s): %s",
        rows > 0 and deleted or "nothing", periodLabel:lower(), result.rows, result.renderRows, result.files, names))
    logFromWindow(P, timingLine(timing))
    for _, problem in ipairs(outcome.problems) do
        utils.printError(problem)
        logFromWindow(P, "delete problem: " .. problem)
    end
    return outcome
end

-- The text of the merge dialog, above its name field. labels are the
-- projects that become one, in table order. They are counted, not named,
-- for the reason deleteWarningText gives.
local function mergeWarningText(labels)
    return #labels .. " projects become one, in every period.\n\n"
        .. "The rows as they were are kept in the Merged folder."
end

-- Put the projects among the placed lines (see pickDeleteTargets; timelines
-- and rows that stand for several projects do not count) under one name, in
-- every daily file whatever period is on screen. ask(text, name) shows the
-- dialog, its field holding the name that was logged last, and returns the
-- name to use or nil to leave things as they are.
-- Returns what the window has to do, as deletePlaced does.
local function mergePlaced(P, hookPath, outputDir, placed, ask)
    local ordered = {}
    for index, place in ipairs(placed) do
        ordered[index] = place
    end
    table.sort(ordered, function(a, b) return a.rowIndex < b.rowIndex end)
    local projects, labels, selected = {}, {}, {}
    for _, place in ipairs(ordered) do
        local project = place.row.key
        if project ~= nil and not place.child and not selected[project] then
            selected[project] = true
            projects[#projects + 1] = project
            labels[#labels + 1] = place.row.label
        end
    end
    if #projects < 2 then
        return { note = "Select two or more projects to merge." }
    end
    local names = listedNames(labels)

    -- Another copy's logger writes to the logs and cannot be paused from here
    local owner = hookOwner(P, hookPath)
    if owner == "other" then
        local refused = "Automatic logging runs from another copy of Time Tracker. "
            .. "Merge the projects from that copy's window."
        utils.printWarning(refused)
        logFromWindow(P, "merge refused, logging runs from another copy: " .. names)
        return { refused = refused }
    end

    local alive = loggerState(P) ~= nil
    local journal = alive and utils.readJSONFile(P.journal) or nil
    local answer = ask(mergeWarningText(labels), latestProject(outputDir, projects, journal))
    if answer == nil then
        print("Merge cancelled")
        logFromWindow(P, "merge cancelled: " .. names)
        return {}
    end
    local typed = tostring(answer):gsub("%c", " ")  -- a name is one line of plain text
    local name = typed:match("^%s*(.-)%s*$")
    if name == "" then
        logFromWindow(P, "merge without a name, nothing done: " .. names)
        return { note = "Type the name to merge under. Nothing was merged." }
    end

    local result, mergeErr, startErr, timing = withLoggerPaused(P, owner == "this" or alive, mergeLoggedTime,
        outputDir, projects, name)
    if timing.refused then
        utils.printWarning(timing.refused)
        logFromWindow(P, "merge refused, the logger did not step aside: " .. names)
        return { refused = timing.refused }
    end

    local outcome = { changed = true, problems = {} }
    local rows = result.rows + result.renderRows
    if rows > 0 then
        utils.printSuccess(string.format("Merged %d projects into %s: %d time row(s) and %d render row(s) in %d file(s)",
            #projects, name, result.rows, result.renderRows, result.files))
        print("The rows as they were are kept in: " .. tostring(result.dir))
        outcome.note = string.format("Merged %d projects into %s. The rows as they were are in the Merged folder.",
            #projects, shortenMiddle(name, 40))
        -- A project that was renamed away and is open in Resolve goes on
        -- being logged under the name it has there
        local open = openSpan(journal)
        if open and open.project ~= name and selected[open.project] then
            outcome.note = outcome.note .. " " .. shortenMiddle(open.project, 40)
                .. " is open in Resolve, so new time is still logged under that name."
        end
    else
        outcome.note = "Nothing was merged: that time was not in the log files."
    end
    if mergeErr then
        outcome.note = nil
        outcome.problems[#outcome.problems + 1] = "The merge stopped early: "
            .. (tostring(mergeErr):gsub("[%.%s]*$", "")) .. "."
            .. (rows > 0 and (" " .. rows .. " row(s) were renamed before that.") or "")
    end
    if startErr then
        outcome.problems[#outcome.problems + 1] = startErr
    end
    logFromWindow(P, string.format("merged into %s, %d time row(s) and %d render row(s) in %d file(s): %s",
        name, result.rows, result.renderRows, result.files, names))
    logFromWindow(P, timingLine(timing))
    for _, problem in ipairs(outcome.problems) do
        utils.printError(problem)
        logFromWindow(P, "merge problem: " .. problem)
    end
    return outcome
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

-- A menu with its label in front. groupId names the pair, for a menu that
-- is hidden at times together with its label.
local function menuWithLabel(ui, text, id, width, groupId)
    return ui:HGroup{
        ID = groupId,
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
            -- What the lines under a row show. Only a grouping with details
            -- has the choice (see REPORT_GROUPS), and the menu shows only
            -- then: it is the last one so that the others stay where they
            -- are when it comes and goes.
            menuWithLabel(ui, "Show", "DetailCombo", 100, "DetailGroup"),
            ui:HGap(0, 1),
        },

        ui:VGap(12),

        ui:Tree{
            ID = "ReportTree",
            Weight = 1,              -- the page's stretch element: the table grows with the window
            SortingEnabled = false,  -- rows are sorted before they are added: Tree sorting compares text
            Font = ui:Font{ PixelSize = 12 },
            MinimumSize = {300, CONFIG.REPORT_TREE_MIN_HEIGHT},
            -- Rows and headings of a set height, so that the script can
            -- work out how many rows the table has room for (see
            -- reportLayout). The heights are for the text alone: the
            -- padding and the border that STYLES.TREE gives a row (3 px
            -- above and below) and a heading (4 px above and below, 1 px
            -- line) come on top.
            StyleSheet = STYLES.TREE .. string.format(
                " QTreeWidget::item { height: %dpx; } QHeaderView::section { min-height: %dpx; }",
                CONFIG.REPORT_ROW_HEIGHT - 6, CONFIG.REPORT_HEADER_HEIGHT - 9),
            Events = {
                ItemExpanded = true,
                ItemCollapsed = true,           -- the empty rows under the list make room, and take it back
                ItemClicked = true,             -- an empty row under the list lets go of the selection
                ItemSelectionChanged = true,    -- Merge shows while projects are selected
            },
        },

        ui:VGap(10),

        -- The two lines of the total and the button are the same height, so
        -- the button costs the page none, shown or hidden
        ui:HGroup{
            Weight = 0,
            Spacing = 12,
            ui:VGroup{
                Weight = 1,
                Spacing = 0,
                lineLabel(ui, "TotalLabel", 13, TOTAL_STYLE),
                lineLabel(ui, "TotalNote", 11, HINT_STYLE),
            },
            ui:Button{
                ID = "MergeButton",
                Text = "Merge...",
                Weight = 0,
                Hidden = true,  -- until two or more projects are selected
                MinimumSize = {CONFIG.MERGE_BUTTON_WIDTH, 40},
                MaximumSize = {CONFIG.MERGE_BUTTON_WIDTH, 40},
                Font = ui:Font{ PixelSize = 12 },
                StyleSheet = STYLES.BUTTON_SECONDARY,
            },
        },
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

-- Shown above every page but Status while there is an alert (see
-- statusAlert), which sets the text and the button to match. The gap
-- underneath belongs to it, so both go when it is hidden.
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
                ID = "BannerText",
                Text = "Automatic logging is off. Nothing is being recorded.",
                Font = ui:Font{ PixelSize = 12 },
                MinimumSize = {100, 34},
                MaximumSize = {UNBOUNDED, 34},
                StyleSheet = BANNER_STYLE,
                Weight = 1,
            },
            ui:Button{
                ID = "BannerButton",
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

-- The pages in sidebar order: PAGE_HOURS, PAGE_EXPORT, PAGE_STATUS, then
-- Settings
local function dialogPages(ui, prefs)
    return {
        { id = "PageHours", nav = "Hours", content = hoursPage(ui),
            stretch = { id = "ReportTree", height = CONFIG.REPORT_TREE_HEIGHT } },
        { id = "PageExport", nav = "Export", content = exportPage(ui) },
        { id = "PageStatus", nav = "Status", content = statusPage(ui) },
        { id = "PageSettings", nav = "Settings", content = settingsPage(ui, prefs) },
    }
end

-- What the script keeps in hand of the Hours table's layout: the widths of
-- its columns, and the empty rows under its list.
--
-- Column widths. The script sets them and the user drags them, and nothing
-- tells the script about a drag. So the widths are read back from the table
-- before they are next needed, and whatever the table has by then is kept.
-- They are held by what a column shows and not by where it sits, because
-- the Started column comes and goes:
--   started, work, active, render, idle   one width each. Away is the last
--                                         column and takes what is left.
--   afterName   what lies to the right of the name column, Started not
--               counted. The name column is given the rest of the table's
--               width, so a wider window gives its room to the names.
-- saved holds the widths the table was left with last time
-- (prefs.columnWidths; 0 or missing: the normal width).
--
-- Empty rows. A click on the table's own blank space never reaches a
-- script, and with alternating row colors that space is striped like rows.
-- So the list ends in real empty rows, to click on to let go of a
-- selection: as many as the table has room for under the list, and one when
-- the list fills it. lines(count) says how many lines the list shows, and
-- is called again when that changes (a row opened or closed); a resize
-- refits them too. A row that is one too many is hidden, not removed, and
-- shown again when there is room for it. cleared() is for after the table
-- was emptied.
--
-- P is for the log.
-- Returns { capture(), apply(startedShown), resized(), saved(), cleared(),
-- lines(count) }.
local function reportLayout(tree, saved, P)
    local normal = {
        started = CONFIG.REPORT_STARTED_WIDTH,
        work = CONFIG.REPORT_VALUE_WIDTH, active = CONFIG.REPORT_VALUE_WIDTH,
        render = CONFIG.REPORT_VALUE_WIDTH, idle = CONFIG.REPORT_VALUE_WIDTH,
        afterName = CONFIG.REPORT_EDGE_WIDTH + 5 * CONFIG.REPORT_VALUE_WIDTH,
    }
    local widths = {}
    for role, width in pairs(normal) do
        local kept = type(saved) == "table" and tonumber(saved[role]) or 0
        widths[role] = kept > 0 and kept or width
    end

    local layout = nil      -- what the columns show now, left to right: "name" first
    local set = {}          -- the width each column was last given or found with, by its number in the table (from 0)
    local tableWidth = nil  -- the table's size when the name column was last set
    local tableHeight = nil
    local unreadable = false

    local blanks = {}       -- the empty rows under the list, top to bottom: { item, hidden }
    local listLines = 0     -- the lines the list shows now
    local cannotHide = false

    local function startedWidth()
        return layout[2] == "started" and widths.started or 0
    end

    -- The table's width and height now; the size it opens with while it
    -- is not laid out yet
    local function readTableSize()
        local ok, size = pcall(function() return tree:Size() end)
        local width = ok and type(size) == "table" and tonumber(size[1]) or nil
        local height = ok and type(size) == "table" and tonumber(size[2]) or nil
        if not width or width < 300 then
            width = utils.getSidebarContentWidth(CONFIG.DIALOG_WIDTH)
        end
        if not height or height < CONFIG.REPORT_TREE_MIN_HEIGHT then
            height = CONFIG.REPORT_TREE_HEIGHT
        end
        return width, height
    end

    -- Make the empty rows fit: what the table has room for under the list,
    -- and never fewer than one
    local function fitBlanks()
        local room = math.floor((tableHeight - CONFIG.REPORT_FRAME_HEIGHT - CONFIG.REPORT_HEADER_HEIGHT)
            / CONFIG.REPORT_ROW_HEIGHT)
        local wanted = math.max(1, room - listLines)
        for index = #blanks + 1, wanted do
            local item = tree:NewItem()
            tree:AddTopLevelItem(item)
            blanks[index] = { item = item, hidden = false }
        end
        for index, blank in ipairs(blanks) do
            local hide = index > wanted
            if hide ~= blank.hidden and not cannotHide then
                local ok, err = pcall(function() blank.item.Hidden = hide end)
                if ok then
                    blank.hidden = hide
                else
                    cannotHide = true
                    logFromWindow(P, "the table does not hide a row (" .. tostring(err)
                        .. "); empty rows may run on below the table's edge")
                end
            end
        end
    end

    local function cleared()
        blanks = {}
    end

    local function lines(count)
        listLines = count
        if tableHeight then
            fitBlanks()
        end
    end

    -- The width a column has in the table now; nil when the table does not say
    local function readWidth(column)
        local ok, value = pcall(function() return tree.ColumnWidth[column] end)
        local width = ok and tonumber(value) or nil
        if not width or width < 1 then
            if not unreadable then
                unreadable = true
                logFromWindow(P, string.format("the table does not give its column widths (column %d: %s); "
                    .. "widths dragged by hand are not kept", column, tostring(value)))
            end
            return nil
        end
        return math.floor(width + 0.5)
    end

    local function nameWidth()
        return math.max(CONFIG.REPORT_NAME_MIN_WIDTH,
            math.floor(tableWidth - widths.afterName - startedWidth()))
    end

    -- Take the widths as the table has them now: whatever was dragged since
    -- they were last set stays that way
    local function capture()
        if not layout then
            return
        end
        for column = 1, #layout - 1 do
            local width = readWidth(column)
            if width then
                widths[layout[column + 1]], set[column] = width, width
            end
        end
        -- The name column last: what lies right of it is counted with the
        -- width Started has now
        local name = readWidth(0)
        if name then
            widths.afterName, set[0] = tableWidth - name - startedWidth(), name
        end
    end

    -- Give the columns their widths. Call once the header labels are set.
    local function apply(startedShown)
        layout = startedShown and { "name", "started", "work", "active", "render", "idle" }
            or { "name", "work", "active", "render", "idle" }
        tableWidth, tableHeight = readTableSize()
        set = { [0] = nameWidth() }
        for column = 1, #layout - 1 do
            set[column] = widths[layout[column + 1]]
        end
        for column = 0, #layout - 1 do
            tree.ColumnWidth[column] = set[column]
        end
    end

    -- The window was resized: the change in width goes to the name column,
    -- and the empty rows follow the change in height
    local function resized()
        if not layout then
            return
        end
        local name = readWidth(0)
        if name then
            -- a name column dragged since then stays as it was dragged
            widths.afterName, set[0] = tableWidth - name - startedWidth(), name
        end
        tableWidth, tableHeight = readTableSize()
        local width = nameWidth()
        if width ~= set[0] then
            set[0] = width
            tree.ColumnWidth[0] = width
        end
        if #blanks > 0 then
            fitBlanks()
        end
    end

    -- The widths for the preferences. A column at its normal width is saved
    -- as 0, so that a later version can change what normal is.
    local function savedWidths()
        local out = {}
        for role, width in pairs(widths) do
            width = math.floor(width + 0.5)
            out[role] = width ~= normal[role]
                and math.max(CONFIG.REPORT_COLUMN_MIN_WIDTH, math.min(CONFIG.REPORT_COLUMN_MAX_WIDTH, width)) or 0
        end
        return out
    end

    return { capture = capture, apply = apply, resized = resized, saved = savedWidths,
        cleared = cleared, lines = lines }
end

-- Deleting and merging on the Hours page: everything that acts on the rows
-- selected in the table. d holds the window's pieces:
--   dialog, ui, dispatcher, P, hookPath
--   tree            the table
--   note            the hint line under it
--   mergeButton     hidden until two or more projects are selected
--   shown           what the table shows now (group, detail, fromDay, toDay)
--   rows()          the rows the table was filled with, then its lines
--                   (see shownRows and shownLines in runDialog)
--   logFolder(), periodLabel()
--   onHoursPage()   whether the Hours page is the one in front
--   reload()        read the logs again after they changed
-- Returns { listChanged = call it once the table was filled again }.
local function wireRowActions(d)
    local dialog, tree = d.dialog, d.tree

    local BLANK = {}    -- stands for one of the empty rows under the list

    -- The row a top-level line of the table stands for and its position;
    -- BLANK for an empty row under the list; nil for a line underneath a
    -- row. Raises when the line cannot be placed.
    local function rowOfItem(item)
        local index = tonumber(tree:IndexOfTopLevelItem(item))
        if not index then
            error("the table gave no position for a line", 0)
        end
        if index < 0 then
            return nil, nil
        end
        local rows = d.rows()
        if index >= #rows then
            return BLANK, nil
        end
        local row = rows[index + 1]  -- the table counts from 0
        if tostring(item.Text[0]) ~= row.label then
            error("a line is not the row the table says it is", 0)
        end
        return row, index + 1
    end

    -- One selected line as { row, rowIndex, child, childIndex }; child is
    -- nil for a project; BLANK for an empty row. A timeline is told from a
    -- project by where it sits and never by its name: a timeline is often
    -- named like its project.
    local function placeItem(item)
        local row, rowIndex = rowOfItem(item)
        if row == BLANK then
            return BLANK
        elseif row then
            return { row = row, rowIndex = rowIndex }
        end
        local parent = item:Parent()
        if not parent then
            error("a line has no row above it", 0)
        end
        row, rowIndex = rowOfItem(parent)
        if not row or row == BLANK then
            error("a line sits deeper than a timeline", 0)
        end
        local label, child, childIndex = tostring(item.Text[0]), nil, nil
        for index, candidate in ipairs(row.children) do
            if candidate.label == label then
                if child then
                    error("two timelines of one project share a name", 0)
                end
                child, childIndex = candidate, index
            end
        end
        if not child then
            error("a timeline is not under its project", 0)
        end
        return { row = row, rowIndex = rowIndex, child = child, childIndex = childIndex }
    end

    -- The same without asking the table where a line sits: by its name,
    -- and where several lines carry that name, by which of them the selected
    -- line is. Raises when that leaves no line, or more than one.
    local function placeItemByName(item)
        local text, matches = item.Text[0], {}
        if text == nil or tostring(text) == "" then
            return BLANK    -- only the empty rows have no name
        end
        local label = tostring(text)
        local rows, lines = d.rows()
        for rowIndex, row in ipairs(rows) do
            local held = lines[rowIndex] or { children = {} }
            if row.label == label then
                matches[#matches + 1] = { line = held.item, place = { row = row, rowIndex = rowIndex } }
            end
            for childIndex, child in ipairs(row.children) do
                if child.label == label and held.children[childIndex] then
                    matches[#matches + 1] = { line = held.children[childIndex],
                        place = { row = row, rowIndex = rowIndex, child = child, childIndex = childIndex } }
                end
            end
        end
        if #matches == 1 then
            return matches[1].place
        end
        local place = nil
        for _, match in ipairs(matches) do
            if match.line == item then
                if place then
                    error("lines of the same name cannot be told apart", 0)
                end
                place = match.place
            end
        end
        if not place then
            error(#matches == 0 and "a selected line is not in the table"
                or "lines of the same name cannot be told apart", 0)
        end
        return place
    end

    -- The lines selected in the table. The call's result can hold more than
    -- the lines, so only those are returned. nil when it could not be read.
    local function selectedItems()
        local ok, selected = pcall(function() return tree:SelectedItems() end)
        if not ok or type(selected) ~= "table" then
            return nil
        end
        local items = {}
        for _, item in pairs(selected) do   -- pairs: how the table is indexed is not known
            if type(item) == "table" or type(item) == "userdata" then
                items[#items + 1] = item
            end
        end
        return items
    end

    -- Where each selected line sits, the empty rows left out: asked of the
    -- table first, worked out from the names when the table cannot say.
    -- One line that cannot be placed for certain stops everything, because
    -- a guess here would change the wrong time. Returns the places, or nil
    -- and why.
    local function placeSelected(items)
        if not items then
            return nil, "the table did not say what is selected"
        end
        local placed, byPosition, byName = {}, 0, 0
        for _, item in ipairs(items) do
            local ok, place = pcall(placeItem, item)
            if ok then
                byPosition = byPosition + 1
            else
                local named, namedPlace = pcall(placeItemByName, item)
                if not named then
                    return nil, tostring(place) .. "; " .. tostring(namedPlace)
                end
                place, byName = namedPlace, byName + 1
            end
            if place ~= BLANK then
                placed[#placed + 1] = place
            end
        end
        logFromWindow(d.P, string.format("lines placed: %d by position, %d by name", byPosition, byName))
        return placed, nil
    end

    local function clearSelection()
        for _, item in ipairs(selectedItems() or {}) do
            pcall(function() item.Selected = false end)
        end
    end

    local mergeShown = false
    local function showMerge(wanted)
        if wanted ~= mergeShown then
            mergeShown = wanted
            d.mergeButton.Hidden = not wanted
            dialog:RecalcLayout()
        end
    end

    -- While something is selected that can be deleted, the line under the
    -- total names the key for it. Command-Delete, because Resolve has a
    -- command of its own on the plain Delete key: once the user has clicked
    -- in the timeline, Resolve keeps that key and acts on it there,
    -- whichever window is in front, and only the Command combination still
    -- arrives here. Afterwards the line gets back what it said before,
    -- unless something else was written to it meanwhile. On Windows the
    -- combination is Ctrl-Delete.
    local DELETE_HINT = (utils.IS_MACOS and "Command" or "Ctrl") .. "-Delete deletes the selected time."
    local hintOver = nil    -- what the line said before the hint; nil while the hint is not up
    local function noteText()
        local ok, text = pcall(function() return d.note.Text end)
        return ok and type(text) == "string" and text or nil
    end
    local function showDeleteHint(wanted)
        if wanted and hintOver == nil then
            hintOver = noteText() or ""
            d.note.Text = DELETE_HINT
        elseif not wanted and hintOver ~= nil then
            local now = noteText()
            if now == nil or now == DELETE_HINT then
                d.note.Text = hintOver
            end
            hintOver = nil
        end
    end

    -- What the window does with the outcome of deletePlaced or mergePlaced
    local function apply(outcome)
        if outcome.changed then
            local started = clockNow()
            d.reload()
            logFromWindow(d.P, string.format("table read and filled again in %.2f s", clockNow() - started))
        end
        if outcome.note then
            d.note.Text = outcome.note
        end
        if outcome.refused then
            utils.showWarningDialog(d.ui, d.dispatcher, outcome.refused, SCRIPT_INFO.NAME)
        end
        for _, problem in ipairs(outcome.problems or {}) do
            utils.showErrorDialog(d.ui, d.dispatcher, problem, SCRIPT_INFO.NAME)
        end
    end

    -- The places of the selected lines for an action, or nil after saying
    -- on screen and in the log why there are none
    local function placesFor(action, route)
        local items = selectedItems()
        logFromWindow(d.P, string.format("%s asked by the %s: %s line(s) selected, grouped by %s", action, route,
            items and #items or "unreadable", tostring(d.shown.group)))
        if d.shown.group ~= "project" then
            if items and #items > 0 then
                d.note.Text = "Group by Project to " .. action .. " time."
            end
            return nil
        end
        local placed, reason = placeSelected(items)
        if not placed then
            utils.printWarning(action .. ": " .. reason .. ". Nothing was changed.")
            logFromWindow(d.P, action .. " refused, a line could not be placed: " .. reason)
            d.note.Text = "Could not tell which rows are selected. Nothing was changed."
            return nil
        end
        return placed
    end

    -- The Delete key on the Hours page: warn, then take the time of the
    -- selected rows out of the daily files for the period on screen
    local function deleteSelected(route)
        local placed = placesFor("delete", route)
        if not placed then
            return
        end
        apply(deletePlaced(d.P, d.hookPath, d.logFolder(), d.shown.fromDay, d.shown.toDay, d.periodLabel(), placed,
            function(message)
                return utils.showStatusDialog(d.ui, d.dispatcher, {
                    icon = 'warning',
                    title = 'Delete Logged Time?',
                    message = message,
                    closeValue = false,
                    buttons = {
                        { id = 'DeleteBtn', text = 'Delete', value = true, style = 'secondary' },
                        { id = 'CancelBtn', text = 'Cancel', value = false, style = 'primary' },
                    },
                })
            end))
    end

    -- The Merge button: ask for the name, then put the selected projects
    -- under it in every daily file
    local function mergeSelected(route)
        local placed = placesFor("merge", route)
        if not placed then
            return
        end
        apply(mergePlaced(d.P, d.hookPath, d.logFolder(), placed, function(message, name)
            local confirmed, typed = utils.showStatusDialog(d.ui, d.dispatcher, {
                icon = 'warning',
                title = 'Merge Projects?',
                message = message,
                closeValue = false,
                input = { label = "Name", text = name },
                buttons = {
                    { id = 'MergeBtn', text = 'Merge', value = true, style = 'primary' },
                    { id = 'CancelBtn', text = 'Cancel', value = false, style = 'secondary' },
                },
            })
            if not confirmed then
                return nil
            end
            return typed or ""
        end))
    end

    local busy = false      -- an action is on screen or at work
    local endedAt = nil     -- when the last one was over, on clockNow's clock

    -- One way in for the key and the button. A key held down repeats: only
    -- the first press counts.
    local function run(action, route)
        if busy or (endedAt and clockNow() - endedAt < 0.5) or not d.onHoursPage() then
            return
        end
        busy = true
        utils.runWithDialogBusy(dialog, action, route)
        busy = false
        endedAt = clockNow()
    end

    -- Delete, with or without Command: both arrive here as the same key
    function dialog.On.TimeTrackerDialog.KeyPress(ev)
        local key = ev and tonumber(ev.Key)
        if key and (key == utils.KEY_CODES.BACKSPACE or key == utils.KEY_CODES.DELETE) then
            run(deleteSelected, "key")
        end
    end

    function dialog.On.MergeButton.Clicked(ev)
        run(mergeSelected, "button")
    end

    -- A click on the window itself (its background or its plain text) lets
    -- go of the selected rows. Clicks on rows, buttons and menus are taken
    -- by those and never get here, and neither is a click on the table's
    -- own blank space, which is why the list ends in empty rows.
    function dialog.On.TimeTrackerDialog.MousePress(ev)
        clearSelection()
    end

    -- A click on one of the empty rows under the list lets go as well
    function dialog.On.ReportTree.ItemClicked(ev)
        if not ev.item then
            return
        end
        local ok, index = pcall(function() return tonumber(tree:IndexOfTopLevelItem(ev.item)) end)
        local rows = d.rows()
        if ok and index and index >= #rows then
            clearSelection()
        end
    end

    -- Merge shows while two or more projects are selected, and the line
    -- under the total names the Delete key while there is anything to
    -- delete. An empty row that a range swept up is let go of again.
    function dialog.On.ReportTree.ItemSelectionChanged(ev)
        local rows, projects, timelines = d.rows(), 0, 0
        for _, item in ipairs(selectedItems() or {}) do
            local ok, index = pcall(function() return tonumber(tree:IndexOfTopLevelItem(item)) end)
            if ok and index and index >= 0 then
                local row = rows[index + 1]
                if not row then
                    pcall(function() item.Selected = false end)
                elseif row.key ~= nil then
                    projects = projects + 1
                end
            elseif ok and index then
                timelines = timelines + 1   -- a line underneath a row
            end
        end
        local byProject = d.shown.group == "project"
        showMerge(byProject and projects >= 2)
        -- A line underneath can be deleted while it is a timeline, not
        -- while the Show menu has put a project's pages there
        local deletable = projects + (d.shown.detail == "page" and 0 or timelines)
        showDeleteHint(byProject and deletable >= 1)
    end

    -- For when a click on blank space does not do what is expected of it
    local read, mode = pcall(function() return tree.SelectionMode end)
    logFromWindow(d.P, "window opened, table selection mode: " .. tostring(read and mode or "unreadable"))

    return {
        -- A freshly filled table has nothing selected, and the line under
        -- the total is written anew by whoever filled it
        listChanged = function()
            showMerge(false)
            hintOver = nil
        end,
    }
end

-- LuaJIT gives one function at most 60 upvalues, and every function or
-- constant of this file that runDialog names is one: it sits just under
-- that. Logic that needs more of them goes into a function out here (as
-- dialogPages and wireRowActions do), or the script stops loading with "has
-- more than 60 upvalues".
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

    local pages = dialogPages(ui, prefs)

    local dialog = dispatcher:AddWindow({
        ID = 'TimeTrackerDialog',
        WindowTitle = SCRIPT_INFO.NAME,
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
        Events = {
            Close = true,
            Resize = true,      -- the table's name column follows the window's width
            MousePress = true,  -- a click on the window itself lets go of the selected rows
            KeyPress = true,    -- Command-Delete removes the time of the selected rows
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
    local detailCombo = dialog:Find("DetailCombo")
    local detailGroup = dialog:Find("DetailGroup")
    local exportPeriodCombo = dialog:Find("ExportPeriodCombo")
    local exportCard = dialog:Find("ExportCard")
    local exportFiles = dialog:Find("ExportFiles")
    local exportButton = dialog:Find("ExportButton")
    local exportHint = dialog:Find("ExportHint")
    local exportNote = dialog:Find("ExportNote")
    local reportTree = dialog:Find("ReportTree")
    local totalLabel = dialog:Find("TotalLabel")
    local totalNote = dialog:Find("TotalNote")
    local mergeButton = dialog:Find("MergeButton")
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

    -- The Show menu: what the lines under a row show, for a grouping that
    -- has the choice. One grouping has it, so the menu is filled once, with
    -- that grouping's details.
    local detailChoices = {}
    for _, group in ipairs(REPORT_GROUPS) do
        if group.details then
            detailChoices = group.details
            break
        end
    end
    for _, detail in ipairs(detailChoices) do
        detailCombo:AddItem(detail.label)
    end
    detailCombo.CurrentIndex = (indexOfId(detailChoices, prefs.reportDetail) or 1) - 1

    -- nil for a grouping without the choice
    local function selectedDetail()
        local details = selectedGroup().details
        if not details then
            return nil
        end
        return details[(tonumber(detailCombo.CurrentIndex) or 0) + 1] or details[1]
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
        local detail = selectedDetail()
        if detail then
            prefs.reportDetail = detail.id
        end
        prefs.exportPeriod = selectedExportPeriod().id
        savePrefs(prefs)
    end

    -- ------------------------------------------------------------------
    -- Hours page
    -- ------------------------------------------------------------------

    local startedShown = false  -- the table has its Started column now
    local columnCount = nil     -- how many columns the table was last given

    -- The column widths: the ones the table was left with last time, and
    -- from here on whatever the user drags them to. The name column takes
    -- what the others leave of the table's width, which follows the window.
    -- And the empty rows under the list, which fill what room the list
    -- leaves in the table.
    local layout = reportLayout(reportTree, prefs.columnWidths, P)
    local dimColor = treeColor(COLORS.textHint)
    reportTree.AlternatingRowColors = true
    -- In this mode a click on the table's empty area clears the selection,
    -- as in a Finder list
    reportTree.SelectionMode = "ExtendedSelection"

    -- What the table shows now. A combo box echoes a change made from code
    -- as an event, so the handlers compare against this before working.
    -- fromDay and toDay are the days the report was read for (nil, nil: all).
    -- detail is what the lines under a row show, nil for a grouping without
    -- the choice.
    local shown = { period = nil, group = nil, sort = nil, detail = nil, report = nil, startDays = nil,
        fromDay = nil, toDay = nil }

    -- The Show menu and its label are there only for a grouping that has
    -- the choice. They are built showing, so that the window lays them out
    -- with the page, and hidden from the first fill of the table on.
    local detailMenuShown = true
    local function showDetailMenu(wanted)
        if wanted ~= detailMenuShown then
            detailMenuShown = wanted
            detailGroup.Hidden = not wanted
            dialog:RecalcLayout()
        end
    end
    -- The rows the table was last filled with, in the order of its top-level
    -- lines: what a selected line is traced back to when time is deleted.
    -- shownLines holds the lines themselves the same way, one
    -- { item, children = { [position among the row's children] = item } }
    -- per row, with only the lines that are in the table.
    local shownRows, shownLines = {}, {}
    local rowActions = nil  -- deleting and merging, wired once the pages below exist

    -- The script runs in its own process, so every cell written is a round
    -- trip to Resolve. The table therefore starts with as little as it can:
    -- each row gets only the first line underneath it, enough to make it
    -- openable, and the rest are added when the row is opened.
    local unopened = {}  -- row label -> { item, children } still waiting to be added
    -- The rows that are open now, for the empty rows under the list:
    -- children[row label] is the number of lines under a row, rows[row
    -- label] is set while it is open, lines adds up the lines that shows
    local open = { children = {}, rows = {}, lines = 0 }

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
        layout.capture()    -- before the table is emptied: a column the user dragged keeps its width
        reportTree:Clear()
        layout.cleared()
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
        layout.apply(startedShown)

        local firstHours = startedShown and 2 or 1

        unopened = {}
        open = { children = {}, rows = {}, lines = 0 }
        shownRows, shownLines = foldRows(view.rows, CONFIG.REPORT_MAX_ROWS, group.rest), {}
        local lines = 0
        for rowIndex, row in ipairs(shownRows) do
            local item = addReportLine(row, nil)
            local held = { item = item, children = {} }
            shownLines[rowIndex] = held
            lines = lines + 1
            if dimColor then
                -- Idle and away are not working time
                item.TextColor[firstHours + 3] = dimColor
                item.TextColor[firstHours + 4] = dimColor
            end
            if row.children[1] then
                held.children[1] = addReportLine(row.children[1], item)
                lines = lines + 1
            end
            if #row.children > 1 then
                unopened[row.label] = { item = item, children = row.children, held = held.children }
            end
            if #row.children > 0 then
                open.children[row.label] = #row.children
            end
        end
        -- Empty rows under the list, to click on to let go of the selection:
        -- a click on the table's own blank space never reaches the script.
        -- Every row is closed now, so the list shows one line per row.
        layout.lines(#shownRows)
        return lines
    end

    -- A row is opened: the first time, the lines that were left out are
    -- added. The lines under it take their room from the empty rows.
    function dialog.On.ReportTree.ItemExpanded(ev)
        local label = ev.item and tostring(ev.item.Text[0])
        if not label then
            return
        end
        local waiting = unopened[label]
        if waiting then
            unopened[label] = nil
            for index = 2, #waiting.children do
                waiting.held[index] = addReportLine(waiting.children[index], waiting.item)
            end
        end
        if open.children[label] and not open.rows[label] then
            open.rows[label] = true
            open.lines = open.lines + open.children[label]
            layout.lines(#shownRows + open.lines)
        end
    end

    -- A row is closed: the empty rows take the room back
    function dialog.On.ReportTree.ItemCollapsed(ev)
        local label = ev.item and tostring(ev.item.Text[0])
        if label and open.rows[label] then
            open.rows[label] = nil
            open.lines = open.lines - open.children[label]
            layout.lines(#shownRows + open.lines)
        end
    end

    -- The window was resized: extra width goes to the names, extra height
    -- to empty rows
    function dialog.On.TimeTrackerDialog.Resize(ev)
        layout.resized()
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
            shown.fromDay, shown.toDay = fromDay, toDay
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
        local detail = selectedDetail()
        showDetailMenu(detail ~= nil)
        local view = reportView(visible, group.id, sort.id, byStart and shown.startDays or nil, detail and detail.id)
        local lines = fillReportTree(view, group, byStart)
        shown.period, shown.group, shown.sort, shown.detail = period.id, group.id, sort.id, detail and detail.id
        if rowActions then
            rowActions.listChanged()
        end
        totalLabel.Text, totalNote.Text = totalLines(report, hidden, prefs.hideUnderMinutes)

        print(string.format("Hours: %s by %s%s, %s. %d day(s), %d row(s)%s; %d line(s) shown in %.0f ms%s",
            period.label, group.label:lower(), detail and (" with " .. detail.label:lower()) or "",
            sort.label:lower(), report.days, report.rows,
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
        exportHint.StyleSheet = "color: " .. COLORS.textHint .. ";"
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
        refreshExportPage()
        -- Said in the window too, in place of the hint: the folder that
        -- opens can come up behind it. The hint is back with the next refresh.
        exportHint.StyleSheet = "color: " .. COLORS.accentSuccess .. ";"
        exportHint.Text = string.format("Exported %d files to %s", #result.files, shortenMiddle(result.dir, 64))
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

    function dialog.On.DetailCombo.CurrentIndexChanged(ev)
        local detail = selectedDetail()
        if detail and detail.id ~= shown.detail then
            showReport(false)
            collectAndSave()
        end
    end

    -- ------------------------------------------------------------------
    -- Status page
    -- ------------------------------------------------------------------

    local sidebar = nil         -- the page switcher, set once the pages are wired
    local alert = nil           -- as of the last status read: "off", "stuck" or nil, see statusAlert
    local bannerKind = nil      -- the alert the banner shows now, nil while it is hidden

    -- The banner repeats the alert on the pages that do not show the status
    -- card: it asks for logging to be enabled, or points to the Status page
    -- for a logger that is not responding. It takes its height from the
    -- Hours table; the window keeps its size.
    local function updateBanner()
        local wanted = sidebar ~= nil and sidebar.current() ~= PAGE_STATUS and alert or nil
        if wanted ~= bannerKind then
            bannerKind = wanted
            if wanted then
                local stuck = wanted == "stuck"
                dialog:Find("BannerText").Text = stuck and "The logger is not responding. Nothing is being recorded."
                    or "Automatic logging is off. Nothing is being recorded."
                dialog:Find("BannerButton").Text = stuck and "Show Status" or "Enable Automatic Logging"
            end
            banner.Hidden = not wanted
            dialog:RecalcLayout()
        end
    end

    local function refreshStatus()
        local status = getStatus(P, hookPath, prefs)
        alert = statusAlert(status)
        statusCard.Text = statusCardHtml(status)
        statusCard.StyleSheet = alert and ALERT_CARD_STYLE or CARD_STYLE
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
            local _, stillRunning = uninstall(P, hookPath)
            utils.printSuccess("Automatic logging disabled")
            if stillRunning then
                utils.printWarning(stillRunning)
                refreshStatus()
                utils.showWarningDialog(ui, dispatcher, stillRunning, SCRIPT_INFO.NAME)
                return
            end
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
                utils.IS_MACOS
                    and ("The logger cannot write to the log folder. Check that the folder exists and that macOS allows "
                        .. "DaVinci Resolve to access it (System Settings > Privacy & Security > Files and Folders).")
                    or "The logger cannot write to the log folder. Check that the folder exists and can be written to.",
                SCRIPT_INFO.NAME)
        end
    end

    function dialog.On.InstallButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, toggleInstall)
    end

    function dialog.On.BannerButton.Clicked(ev)
        if bannerKind == "stuck" then
            sidebar.show(PAGE_STATUS)  -- the card there says what to do about it
            return
        end
        utils.runWithDialogBusy(dialog, function()
            toggleInstall(true)
            if sidebar.current() == PAGE_HOURS then
                showReport(true)  -- the logger's first minutes show from here on
            end
        end)
    end

    -- ------------------------------------------------------------------
    -- Deleting and merging (Hours page)
    -- ------------------------------------------------------------------

    rowActions = wireRowActions({
        dialog = dialog, ui = ui, dispatcher = dispatcher, P = P, hookPath = hookPath,
        tree = reportTree, note = totalNote, mergeButton = mergeButton, shown = shown,
        rows = function() return shownRows, shownLines end,
        logFolder = function() return logDir(prefs) end,
        periodLabel = function()
            return (PERIODS[indexOfId(PERIODS, shown.period) or 0] or selectedPeriod()).label
        end,
        onHoursPage = function() return sidebar ~= nil and sidebar.current() == PAGE_HOURS end,
        reload = function()
            shown.report, shown.startDays = nil, nil
            showReport(true)
            refreshStatus()
        end,
    })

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
        -- The next open starts at the size the window has now, with the
        -- table's columns as wide as they are now
        local width, height = sidebar.size()
        if width and height then
            prefs.windowWidth, prefs.windowHeight = math.floor(width), math.floor(height)
        end
        layout.capture()
        prefs.columnWidths = layout.saved()
        collectAndSave()
        dispatcher:ExitLoop()
    end

    local status = refreshStatus()
    -- A logger that has only just started holds the mutex for a moment
    -- before its first heartbeat, and looks like one that is not
    -- responding. It gets SILENT_WAIT_S to show which, as in pauseLogger,
    -- before the window opens on an alert about it.
    for _ = 1, CONFIG.SILENT_WAIT_S * 4 do
        if not status.stuck then break end
        utils.sleep(0.25)
        status = refreshStatus()
    end
    print(installLine(status))
    print(loggerLine(status))
    print(status.totals)

    -- Opens on the hours once logging is on, and on the status card while
    -- there is an alert: on the Enable button before logging is on, on the
    -- way out for a logger that is not responding.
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
        initial = status.installed and alert ~= "stuck" and PAGE_HOURS or PAGE_STATUS,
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
    utils.prewarmDialogSections(dialog, { banner, mergeButton })  -- hidden until now: laid out once before they can show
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

if WIN then
    -- Self-test: start the "holdlock" mode of this script as a process of its
    -- own for a data folder. It owns that folder's mutex, as a logger does,
    -- and keeps keepFile open when one is given. True once it is in place.
    function WIN.testHold(dataDir, keepFile)
        local own = buildPaths()
        local fuscriptPath = WIN.fuscript()
        if not own or not fuscriptPath then
            return false
        end
        os.remove(dataDir .. "/time_tracker_release")
        WIN.setEnv("TIME_TRACKER_DATA_DIR", dataDir)
        local started = WIN.start('"' .. fuscriptPath .. '" "' .. (own.scriptPath:gsub("/", "\\")) .. '" holdlock'
            .. (keepFile and (' "' .. keepFile .. '"') or ""))
        WIN.setEnv("TIME_TRACKER_DATA_DIR", nil)
        if not started then
            return false
        end
        for _ = 1, 100 do
            if utils.fileExists(dataDir .. "/time_tracker_holding") then
                return true
            end
            utils.sleep(0.1)
        end
        return false
    end

    -- Self-test: end that process and wait until it has let go
    function WIN.testRelease(dataDir)
        local release = io.open(dataDir .. "/time_tracker_release", "wb")
        if release then
            release:close()
        end
        for _ = 1, 100 do
            if not utils.fileExists(dataDir .. "/time_tracker_holding")
                and not WIN.taken({ dataDir = dataDir }) then
                break
            end
            utils.sleep(0.1)
        end
        os.remove(dataDir .. "/time_tracker_release")
    end
end

-- The checks for pausing the logger in place, for the Hours table's column
-- widths and for the window's alert. A function of their own: runSelfTest
-- already names most of this file, and LuaJIT gives one function 60
-- upvalues at most (see runDialog).
local function checkPauseAndColumns(check)
    local scratch = os.tmpname()
    os.remove(scratch)
    utils.createDirectory(scratch)
    local logs = utils.joinPath(scratch, "logs")
    local paths = {
        dataDir = scratch, scriptPath = utils.joinPath(scratch, "no_such_script.lua"),
        settings = utils.joinPath(scratch, "user_preferences.json"),
        journal = utils.joinPath(scratch, "time_tracker_state.json"),
        heartbeat = utils.joinPath(scratch, "time_tracker_heartbeat"),
        stop = utils.joinPath(scratch, "time_tracker_stop"),
        log = utils.joinPath(scratch, "time_tracker.log"),
    }
    -- Rows written by a mistake in here would land in the scratch folder,
    -- never in the real logs
    writeFileAtomic(paths.settings, utils.encodeJSON({ [SETTINGS_KEY] = { outputDir = logs } }))

    -- The logger's side of a pause
    writeFileAtomic(paths.stop, (os.time() - CONFIG.PAUSE_EXPIRES_S - 5) .. " pause\n")
    local satOut = sitOutPause(paths, "S1")
    local beat = readHeartbeat(paths)
    check("a paused logger says so in its heartbeat, stays alive and goes on once the pause is over",
        satOut == nil and beat ~= nil and beat.marker == "paused" and beat.extra == "S1"
        and loggerState(paths) == "paused" and not utils.fileExists(paths.stop), satOut)
    writeFileAtomic(paths.stop, "100\n")
    check("a pause that becomes a stop ends as a stop", sitOutPause(paths, "S1") == "stop")
    os.remove(paths.stop)

    -- The window's side
    os.remove(paths.heartbeat)
    check("no logger running: the pause is asked for and nothing is waited for",
        pauseLogger(paths) == "gone" and stopRequest(paths) == "pause")
    if WIN then
        -- "gone" left the mutex with this process. From here a logger has to
        -- be alive for the checks below, and on Windows that is a process
        -- that owns the mutex, whatever the heartbeat file says.
        WIN.letGo(paths)
        check("Windows: a process stands in for the logger", WIN.testHold(scratch))
    end
    writeHeartbeat(paths, "paused", "S1")
    check("a logger that stepped aside counts as paused", pauseLogger(paths) == "paused")
    writeHeartbeat(paths, "run", "S1")
    check("ending the pause takes the stop file away and finds the logger back",
        resumeLogger(paths) == true and not utils.fileExists(paths.stop))

    -- A change made while the logger waits. Its journal is its own: read
    -- back, the render job in it would be written out as interrupted.
    local now = os.time()
    local journalText = utils.encodeJSON({ version = 1, session = "S1", resolvePid = "1", lastT = now, pending = {},
        render = { start = now - 60, project = "Keep", jobs = { { start = now - 60, finish = now - 60,
            status = "Interrupted", project = "Keep", timeline = "T1", jobName = "Job 1", outputPath = "/tmp/x.mov",
            preset = "", format = "", codec = "", resolution = "", frameRate = "" } } } })
    writeFileAtomic(paths.journal, journalText)
    writeHeartbeat(paths, "paused", "S1")
    local seenPause = nil
    local result, changeErr, startErr, timing = withLoggerPaused(paths, true, function(value)
        seenPause = stopRequest(paths)
        writeHeartbeat(paths, "run", "S1")  -- stands for the logger going on once the pause ends
        return { rows = value, renderRows = 0, seconds = {}, files = 1 }, nil
    end, 7)
    check("a change runs while the logger waits, and the logger is left running",
        seenPause == "pause" and result.rows == 7 and changeErr == nil and startErr == nil
        and timing.held == "paused" and not utils.fileExists(paths.stop), startErr)
    check("the waiting logger's journal is left alone",
        readFile(paths.journal) == journalText and not utils.directoryExists(logs))
    if WIN then
        WIN.testRelease(scratch)
        os.remove(paths.journal)    -- the stand-in's: with no logger left, an edit would replay it
    end
    os.remove(paths.heartbeat)
    local _, _, _, quiet = withLoggerPaused(paths, false, function()
        return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil
    end)
    check("without a logger nothing is asked of one", quiet.held == nil and not utils.fileExists(paths.stop))
    local failed, failedErr = withLoggerPaused(paths, false, function() error("boom", 0) end)
    check("a change that raises is reported and not passed on", failed.rows == 0 and failedErr == "boom", failedErr)
    check("the log line says where the time went",
        timingLine({ held = "paused", pause = 0.124, change = 0.02, back = 0.05 })
            == "took 0.19 s: logger paused in place 0.12 s, files 0.02 s, logger back 0.05 s"
        and timingLine({ held = "gone", pause = 1.2, change = 0.02, back = 1.68 })
            == "took 2.90 s: logger out of the way 1.20 s, files 0.02 s, a new logger started 1.68 s"
        and timingLine({ pause = 0, change = 0.021, back = 0 }) == "took 0.02 s: no logger to pause, files 0.02 s",
        timingLine({ held = "paused", pause = 0.124, change = 0.02, back = 0.05 }))

    -- The Hours table's columns, against a stand-in for the table
    local function fakeTree(width)
        local tree = { ColumnWidth = {}, width = width }
        function tree:Size()
            return { self.width, 300 }
        end
        return tree
    end
    local edge, hours, startedWidth = CONFIG.REPORT_EDGE_WIDTH, CONFIG.REPORT_VALUE_WIDTH, CONFIG.REPORT_STARTED_WIDTH
    local tree = fakeTree(700)
    local w = tree.ColumnWidth
    local columns = reportLayout(tree, nil, paths)
    columns.capture()   -- nothing is set yet: nothing to read, nothing to resize
    columns.resized()
    columns.apply(false)
    check("columns open at their normal widths, the names taking what the others leave",
        w[0] == 700 - edge - 5 * hours and w[1] == hours and w[4] == hours and w[5] == nil, w[0])
    columns.capture()
    columns.apply(true)
    check("the Started column takes its width from the names",
        w[0] == 700 - edge - 5 * hours - startedWidth and w[1] == startedWidth and w[2] == hours and w[5] == hours,
        w[0])

    w[0], w[2] = 300, 100   -- the name column and Work, dragged wider
    columns.capture()
    columns.apply(true)
    check("columns dragged by hand keep their widths when the table is filled again",
        w[0] == 300 and w[1] == startedWidth and w[2] == 100 and w[3] == hours, w[0])
    columns.capture()
    columns.apply(false)
    check("when the Started column goes the names take its room back, and Work stays as dragged",
        w[0] == 300 + startedWidth and w[1] == 100 and w[2] == hours, w[0])

    tree.width = 820
    columns.resized()
    check("a wider window gives its room to the names", w[0] == 300 + startedWidth + 120 and w[1] == 100, w[0])
    w[0], tree.width = 400, 800     -- the names dragged narrower, then the window
    columns.resized()
    check("a name column dragged before a resize goes on from where it was dragged to", w[0] == 380, w[0])

    columns.capture()
    local kept = columns.saved()
    check("the widths to remember: what was dragged, and 0 for a column left at its normal width",
        kept.work == 100 and kept.afterName == 420 and kept.active == 0 and kept.render == 0
        and kept.idle == 0 and kept.started == 0, kept.afterName)
    local reopened = fakeTree(800)
    reportLayout(reopened, normalizeSettings({ columnWidths = kept }).columnWidths, paths).apply(false)
    check("the next window opens with the columns as they were left",
        reopened.ColumnWidth[0] == 380 and reopened.ColumnWidth[1] == 100 and reopened.ColumnWidth[2] == hours,
        reopened.ColumnWidth[0])
    local narrow = fakeTree(400)
    reportLayout(narrow, { afterName = 2000 }, paths).apply(true)
    check("the name column never gets less than its minimum",
        narrow.ColumnWidth[0] == CONFIG.REPORT_NAME_MIN_WIDTH, narrow.ColumnWidth[0])

    -- A table that takes widths but does not give them back
    local written = {}
    local mute = { ColumnWidth = setmetatable({}, {
        __index = function() return "?" end,
        __newindex = function(_, column, width) written[column] = width end,
    }) }
    function mute:Size()
        return { 700, 300 }
    end
    os.remove(paths.log)
    local muted = reportLayout(mute, nil, paths)
    muted.apply(false)
    muted.capture()
    muted.resized()
    muted.apply(false)
    local muteLog = readFile(paths.log) or ""
    local _, notes = muteLog:gsub("does not give its column widths", "")
    check("a table that does not give its widths back keeps the normal ones, and the log says so once",
        written[0] == 700 - edge - 5 * hours and written[1] == hours and muted.saved().afterName == 0
        and muted.saved().work == 0 and notes == 1, muteLog)

    -- The empty rows under the list, against a stand-in that keeps its rows
    local function rowTree(height, refusesHiding)
        local fake = { ColumnWidth = {}, height = height, rows = {} }
        function fake:Size()
            return { 700, self.height }
        end
        function fake:NewItem()
            if refusesHiding then
                return setmetatable({}, { __newindex = function() error("no such property", 0) end })
            end
            return {}
        end
        function fake:AddTopLevelItem(item)
            self.rows[#self.rows + 1] = item
        end
        function fake:shown()
            local count = 0
            for _, item in ipairs(self.rows) do
                if not item.Hidden then
                    count = count + 1
                end
            end
            return count
        end
        return fake
    end
    local rowHeight = CONFIG.REPORT_ROW_HEIGHT
    local room = math.floor((300 - CONFIG.REPORT_FRAME_HEIGHT - CONFIG.REPORT_HEADER_HEIGHT) / rowHeight)
    local short = rowTree(300)
    local shortLayout = reportLayout(short, nil, paths)
    shortLayout.lines(4)    -- before the columns are set the table's size is not known: nothing yet
    local early = #short.rows
    shortLayout.apply(false)
    shortLayout.lines(4)
    check("a short list is filled up with empty rows, as many as the table has room for",
        early == 0 and room > 8 and #short.rows == room - 4 and short:shown() == room - 4, #short.rows)
    shortLayout.lines(4 + 3)    -- a row with three lines under it is opened
    check("an opened row takes its room from the empty rows, which are hidden and not removed",
        #short.rows == room - 4 and short:shown() == room - 7, short:shown())
    shortLayout.lines(4)
    check("the empty rows are shown again once the row is closed", short:shown() == room - 4, short:shown())
    short.height = 300 + 3 * rowHeight
    shortLayout.resized()
    check("a taller table gets more empty rows",
        #short.rows == room - 4 + 3 and short:shown() == room - 4 + 3, #short.rows)
    short.height = 300
    shortLayout.resized()
    check("a lower table hides the ones it has no room for", short:shown() == room - 4, short:shown())
    shortLayout.lines(room + 20)
    check("a list that fills the table keeps one empty row at its end", short:shown() == 1, short:shown())
    shortLayout.cleared()
    short.rows = {}
    shortLayout.lines(2)
    check("an emptied table starts over", #short.rows == room - 2 and short:shown() == room - 2, #short.rows)

    local stubborn = rowTree(300, true)
    os.remove(paths.log)
    local stubbornLayout = reportLayout(stubborn, nil, paths)
    stubbornLayout.apply(false)
    stubbornLayout.lines(4)
    stubbornLayout.lines(7)
    stubbornLayout.lines(4)
    local _, hideNotes = (readFile(paths.log) or ""):gsub("does not hide a row", "")
    check("a table that will not hide a row keeps its empty rows, and the log says so once",
        #stubborn.rows == room - 4 and hideNotes == 1, hideNotes)

    local tidied = normalizeSettings({ columnWidths = { work = "100.7", idle = 5, active = 99999, started = -3,
        afterName = "x" } }).columnWidths
    check("remembered column widths: none by default, whole pixels, within their limits",
        normalizeSettings(nil).columnWidths.work == 0 and normalizeSettings({ columnWidths = 7 }).columnWidths.idle == 0
        and tidied.work == 100 and tidied.idle == CONFIG.REPORT_COLUMN_MIN_WIDTH
        and tidied.active == CONFIG.REPORT_COLUMN_MAX_WIDTH and tidied.started == 0 and tidied.afterName == 0
        and tidied.render == 0, tidied.work)

    -- What the window raises an alert about
    check("the alert: logging that is off, a logger that is not responding, and nothing else",
        statusAlert({}) == "off" and statusAlert({ stuck = true }) == "off"
        and statusAlert({ otherCopy = true, stuck = true }) == nil
        and statusAlert({ installed = true, running = true }) == nil
        and statusAlert({ installed = true, stuck = true }) == "stuck")
    local stuckCard = statusCardHtml({ installed = true, stuck = true, loggerPid = 4242, totals = "Today: 1h active" })
    local runningCard = statusCardHtml({ installed = true, running = true, since = "09:00", totals = "Today: 1h active" })
    check("a logger that is not responding: the card says so, names its process and drops the totals",
        stuckCard:find("The logger is not responding", 1, true) ~= nil
        and stuckCard:find("fuscript.exe (process 4242) in Task Manager", 1, true) ~= nil
        and stuckCard:find("Today:", 1, true) == nil
        and runningCard:find("not responding", 1, true) == nil
        and runningCard:find("Today: 1h active", 1, true) ~= nil)

    for _, path in ipairs({ paths.settings, paths.journal, paths.heartbeat, paths.stop, paths.log }) do
        os.remove(path)
    end
    os.remove(scratch)
    check("the pause test folder is cleaned up", not utils.directoryExists(scratch))
end

-- The checks for page names, for time that was logged without a page and
-- for the pages under a project. A function of their own for the same
-- reason.
local function checkPagesAndShares(check)
    check("a page reads as Resolve writes it, and a missing one is named",
        pageLabel("edit") == "Edit" and pageLabel("fairlight") == "Fairlight"
        and pageLabel("") == "(no page)" and pageLabel(nil) == "(no page)")
    check("a sample without a page keeps the page before it",
        namedOr("color", "edit") == "color" and namedOr(nil, "edit") == "edit"
        and namedOr("", "edit") == "edit" and namedOr(nil, "") == "")
    check("a share reads as a whole percent", shareText(62, 100) == "62%" and shareText(1, 1000) == "<1%"
        and shareText(0, 100) == "0%" and shareText(100, 100) == "100%" and shareText(5, 0) == "")

    -- Rows as a logger from before namedOr wrote them: no page while a
    -- render ran, and none for the odd sample
    local function row(seconds, state, timeline, page, session)
        return csvLine({ "2026-03-10", "s", "e", seconds, state, "Job", timeline, page, session, "change" })
    end
    local lines = {
        row(40, "active", "Cut", "", "one"),        -- no page named before it
        row(600, "active", "Cut", "edit", "one"),
        row(5, "active", "Cut", "", "one"),
        row(300, "active", "Cut", "deliver", "one"),
        row(900, "render", "Cut", "", "one"),
        row(60, "away", "Cut", "", "one"),
        row(30, "active", "Grade", "", "two"),      -- another session: nothing is carried over
        row(120, "active", "Grade", "color", "two"),
    }
    local carry, pages = pageCarrier(), {}
    for index, line in ipairs(lines) do
        pages[index] = carry(parseCsvLine(line))[8]
    end
    check("a row without a page takes the page before it, inside its own session only",
        table.concat(pages, ",") == ",edit,edit,deliver,deliver,deliver,,color", table.concat(pages, ","))

    local folder = os.tmpname()
    os.remove(folder)
    utils.createDirectory(folder)
    local dayFile = utils.joinPath(folder, "2026-03-10_time.csv")
    local asLogged = TIME_HEADER .. "\n" .. table.concat(lines, "\n") .. "\n"
    writeFileAtomic(dayFile, asLogged)
    local report = loadReport(folder, nil, nil, nil)
    local byLabel = {}
    for _, pageRow in ipairs(reportView(report, "page").rows) do
        byLabel[pageRow.label] = pageRow.seconds
    end
    check("the Hours page counts a render on the page it was started from, and the file stays as logged",
        byLabel.Deliver ~= nil and byLabel.Deliver.render == 900 and byLabel.Deliver.away == 60
        and byLabel.Deliver.active == 300 and byLabel.Edit.active == 605 and byLabel.Color.active == 120
        and byLabel["(no page)"].active == 70 and readFile(dayFile) == asLogged)

    local exportDir = folder .. "_export"
    local exported = runExport(folder, exportDir, "all", os.time())
    local summary = exported and readFile(utils.joinPath(exportDir, exported.files[1])) or ""
    local rowsText = exported and readFile(utils.joinPath(exportDir, exported.files[2])) or ""
    check("the summary export counts the same way, and the rows export holds the rows as logged",
        summary:find("2026-03-10,Job,Cut,Deliver,0.083,0.250,0.000,0.017\n", 1, true) ~= nil
        and summary:find("2026-03-10,Job,Cut,,0.011,0.000,0.000,0.000\n", 1, true) ~= nil
        and rowsText == asLogged, summary)

    -- Under a project: working time is 1095 s active and 900 s render
    local job = reportView(report, "project", nil, nil, "page").rows[1]
    local pageSum = 0
    for _, child in ipairs(job.children) do
        pageSum = pageSum + loggedSeconds(child.seconds)
    end
    check("a project's pages: most worked first, each with its share of the project's working time",
        #job.children == 4 and job.children[1].label == "Deliver  60%" and job.children[2].label == "Edit  30%"
        and job.children[3].label == "Color  6%" and job.children[4].label == "(no page)  4%"
        and job.children[1].key == "deliver" and job.children[1].kind == "page"
        and job.children[1].seconds.render == 900 and pageSum == loggedSeconds(job.seconds),
        job.children[1].label)
    check("left to itself a project lists its timelines, and each line says what it is",
        reportView(report, "project").rows[1].children[1].label == "Cut"
        and reportView(report, "project").rows[1].children[1].kind == "timeline"
        and reportView(report, "project", nil, nil, "timeline").rows[1].children[2].label == "Grade"
        and reportView(report, "day", nil, nil, "page").rows[1].children[1].kind == "project"
        and reportView(report, "page", nil, nil, "page").rows[1].children[1].label == "Job")
    local awayOnly = newReport()
    addSeconds(awayOnly, "2026-03-10", "Parked", "T", "edit", "away", 600)
    check("a project without working time lists its pages without a share",
        reportView(awayOnly, "project", nil, nil, "page").rows[1].children[1].label == "Edit")

    -- A page line is never a timeline of that name
    local pageLine = { row = job, rowIndex = 1, child = job.children[2], childIndex = 2 }
    local picked = pickDeleteTargets({ pageLine })
    check("a page under a project is not taken for a timeline",
        picked.pages == 1 and #picked.list == 0 and next(picked.targets.projects) == nil
        and next(picked.targets.timelines) == nil)
    local paths = { log = folder .. "_window.log" }
    local refused = deletePlaced(paths, folder .. "_hook", folder, nil, nil, "All time",
        { { row = job, rowIndex = 1 }, pageLine }, function() error("the warning was shown") end)
    check("a selection holding a page deletes nothing, the project selected with it included",
        refused.note == "Set Show to Timelines to delete a single timeline." and not refused.changed
        and readFile(dayFile) == asLogged
        and (readFile(paths.log) or ""):find("delete refused, 1 of the selected line(s) are pages", 1, true) ~= nil,
        refused.note)

    check("the Show menu's choice is remembered, and only the Project grouping has one",
        normalizeSettings({ reportDetail = "page" }).reportDetail == "page"
        and normalizeSettings(nil).reportDetail == "" and normalizeSettings({ reportDetail = 3 }).reportDetail == ""
        and REPORT_GROUPS[1].id == "project" and REPORT_GROUPS[1].details[1].id == "timeline"
        and REPORT_GROUPS[1].details[2].id == "page" and REPORT_GROUPS[2].details == nil
        and REPORT_GROUPS[3].details == nil)
    check("the window is wide enough for four menus and no wider at most than before",
        CONFIG.DIALOG_WIDTH == 920 and CONFIG.DIALOG_WIDTH + CONFIG.DIALOG_MAX_EXTRA_WIDTH == 1200)

    for _, name in ipairs(exported and exported.files or {}) do
        os.remove(utils.joinPath(exportDir, name))
    end
    os.remove(exportDir)
    os.remove(dayFile)
    os.remove(paths.log)
    os.remove(folder)
    check("the page test folders are cleaned up", not utils.directoryExists(folder)
        and not utils.directoryExists(exportDir))
end

if WIN then
    -- The checks for what only Windows has: the mutex, the one-step file
    -- replacement, an edit that is refused or stops at a file it cannot
    -- have, the sampler's arithmetic and the startup hook. A stand-in
    -- process (WIN.testHold) plays the logger that is alive and silent.
    function WIN.selfTest(check)
        local scratch = os.tmpname()
        os.remove(scratch)
        scratch = scratch:gsub("\\", "/")
        utils.createDirectory(scratch)
        local logs = scratch .. "/logs"
        utils.createDirectory(logs)
        local paths = {
            dataDir = scratch, scriptPath = scratch .. "/no_such_script.lua",
            settings = scratch .. "/user_preferences.json", journal = scratch .. "/time_tracker_state.json",
            heartbeat = scratch .. "/time_tracker_heartbeat", stop = scratch .. "/time_tracker_stop",
            log = scratch .. "/time_tracker.log", bootLog = scratch .. "/time_tracker_boot.log",
        }
        writeFileAtomic(paths.settings, utils.encodeJSON({ [SETTINGS_KEY] = { outputDir = logs } }))
        local function untouched()
            return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil
        end

        -- The sampler's arithmetic
        check("Windows: idle time survives the 32-bit tick starting again from zero",
            WIN.idleSeconds(5000, 2000) == 3 and WIN.idleSeconds(1000, 4294967296 - 2000) == 3)
        local clocks = {}
        local awake = WIN.wakeTime(clocks, 1000, 100, 100) == nil and WIN.wakeTime(clocks, 1005, 105, 105) == nil
            and WIN.wakeTime(clocks, 1010, 110.9, 110) == nil    -- the two clocks drift a little while awake
        local woke = WIN.wakeTime(clocks, 1075, 175.9, 115)     -- 65 s later, of which the computer was awake for 5
        check("Windows: a sleep between two samples gives the time it woke, and nothing else does",
            awake and woke == 1070 and WIN.wakeTime(clocks, 1080, 180.9, 120) == 1070, woke)

        -- The mutex
        check("Windows: with no logger the mutex is there to take, and taking it twice is one taking",
            not WIN.taken(paths) and WIN.claim(paths) and WIN.claim(paths))
        WIN.letGo(paths)
        local standIn = WIN.testHold(scratch)
        check("Windows: while another process owns the mutex it cannot be taken", standIn
            and WIN.taken(paths) and not WIN.claim(paths))

        -- A logger that is alive and silent: nothing is changed, nothing is ended
        writeFileAtomic(paths.journal, "{}")
        local poll, called = CONFIG.POLL_S, false
        local _, _, _, timing = withLoggerPaused(paths, true, function()
            called = true
            return untouched()
        end)
        check("Windows: a logger that does not step aside stops the edit before it starts",
            timing.refused ~= nil and not called and not utils.fileExists(paths.stop)
            and readFile(paths.journal) == "{}" and WIN.taken(paths), timing.refused)
        check("Windows: a logger that was silent already is not waited for at length",
            timing.pause >= CONFIG.SILENT_WAIT_S and timing.pause < CONFIG.SILENT_WAIT_S + 2, timing.pause)
        writeHeartbeat(paths, "run", "S1")
        CONFIG.POLL_S = -1     -- pauseLogger waits POLL_S + 5 s for an answer: four seconds here
        local _, _, _, patient = withLoggerPaused(paths, true, function()
            called = true
            return untouched()
        end)
        CONFIG.POLL_S = poll
        os.remove(paths.heartbeat)
        check("Windows: one that was heard from a moment ago gets the whole wait, and the same refusal",
            patient.refused ~= nil and not called and not utils.fileExists(paths.stop)
            and patient.pause > CONFIG.SILENT_WAIT_S + 1, patient.pause)
        local _, _, _, noHook = withLoggerPaused(paths, false, function()
            called = true
            return untouched()
        end)
        check("Windows: the same without a hook, for a logger that outlived a Disable",
            noHook.refused ~= nil and not called)
        os.remove(paths.journal)
        WIN.testRelease(scratch)
        check("Windows: once that process has ended the mutex is free again",
            not WIN.taken(paths) and WIN.claim(paths))
        WIN.letGo(paths)

        -- An edit with no logger alive keeps the mutex to its end
        local own = buildPaths()
        local loggerStart = own and WIN.fuscript()
            and (WIN.loggerCommand({ scriptPath = own.scriptPath }, WIN.fuscript()) .. "0") or nil
        local function startRealLogger()
            WIN.setEnv("TIME_TRACKER_DATA_DIR", scratch)
            local started = loggerStart ~= nil and WIN.start(loggerStart)
            WIN.setEnv("TIME_TRACKER_DATA_DIR", nil)
            return started
        end
        local startedInside, wroteInside = false, true
        withLoggerPaused(paths, false, function()
            startedInside = startRealLogger()
            utils.sleep(1.5)
            wroteInside = utils.fileExists(paths.log)
            return untouched()
        end)
        check("Windows: a logger started in the middle of an edit does not get to run",
            startedInside and not wroteInside)
        -- The same start once the edit is over. The stop request makes it
        -- say one line and end, whether or not Resolve is running.
        writeFileAtomic(paths.stop, tostring(os.time()) .. "\n")
        local ranAfter = startRealLogger() and waitFor(8, function()
            return (readFile(paths.log) or ""):find("logger not started", 1, true) ~= nil
        end)
        waitFor(5, function() return not WIN.taken(paths) end)
        check("Windows: the same logger runs once the edit is over", ranAfter, readFile(paths.log))
        for _, path in ipairs({ paths.stop, paths.log, paths.bootLog, paths.heartbeat, paths.journal }) do
            os.remove(path)
        end

        -- One-step replacement, and an edit that stops at a file it cannot have
        local function day(date, project)
            return table.concat({ TIME_HEADER, csvLine({ date, date .. "T09:00:00+10:00", date .. "T09:10:00+10:00",
                "600", "active", project, "T1", "edit", "S1", "change" }) }, "\n") .. "\n"
        end
        local dayOne, dayTwo = logs .. "/2026-03-10_time.csv", logs .. "/2026-03-11_time.csv"
        writeFileAtomic(dayOne, day("2026-03-10", "Beta"))
        writeFileAtomic(dayTwo, day("2026-03-11", "Beta"))
        local dayTwoText = readFile(dayTwo)
        standIn = WIN.testHold(scratch, dayTwo)    -- "Excel" has the second day open
        local replaced, replaceErr = writeFileAtomic(dayTwo, "NEW")
        check("Windows: a file open elsewhere is not replaced, stays as it was, and no temporary file is left",
            standIn and not replaced and replaceErr ~= nil and readFile(dayTwo) == dayTwoText
            and not utils.fileExists(dayTwo .. ".editorscripts-tmp"), replaceErr)
        local stopped, stoppedErr = mergeLoggedTime(logs, { "Alpha", "Beta" }, "Alpha")
        check("Windows: a merge stops at the day it cannot have, says how far it got, and leaves that day alone",
            stopped.files == 1 and stopped.rows == 1 and stoppedErr ~= nil and readFile(dayTwo) == dayTwoText
            and (readFile(dayOne) or ""):find(",Alpha,", 1, true) ~= nil, stoppedErr)
        WIN.testRelease(scratch)
        local finished, finishedErr = mergeLoggedTime(logs, { "Alpha", "Beta" }, "Alpha")
        check("Windows: asked again with that file closed, the merge finishes",
            finished.files == 1 and finishedErr == nil and (readFile(dayTwo) or ""):find(",Alpha,", 1, true) ~= nil
            and not (readFile(dayTwo) or ""):find(",Beta,", 1, true), finishedErr)

        -- The heartbeat's second line, and the startup hook for a path with
        -- spaces and brackets
        local beatFile = io.open(paths.heartbeat, "wb")
        if beatFile then
            beatFile:write(tostring(os.time()), " run S1\npid=4242 journal=disk full\n")
            beatFile:close()
        end
        local beat = readHeartbeat(paths) or {}
        check("Windows: the heartbeat's second line is read, and its first line as before",
            beat.marker == "run" and beat.extra == "S1" and beat.pid == "4242" and beat.journalError == "disk full"
            and loggerState(paths) == "run", beat.pid)
        local copy = {
            scriptPath = "C:\\Users\\x\\Scripts\\Edit (v2)\\Time Tracker.lua",
            dataDir = "C:/Users/x/Scripts/Edit (v2)/.data",
            heartbeat = "C:/Users/x/Scripts/Edit (v2)/.data/time_tracker_heartbeat",
        }
        local hook = buildHookContent(copy, "C:\\Users\\x\\Scripts\\time_tracker.scriptlib")
        local command = WIN.loggerCommand(copy, "C:\\Program Files\\Resolve\\fuscript.exe")
        check("Windows: the hook is valid Lua, names its copy, and starts nothing through a console",
            loadstring(hook) ~= nil and hookDataDir(hook) == copy.dataDir and hookOwnerOf(hook, copy) == "this"
            and not hook:find("os.execute", 1, true) and not hook:find("io.popen", 1, true))
        check("Windows: the logger's command line quotes both paths",
            command == '"C:\\Program Files\\Resolve\\fuscript.exe" "C:\\Users\\x\\Scripts\\Edit (v2)\\Time Tracker.lua" run child ',
            command)

        for _, path in ipairs({ paths.heartbeat, paths.settings, dayOne, dayTwo,
                logs .. "/" .. CONFIG.MERGED_FOLDER .. "/2026-03-10_time.csv",
                logs .. "/" .. CONFIG.MERGED_FOLDER .. "/2026-03-11_time.csv",
                logs .. "/" .. CONFIG.MERGED_FOLDER, logs, scratch }) do
            os.remove(path)
        end
        check("Windows: the test folder is cleaned up", not utils.directoryExists(scratch))
    end
end

local function runSelfTest()
    local failures, checks = 0, 0
    -- The checks tidy up with os.remove, which takes an empty folder away on
    -- the Mac and not on Windows. For the length of the self-test it does
    -- there too.
    local plainRemove = os.remove
    if WIN then
        os.remove = function(path)
            local removed, err = plainRemove(path)
            if not removed and utils.directoryExists(path) then
                return WIN.removeDir(path)
            end
            return removed, err
        end
    end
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
    -- The offset itself, against local time minus UTC, for a date in
    -- January and one in July: where the clocks change, the two differ
    local offsetsMatch = true
    for _, month in ipairs({ 1, 7 }) do
        local t = os.time({ year = 2026, month = month, day = 15, hour = 12 })
        local sign, hh, mm = isoTime(t):match("([+-])(%d%d):(%d%d)$")
        local here, utc = os.date("*t", t), os.date("!*t", t)
        utc.isdst = here.isdst
        if not sign or (tonumber(hh) * 3600 + tonumber(mm) * 60) * (sign == "-" and -1 or 1)
                ~= os.difftime(os.time(here), os.time(utc)) then
            offsetsMatch = false
        end
    end
    check("the UTC offset written is the real one, in January and in July", offsetsMatch,
        isoTime(os.time({ year = 2026, month = 1, day = 15, hour = 12 })))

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
    check("summary carries the page, written with its capital",
        summaryText:find(SUMMARY_HEADER .. "\n", 1, true) == 1
        and summaryText:find('2026-03-10,"Acme, Spring",Cut 1,Edit,1.500,0.000,0.000,0.000\n', 1, true) ~= nil
        and summaryText:find('2026-03-10,"Acme, Spring",Cut 1,Deliver,0.000,0.250,0.000,0.000\n', 1, true) ~= nil,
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
    check("by page: most worked first, projects underneath", #byPage.rows == 3 and byPage.rows[1].label == "Edit"
        and byPage.rows[1].key == "edit"
        and workSeconds(byPage.rows[1].seconds) == 12600 and byPage.rows[2].label == "Color"
        and byPage.rows[3].label == "Deliver" and byPage.rows[1].children[1].label == "Other")
    check("every view adds up to the report total", addsUp(byProject) and addsUp(byDay) and addsUp(byPage))
    local folded = foldRows(byPage.rows, 1, "More pages")
    check("a long view folds its tail into one row", #folded == 2 and folded[1].label == "Edit"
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

    -- Deleting time: rows leave the daily files and are kept in Deleted
    local function aTimeRow(date, seconds, state, project, timeline)
        return csvLine({ date, "s", "e", seconds, state, project, timeline, "edit", "id", "change" })
    end
    local function aRenderRow(date, project, timeline)
        return csvLine({ date, "s", "e", 60, "Complete", project, timeline, "job", "/out/a.mov", "preset",
            "mov", "h264", "1920x1080", "25", "", "", "id" })
    end
    local function fileOf(header, lines)
        return header .. "\n" .. table.concat(lines, "\n") .. "\n"
    end
    local keepName = 'Keep, "A"'    -- a name that needs quoting in a CSV
    local febJunk, febKeep = aTimeRow("2026-02-27", 600, "active", "Junk", "T1"),
        aTimeRow("2026-02-27", 300, "active", keepName, "Main")
    local junkOne, junkTwo = aTimeRow("2026-03-10", 1200, "active", "Junk", "T1"),
        aTimeRow("2026-03-10", 100, "idle", "Junk", "T2")
    local keepMain, keepScratch = aTimeRow("2026-03-10", 700, "active", keepName, "Main"),
        aTimeRow("2026-03-10", 50, "away", keepName, "Scratch")
    local keepNamedJunk = aTimeRow("2026-03-10", 30, "active", keepName, "Junk")  -- a timeline named like a project
    local tornRow = "2026-03-10,s,e,40,active,Junk"     -- cut short after the project: the Hours page counts it
    local tornLine = "2026-03-10,s,e"                   -- cut short before the seconds: no row at all
    local junkAlone = aTimeRow("2026-03-11", 900, "render", "Junk", "T1")
    local junkRender, keepRender = aRenderRow("2026-03-10", "Junk", "T1"), aRenderRow("2026-03-10", keepName, "Main")

    local delFolder = os.tmpname()
    os.remove(delFolder)
    utils.createDirectory(delFolder)
    local keptFolder = deletedDir(delFolder)
    local febFile, marFile = fileOf(TIME_HEADER, { febJunk, febKeep }),
        fileOf(TIME_HEADER, { junkOne, keepMain, junkTwo, keepScratch, keepNamedJunk, tornLine, tornRow })
    writeFileAtomic(utils.joinPath(delFolder, "2026-02-27_time.csv"), febFile)
    writeFileAtomic(utils.joinPath(delFolder, "2026-03-10_time.csv"), marFile)
    writeFileAtomic(utils.joinPath(delFolder, "2026-03-11_time.csv"), fileOf(TIME_HEADER, { junkAlone }))
    writeFileAtomic(utils.joinPath(delFolder, "2026-03-10_renders.csv"), fileOf(RENDER_HEADER, { junkRender, keepRender }))

    local noTargets = { projects = { Missing = true }, timelines = { Junk = { Missing = true } } }
    local untouched, untouchedErr = deleteLoggedTime(delFolder, nil, nil, noTargets)
    check("deleting something that is not there changes nothing", untouchedErr == nil and untouched.rows == 0
        and untouched.files == 0 and readFile(utils.joinPath(delFolder, "2026-03-10_time.csv")) == marFile
        and not utils.directoryExists(keptFolder), untouchedErr)

    local junkTargets = { projects = { Junk = true }, timelines = {} }
    local gone, goneErr = deleteLoggedTime(delFolder, "2026-03-01", "2026-03-31", junkTargets)
    check("a deleted project: its time rows and render rows in the period, counted by state",
        goneErr == nil and gone.rows == 4 and gone.renderRows == 1 and gone.files == 3
        and gone.seconds.active == 1240 and gone.seconds.idle == 100 and gone.seconds.render == 900
        and loggedSeconds(gone.seconds) == 2240, goneErr or gone.rows)
    check("the other rows stay as the text they were, in their order, a line that is no row among them",
        readFile(utils.joinPath(delFolder, "2026-03-10_time.csv"))
            == fileOf(TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine })
        and readFile(utils.joinPath(delFolder, "2026-03-10_renders.csv")) == fileOf(RENDER_HEADER, { keepRender }))
    check("days outside the period are not touched",
        readFile(utils.joinPath(delFolder, "2026-02-27_time.csv")) == febFile)
    check("a daily file left without rows is removed",
        not utils.fileExists(utils.joinPath(delFolder, "2026-03-11_time.csv")))
    check("deleted rows are kept in the Deleted folder, in files named like the daily ones",
        readFile(utils.joinPath(keptFolder, "2026-03-10_time.csv")) == fileOf(TIME_HEADER, { junkOne, junkTwo, tornRow })
        and readFile(utils.joinPath(keptFolder, "2026-03-11_time.csv")) == fileOf(TIME_HEADER, { junkAlone })
        and readFile(utils.joinPath(keptFolder, "2026-03-10_renders.csv")) == fileOf(RENDER_HEADER, { junkRender }))
    local afterDelete = loadReport(delFolder, nil, nil, nil)
    check("the Hours page and exports never read the Deleted folder", afterDelete ~= nil and afterDelete.days == 2
        and afterDelete.total.active == 600 + 300 + 700 + 30 and afterDelete.total.render == nil
        and exportPreview(delFolder, "all", base).days == 2, afterDelete and afterDelete.total.active)

    local scratchTargets = { projects = {}, timelines = { [keepName] = { Scratch = true } } }
    local oneTimeline, timelineErr = deleteLoggedTime(delFolder, nil, nil, scratchTargets)
    check("a deleted timeline takes only its own time out of its project", timelineErr == nil
        and oneTimeline.rows == 1 and oneTimeline.seconds.away == 50 and oneTimeline.renderRows == 0
        and readFile(utils.joinPath(delFolder, "2026-03-10_time.csv"))
            == fileOf(TIME_HEADER, { keepMain, keepNamedJunk, tornLine }), timelineErr)
    check("a second delete adds to the same file in Deleted, under its one header",
        readFile(utils.joinPath(keptFolder, "2026-03-10_time.csv"))
            == fileOf(TIME_HEADER, { junkOne, junkTwo, tornRow, keepScratch }))
    local noProject = { projects = { [""] = true }, timelines = {} }
    check("time with no project can be a target, a line that is no row never is",
        isDeleteTarget(noProject, parseCsvLine(aTimeRow("2026-03-10", 5, "active", "", "")), "time")
        and not isDeleteTarget(noProject, parseCsvLine(tornLine), "time")
        and not isDeleteTarget(noProject, parseCsvLine("2026-03-10,s,e,60,Complete"), "renders")
        and isDeleteTarget(noProject, parseCsvLine(aRenderRow("2026-03-10", "", "")), "renders"))
    check("a timeline named like a deleted project is not that project",
        not isDeleteTarget(junkTargets, parseCsvLine(keepNamedJunk), "time")
        and isDeleteTarget({ projects = {}, timelines = { [keepName] = { Junk = true } } },
            parseCsvLine(keepNamedJunk), "time"))

    -- No room for the kept rows: the daily file must stay whole
    local blockedFolder = delFolder .. "_blocked"
    utils.createDirectory(blockedFolder)
    writeFileAtomic(utils.joinPath(blockedFolder, "2026-03-10_time.csv"), marFile)
    writeFileAtomic(deletedDir(blockedFolder), "a file where the folder should be")
    local blocked, blockedErr = deleteLoggedTime(blockedFolder, nil, nil, junkTargets)
    check("rows that cannot be kept are not deleted", blockedErr ~= nil and blocked.rows == 0
        and readFile(utils.joinPath(blockedFolder, "2026-03-10_time.csv")) == marFile, blockedErr)

    for _, name in ipairs({ "2026-03-10_time.csv", "2026-03-11_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(keptFolder, name))
    end
    os.remove(keptFolder)
    for _, name in ipairs({ "2026-02-27_time.csv", "2026-03-10_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(delFolder, name))
    end
    os.remove(delFolder)
    os.remove(utils.joinPath(blockedFolder, "2026-03-10_time.csv"))
    os.remove(deletedDir(blockedFolder))
    os.remove(blockedFolder)
    check("the delete test folders are cleaned up", not utils.directoryExists(delFolder)
        and not utils.directoryExists(blockedFolder))

    -- The warning before a delete
    local oneProject = { { label = "Junk", project = "Junk", seconds = { active = 3600, idle = 600 } } }
    check("the warning names one project, its hours and the period",
        deleteWarningText(oneProject, "This month", false) == "Junk\nThis month: 1h 10m logged, 1h 00m of it work.\n\n"
            .. "Kept in the Deleted folder.",
        deleteWarningText(oneProject, "This month", false))
    local longName = { { label = "AB012_260303_SpringOutdoorCampaign_Master", project = "x", seconds = { active = 60 } } }
    local longText = deleteWarningText(longName, "Today", true)
    check("one long name is cut to a line of the dialog, and the open project is called out without its name",
        longText == "AB012_260303_S...ampaign_Master\nToday: 1m logged, all of it work.\n\n"
            .. "Kept in the Deleted folder.\nIt is open in Resolve and starts logging again from zero."
        and #longText:match("^[^\n]*") <= 32, longText)
    local several = { oneProject[1] }
    for index = 1, 7 do
        several[#several + 1] = { label = "Job / Cut " .. index, project = "Job", timeline = "Cut " .. index,
            seconds = { away = 60 } }
    end
    local severalText, severalSeconds = deleteWarningText(several, "All time", true)
    check("several rows: counted and never named, the open one called out",
        severalText == "1 project and 7 timelines, all time\n1h 17m logged, 1h 00m of it work.\n\n"
            .. "Kept in the Deleted folder.\nOne of them is open in Resolve and starts logging again from zero."
        and severalSeconds == 4620, severalText)
    local eight = {}
    for index = 1, 8 do
        eight[index] = { label = "AB0" .. index .. "_A_Long_Project_Name_That_Would_Break_In_Two", project = "P" .. index,
            seconds = { active = 150, away = 495 } }
    end
    local eightText = deleteWarningText(eight, "All time", false)
    local _, eightBreaks = eightText:gsub("\n", "")
    check("eight projects take the same four lines as two",
        eightText == "8 projects, all time\n1h 26m logged, 20m of it work.\n\nKept in the Deleted folder."
        and eightBreaks == 3, eightText)
    check("the warning says when none or all of the time is work",
        deleteWarningText({ several[2] }, "Today", false):find("Today: 1m logged, none of it work.", 1, true) ~= nil
        and deleteWarningText({ { label = "A", seconds = { render = 120 } } }, "Today", false)
            :find("2m logged, all of it work.", 1, true) ~= nil)

    -- What a selection takes
    local rowA = { key = "A", label = "A", seconds = { active = 100 }, children = {
        { key = "A", label = "A", seconds = { active = 60 }, kind = "timeline" },
        { key = "", label = "(no timeline)", seconds = { active = 40 }, kind = "timeline" },
    } }
    local rowNone = { key = "", label = "(no project)", seconds = { idle = 5 }, children = {
        { key = "Cut", label = "Cut", seconds = { idle = 5 }, kind = "timeline" },
    } }
    local restRow = { label = "More projects (3)", seconds = {}, children = {} }
    local mixed = pickDeleteTargets({
        { row = rowNone, rowIndex = 2, child = rowNone.children[1], childIndex = 1 },
        { row = rowA, rowIndex = 1, child = rowA.children[1], childIndex = 1 },
        { row = rowA, rowIndex = 1 },
        { row = restRow, rowIndex = 3 },
    })
    check("a selection in table order: a project covers its own timelines, a folded row is left alone",
        mixed.targets.projects.A == true and mixed.targets.timelines.A == nil
        and mixed.targets.timelines[""].Cut == true and #mixed.list == 2 and mixed.list[1].label == "A"
        and mixed.list[1].timeline == nil and mixed.list[2].label == "(no project) / Cut"
        and mixed.list[2].timeline == "Cut" and mixed.folded == 1, #mixed.list)
    local timelineOnly = pickDeleteTargets({ { row = rowA, rowIndex = 1, child = rowA.children[1], childIndex = 1 } })
    check("a timeline named like its project takes the timeline, not the project",
        timelineOnly.targets.projects.A == nil and timelineOnly.targets.timelines.A.A == true
        and #timelineOnly.list == 1 and timelineOnly.list[1].label == "A / A")
    local unnamed = pickDeleteTargets({ { row = rowA, rowIndex = 1, child = rowA.children[2], childIndex = 2 } })
    check("time with no timeline can be taken on its own", unnamed.targets.timelines.A[""] == true
        and unnamed.list[1].timeline == "")

    -- The whole delete as the window runs it, here with logging off
    local runFolder = os.tmpname()
    os.remove(runFolder)
    utils.createDirectory(runFolder)
    local runDay = utils.joinPath(runFolder, "2026-03-10_time.csv")
    writeFileAtomic(runDay, marFile)
    local noLogger = {
        dataDir = runFolder .. "_data", heartbeat = runFolder .. "_data/time_tracker_heartbeat",
        journal = runFolder .. "_data/time_tracker_state.json", stop = runFolder .. "_data/time_tracker_stop",
        log = runFolder .. "_window.log",
    }
    local runHook = runFolder .. "_hook"
    local junkPlaced = { { row = { key = "Junk", label = "Junk", seconds = { active = 1240, idle = 100 },
        children = {} }, rowIndex = 1 } }
    local function neverAsked()
        error("the warning was shown")
    end
    local askedText = nil
    local cancelled = deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced, function(text)
        askedText = text
        return false
    end)
    check("a cancelled delete touches nothing",
        tostring(askedText):find("Junk\nAll time: 22m logged, 20m of it work.", 1, true) == 1
        and next(cancelled) == nil and readFile(runDay) == marFile, askedText)
    local confirmedRun = deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced,
        function() return true end)
    check("a confirmed delete takes the time and says how much", confirmedRun.changed == true
        and confirmedRun.note == "Deleted 22m. The rows are in the Deleted folder." and #confirmedRun.problems == 0
        and readFile(runDay) == fileOf(TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine })
        and not utils.fileExists(noLogger.stop), confirmedRun.note)
    local repeated = deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced,
        function() return true end)
    check("time that is no longer in the files: said so, no error",
        repeated.note == "Nothing was deleted: that time was not in the log files." and #repeated.problems == 0)
    local foldedOnly = deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time",
        { { row = restRow, rowIndex = 1 } }, neverAsked)
    check("a folded row alone gets a hint and no warning", not foldedOnly.changed
        and foldedOnly.note == "That row stands for several projects and cannot be deleted as one.")
    check("nothing selected, nothing said",
        next(deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", {}, neverAsked)) == nil)

    local otherData = runFolder .. "_other"
    utils.createDirectory(otherData)
    writeFileAtomic(runHook, buildHookContent({
        scriptPath = otherData .. "/time_tracker.lua", dataDir = otherData,
        heartbeat = otherData .. "/time_tracker_heartbeat", lock = otherData .. "/time_tracker.lock",
        bootLog = otherData .. "/time_tracker_boot.log",
    }, runHook))
    local keepPlaced = { { row = { key = keepName, label = keepName, seconds = { active = 730 }, children = {} },
        rowIndex = 1 } }
    local refusedRun = deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", keepPlaced, neverAsked)
    check("logging from another copy: refused before anything is asked or touched", refusedRun.refused ~= nil
        and not refusedRun.changed
        and readFile(runDay) == fileOf(TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine }))

    local windowLog = readFile(noLogger.log) or ""
    check("the log keeps what the window was asked to delete and what came of it",
        windowLog:find("  Window: delete cancelled: Junk\n", 1, true) ~= nil
        and windowLog:find("  Window: deleted 22m from all time, 3 time row(s) and 0 render row(s) in 1 file(s): Junk\n",
            1, true) ~= nil
        and windowLog:find("  Window: deleted nothing from all time, 0 time row(s)", 1, true) ~= nil
        and windowLog:find("  Window: delete refused, logging runs from another copy: " .. keepName .. "\n", 1, true)
            ~= nil, windowLog)
    logFromWindow({}, "no log file named: nothing written, nothing raised")
    os.remove(noLogger.log)
    os.remove(runHook)
    os.remove(otherData)
    os.remove(utils.joinPath(deletedDir(runFolder), "2026-03-10_time.csv"))
    os.remove(deletedDir(runFolder))
    os.remove(runDay)
    os.remove(runFolder)
    check("the delete run folders are cleaned up", not utils.directoryExists(runFolder)
        and not utils.directoryExists(otherData) and not utils.fileExists(runHook))

    -- Merging: rows take one project name, the rows as they were are kept
    local quotedOld = 'Old, "Name" 2'   -- an old name that needs quoting
    local oldFeb = aTimeRow("2026-02-27", 600, "active", "Old Name", "T1")
    local oldMar = aTimeRow("2026-03-10", 100, "idle", quotedOld, "T2")
    local newMar = aTimeRow("2026-03-10", 700, "active", "New Name", "T1")
    local otherMar = aTimeRow("2026-03-10", 50, "away", keepName, "Scratch")
    local oldRender = aRenderRow("2026-03-10", "Old Name", "T1")
    local mergeFolder = os.tmpname()
    os.remove(mergeFolder)
    utils.createDirectory(mergeFolder)
    local mergeKept = mergedDir(mergeFolder)
    local mergeFeb = utils.joinPath(mergeFolder, "2026-02-27_time.csv")
    local mergeMar = utils.joinPath(mergeFolder, "2026-03-10_time.csv")
    local mergeRenders = utils.joinPath(mergeFolder, "2026-03-10_renders.csv")
    writeFileAtomic(mergeFeb, fileOf(TIME_HEADER, { oldFeb }))
    writeFileAtomic(mergeMar, fileOf(TIME_HEADER, { oldMar, newMar, otherMar, tornLine }))
    writeFileAtomic(mergeRenders, fileOf(RENDER_HEADER, { oldRender, keepRender }))
    local oneRecord = { "Old Name", quotedOld, "New Name" }

    check("the name logged last is the one in the latest row",
        latestProject(mergeFolder, oneRecord, nil) == "New Name"
        and latestProject(mergeFolder, { "Old Name", quotedOld }, nil) == quotedOld,
        latestProject(mergeFolder, oneRecord, nil))
    check("the project the logger is in right now counts as the latest; names never logged fall back to the first",
        latestProject(mergeFolder, oneRecord, { lastT = base + 600,
            span = { start = base, state = "active", project = "Old Name", timeline = "T", page = "edit" } }) == "Old Name"
        and latestProject(mergeFolder, { "Never", "Logged" }, nil) == "Never")

    local merged, mergeErr = mergeLoggedTime(mergeFolder, oneRecord, "New Name")
    check("a merge renames the other names' time rows and render rows, in every daily file",
        mergeErr == nil and merged.rows == 2 and merged.renderRows == 1 and merged.files == 3
        and merged.seconds.active == 600 and merged.seconds.idle == 100, mergeErr or merged.rows)
    check("renamed rows keep their place and all but the name; the other rows keep their exact text",
        readFile(mergeFeb) == fileOf(TIME_HEADER, { aTimeRow("2026-02-27", 600, "active", "New Name", "T1") })
        and readFile(mergeMar) == fileOf(TIME_HEADER,
            { aTimeRow("2026-03-10", 100, "idle", "New Name", "T2"), newMar, otherMar, tornLine })
        and readFile(mergeRenders) == fileOf(RENDER_HEADER, { aRenderRow("2026-03-10", "New Name", "T1"), keepRender }),
        readFile(mergeMar))
    check("the rows as they were are kept in the Merged folder, in files named like the daily ones",
        readFile(utils.joinPath(mergeKept, "2026-02-27_time.csv")) == fileOf(TIME_HEADER, { oldFeb })
        and readFile(utils.joinPath(mergeKept, "2026-03-10_time.csv")) == fileOf(TIME_HEADER, { oldMar })
        and readFile(utils.joinPath(mergeKept, "2026-03-10_renders.csv")) == fileOf(RENDER_HEADER, { oldRender }))
    local afterMerge = reportView(loadReport(mergeFolder, nil, nil, nil), "project")
    check("the merged project is one record, from its first day on, and Merged is never read",
        #afterMerge.rows == 2 and afterMerge.rows[1].key == "New Name" and afterMerge.rows[1].seconds.active == 1300
        and afterMerge.rows[1].seconds.idle == 100 and afterMerge.rows[1].first == "2026-02-27", #afterMerge.rows)

    local again, againErr = mergeLoggedTime(mergeFolder, { "New Name", keepName }, keepName)
    check("a name that needs quoting goes in as a CSV field, and a second merge adds to the Merged files",
        againErr == nil and again.rows == 3 and again.renderRows == 1
        and readFile(mergeMar) == fileOf(TIME_HEADER, { aTimeRow("2026-03-10", 100, "idle", keepName, "T2"),
            aTimeRow("2026-03-10", 700, "active", keepName, "T1"), otherMar, tornLine })
        and readFile(utils.joinPath(mergeKept, "2026-03-10_time.csv")) == fileOf(TIME_HEADER,
            { oldMar, aTimeRow("2026-03-10", 100, "idle", "New Name", "T2"), newMar }), againErr or again.rows)
    check("names without rows are nothing to merge",
        (mergeLoggedTime(mergeFolder, { "Nobody", "No one" }, "Nobody")).files == 0)
    check("the merge dialog counts the projects and says where their rows are kept",
        mergeWarningText({ "A", "B" }) == "2 projects become one, in every period.\n\n"
            .. "The rows as they were are kept in the Merged folder.",
        mergeWarningText({ "A", "B" }))

    -- The whole merge as the window runs it, with logging off
    local mergePaths = {
        dataDir = mergeFolder .. "_data", heartbeat = mergeFolder .. "_data/time_tracker_heartbeat",
        journal = mergeFolder .. "_data/time_tracker_state.json", stop = mergeFolder .. "_data/time_tracker_stop",
        log = mergeFolder .. "_window.log",
    }
    local mergeHook = mergeFolder .. "_hook"
    local function projectPlace(name, index)
        return { row = { key = name, label = name, seconds = {}, children = {} }, rowIndex = index }
    end
    local twoPlaced = {
        projectPlace(keepName, 2), projectPlace("Extra", 1),
        { row = restRow, rowIndex = 3 },
        { row = rowA, rowIndex = 4, child = rowA.children[1], childIndex = 1 },
    }
    local mergeText, mergeDefault = nil, nil
    local cancelledMerge = mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function(text, name)
        mergeText, mergeDefault = text, name
        return nil
    end)
    check("the merge dialog opens with the name logged last; cancelled, nothing changes",
        next(cancelledMerge) == nil and mergeDefault == keepName
        and tostring(mergeText):find("2 projects become one, in every period.\n", 1, true) == 1
        and (readFile(mergeMar) or ""):find("Final", 1, true) == nil, mergeDefault)
    local unnamedMerge = mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function() return "   " end)
    check("no name typed, nothing merged", not unnamedMerge.changed
        and unnamedMerge.note == "Type the name to merge under. Nothing was merged.")
    local mergedRun = mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function() return "  Final\tCut " end)
    check("a typed name is tidied and every selected project goes under it", mergedRun.changed == true
        and #mergedRun.problems == 0
        and mergedRun.note == "Merged 2 projects into Final Cut. The rows as they were are in the Merged folder."
        and readFile(mergeFeb) == fileOf(TIME_HEADER, { aTimeRow("2026-02-27", 600, "active", "Final Cut", "T1") })
        and not utils.fileExists(mergePaths.stop), mergedRun.note)
    check("one project, with timelines and folded rows around it, is nothing to merge",
        mergePlaced(mergePaths, mergeHook, mergeFolder, { twoPlaced[1], twoPlaced[3], twoPlaced[4] }, neverAsked).note
            == "Select two or more projects to merge.")

    local mergeOther = mergeFolder .. "_other"
    utils.createDirectory(mergeOther)
    writeFileAtomic(mergeHook, buildHookContent({
        scriptPath = mergeOther .. "/time_tracker.lua", dataDir = mergeOther,
        heartbeat = mergeOther .. "/time_tracker_heartbeat", lock = mergeOther .. "/time_tracker.lock",
        bootLog = mergeOther .. "/time_tracker_boot.log",
    }, mergeHook))
    check("logging from another copy: the merge is refused before anything is asked",
        mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, neverAsked).refused ~= nil)
    local mergeLog = readFile(mergePaths.log) or ""
    check("the log keeps what was merged into what",
        mergeLog:find("  Window: merge cancelled: Extra, " .. keepName .. "\n", 1, true) ~= nil
        and mergeLog:find("  Window: merged into Final Cut, 4 time row(s) and 2 render row(s) in 3 file(s): Extra, "
            .. keepName .. "\n", 1, true) ~= nil
        and mergeLog:find("  Window: merge refused, logging runs from another copy: ", 1, true) ~= nil, mergeLog)

    os.remove(mergePaths.log)
    os.remove(mergeHook)
    os.remove(mergeOther)
    for _, name in ipairs({ "2026-02-27_time.csv", "2026-03-10_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(mergeKept, name))
        os.remove(utils.joinPath(mergeFolder, name))
    end
    os.remove(mergeKept)
    os.remove(mergeFolder)
    check("the merge test folders are cleaned up", not utils.directoryExists(mergeFolder)
        and not utils.directoryExists(mergeOther) and not utils.fileExists(mergeHook))

    -- The stop file: a stop stays, a pause runs out
    local stopFile = os.tmpname()
    local stopPaths = { stop = stopFile }
    local function stopFileWith(text)
        writeFileAtomic(stopFile, text)
        return stopRequest(stopPaths)
    end
    check("a stop is a stop however old it is", stopFileWith("100\n") == "stop" and readFile(stopFile) ~= nil
        and stopFileWith("") == "stop")
    check("a fresh pause is a pause", stopFileWith(os.time() .. " pause\n") == "pause"
        and readFile(stopFile) ~= nil)
    check("a pause left behind runs out and is cleared",
        stopFileWith((os.time() - CONFIG.PAUSE_EXPIRES_S - 5) .. " pause\n") == nil and readFile(stopFile) == nil)
    check("no stop file, nothing asked", stopRequest(stopPaths) == nil)
    os.remove(stopFile)

    checkPauseAndColumns(check)
    checkPagesAndShares(check)
    if WIN then
        WIN.selfTest(check)
    end
    os.remove = plainRemove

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

local mode = (type(arg) == "table" and type(arg[1]) == "string") and arg[1] or ""

local PATHS, pathErr = buildPaths()
local osName = detectOS()

if mode == "run" then
    -- Headless logger: no console header, everything goes to the log file
    if not PATHS or (osName ~= "mac" and not WIN) then
        print(utils.STATUS.ERROR .. " " .. (pathErr or CONFIG.UNSUPPORTED_MESSAGE))
        return
    end
    if WIN then
        -- One logger at a time. The Mac's lockf wrapper decides that before
        -- the logger starts; here the logger takes the mutex itself, waiting
        -- as many seconds as its third argument says, and one that does not
        -- get it ends without a word (the hook asks on every script run).
        if WIN.claim(PATHS, tonumber(arg[3]) or 0) then
            -- An error on the way would be lost with no console to show it:
            -- it goes where the Mac's shell redirect puts it. (The logger's
            -- own os.exit arrives here too, see finish in runLogger.)
            local ran, failure = xpcall(function() runLogger(PATHS) end, debug.traceback)
            if not ran and not PATHS.leaving then
                local boot = io.open(PATHS.bootLog, "ab")
                if boot then
                    boot:write(os.date("%Y-%m-%d %H:%M:%S"), "  ", tostring(failure), "\n")
                    boot:close()
                end
            end
            WIN.letGo(PATHS)    -- done with the files: a window waiting for the mutex has it now, not at process end
        end
        if arg[2] == "child" then
            os.exit(0)  -- skip fuscript's slow teardown
        end
        return
    end
    runLogger(PATHS)
    return
end

-- For the self-test on Windows only: stands in for a logger that is alive
-- and says nothing. Takes the mutex, keeps the file named by the second
-- argument open if there is one, and stays until time_tracker_release
-- appears in the data folder (a minute at most).
if mode == "holdlock" then
    if WIN and PATHS and WIN.claim(PATHS, 0) then
        local kept = type(arg[2]) == "string" and arg[2] ~= "" and io.open(arg[2], "rb") or nil
        local holding = io.open(PATHS.dataDir .. "/time_tracker_holding", "wb")
        if holding then
            holding:close()
        end
        for _ = 1, 600 do
            if utils.fileExists(PATHS.dataDir .. "/time_tracker_release") then
                break
            end
            utils.sleep(0.1)
        end
        if kept then
            kept:close()
        end
        os.remove(PATHS.dataDir .. "/time_tracker_holding")
    end
    os.exit(0)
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
    if osName ~= "mac" and not WIN then
        utils.printError(CONFIG.UNSUPPORTED_MESSAGE)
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
if osName ~= "mac" and not WIN then
    utils.printError(CONFIG.UNSUPPORTED_MESSAGE)
    utils.showErrorDialog(ctx.ui, ctx.dispatcher, CONFIG.UNSUPPORTED_MESSAGE, SCRIPT_INFO.NAME)
    return
end

if not PATHS then
    utils.printError(pathErr or "Could not locate this script on disk.")
    return
end

runDialog(ctx, PATHS)
