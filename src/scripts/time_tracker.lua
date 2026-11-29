local SCRIPT_INFO = {
    NAME = "Time Tracker",
    VERSION = "1.0.0",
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
        - Main window: the logged time of a day, a week or a month, stepped
          through with two arrows, or of all time. The working time of the
          period stands over a bar that splits it by Resolve page and
          render, and under that a table takes the rest of the window. A
          click on a column heading sorts it
        - Settings window, opened by the gear: the table groups by project,
          by day or by page, and its rows open into projects, timelines or
          pages, each page with its share of the row's working time. Every
          column but the names and Work can be left out, and projects under
          a chosen number of minutes too. The same window turns automatic
          logging on and off and holds the logger's options and the log
          folder. It stays open beside the main window, whose table follows
          every change at once
        - Deleting time: grouped by project, select projects or the
          timelines under them and click Delete in the bar that appears
          under the table, or press Command-Delete (Ctrl-Delete on Windows).
          Their time in the period shown leaves the logs and is kept in a
          Deleted folder inside the log folder
        - Merging projects: select two or more projects and click Merge in
          that bar to put all their time under one name, for a project that
          was renamed along the way. The rows as they were are kept in a
          Merged folder
        - Export CSV: for the period in the main window, one small summary
          file (hours per day, project, timeline and page), one file of
          every row and one of every render job, each of which can be left
          out, written to a folder chosen at export. The Export window
          shows what the period holds before anything is written
        - The state of the logging stands beside the period's total. While
          logging is off an alert stands above the period, with a button
          that enables it; before anything was ever logged, a first-run
          page takes the main window's place and says what gets logged
        - The main window can be resized and the columns of its table
          dragged wider or narrower: it opens with the size and the column
          widths it was left with
        - Crash safe: the open span is journaled every few seconds and
          recovered on the next start. Time the log folder cannot take
          (a drive that is away) is kept and written once it can
        - One window at a time: a second launch brings the open window
          to the front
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
        - "selftest": runs the checks, no Resolve needed. They are a file
                      of their own (modules/time_tracker/selftest.lua)
                      and not part of the built script, which runs
                      them when src/lib is on the Lua path

    Files:
        - Logs go to Documents/Resolve Time Tracker unless another folder
          is chosen in the Settings window: YYYY-MM-DD_time.csv,
          YYYY-MM-DD_renders.csv and a README.md describing the columns
        - Exports go to the folder chosen at export
        - The code lives in src/lib/modules/time_tracker/ (core, report,
          logger, dialog); this file holds the modes. The built script
          is one file
        - Internal state lives in .data/ next to this script
          (time_tracker_state.json, _heartbeat, _session, .lock,
          _window.lock, _edit.lock, .log, _boot.log, and a held folder for
          rows the log folder did not take yet). The lock files are the
          Mac's; on Windows named mutexes do their job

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
        3. Open it again whenever the hours are needed: read them in the
           window, or get the files with Export CSV

--]]

-- The library is the first require of this file. That order, and no other
-- file of this script naming it, keeps it at the end of the built script,
-- where the all-in-one installer stores it once for all scripts.
local utils = require("ResolveKit")

-- The script's own parts, in src/lib/modules/time_tracker/. They are bundled
-- into the built script, which stays one file.
local Core = require("modules.time_tracker.core")
Core.SCRIPT_INFO = SCRIPT_INFO
local Report = require("modules.time_tracker.report")
local Logger = require("modules.time_tracker.logger")
local Dialog = require("modules.time_tracker.dialog")
local CONFIG, WIN = Core.CONFIG, Core.WIN

-- ============================================================================
-- MAIN SCRIPT
-- ============================================================================

local mode = (type(arg) == "table" and type(arg[1]) == "string") and arg[1] or ""

local PATHS, pathErr = Core.buildPaths()
local osName = Core.detectOS()

-- The checks, modules/time_tracker/selftest.lua, are left out of the built
-- script: their name goes to require through pcall and is never written as
-- require("..."), so the bundler does not pack the file. A copy run from
-- the source finds it beside the other modules; a built script finds it when
-- the repository's src/lib folder is on the Lua path. Either way they are
-- handed the parts this script loaded, so they check this code and no other.
local PARTS = { utils = utils, Core = Core, Report = Report, Logger = Logger, Dialog = Dialog }
local function loadSelfTest()
    local found, selfTest = pcall(require, "modules.time_tracker.selftest")
    if found and type(selfTest) == "table" then
        return selfTest, nil
    end
    local problem = tostring(selfTest)
    if not found and not problem:find("not found", 1, true) then
        return nil, "The self-test could not be loaded: " .. problem
    end
    return nil, "The self-test is not part of this build. Put the repository's src/lib folder on the Lua path "
        .. "(LUA_PATH=\"<repo>/src/lib/?.lua;;\") and run it again."
end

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
            local ran, failure = xpcall(function() Logger.runLogger(PATHS) end, debug.traceback)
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
    Logger.runLogger(PATHS)
    return
end

-- For the self-test on Windows only: a stand-in for a silent logger, an open
-- window or a window at work on the daily files (see holdLock in selftest.lua)
if mode == "holdlock" then
    local selfTest = loadSelfTest()
    if selfTest then
        selfTest.holdLock(PARTS, PATHS)
    end
    os.exit(0)
end

print("\n")
utils.printHeader(SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION)

if mode == "selftest" then
    local selfTest, loadErr = loadSelfTest()
    if not selfTest then
        utils.printError(loadErr)
        return
    end
    selfTest.run(PARTS)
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
    local prefs = Core.readSettingsFile(PATHS) or Core.normalizeSettings(nil)

    if mode == "export" then
        local wanted = type(arg[2]) == "string" and arg[2] or Report.DEFAULT_PERIOD
        local period = Report.PERIODS[Report.indexOfId(Report.PERIODS, wanted) or 0]
        if not period then
            utils.printError("Unknown period: " .. wanted
                .. ". Use today, this_week, last_week, this_month, last_month or all.")
            return
        end
        local folder = type(arg[3]) == "string" and arg[3] ~= "" and arg[3] or Report.defaultExportDir(Core.logDir(prefs))
        local fromDay, toDay = Report.periodRange(period.id, os.time())
        local result, exportErr = Report.runExport(Core.logDir(prefs), folder, fromDay, toDay)
        if not result then
            utils.printError(exportErr)
            return
        end
        Report.printExportResult(period.label, result)
        return
    end

    local status = Logger.getStatus(PATHS, Logger.hookFilePath(nil), prefs)
    print(Logger.installLine(status))
    print(Logger.loggerLine(status))
    if status.outputError then
        utils.printWarning("The logger cannot write to the log folder: " .. tostring(status.outputError))
    end
    print("Log folder: " .. Core.logDir(prefs))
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

-- One window at a time, for this copy of the script. Two of them would each
-- pause the logger and change the daily files without knowing of the other.
-- The window holds a lock for as long as it is open, which the system lets
-- go of should the window's process end any other way. A launch that finds
-- it taken brings the open window to the front and ends. (The half second
-- is for a window that is just closing. A lock that cannot be had at all,
-- in a data folder that cannot be written to, turns no window away.)
utils.createDirectory(PATHS.dataDir)    -- the Mac's lock is a file in there
local onlyWindow, whyNot = Core.claim(PATHS, "window", 0.5)
if not onlyWindow and whyNot ~= "unavailable" then
    print(SCRIPT_INFO.NAME .. " is already open")
    if not Dialog.raiseOpenWindow(ctx.ui) then
        utils.showWarningDialog(ctx.ui, ctx.dispatcher, SCRIPT_INFO.NAME .. " is already open.", SCRIPT_INFO.NAME)
    end
    return
end

Dialog.runDialog(ctx, PATHS)
Core.letGo(PATHS, "window")
