-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    core.lua - Time Tracker: what every other part builds on

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    The constants, the paths, the file and text helpers, the Windows system
    calls (WIN), the settings, the span engine and the writing of the daily
    files.
--]]

-- The library is fetched through another name for require, on purpose. The
-- bundler places a module where it first meets require("..."), so a
-- require("ResolveKit") in this file would put the library ahead of this
-- script's other modules in the built script, and the all-in-one installer
-- stores the library once only while it is the END of every built script.
-- The entry script names the library, which is what bundles it. The other
-- Time Tracker files take it from here, as Core.utils.
local fromBundle = require
local utils = fromBundle("ResolveKit")

-- ============================================================================
-- CONFIG
-- ============================================================================

local CONFIG = {
    -- The window. Sizes are those of its content: Resolve puts 10 px around
    -- a window's content, so on screen the window is 20 px wider and taller.
    DIALOG_WIDTH = 620,             -- the smallest width (640 on screen), which the window also opens at
    DIALOG_MIN_HEIGHT = 580,        -- ...and the smallest height (600 on screen). It has no largest size.
    DIALOG_PADDING = 28,            -- between the content's edge and the pages, and between the blocks of a page
    COLUMN_WIDTH = 524,             -- First run: the width of its content, in the middle of a window of any width
    SETTINGS_DIALOG_WIDTH = 456,    -- the Settings window, which has one size (476 x 470 on screen) and no footer.
    SETTINGS_DIALOG_HEIGHT = 450,   -- It is taller only while its status box has more to say than two lines.
    EXPORT_DIALOG_WIDTH = 500,      -- the Export window, likewise (520 x 500 on screen)
    EXPORT_DIALOG_HEIGHT = 480,
    RANGE_LABEL_WIDTH = 204,        -- the days between the two arrows; fixed, so the arrows never move
    UNIT_MENU_WIDTH = 88,           -- the menu after them: as wide as its longest entry needs (see popupStyle)
    REPORT_TREE_HEIGHT = 200,       -- the height the table is measured at (it takes what the window has left)
    REPORT_TREE_MIN_HEIGHT = 150,   -- ...and the least it is left with: the alert above it and the bar for the
                                    -- selected rows under it take their height from it
    REPORT_COLUMN_WIDTHS = {        -- Table: the widths the hours columns start with
        work = 66, active = 66, render = 66, idle = 58, away = 72,
    },
    REPORT_STARTED_WIDTH = 86,      -- Table: width of the Started column, when it shows
    REPORT_EDGE_WIDTH = 24,         -- Table: what the table's frame and scroll bar take of its width
    REPORT_NAME_MIN_WIDTH = 80,     -- Table: the least the name column is given
    REPORT_SPARE_MIN_WIDTH = 48,    -- Table: the least empty space after the columns that gets a column of its own
                                    -- (see reportLayout); no less than the narrowest the table lets a column be
    REPORT_COLUMN_MIN_WIDTH = 24,   -- Table: a remembered column width is kept between these two
    REPORT_COLUMN_MAX_WIDTH = 2000,
    REPORT_MAX_ROWS = 200,          -- Table: rows listed before the rest is folded into one
    REPORT_ROW_HEIGHT = 24,         -- Table: height of a row of the table, set through its style sheet
    REPORT_HEADER_HEIGHT = 26,      -- ...and of its headings
    REPORT_FRAME_SIZE = 2,          -- ...and what its border takes of its height, and of its width
    BREAKDOWN_PAGES = 3,            -- pages named in the bar under the total before the rest is "Other"

    POLL_S = 5,                     -- logger sample interval
    STOP_CHECK_S = 0.1,             -- between samples the logger looks for a stop or a pause this often
    PAUSE_CHECK_S = 0.05,           -- ...and while a pause lasts, both sides look this often
    SILENT_WAIT_S = 2,              -- Windows: a logger with no fresh heartbeat gets this long to answer
    CHECKPOINT_S = 900,             -- flush an unchanged span to the CSV this often
    GAP_S = 120,                    -- unexplained hole between polls: credit nothing
    WAKE_INPUT_SLACK_S = 2,         -- input this close before a wake counts as "since the wake"
    QUIET_S = 15,                   -- no API calls this long after a project closes or a quit begins
    LAUNCH_QUIET_S = 15,            -- Windows: nor this long after Resolve's launch started the logger (see runLogger)
    HEARTBEAT_FRESH_S = 20,         -- heartbeat younger than this = logger alive
    HUNG_AFTER_S = 90,              -- heartbeat older than this = kill before respawn
    PAUSE_EXPIRES_S = 120,          -- a pause older than this, with no window at work on the files, was left by one that died
    PAUSE_REFRESH_S = 30,           -- a window still at work writes its pause again this often
    LOG_MAX_BYTES = 262144,
    MAX_PENDING_ROWS = 5000,        -- rows kept in memory once neither the log folder nor the data folder took them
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
    OWN_README = "Time Tracker README.md",  -- inside the log folder: the guide's name beside a README of the user's own
    DIALOG_MAX_NAMES = 6,                   -- names in the log line of a delete or a merge before "and N more"

    -- macOS, and Windows when its side of this script loaded (WIN)
    UNSUPPORTED_MESSAGE = "Time Tracker works on macOS and Windows only.",
}

-- The three characters of the window that are not ASCII, written as their
-- UTF-8 bytes so that the source stays ASCII. They are plain punctuation,
-- which every text font has; should a platform show boxes for them, this is
-- the one place to put "-", "<" and ">" back.
local GLYPHS = {
    DASH = "\226\128\147",      -- an en dash: between two days, and for nothing in a cell of the table
    PREVIOUS = "\226\128\185",  -- a single left angle quote: the arrow to the period before
    NEXT = "\226\128\186",      -- ...and to the period after
    -- What goes in front of a time in the table to make it sort (see
    -- cellDuration in dialog.lua). It has to count when texts are compared
    -- and should not be seen: a hair space, the thinnest space there is,
    -- where it is known to count (macOS), a plain space elsewhere.
    TIME_PAD = utils.IS_MACOS and "\226\128\138" or " ",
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

- Rows never overlap. The one exception: when the computer's clock is set
  back while Resolve is open, the rows before and after it can share clock
  time. Their seconds are still right.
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
| note | estimated (start derived from the reported time), partial (logging began mid-render), interrupted (an Unlisted render that was cut short) or the error text of a failed job |

Interrupted means the render ended without a final status, for example
because Resolve or the logger stopped during it. Unlisted means a render ran
with no matching job in the render queue, for example a Quick Export.

Render time is also present in the time file as state render. Do not add the
two files together.

## Exported files

Written by Export CSV in the Time Tracker window, into a folder chosen at
export. An export covers one period (a day, a week, a month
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

Time deleted in the Time Tracker window is moved here, into files named like
the daily files it came from. Nothing reads this folder: the window and
exports leave it out. To put time back, quit Resolve and move
the lines into the daily file of the same name. The folder can be emptied at
any time.

## Merged

When projects are merged in the Time Tracker window, their rows take one
project name. The rows as they were before are copied here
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
-- (LuaJIT gives a file 200 local variables at script level, 196 once the
-- build has wrapped the file in a function with four parameters of its own,
-- and gives one function 60 upvalues. A name too many and the built script
-- does not load, although the source still does. The Windows side lives in
-- one table, WIN, with its paths written out where they are used, so it
-- costs one name.)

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
        windowLock = dataDir .. "/time_tracker_window.lock",
        editLock = dataDir .. "/time_tracker_edit.lock",
        held = dataDir .. "/held",
        stop = dataDir .. "/time_tracker_stop",
        log = dataDir .. "/time_tracker.log",
        bootLog = dataDir .. "/time_tracker_boot.log",
    }, nil
end

-- ============================================================================
-- FILE & TEXT HELPERS
-- ============================================================================

-- The whole of a file. When it cannot be had: nil, why, and the system's
-- number for the error on opening it (2: there is no such file), so that a
-- file that is not there can be told from one that could not be read.
local function readFile(path)
    local f, openErr, code = io.open(path, "rb")
    if not f then
        return nil, openErr, code
    end
    local content, readErr = f:read("*a")
    f:close()
    if not content then
        return nil, readErr or "could not be read"
    end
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
        -- which: nil for the logger's mutex, "window" for the one that keeps
        -- this copy to a single window, "edit" for the one a window holds
        -- while it changes the daily files (see the locks further down).
        function WIN.mutexName(P, which)
            local text, hash = P.dataDir:lower():gsub("\\", "/"), 5381
            for i = 1, #text do
                hash = (hash * 33 + text:byte(i)) % 4294967296
            end
            local kind = which == "window" and "Window." or which == "edit" and "Edit." or ""
            return string.format("Local\\EditorScripts.TimeTracker.%s%08x", kind, hash)
        end

        local owned = {}    -- mutex name -> its handle, while this process owns it

        -- Take this copy's mutex, waiting up to waitSeconds for it (not at
        -- all when left out). True when this process owns it afterwards: no
        -- logger is alive then, and none can start until WIN.letGo.
        function WIN.claim(P, waitSeconds, which)
            local name = WIN.mutexName(P, which)
            if owned[name] then
                return true
            end
            local handle = C.CreateMutexA(nil, 0, name)
            if handle == nil then
                return false, "unavailable"     -- Windows gave no mutex: nobody else has it either
            end
            local result = tonumber(C.WaitForSingleObject(handle, math.floor((waitSeconds or 0) * 1000)))
            if result == 0 or result == 0x80 then   -- 0x80: its last owner ended without letting go
                owned[name] = handle
                return true
            end
            C.CloseHandle(handle)
            return false
        end

        function WIN.letGo(P, which)
            local name = WIN.mutexName(P, which)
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

        -- Whether Resolve.exe itself started this process. True of the
        -- logger the startup hook starts as Resolve launches, where the hook
        -- runs inside Resolve; a hook that runs with a script starts the
        -- logger from that script's own process.
        function WIN.startedByResolve()
            local snapshot = C.CreateToolhelp32Snapshot(2, 0)    -- TH32CS_SNAPPROCESS
            if snapshot == nil or tonumber(ffi.cast("intptr_t", snapshot)) == -1 then
                return false
            end
            local entry = ffi.new("TT_PROCESSENTRY32")
            entry.dwSize = ffi.sizeof(entry)
            local mine, parent, resolves = WIN.pid(), nil, {}
            local more = C.Process32First(snapshot, entry)
            while more ~= 0 do
                local pid = tonumber(entry.th32ProcessID)
                if pid == mine then
                    parent = tonumber(entry.th32ParentProcessID)
                end
                if ffi.string(entry.szExeFile):lower() == "resolve.exe" then
                    resolves[pid] = true
                end
                more = C.Process32Next(snapshot, entry)
            end
            C.CloseHandle(snapshot)
            return parent ~= nil and resolves[parent] == true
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

-- ============================================================================
-- LOCKS
-- Who may write. A copy of the script has three locks: the logger's, held
-- by the logger for as long as it runs and by the window while it changes
-- the daily files or the journal with no logger alive; the window's, which
-- keeps the copy to one window; and the edit lock, which a window holds from
-- before it asks a running logger to step aside until its change to the
-- daily files is done, so that the logger can tell a change that takes long
-- from a pause that was left behind (see stopRequest in logger.lua). On
-- Windows they are the named mutexes above. On the Mac they are files locked
-- with flock, which is also what the lockf around the logger takes (see
-- spawnCommand in logger.lua), so the two see each other. Either kind is let
-- go of by the system when its process ends, however it ends.
-- ============================================================================

-- The Mac's side: nil elsewhere, and where LuaJIT's ffi is not to be had
local macLock = nil
if detectOS() == "mac" then
    local loaded, ffi = pcall(require, "ffi")
    if loaded and pcall(ffi.cdef, "int open(const char*, int, ...); int flock(int, int); int close(int);") then
        local held = {}     -- lock file -> its descriptor, while this process holds the lock
        macLock = {}

        -- True, or false and why: "taken" by another process, or
        -- "unavailable" when the lock file itself cannot be opened (a data
        -- folder that is missing or cannot be written to)
        function macLock.claim(path)
            if held[path] then
                return true
            end
            -- Read and write, made when it is not there, and closed in any
            -- program this process starts: a logger started from the window
            -- would otherwise carry the window's locks for its whole life
            local fd = ffi.C.open(path, 0x01000202, ffi.cast("int", 420))   -- O_RDWR, O_CREAT, O_CLOEXEC; mode 644
            if fd < 0 then
                return false, "unavailable"
            end
            if ffi.C.flock(fd, 6) ~= 0 then     -- LOCK_EX and LOCK_NB: taken, or not at all
                ffi.C.close(fd)
                return false, "taken"
            end
            held[path] = fd
            return true
        end

        function macLock.letGo(path)
            if held[path] then
                ffi.C.close(held[path])
                held[path] = nil
            end
        end
    end
end

-- Whether a lock can be asked at all. Without one (a Mac without ffi) a
-- logger counts as gone when its heartbeat is old, and a second window opens.
local LOCKS = WIN ~= nil or macLock ~= nil

-- The Mac's lock file for a lock of this copy (which: as for claim)
local function lockFile(P, which)
    if which == "window" then
        return P.windowLock or (P.dataDir .. "/time_tracker_window.lock")
    elseif which == "edit" then
        return P.editLock or (P.dataDir .. "/time_tracker_edit.lock")
    end
    return P.lock or (P.dataDir .. "/time_tracker.lock")
end

-- Take a lock of this copy, waiting up to waitSeconds for it (not at all
-- when left out). which: nil for the logger's, "window" for the window's,
-- "edit" for the edit lock.
-- True when this process holds it afterwards, until letGo: for the logger's
-- lock, no logger is alive then and none can start. False when it does not,
-- with "unavailable" as a second value when that is not because another
-- process has it: the lock itself could not be had (the data folder is
-- missing or cannot be written to).
local function claim(P, which, waitSeconds)
    if WIN then
        return WIN.claim(P, waitSeconds, which)
    end
    if not macLock then
        return true
    end
    local path = lockFile(P, which)
    local waited = 0
    while true do
        local mine, why = macLock.claim(path)
        if mine then
            return true
        end
        if why == "unavailable" or waited >= (waitSeconds or 0) then
            return false, why
        end
        utils.sleep(0.05)
        waited = waited + 0.05
    end
end

local function letGo(P, which)
    if WIN then
        WIN.letGo(P, which)
    elseif macLock then
        macLock.letGo(lockFile(P, which))
    end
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
-- It counts and cuts characters, not bytes: a name in another script than
-- the Latin one takes two to four bytes a character, and a cut inside one
-- would leave half a character at either side of the dots.
local function shortenMiddle(text, maxChars)
    if #text <= maxChars then
        return text     -- no more bytes than that, so no more characters either
    end
    local starts = {}   -- the byte each character starts at, and one past the end
    for index = 1, #text do
        local byte = text:byte(index)
        if byte < 0x80 or byte >= 0xC0 then     -- not a byte from the inside of a character
            starts[#starts + 1] = index
        end
    end
    local count = #starts
    starts[count + 1] = #text + 1
    if count <= maxChars then
        return text
    end
    local keep = math.floor((maxChars - 3) / 2)
    return text:sub(1, starts[keep + 1] - 1) .. "..." .. text:sub(starts[count - keep + 1])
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
    local columns = type(raw.showColumns) == "table" and raw.showColumns or {}
    local unders = type(raw.reportUnder) == "table" and raw.reportUnder or {}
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
        reportUnit = text(raw.reportUnit),          -- the table: day, week, month or all, and the grouping last shown
        reportGroup = text(raw.reportGroup),
        reportUnder = {                             -- ...and what the rows of each grouping open into (empty: the
            -- grouping's own choice, see Report.levelUnder). Projects had the choice first, under another name.
            project = text(unders.project ~= nil and unders.project or raw.reportDetail),
            day = text(unders.day), page = text(unders.page),
        },
        hideUnderMinutes = hide,                    -- Table: projects with less working time are left out
        showColumns = {                             -- Table: the columns the table has beside the names and Work.
            started = columns.started ~= false,     -- Idle and Away are left out until asked for.
            active = columns.active ~= false, render = columns.render ~= false,
            idle = columns.idle == true, away = columns.away == true,
        },
        exportDir = text(raw.exportDir),            -- the folder the last export went to
        reportSort = {                              -- Table: the sort last used, one per grouping
            project = text(sorts.project), day = text(sorts.day), page = text(sorts.page),
        },
        windowWidth = pixels(raw.windowWidth),      -- the size the window was left at; 0: its normal size
        windowHeight = pixels(raw.windowHeight),
        columnWidths = {                            -- Table: the column widths the table was left with
            name = columnWidth(widths.name),        -- (see reportLayout); 0: the normal width
            started = columnWidth(widths.started),
            work = columnWidth(widths.work), active = columnWidth(widths.active),
            render = columnWidth(widths.render), idle = columnWidth(widths.idle),
            away = columnWidth(widths.away),
        },
    }
end

-- The log folder used until another one is chosen in the Settings window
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

-- Returns true, or nil and why: the logger reads the options from this file,
-- so a setting that was not saved is one it does not have
local function savePrefs(prefs)
    local settings = utils.loadSettings() or {}
    settings[SETTINGS_KEY] = prefs
    local saved, err = utils.saveSettings(settings)
    if not saved then
        utils.printWarning("Could not save preferences: " .. tostring(err))
        return nil, tostring(err or "unknown error")
    end
    return true, nil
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

    -- A stretch of the open span that is over. It is cut at every midnight
    -- inside it: every daily file stands alone.
    local function emit(startT, endT, reason)
        local midnight = nextMidnight(startT)
        while midnight < endT do
            rows[#rows + 1] = closedRow(E.span, startT, midnight, "midnight")
            startT = midnight
            midnight = nextMidnight(midnight)
        end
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

    -- 5. Change of state, project, timeline or page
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

    -- 6. Midnight: the span is written up to it and goes on in the new day.
    -- An active span waits with that until there was input after midnight:
    -- as at a checkpoint, it is only committed up to the last input, because
    -- the time since then turns out to be idle when no more input comes, and
    -- idle is backdated to the last input (step 5, which then gives the
    -- minutes before midnight to the day they belong to). So for at most the
    -- idle threshold the open span can reach back over midnight.
    local midnight = nextMidnight(E.span.start)
    while midnight <= t and not (E.span.state == "active" and E.lastActivity < midnight) do
        emit(E.span.start, midnight, "midnight")
        E.span.start = midnight
        midnight = nextMidnight(midnight)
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

-- Append one line, writing the header for a new file.
-- A crash in the middle of a write can leave the file ending in a line that
-- was cut short. When that is the beginning of the line to write now (the
-- same row: cut off, or whole but for its line break), it is taken out
-- first, so that the row is there once and not once and a half. Any other
-- unfinished line is kept, on a line of its own.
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
    if needNewline then
        local content, readErr = readFile(path)
        if not content then
            return nil, "Could not read " .. path .. ": " .. tostring(readErr)
        end
        local cutShort = content:match("[^\n]*$")
        local kept = nil
        if cutShort == content and (header .. "\n" .. line):sub(1, #content) == content then
            kept = ""       -- a new file that got no further than part of its first write
        elseif line:sub(1, #cutShort) == cutShort then
            kept = content:sub(1, #content - #cutShort)
        end
        if kept then
            local rewritten, rewriteErr = writeFileAtomic(path, kept)
            if not rewritten then
                return nil, "Could not rewrite " .. path .. ": " .. tostring(rewriteErr)
            end
            needHeader, needNewline = kept == "", false
        end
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

-- Whether a README in a log folder is the guide this script wrote: its
-- first line is the guide's heading and nothing more, or the file is empty
-- (the guide's first write got no further). A heading that only begins like
-- the guide's ("# Resolve time logs for our team") is somebody else's.
local function isOwnGuide(text)
    return text == "" or text:match("^[^\r\n]*") == README_TEXT:match("^[^\n]*")
end

-- Keep the guide to the files in step with this version of the script. It
-- is README.md where the folder has none, or has ours (see isOwnGuide). Any
-- folder can be chosen as the log folder, one with a README of its own too:
-- that file is never opened for writing, and the guide goes beside it under
-- a name of its own. A file of that name which is not ours is left alone
-- just the same: the folder then gets no guide, and both files stay as they
-- are. A file that is there and cannot be read is not known to be ours.
-- Opening the guide for append first proves the folder is writable. Returns
-- true or nil, error.
local function ensureReadme(dir)
    for _, name in ipairs({ "README.md", CONFIG.OWN_README }) do
        local path = utils.joinPath(dir, name)
        local existing, _, code = readFile(path)
        if (existing == nil and code == 2) or (existing ~= nil and isOwnGuide(existing)) then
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
    end
    return true, nil
end

-- Append queued rows in order. Stops at the first failure and keeps the
-- rest queued. Returns true when the queue is empty afterwards.
-- A row that can be on disk already (restored from a journal, held back,
-- or part of a write that failed: entry.recovered) is looked for in the
-- whole of its daily file and not written a second time. The file is read
-- once per call. When it cannot be read the row stays queued: written
-- unseen, it could be a row twice.
-- plain: the folder gets no guide (the folder of held rows, see logger.lua).
local function flushPending(pending, outputDir, plain)
    if #pending == 0 then
        return true, nil
    end
    local ok, err = ensureOutputDir(outputDir)
    if not ok then
        return false, err
    end
    if not plain then
        ensureReadme(outputDir)
    end
    local known = {}    -- path -> the lines of that file, as a set
    local function onDisk(path, line)
        local lines = known[path]
        if not lines then
            local text, readErr, code = readFile(path)
            if not text and code ~= 2 then
                return nil, "Could not read " .. path .. ": " .. tostring(readErr)
            end
            lines = {}
            for existing in (text or ""):gmatch("[^\r\n]+") do
                lines[existing] = true
            end
            known[path] = lines
        end
        return lines[line] == true, nil
    end
    while #pending > 0 do
        local entry = pending[1]
        local path = utils.joinPath(outputDir, entry.date .. "_" .. entry.kind .. ".csv")
        local there = false
        if entry.recovered then
            local readErr
            there, readErr = onDisk(path, entry.line)
            if there == nil then
                return false, readErr
            end
        end
        if not there then
            local header = entry.kind == "time" and TIME_HEADER or RENDER_HEADER
            local wrote, writeErr = appendCsv(path, header, entry.line)
            if not wrote then
                entry.recovered = true  -- A failed flush can still have reached the volume.
                return false, writeErr
            end
            if known[path] then
                known[path][entry.line] = true
            end
        end
        table.remove(pending, 1)
    end
    return true, nil
end

-- ============================================================================
-- EXPORTS
-- ============================================================================

return {
    -- SCRIPT_INFO is added by the entry script, before it loads the other files
    utils = utils,
    CONFIG = CONFIG,
    GLYPHS = GLYPHS,
    TIME_HEADER = TIME_HEADER,
    RENDER_HEADER = RENDER_HEADER,
    SUMMARY_HEADER = SUMMARY_HEADER,
    STATE_ORDER = STATE_ORDER,
    FUSCRIPT_MAC = FUSCRIPT_MAC,
    MODULES_SUFFIX = MODULES_SUFFIX,
    SCRIPTS_SUFFIX = SCRIPTS_SUFFIX,
    detectOS = detectOS,
    execSucceeded = execSucceeded,
    buildPaths = buildPaths,
    readFile = readFile,
    writeFileAtomic = writeFileAtomic,
    writeFileIfChanged = writeFileIfChanged,
    parentDir = parentDir,
    clockNow = clockNow,
    shellCapture = shellCapture,
    WIN = WIN,
    LOCKS = LOCKS,
    claim = claim,
    letGo = letGo,
    dayOf = dayOf,
    csvLine = csvLine,
    parseCsvLine = parseCsvLine,
    shortenMiddle = shortenMiddle,
    formatDuration = formatDuration,
    normalizeSettings = normalizeSettings,
    defaultLogDir = defaultLogDir,
    logDir = logDir,
    loadPrefs = loadPrefs,
    savePrefs = savePrefs,
    readSettingsFile = readSettingsFile,
    newEngine = newEngine,
    engineStep = engineStep,
    engineClose = engineClose,
    timeEntry = timeEntry,
    renderEntry = renderEntry,
    ensureOutputDir = ensureOutputDir,
    appendCsv = appendCsv,
    ensureReadme = ensureReadme,
    flushPending = flushPending,
    nextMidnight = nextMidnight,

    -- For the self-test only
    SETTINGS_KEY = SETTINGS_KEY,
    README_TEXT = README_TEXT,
    isoTime = isoTime,
}
