-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    selftest.lua - Time Tracker: the checks

    Run with the "selftest" argument of the Time Tracker script
    (src/scripts/time_tracker.lua). Needs no Resolve.

    This file is NOT part of the built script. A copy run from the source
    finds it beside the other modules; a built script finds it when the
    repository's src/lib folder is on the Lua path:

        LUA_PATH="<repo>/src/lib/?.lua;;" fuscript <built script> selftest

    It requires nothing. The entry script hands over the modules it loaded
    (see adopt), so the checks run against that code: the source's when
    started from the source, the built script's when started from a build.
    A require here would load the source files next to this one instead,
    and a check of a built script would pass without having looked at it.
--]]

local SelfTest = {}

local utils, Core, Report, Logger, Dialog, CONFIG, WIN

-- parts: { utils, Core, Report, Logger, Dialog }, as the entry script loaded them
local function adopt(parts)
    utils, Core, Report, Logger, Dialog = parts.utils, parts.Core, parts.Report, parts.Logger, parts.Dialog
    CONFIG, WIN = Core.CONFIG, Core.WIN
end

-- ============================================================================
-- SELF TEST (span engine, CSV helpers and reports; needs no Resolve)
-- ============================================================================

-- (Added to WIN from run: WIN is only known once the modules are handed over.)
local function addHoldHelpers()
    -- Self-test: start the "holdlock" mode of this script as a process of its
    -- own for a data folder. It owns that folder's mutex, as a logger does
    -- (which = "window": the window's mutex, as an open window does; "edit":
    -- the edit mutex, as a window at work on the daily files does), and
    -- keeps keepFile open when one is given. True once it is in place.
    function WIN.testHold(dataDir, keepFile, which)
        local own = Core.buildPaths()
        local fuscriptPath = WIN.fuscript()
        if not own or not fuscriptPath then
            return false
        end
        os.remove(dataDir .. "/time_tracker_release")
        WIN.setEnv("TIME_TRACKER_DATA_DIR", dataDir)
        local started = WIN.start('"' .. fuscriptPath .. '" "' .. (own.scriptPath:gsub("/", "\\")) .. '" holdlock'
            .. (keepFile and (' "' .. keepFile .. '"') or "") .. (which and (" " .. which) or ""))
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
    function WIN.testRelease(dataDir, which)
        local release = io.open(dataDir .. "/time_tracker_release", "wb")
        if release then
            release:close()
        end
        local P = { dataDir = dataDir }
        for _ = 1, 100 do
            if not utils.fileExists(dataDir .. "/time_tracker_holding") then
                if not which and not WIN.taken(P) then
                    break
                end
                -- Nothing looks at the other mutexes without taking them
                if which and WIN.claim(P, 0, which) then
                    WIN.letGo(P, which)
                    break
                end
            end
            utils.sleep(0.1)
        end
        os.remove(dataDir .. "/time_tracker_release")
    end
end

-- A process that stands in for a logger that is alive: it holds the logger's
-- lock for a data folder, whatever the heartbeat file there says. On Windows
-- it is this script's "holdlock" mode (see addHoldHelpers); on the Mac a
-- shell inside lockf, which is what the logger's own wrapper is. reach (the
-- Mac only): its command line ends like the logger's, so the window's
-- force-quit finds it; a plain one it leaves alone. Either ends by itself
-- after a minute. True once the lock is held. P needs dataDir (and
-- scriptPath, for reach). which: "window" for the window's lock in place of
-- the logger's, as an open window holds it; "edit" for the edit lock, as a
-- window at work on the daily files holds it.
local function holdLock(P, reach, which)
    if WIN then
        return WIN.testHold(P.dataDir, nil, which)
    end
    if not Core.LOCKS then
        return true
    end
    local release = P.dataDir .. "/time_tracker_release"
    os.remove(release)
    local lockFile = P.dataDir .. (which == "window" and "/time_tracker_window.lock"
        or which == "edit" and "/time_tracker_edit.lock" or "/time_tracker.lock")
    local wait = 'i=0; while [ ! -e "' .. release .. '" ] && [ $i -lt 600 ]; do /bin/sleep 0.1; i=$((i+1)); done'
    os.execute("/usr/bin/lockf -k -s -t 5 " .. utils.shellQuote(lockFile)
        .. " /bin/sh -c " .. utils.shellQuote(wait)
        .. (reach and (" " .. utils.shellQuote(P.scriptPath) .. " run") or " stand-in")
        .. " >/dev/null 2>&1 &")
    for _ = 1, 50 do
        utils.sleep(0.1)
        if not Core.claim(P, which) then
            return true
        end
        Core.letGo(P, which)
    end
    return false
end

-- End that process and wait until it has let go
local function releaseLock(P, which)
    if WIN then
        return WIN.testRelease(P.dataDir, which)
    end
    if not Core.LOCKS then
        return
    end
    local release = io.open(P.dataDir .. "/time_tracker_release", "wb")
    if release then
        release:close()
    end
    for _ = 1, 50 do
        if Core.claim(P, which) then
            Core.letGo(P, which)
            break
        end
        utils.sleep(0.1)
    end
    os.remove(P.dataDir .. "/time_tracker_release")
end

-- The checks for pausing the logger in place, for the Hours table's column
-- widths and for the window's alert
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
    Core.writeFileAtomic(paths.settings, utils.encodeJSON({ [Core.SETTINGS_KEY] = { outputDir = logs } }))

    -- The logger's side of a pause
    Core.writeFileAtomic(paths.stop, (os.time() - CONFIG.PAUSE_EXPIRES_S - 5) .. " pause\n")
    local satOut = Logger.sitOutPause(paths, "S1")
    local beat = Logger.readHeartbeat(paths)
    check("a paused logger says so in its heartbeat, stays alive and goes on once the pause is over",
        satOut == nil and beat ~= nil and beat.marker == "paused" and beat.extra == "S1"
        and Logger.loggerState(paths) == "paused" and not utils.fileExists(paths.stop), satOut)
    Core.writeFileAtomic(paths.stop, "100\n")
    check("a pause that becomes a stop ends as a stop", Logger.sitOutPause(paths, "S1") == "stop")
    os.remove(paths.stop)

    -- The window's side
    os.remove(paths.heartbeat)
    check("no logger running: the pause is asked for and nothing is waited for",
        Logger.pauseLogger(paths) == "gone" and Logger.stopRequest(paths) == "pause")
    -- "gone" left the logger's lock with this process. From here a logger
    -- has to be alive for the checks below, and that is a process that holds
    -- the lock, whatever the heartbeat file says.
    Core.letGo(paths)
    check("a process stands in for the logger", holdLock(paths))
    Logger.writeHeartbeat(paths, "paused", "S1")
    check("a logger that stepped aside counts as paused", Logger.pauseLogger(paths) == "paused")
    Logger.writeHeartbeat(paths, "run", "S1")
    check("ending the pause takes the stop file away and finds the logger back",
        Logger.resumeLogger(paths) == true and not utils.fileExists(paths.stop))

    -- A change made while the logger waits. Its journal is its own: read
    -- back, the render job in it would be written out as interrupted.
    local now = os.time()
    local journalText = utils.encodeJSON({ version = 1, session = "S1", resolvePid = "1", lastT = now, pending = {},
        render = { start = now - 60, project = "Keep", jobs = { { start = now - 60, finish = now - 60,
            status = "Interrupted", project = "Keep", timeline = "T1", jobName = "Job 1", outputPath = "/tmp/x.mov",
            preset = "", format = "", codec = "", resolution = "", frameRate = "" } } } })
    Core.writeFileAtomic(paths.journal, journalText)
    Logger.writeHeartbeat(paths, "paused", "S1")
    local seenPause = nil
    local result, changeErr, startErr, timing = Dialog.withLoggerPaused(paths, true, function(value)
        seenPause = Logger.stopRequest(paths)
        Logger.writeHeartbeat(paths, "run", "S1")  -- stands for the logger going on once the pause ends
        return { rows = value, renderRows = 0, seconds = {}, files = 1 }, nil
    end, 7)
    check("a change runs while the logger waits, and the logger is left running",
        seenPause == "pause" and result.rows == 7 and changeErr == nil and startErr == nil
        and timing.held == "paused" and not utils.fileExists(paths.stop), startErr)
    check("the waiting logger's journal is left alone",
        Core.readFile(paths.journal) == journalText and not utils.directoryExists(logs))
    if not WIN and Core.LOCKS then
        -- The Mac: a logger behind a heartbeat that has gone quiet is alive
        -- for as long as its lock is held. It is force-quit, and counts as
        -- gone only once its lock is free. This stand-in is none of the
        -- window's to end, so its lock stays taken and nothing is changed.
        local wait = CONFIG.POLL_S
        CONFIG.POLL_S = -4      -- pauseLogger waits POLL_S + 5 s for an answer: one second here
        os.remove(paths.heartbeat)
        local ranUnseen = false
        local _, _, _, behind = Dialog.withLoggerPaused(paths, true, function()
            ranUnseen = true
            return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil
        end)
        check("Mac: a logger alive behind a quiet heartbeat is not taken for gone, and nothing is changed",
            behind.refused ~= nil and not ranUnseen and Core.readFile(paths.journal) == journalText
            and not utils.fileExists(paths.stop) and not utils.directoryExists(logs), behind.refused)
        releaseLock(paths)
        -- One the force-quit reaches: gone, with its lock in the window's hand
        check("Mac: a second stand-in, started like a logger", holdLock(paths, true))
        local reply = Logger.pauseLogger(paths)
        check("Mac: a logger that does not answer is force-quit and then counts as gone",
            reply == "gone" and Core.claim(paths) == true, reply)
        Core.letGo(paths)
        os.remove(paths.stop)
        CONFIG.POLL_S = wait
    end
    releaseLock(paths)
    os.remove(paths.journal)    -- the stand-in's: with no logger left, an edit would replay it
    os.remove(paths.heartbeat)
    local _, _, _, quiet = Dialog.withLoggerPaused(paths, false, function()
        return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil
    end)
    check("without a logger nothing is asked of one", quiet.held == nil and not utils.fileExists(paths.stop))
    local failed, failedErr = Dialog.withLoggerPaused(paths, false, function() error("boom", 0) end)
    check("a change that raises is reported and not passed on", failed.rows == 0 and failedErr == "boom", failedErr)
    check("the log line says where the time went",
        Dialog.timingLine({ held = "paused", pause = 0.124, change = 0.02, back = 0.05 })
            == "took 0.19 s: logger paused in place 0.12 s, files 0.02 s, logger back 0.05 s"
        and Dialog.timingLine({ held = "gone", pause = 1.2, change = 0.02, back = 1.68 })
            == "took 2.90 s: logger out of the way 1.20 s, files 0.02 s, a new logger started 1.68 s"
        and Dialog.timingLine({ pause = 0, change = 0.021, back = 0 }) == "took 0.02 s: no logger to pause, files 0.02 s",
        Dialog.timingLine({ held = "paused", pause = 0.124, change = 0.02, back = 0.05 }))

    -- The table's columns, against a stand-in for the table
    local function fakeTree(width)
        local tree = { ColumnWidth = {}, width = width }
        function tree:Size()
            return { self.width, 300 }
        end
        function tree:SetHeaderLabels(labels)
            self.labels = labels
            self.ColumnCount = math.max(self.ColumnCount or 0, #labels)
        end
        return tree
    end
    local edge, startedWidth = CONFIG.REPORT_EDGE_WIDTH, CONFIG.REPORT_STARTED_WIDTH
    local hours = CONFIG.REPORT_COLUMN_WIDTHS
    local every = { started = true, active = true, render = true, idle = true, away = true }
    local plainColumns, plainLabels = Report.tableColumns("Project", false, every)
    local startedColumns, startedLabels = Report.tableColumns("Project", true, every)
    check("the table's columns with every one asked for, for a grouping without and with a Started column",
        table.concat(plainColumns, ",") == "name,work,active,render,idle,away"
        and table.concat(plainLabels, ",") == "Project,Work,Active,Render,Idle,Away"
        and table.concat(startedColumns, ",") == "name,started,work,active,render,idle,away"
        and table.concat(startedLabels, ",") == "Project,Started,Work,Active,Render,Idle,Away",
        table.concat(startedLabels, ","))
    -- What lies right of the names: the five hours columns and the table's edge
    local after = edge + hours.work + hours.active + hours.render + hours.idle + hours.away
    local tree = fakeTree(700)
    local w = tree.ColumnWidth
    local columns = Dialog.reportLayout(tree, nil, paths)
    columns.capture()   -- nothing is set yet: nothing to read, nothing to resize
    columns.resized()
    columns.apply(plainColumns, plainLabels)
    check("columns open at their normal widths, the names taking what the others leave",
        w[0] == 700 - after and w[1] == hours.work and w[4] == hours.idle and w[5] == hours.away and w[6] == nil
        and #tree.labels == 6, w[0])
    columns.capture()
    columns.apply(startedColumns, startedLabels)
    check("the Started column takes its width from the names",
        w[0] == 700 - after - startedWidth and w[1] == startedWidth and w[2] == hours.work
        and w[6] == hours.away and #tree.labels == 7, w[0])
    tree.width = 820
    columns.resized()
    check("a wider window gives its room to names that were never dragged narrower",
        w[0] == 820 - after - startedWidth and #tree.labels == 7, w[0])
    tree.width = 700
    columns.resized()

    w[0], w[2] = 300, 100   -- the name column and Work, dragged wider than the table has room for
    columns.capture()
    columns.apply(startedColumns, startedLabels)
    check("columns dragged out past the table's edge: Work keeps its width and the names give way",
        w[0] == 700 - after - startedWidth - (100 - hours.work) and w[2] == 100 and w[3] == hours.active, w[0])
    columns.capture()
    columns.apply(plainColumns, plainLabels)
    check("when the Started column goes the names take its room, the hours staying at the table's edge",
        w[0] == 700 - after - (100 - hours.work) and w[1] == 100 and w[2] == hours.active and tree.ColumnCount == 6
        and #tree.labels == 6, w[0])

    -- The hours with Work at 100, and then with Away at 90 as well
    local dragged = after - hours.work + 100
    w[0] = 300              -- the names, dragged narrower: the columns are narrower than the table now
    tree.width = 300 + dragged + 120
    columns.resized()
    check("a window wider than the columns leaves them as they are, and the table ends in an empty column",
        w[0] == 300 and w[1] == 100 and w[5] == hours.away and w[6] == 1 and #tree.labels == 7
        and tree.labels[7] == "", w[0])
    dragged = dragged - hours.away + 90
    w[5] = 90               -- Away has an edge of its own there, and is dragged wider
    tree.width = 300 + dragged + 60
    columns.resized()
    check("beside the empty column Away is dragged like any other", w[0] == 300 and w[5] == 90 and #tree.labels == 7,
        w[5])
    w[6] = 500              -- the empty column itself, dragged out past the table's edge
    columns.resized()
    check("an empty column dragged out past the edge is given its width again", w[6] == 1 and w[5] == 90, w[6])
    tree.width = 300 + dragged + 20
    columns.resized()
    check("space too narrow for a column of its own is left to Away, and the empty column goes",
        w[0] == 300 and w[5] == 90 and tree.ColumnCount == 6 and #tree.labels == 6, w[0])
    tree.width = 300 + dragged + 120
    columns.resized()
    check("the empty column is back when the window grows before its edge has reached the last column",
        w[0] == 300 and w[6] == 1 and #tree.labels == 7, w[0])
    tree.width = 300 + dragged - 100
    columns.resized()
    check("once the window's edge reaches the last column the hours stay at it and the names give way",
        w[0] == 200 and w[1] == 100 and w[5] == 90 and #tree.labels == 6, w[0])
    w[5] = 400              -- the last column, dragged out past the table's edge
    columns.resized()
    check("a last column dragged out past the edge is given its width again", w[5] == 90 and w[0] == 200, w[5])
    tree.width = 300 + dragged + 120
    columns.resized()
    check("from then on the hours stay at the edge however wide the window gets, the names taking the room",
        w[0] == 420 and w[5] == 90 and #tree.labels == 6, w[0])
    w[0] = 240              -- the names, dragged narrower again
    tree.width = tree.width - 20
    columns.resized()
    check("until the name column is dragged narrower, which stays as it was dragged",
        w[0] == 240 and w[6] == 1 and #tree.labels == 7, w[0])

    columns.capture()
    local kept = columns.saved()
    check("the widths to remember: what was dragged, and 0 for a column left at its normal width",
        kept.name == 240 and kept.work == 100 and kept.away == 90 and kept.active == 0 and kept.render == 0
        and kept.idle == 0 and kept.started == 0, kept.name)
    local reopened = fakeTree(800)
    Dialog.reportLayout(reopened, Core.normalizeSettings({ columnWidths = kept }).columnWidths, paths)
        .apply(plainColumns, plainLabels)
    check("the next window opens with the columns as they were left",
        reopened.ColumnWidth[0] == 240 and reopened.ColumnWidth[1] == 100 and reopened.ColumnWidth[2] == hours.active
        and reopened.ColumnWidth[5] == 90 and reopened.ColumnWidth[6] == 1, reopened.ColumnWidth[0])
    local narrow = fakeTree(400)
    Dialog.reportLayout(narrow, { work = 500 }, paths).apply(startedColumns, startedLabels)
    check("the name column never gets less than its minimum",
        narrow.ColumnWidth[0] == CONFIG.REPORT_NAME_MIN_WIDTH, narrow.ColumnWidth[0])

    -- Every column but the names and Work can be left out. As shipped,
    -- Idle and Away are.
    local shipped = Core.normalizeSettings(nil).showColumns
    local shortColumns, shortLabels = Report.tableColumns("Day", false, shipped)
    local shippedColumns = Report.tableColumns("Project", true, shipped)
    local idleColumns, idleLabels = Report.tableColumns("Project", true,
        { started = true, active = true, render = true, idle = true })
    local awayColumns = Report.tableColumns("Page", false, { active = true, render = true, away = true })
    check("as shipped the table has neither Idle nor Away, and each can be asked for by itself",
        table.concat(shortColumns, ",") == "name,work,active,render" and table.concat(shortLabels, ",") == "Day,Work,Active,Render"
        and table.concat(shippedColumns, ",") == "name,started,work,active,render"
        and table.concat(idleColumns, ",") == "name,started,work,active,render,idle"
        and table.concat(idleLabels, ",") == "Project,Started,Work,Active,Render,Idle"
        and table.concat(awayColumns, ",") == "name,work,active,render,away",
        table.concat(shortColumns, ",") .. " / " .. table.concat(idleColumns, ",") .. " / " .. table.concat(awayColumns, ","))
    local bareColumns, bareLabels = Report.tableColumns("Project", true, {})
    local optional = {}
    for index, column in ipairs(Report.OPTIONAL_COLUMNS) do
        optional[index] = column.id .. "=" .. column.label
    end
    check("every column but the names and Work can be left out, Started for itself too",
        table.concat(bareColumns, ",") == "name,work" and table.concat(bareLabels, ",") == "Project,Work"
        and table.concat((Report.tableColumns("Project", true)), ",") == "name,work"
        and table.concat((Report.tableColumns("Project", true, { started = true })), ",") == "name,started,work"
        and table.concat((Report.tableColumns("Day", false, { started = true, render = true })), ",") == "name,work,render"
        and table.concat((Report.tableColumns("Project", true, { active = true, away = true, work = false, name = false })), ",")
            == "name,work,active,away"
        and table.concat(optional, ",") == "started=Started,active=Active,render=Render,idle=Idle,away=Away",
        table.concat(bareColumns, ",") .. " / " .. table.concat(optional, ","))
    local someColumns = Core.normalizeSettings({ showColumns = { started = false, active = "no", render = false,
        idle = true, away = 1, work = false } }).showColumns
    check("the settings: Started, Active and Render are there unless switched off, Idle and Away only when switched on",
        shipped.started == true and shipped.active == true and shipped.render == true and shipped.idle == false
        and shipped.away == false and shipped.work == nil and shipped.name == nil
        and someColumns.started == false and someColumns.active == true and someColumns.render == false
        and someColumns.idle == true and someColumns.away == false and someColumns.work == nil
        and Core.normalizeSettings({ showColumns = "all" }).showColumns.idle == false
        and Core.normalizeSettings({ showIdle = true }).showColumns.idle == false)
    local short = fakeTree(700)
    local sw = short.ColumnWidth
    local shortAfter = edge + hours.work + hours.active + hours.render
    local shortLayout = Dialog.reportLayout(short, { idle = 120 }, paths)
    shortLayout.apply(shortColumns, shortLabels)
    check("without Idle and Away the names take their room, and Render is the column at the table's edge",
        sw[0] == 700 - shortAfter and sw[1] == hours.work and sw[3] == hours.render and sw[4] == nil
        and #short.labels == 4, sw[0])
    sw[3] = 400             -- Render, the last column now, dragged out past the table's edge
    shortLayout.resized()
    check("the last column is brought back to the edge whichever column it is",
        sw[3] == hours.render and sw[0] == 700 - shortAfter, sw[3])
    sw[0] = 200             -- the names dragged narrower: the table ends in the empty column
    shortLayout.resized()
    check("the empty column follows the last column the table has",
        sw[0] == 200 and sw[4] == 1 and #short.labels == 5 and short.labels[5] == "", sw[4])
    sw[3] = 90              -- Render has an edge of its own there, and is dragged wider
    shortLayout.capture()
    shortLayout.apply(plainColumns, plainLabels)
    check("Idle and Away come back at the widths they were left with, the others as they were dragged",
        sw[3] == 90 and sw[4] == 120 and sw[5] == hours.away and short.labels[5] == "Idle" and short.labels[6] == "Away",
        tostring(sw[4]))
    shortLayout.capture()
    shortLayout.apply(shortColumns, shortLabels)
    local shortKept = shortLayout.saved()
    check("when they go again their widths are kept for the next time",
        sw[3] == 90 and short.labels[4] == "Render" and (short.labels[5] == nil or short.labels[5] == "")
        and shortKept.idle == 120 and shortKept.render == 90 and shortKept.away == 0 and shortKept.work == 0,
        tostring(shortKept.idle) .. " " .. tostring(shortKept.render))
    local bare = fakeTree(700)
    local bw = bare.ColumnWidth
    local bareLayout = Dialog.reportLayout(bare, nil, paths)
    bareLayout.apply(bareColumns, bareLabels)
    check("with nothing but the names and Work, Work is the column at the table's edge",
        bw[0] == 700 - edge - hours.work and bw[1] == hours.work and bw[2] == nil and #bare.labels == 2, bw[0])
    bw[1] = 300             -- Work, the last column, dragged out past the edge
    bareLayout.resized()
    bw[0] = 250             -- and the names dragged narrower
    bareLayout.resized()
    check("and it follows the same rule: brought back to the edge, then an empty column after it",
        bw[1] == hours.work and bw[0] == 250 and bw[2] == 1 and bare.labels[3] == "", tostring(bw[1]) .. " " .. tostring(bw[2]))

    -- A table that takes widths but does not give them back
    local written = {}
    local mute = { ColumnWidth = setmetatable({}, {
        __index = function() return "?" end,
        __newindex = function(_, column, width) written[column] = width end,
    }) }
    function mute:Size()
        return { 700, 300 }
    end
    function mute:SetHeaderLabels()
    end
    os.remove(paths.log)
    local muted = Dialog.reportLayout(mute, nil, paths)
    muted.apply(plainColumns, plainLabels)
    muted.capture()
    muted.resized()
    muted.apply(plainColumns, plainLabels)
    local muteLog = Core.readFile(paths.log) or ""
    local _, notes = muteLog:gsub("does not give its column widths", "")
    check("a table that does not give its widths back keeps the normal ones, and the log says so once",
        written[0] == 700 - after and written[1] == hours.work and muted.saved().name == 0
        and muted.saved().work == 0 and notes == 1, muteLog)

    -- The times in the table's cells: the table sorts by their text
    local function timeTexts(list)
        local out = {}
        for index, seconds in ipairs(list) do
            out[index] = Dialog.cellDuration(seconds)
        end
        return out
    end
    local dash, pad = Core.GLYPHS.DASH, Core.GLYPHS.TIME_PAD
    local function pads(count)
        return string.rep(pad, count)
    end
    local times = timeTexts({ 0, 30, 60, 300, 3000, 3780, 31560, 37560, 3599940 })
    check("a time in a cell is written as before, with padding in front for every level it is short of the largest",
        times[1] == pads(6) .. dash and times[2] == pads(5) .. "<1m" and times[3] == pads(5) .. "1m"
        and times[4] == pads(5) .. "5m" and times[5] == pads(4) .. "50m" and times[6] == pads(3) .. "1h 03m"
        and times[7] == pads(3) .. "8h 46m" and times[8] == pads(2) .. "10h 26m" and times[9] == pads(1) .. "999h 59m"
        and Dialog.cellDuration(nil) == times[1], table.concat(times, "|"))
    check("in a column it is padded up to that column's largest time only, which stands at the very left",
        Dialog.cellDuration(3780, 3) == "1h 03m" and Dialog.cellDuration(3000, 3) == pads(1) .. "50m"
        and Dialog.cellDuration(300, 3) == pads(2) .. "5m" and Dialog.cellDuration(30, 3) == pads(2) .. "<1m"
        and Dialog.cellDuration(0, 3) == pads(3) .. dash and Dialog.cellDuration(3000, 2) == "50m"
        and Dialog.cellDuration(0, 0) == dash and Dialog.cellDuration(37560, 3) == "10h 26m",
        Dialog.cellDuration(300, 3))
    local tops = Dialog.timeTops({
        { seconds = { active = 3000, render = 600, idle = 30 }, children = {
            { seconds = { active = 2400, render = 600, away = 36000 } }, { seconds = { active = 600 } } } },
        { seconds = { active = 300 }, children = {} },
    })
    check("a column's largest time is looked for in the rows and in the lines under them",
        tops.work == 3 and tops.active == 2 and tops.render == 2 and tops.idle == 1 and tops.away == 4
        and Dialog.timeTops({}).work == 0, tops.work .. " " .. tops.active .. " " .. tops.away)
    check("the padding is one thin space on a Mac and a plain one elsewhere",
        pad == (utils.IS_MACOS and "\226\128\138" or " "), #pad)
    -- As a table compares texts: a space before a sign, a sign before a digit, a digit before a letter
    local function textKey(text)
        return (text:gsub(pad, " "):gsub(dash, "-"):gsub(".", function(letter)
            if letter == " " then
                return "\1"
            elseif letter:match("%d") then
                return string.char(0x40 + tonumber(letter))
            elseif letter:match("%a") then
                return letter
            end
            return "\2"
        end))
    end
    local inOrder = true
    for index = 2, #times do
        inOrder = inOrder and textKey(times[index - 1]) < textKey(times[index])
    end
    check("the texts of the times sort the way the times do", inOrder, table.concat(times, "|"))
    -- ...and so they do padded for a column, whatever its largest time
    local rising = { 0, 30, 60, 300, 599, 600, 3000, 3599, 3600, 3780, 31560, 36000, 37560, 3599940, 3600000 }
    local columnsInOrder, wrongAt = true, ""
    for top = 0, 6 do
        local before = nil
        for _, seconds in ipairs(rising) do
            -- only the times such a column can hold: none larger than its largest
            if Dialog.timeTops({ { seconds = { active = seconds } } }).active <= top then
                local key = textKey(Dialog.cellDuration(seconds, top))
                if before and key < before then
                    columnsInOrder, wrongAt = false, top .. ": " .. Dialog.cellDuration(seconds, top)
                end
                before = key
            end
        end
    end
    check("padded for a column they sort the way the times do too, whatever the column's largest", columnsInOrder, wrongAt)

    -- How the table is sorted, as the settings keep it
    local function sortOf(saved, groupId)
        local column, descending = Report.tableSort(saved, groupId)
        return Report.tableSortText(column, descending)
    end
    check("a grouping opens sorted its own way: most worked first, days newest first",
        sortOf(nil, "project") == "work:desc" and sortOf("", "day") == "name:desc" and sortOf(nil, "page") == "work:desc"
        and sortOf("nonsense", "project") == "work:desc" and sortOf("work:sideways", "page") == "work:desc")
    check("a saved sort is taken as it is", sortOf("away:asc", "project") == "away:asc"
        and sortOf("started:desc", "project") == "started:desc" and sortOf("name:asc", "day") == "name:asc")
    check("only projects have a Started column: a day's start is its name, a page has none",
        sortOf("started:asc", "day") == "name:asc" and sortOf("started:asc", "page") == "work:desc")
    local function sortAmong(saved, groupId, shown)
        local column, descending = Report.tableSort(saved, groupId,
            (Report.tableColumns("x", groupId == "project" and shown.started, shown)))
        return Report.tableSortText(column, descending)
    end
    local asShipped = Core.normalizeSettings(nil).showColumns
    check("a sort by a column the table no longer has gives way to the one the grouping opens with",
        sortAmong("away:asc", "project", asShipped) == "work:desc"
        and sortAmong("idle:desc", "day", { active = true, render = true, away = true }) == "name:desc"
        and sortAmong("idle:asc", "page", asShipped) == "work:desc"
        and sortAmong("away:asc", "project", { started = true, away = true }) == "away:asc"
        and sortAmong("idle:desc", "day", { idle = true }) == "idle:desc"
        and sortAmong("render:asc", "page", asShipped) == "render:asc"
        and sortAmong("render:asc", "page", { active = true }) == "work:desc"
        and sortAmong("active:desc", "day", {}) == "name:desc"
        and sortAmong("started:desc", "project", asShipped) == "started:desc"
        and sortAmong("started:desc", "project", { active = true, render = true }) == "work:desc"
        and sortAmong("work:asc", "project", {}) == "work:asc"
        and sortAmong("name:asc", "day", {}) == "name:asc", sortAmong("away:asc", "project", asShipped))
    check("a sort saved while it was picked from the menu still counts",
        sortOf("work", "project") == "work:desc" and sortOf("newest", "project") == "started:desc"
        and sortOf("oldest", "project") == "started:asc" and sortOf("name", "page") == "name:asc"
        and sortOf("newest", "day") == "name:desc" and sortOf("oldest", "day") == "name:asc")

    -- The rows are given to the table in the order it will sort them into
    local function tableRow(label, active, render, started)
        return { label = label, started = started, seconds = { active = active, render = render }, children = {} }
    end
    local given = { tableRow("beta", 3600, 0, "2026-03-02"), tableRow("Alpha", 60, 600, "2026-03-09"),
        tableRow("Gamma", 3600, 0, nil), tableRow("delta", 0, 0, "2026-01-05") }
    local function givenAs(column, descending, rows)
        local names = {}
        for index, row in ipairs(Report.sortedForTable(rows or given, column, descending, Dialog.cellDuration)) do
            names[index] = row.label
        end
        return table.concat(names, ",")
    end
    -- 61 and 100 seconds both read 1m, 20 and 50 both <1m: level in the table, so level here
    local close = { tableRow("one", 100, 0), tableRow("two", 61, 0), tableRow("three", 50, 0),
        tableRow("four", 20, 0), tableRow("five", 120, 0) }
    check("times that read the same count as level, whichever way round",
        givenAs("active", false, close) == "three,four,one,two,five"
        and givenAs("active", true, close) == "five,one,two,three,four", givenAs("active", false, close))
    check("rows go to the table by the sorted column, level ones in the order they came",
        givenAs("work", true) == "beta,Gamma,Alpha,delta" and givenAs("work", false) == "delta,Alpha,beta,Gamma"
        and givenAs("render", true) == "Alpha,beta,Gamma,delta" and givenAs("render", false) == "beta,Gamma,delta,Alpha"
        and givenAs("idle", false) == "beta,Alpha,Gamma,delta", givenAs("work", true))
    check("by name they go without regard to case, by start with the row that has none first",
        givenAs("name", false) == "Alpha,beta,delta,Gamma" and givenAs("name", true) == "Gamma,delta,beta,Alpha"
        and givenAs("started", false) == "Gamma,delta,beta,Alpha" and givenAs("started", true) == "Alpha,beta,delta,Gamma"
        and given[1].label == "beta" and Report.sortedForTable(given, "work", true) ~= given, givenAs("name", false))

    local tidied =Core.normalizeSettings({ columnWidths = { work = "100.7", idle = 5, active = 99999, started = -3,
        name = "x", afterName = 300 } }).columnWidths
    check("remembered column widths: none by default, whole pixels, within their limits",
        Core.normalizeSettings(nil).columnWidths.work == 0 and Core.normalizeSettings({ columnWidths = 7 }).columnWidths.idle == 0
        and tidied.work == 100 and tidied.idle == CONFIG.REPORT_COLUMN_MIN_WIDTH
        and tidied.active == CONFIG.REPORT_COLUMN_MAX_WIDTH and tidied.started == 0 and tidied.name == 0
        and tidied.away == 0 and tidied.afterName == nil and tidied.render == 0, tidied.work)

    -- What the window raises an alert about
    check("the alert: logging that is off, a logger that is not responding, and nothing else",
        Dialog.statusAlert({}) == "off" and Dialog.statusAlert({ stuck = true }) == "off"
        and Dialog.statusAlert({ otherCopy = true, stuck = true }) == nil
        and Dialog.statusAlert({ installed = true, running = true }) == nil
        and Dialog.statusAlert({ installed = true, stuck = true }) == "stuck")
    -- The status box of the Settings window: its text, and the height it
    -- needs, which is the usual one (50) for two short lines
    local stuckCard, stuckHeight = Dialog.statusCardHtml({ installed = true, stuck = true, loggerPid = 4242 })
    local runningCard, runningHeight = Dialog.statusCardHtml({ installed = true, running = true, since = "09:00" })
    check("a logger that is not responding: the box says so and names its process, in a third line",
        stuckCard:find("The logger is not responding", 1, true) ~= nil
        and stuckCard:find("fuscript.exe (process 4242) in Task Manager", 1, true) ~= nil and stuckHeight > 50
        and runningCard:find("not responding", 1, true) == nil
        and runningCard:find("Automatic logging is on", 1, true) ~= nil
        and runningCard:find("Logger running since 09:00", 1, true) ~= nil and runningHeight == 50, stuckHeight)
    local offCard, offHeight = Dialog.statusCardHtml({})
    local otherCard, otherHeight = Dialog.statusCardHtml({ otherCopy = true, otherDir = "/Scripts/Other" })
    local waitCard, waitHeight = Dialog.statusCardHtml({ installed = true, waiting = true })
    check("the box while logging is off, while another copy has it on, and while the logger waits",
        offCard:find("Automatic logging is off", 1, true) ~= nil
        and offCard:find("Time in Resolve is not being recorded.", 1, true) ~= nil and offHeight == 50
        and otherCard:find("Logging on in another copy", 1, true) ~= nil
        and otherCard:find("/Scripts/Other", 1, true) ~= nil
        and otherCard:find("Disable it there first.", 1, true) ~= nil and otherHeight > 50
        and waitCard:find("Waiting for a project to open", 1, true) ~= nil and waitHeight == 50, offHeight)
    -- The box is a small one: 12 px for its first line, 10 px for the rest
    check("the box's first line is in the size of plain text, the lines under it smaller",
        runningCard:find('font-size:12px; color:' .. utils.COLORS.textPrimary .. ';">Automatic logging is on', 1, true) ~= nil
        and runningCard:find('font-size:10px; color:' .. utils.COLORS.accentSuccess .. ';">Logger running', 1, true) ~= nil
        and select(2, stuckCard:gsub("font%-size:10px", "")) == 2 and stuckCard:find("font-size:14px", 1, true) == nil,
        runningCard)

    -- The state of the logging beside the total: the dot's color, whether
    -- it is filled, and the text. An alert says it above the period instead.
    local function plain(html)
        return (html:gsub("<[^>]+>", ""):gsub("&nbsp;", " "))
    end
    local onColor, onFilled, onText = Dialog.statusLine({ installed = true, running = true, since = "14:14" })
    local idleColor, idleFilled, idleText = Dialog.statusLine({ installed = true })
    local _, _, otherText = Dialog.statusLine({ otherCopy = true, running = true })
    check("the state beside the total: on, on without a logger, on in another copy; none during an alert",
        onFilled == true and plain(onText) == "Logging on" and onColor ~= idleColor
        and idleFilled == false and plain(idleText) == "Logging on  logger not running"
        and plain(otherText) == "Logging on  in another copy"
        and Dialog.statusLine({}) == nil and Dialog.statusLine({ installed = true, stuck = true }) == nil,
        plain(onText))

    -- A path in a box: the home folder as a tilde, the middle cut out of a long one
    local home = os.getenv("HOME")
    check("a path in a box starts at the home folder's tilde and is cut in the middle when long",
        Dialog.displayPath("/Volumes/Work/Logs", 40) == "/Volumes/Work/Logs"
        and #Dialog.displayPath("/Volumes/" .. string.rep("x", 80) .. "/Logs", 40) <= 40
        and (not home or #home < 2
            or Dialog.displayPath(home .. "/Documents/Time", 40) == "~/Documents/Time"),
        Dialog.displayPath("/Volumes/Work/Logs", 40))

    for _, path in ipairs({ paths.settings, paths.journal, paths.heartbeat, paths.stop, paths.log,
            utils.joinPath(scratch, "time_tracker.lock"), utils.joinPath(scratch, "time_tracker_edit.lock") }) do
        os.remove(path)
    end
    os.remove(scratch)
    check("the pause test folder is cleaned up", not utils.directoryExists(scratch))
end

-- The checks for the faults found in the review before 1.0.0: a row written
-- once whatever interrupts its write, rows kept while the log folder is
-- away, render jobs that are cut short, a README of the user's own, daily
-- files and journals that cannot be read, idle time across midnight, and the
-- locks. A function of their own for the same reason as the ones above.
local function checkReleaseFixes(check)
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
        held = utils.joinPath(scratch, "held"),
    }
    local function logInto(folder)
        Core.writeFileAtomic(paths.settings, utils.encodeJSON({ [Core.SETTINGS_KEY] = { outputDir = folder } }))
    end
    logInto(logs)
    local log = Logger.openLog(paths)
    local base = os.time({ year = 2026, month = 3, day = 10, hour = 12, min = 0, sec = 0 })
    local dayFile = utils.joinPath(logs, "2026-03-10_time.csv")
    local nothing = { rows = 0, renderRows = 0, seconds = {}, files = 0 }

    -- Rows of five seconds each, one after the other, as the logger queues them
    local function rowsOf(count, from, project)
        local entries = {}
        for index = 1, count do
            local start = (from or base) + (index - 1) * 5
            entries[index] = Core.timeEntry({ start = start, finish = start + 5, state = "active",
                project = project or "Alpha", timeline = "Cut " .. index, page = "edit", reason = "change" }, "S1")
        end
        return entries
    end
    local function textOf(entries, from, to)
        local lines = {}
        for index = from, to do
            lines[#lines + 1] = entries[index].line
        end
        return table.concat(lines, "\n") .. "\n"
    end
    -- The data lines of a daily file, and the seconds a report would count in them
    local function written(path)
        local lines, seconds, isFirst = {}, 0, true
        for line in (Core.readFile(path) or ""):gmatch("[^\r\n]+") do
            if not (isFirst and line:sub(1, 5) == "date,") then
                lines[#lines + 1] = line
                local fields = Core.parseCsvLine(line)
                if fields[5] and fields[5] ~= "" then
                    seconds = seconds + (tonumber(fields[4]) or 0)
                end
            end
            isFirst = false
        end
        return lines, seconds
    end
    -- Whether a file holds exactly these rows, each once
    local function holdsOnce(path, entries, extra)
        local lines, seconds = written(path)
        local wanted, seen = {}, {}
        for _, entry in ipairs(entries) do
            wanted[entry.line] = true
        end
        for _, line in ipairs(lines) do
            if seen[line] or not (wanted[line] or line == extra) then
                return false, "a line twice or of no row: " .. line
            end
            seen[line] = true
        end
        local count = #entries + (extra and 1 or 0)
        return #lines == count and seconds == #entries * 5, #lines .. " line(s), " .. seconds .. " s"
    end
    -- Remove a test folder: its files, the folders named (the deepest first), then itself
    local function wipe(dir, folders)
        for _, file in ipairs(utils.walkDirectory(dir, { recursive = true, skipDotDirs = false }) or {}) do
            os.remove(file.path)
        end
        for _, folder in ipairs(folders or {}) do
            os.remove(utils.joinPath(dir, folder))
        end
        os.remove(dir)
    end

    -- ------------------------------------------------------------------
    -- A logger died with 200 rows in its journal (more than the last 8 KiB
    -- of a daily file hold). Whatever part of them had reached the file,
    -- recovery leaves each row there once, and so does a second recovery
    -- from the same journal.
    -- ------------------------------------------------------------------
    local batch = rowsOf(200)
    local function recovered(onDisk)
        utils.createDirectory(logs)
        os.remove(dayFile)
        if onDisk then
            Core.writeFileAtomic(dayFile, Core.TIME_HEADER .. "\n" .. onDisk)
        end
        for _ = 1, 2 do
            Core.writeFileAtomic(paths.journal, utils.encodeJSON({ version = 1, session = "S1", pending = batch }))
            Logger.recoverNow(paths, log)
        end
        return holdsOnce(dayFile, batch)
    end
    local before, beforeSaid = recovered(nil)
    check("recovery, the logger died before the write: every row is written, once", before, beforeSaid)
    local during, duringSaid = recovered(textOf(batch, 1, 120))
    check("recovery, it died in the middle of the rows: the rest is written, none twice", during, duringSaid)
    local after, afterSaid = recovered(textOf(batch, 1, 200))
    check("recovery, it died after the write: 200 rows on disk stay 200", after, afterSaid)
    local cutAt = batch[121].line:find(",active,", 1, true) + #",active"
    local torn, tornSaid = recovered(textOf(batch, 1, 120) .. batch[121].line:sub(1, cutAt))
    check("recovery, a row was cut short in its write: it is there once, and whole", torn, tornSaid)
    local bare, bareSaid = recovered(textOf(batch, 1, 120) .. batch[121].line)
    check("recovery, a row is whole but for its line break: not written a second time", bare, bareSaid)
    utils.createDirectory(logs)
    Core.writeFileAtomic(dayFile, Core.TIME_HEADER .. "\n" .. textOf(batch, 1, 2) .. "not a row of ours")
    Core.writeFileAtomic(paths.journal, utils.encodeJSON({ version = 1, session = "S1", pending = batch }))
    Logger.recoverNow(paths, log)
    local kept, keptSaid = holdsOnce(dayFile, batch, "not a row of ours")
    check("an unfinished line that is no row of the journal's is kept, on a line of its own", kept, keptSaid)
    check("a journal that was written out is gone", not utils.fileExists(paths.journal))

    -- ------------------------------------------------------------------
    -- The log folder is away (its drive is not there): rows are held in the
    -- data folder, more of them than a journal was ever allowed, and reach
    -- the log folder once it is back. Meanwhile nothing may be deleted or
    -- merged.
    -- ------------------------------------------------------------------
    local drive = utils.joinPath(scratch, "drive")      -- stands for a volume that is not mounted
    local awayLogs = utils.joinPath(drive, "logs")
    logInto(awayLogs)
    local many = rowsOf(3000)
    for _, entry in ipairs(rowsOf(2001, base + 86400)) do
        many[#many + 1] = entry
    end
    local queue = {}
    for index, entry in ipairs(many) do
        queue[index] = { kind = entry.kind, date = entry.date, line = entry.line }
    end
    local wrote, wroteErr = Logger.writeOut(paths, queue, awayLogs)
    check("the log folder is away: 5,001 rows are held, none is dropped and none stays queued",
        wrote == false and wroteErr ~= nil and #queue == 0 and Logger.heldRows(paths)
        and not utils.directoryExists(drive)
        and #written(utils.joinPath(paths.held, "2026-03-10_time.csv")) == 3000
        and #written(utils.joinPath(paths.held, "2026-03-11_time.csv")) == 2001, wroteErr)
    check("the held rows have no guide beside them", not utils.fileExists(utils.joinPath(paths.held, "README.md")))
    local ranHeld = false
    local _, _, _, heldTiming = Dialog.withLoggerPaused(paths, false, function()
        ranHeld = true
        return nothing, nil
    end)
    check("while rows are held, nothing is deleted or merged, and the window says why",
        not ranHeld and tostring(heldTiming.refused):find("has not reached the log folder", 1, true) ~= nil
        and Logger.heldRows(paths), heldTiming.refused)
    utils.createDirectory(drive)        -- the drive is back; a logger starts, or the window recovers
    local back, backErr = Logger.recoverNow(paths, log)
    local dayOne, dayOneSaid = holdsOnce(utils.joinPath(awayLogs, "2026-03-10_time.csv"), rowsOf(3000))
    local dayTwo, dayTwoSaid = holdsOnce(utils.joinPath(awayLogs, "2026-03-11_time.csv"), rowsOf(2001, base + 86400))
    check("the folder is back: every held row is in it, once, and nothing is held any more",
        back == true and dayOne and dayTwo and not Logger.heldRows(paths) and not utils.directoryExists(paths.held),
        tostring(backErr) .. " / " .. tostring(dayOneSaid) .. " / " .. tostring(dayTwoSaid))
    local ranFree = false
    Dialog.withLoggerPaused(paths, false, function()
        ranFree = true
        return nothing, nil
    end)
    check("with nothing held, a change runs again", ranFree)

    -- A row cut short while it was being held is still in the journal of
    -- that moment: it comes in by the journal, whole, and not by its piece
    local three = rowsOf(3, base + 7200, "Beta")
    utils.createDirectory(paths.held)
    Core.writeFileAtomic(utils.joinPath(paths.held, "2026-03-10_time.csv"),
        Core.TIME_HEADER .. "\n" .. three[1].line .. "\n" .. three[2].line:sub(1, 70))
    Core.writeFileAtomic(paths.journal, utils.encodeJSON({ version = 1, session = "S1", pending = { three[2], three[3] } }))
    -- Another log folder was chosen meanwhile: held rows go where the logs go now
    local moved = utils.joinPath(scratch, "moved")
    logInto(moved)
    local settled = Logger.recoverNow(paths, log)
    local movedOk, movedSaid = holdsOnce(utils.joinPath(moved, "2026-03-10_time.csv"), three)
    check("held rows go to the log folder of the moment, and a row cut short while held comes in whole",
        settled == true and movedOk and not Logger.heldRows(paths), movedSaid)
    logInto(logs)

    -- ------------------------------------------------------------------
    -- Render jobs the logger does not see the end of
    -- ------------------------------------------------------------------
    local statuses, queueJobs = {}, {}
    local project = {}
    function project:GetRenderJobList()
        return queueJobs
    end
    function project:GetRenderJobStatus(id)
        return { JobStatus = statuses[id], TimeTakenToRenderInMs = statuses[id] == "Complete" and 20000 or nil }
    end
    local function sample(rendering)
        return { projectHandle = project, project = "Alpha", timeline = "T1", rendering = rendering }
    end
    local function aJob(id, name)
        return { JobId = id, RenderJobName = name, TimelineName = "T1", TargetDir = "/out", OutputFilename = id .. ".mov" }
    end

    queueJobs, statuses = { aJob("j1", "Job 1") }, { j1 = "Rendering" }
    local RT = Logger.newRenderTracker()
    local opened = Logger.renderStep(RT, base, sample(true), false)
    local cutShort = Logger.closeRenders(RT, base + 30)
    check("a job that is rendering when the logger leaves gets one row, as Interrupted",
        #opened == 0 and #cutShort == 1 and cutShort[1].status == "Interrupted" and cutShort[1].jobName == "Job 1"
        and cutShort[1].start == base and cutShort[1].finish == base + 30 and cutShort[1].project == "Alpha"
        and RT.active == false and #Logger.closeRenders(RT, base + 40) == 0, #cutShort)

    queueJobs, statuses = { aJob("j1", "Job 1"), aJob("j2", "Job 2") }, { j1 = "Rendering", j2 = "Ready" }
    RT = Logger.newRenderTracker()
    Logger.renderStep(RT, base, sample(true), false)
    statuses.j1 = "Complete"
    local done = Logger.renderStep(RT, base + 20, sample(true), false)
    local leftOver = Logger.closeRenders(RT, base + 25)
    check("a job that finished has its row already and gets no second one; a job that never started gets none",
        #done == 1 and done[1].status == "Complete" and done[1].jobName == "Job 1" and #leftOver == 0, #leftOver)

    queueJobs, statuses = {}, {}
    RT = Logger.newRenderTracker()
    Logger.renderStep(RT, base, sample(true), false)
    local quickJournal = Logger.renderJournal(RT)
    local quick = Logger.closeRenders(RT, base + 12)
    check("a render with no job in the queue that is cut short: one Unlisted row, noted as interrupted",
        #quick == 1 and quick[1].status == "Unlisted" and quick[1].note == "interrupted" and quick[1].timeline == "T1"
        and quick[1].start == base and quick[1].finish == base + 12 and quickJournal.unlisted == "T1", #quick)
    RT = Logger.newRenderTracker()
    Logger.renderStep(RT, base, sample(true), false)
    local wholeQuick = Logger.renderStep(RT, base + 12, sample(false), false)
    check("the same render seen to its end is Unlisted without a note, as before",
        #wholeQuick == 1 and wholeQuick[1].status == "Unlisted" and wholeQuick[1].note == nil
        and #Logger.closeRenders(RT, base + 20) == 0)
    check("a tracker with no render open has nothing to close", #Logger.closeRenders(Logger.newRenderTracker(), base) == 0)

    -- The same from a journal, after a crash
    local renderFile = utils.joinPath(logs, "2026-03-10_renders.csv")
    os.remove(renderFile)
    Core.writeFileAtomic(paths.journal, utils.encodeJSON({ version = 1, session = "S1", lastT = base + 12,
        pending = {}, render = quickJournal }))
    Logger.recoverNow(paths, log)
    local renderLines = written(renderFile)
    check("a crash during such a render: recovery writes the same one row",
        #renderLines == 1 and renderLines[1]:find(",12,Unlisted,Alpha,T1,", 1, true) ~= nil
        and renderLines[1]:find(",interrupted,S1", 1, true) ~= nil, renderLines[1])
    os.remove(renderFile)
    Core.writeFileAtomic(paths.journal, utils.encodeJSON({ version = 1, session = "S1", lastT = base + 12,
        pending = {}, render = { start = base, project = "Alpha", jobs = {} } }))
    Logger.recoverNow(paths, log)
    check("a journal from before that mark writes no render row for a render without jobs",
        not utils.fileExists(renderFile))

    -- ------------------------------------------------------------------
    -- The guide, and a README of the user's own
    -- ------------------------------------------------------------------
    local own = utils.joinPath(scratch, "own")
    utils.createDirectory(own)
    local theirs = "# My project\n\nNotes of my own.\n"
    local ownReadme, ownGuide = utils.joinPath(own, "README.md"), utils.joinPath(own, CONFIG.OWN_README)
    Core.writeFileAtomic(ownReadme, theirs)
    local guided = Core.ensureReadme(own)
    Core.flushPending(rowsOf(1), own)       -- the logger's way in
    check("a README of the user's own stays byte for byte, and the guide goes beside it under its own name",
        guided == true and Core.readFile(ownReadme) == theirs and Core.readFile(ownGuide) == Core.README_TEXT)
    local ours = utils.joinPath(scratch, "ours")
    utils.createDirectory(ours)
    Core.writeFileAtomic(utils.joinPath(ours, "README.md"), Core.README_TEXT:match("^[^\n]*") .. "\n\nAn older guide.\n")
    Core.ensureReadme(ours)
    local fresh = utils.joinPath(scratch, "fresh")
    utils.createDirectory(fresh)
    Core.ensureReadme(fresh)
    check("the guide of an earlier version is brought up to date, and a folder without one gets README.md",
        Core.readFile(utils.joinPath(ours, "README.md")) == Core.README_TEXT
        and not utils.fileExists(utils.joinPath(ours, CONFIG.OWN_README))
        and Core.readFile(utils.joinPath(fresh, "README.md")) == Core.README_TEXT
        and not utils.fileExists(utils.joinPath(fresh, CONFIG.OWN_README)))

    -- ------------------------------------------------------------------
    -- A daily file that cannot be read is never taken for an empty one
    -- ------------------------------------------------------------------
    local days = utils.joinPath(scratch, "days")
    utils.createDirectory(days)
    local firstDay, secondDay = utils.joinPath(days, "2026-03-10_time.csv"), utils.joinPath(days, "2026-03-11_time.csv")
    Core.flushPending(rowsOf(120), days)                        -- 600 s of Alpha on the 10th
    Core.flushPending(rowsOf(60, base + 86400, "Beta"), days)   -- 300 s of Beta on the 11th
    local firstText = Core.readFile(firstDay)
    local exportDir = utils.joinPath(scratch, "exported")
    local good = Report.runExport(days, exportDir, nil, nil)
    local exportedRows = utils.joinPath(exportDir, "time_rows_all.csv")
    local goodText = Core.readFile(exportedRows)

    local realRead = Core.readFile
    local function unreadable(path)
        Core.readFile = function(asked)
            if asked == path then
                return nil, "Permission denied", 13
            end
            return realRead(asked)
        end
    end
    unreadable(secondDay)
    local short = Report.loadReport(days, nil, nil, nil)
    check("a report says which day it could not read, and counts the others",
        short ~= nil and short.total.active == 600 and #short.unread == 1 and short.unread[1].date == "2026-03-11"
        and tostring(short.unread[1].error):find("2026-03-11_time.csv", 1, true) ~= nil, short and #short.unread)
    local noPreview, previewErr, previewKind = Report.exportPreview(days, nil, nil)
    check("the Export window is told the period cannot be exported, and which file is why",
        noPreview == nil and previewKind == "unreadable" and tostring(previewErr):find("2026-03-11_time.csv", 1, true) ~= nil,
        previewErr)
    local badExport, badExportErr = Report.runExport(days, exportDir, nil, nil)
    check("an export with an unreadable day writes nothing: the earlier export stays as it was",
        good ~= nil and badExport == nil and tostring(badExportErr):find("2026-03-11_time.csv", 1, true) ~= nil
        and realRead(exportedRows) == goodText, badExportErr)
    local noDelete, noDeleteErr = Report.deleteLoggedTime(days, nil, nil, { projects = { Alpha = true }, timelines = {} })
    check("a delete with an unreadable day in its range changes no file at all",
        noDelete.files == 0 and noDelete.rows == 0 and noDeleteErr ~= nil and realRead(firstDay) == firstText
        and not utils.directoryExists(Report.deletedDir(days)), noDeleteErr)
    Core.readFile = realRead

    -- The list of render files cannot be had
    local realWalk, walks = utils.walkDirectory, 0
    utils.walkDirectory = function(dir, opts)
        walks = walks + 1
        if walks == 2 then
            return nil, "Could not list directory: " .. tostring(dir)
        end
        return realWalk(dir, opts)
    end
    local noList, noListErr = Report.exportPreview(days, nil, nil)
    utils.walkDirectory = realWalk
    check("render files that cannot be listed stop an export too, where they were left out without a word",
        noList == nil and tostring(noListErr):find("Could not list directory", 1, true) ~= nil, noListErr)

    -- ------------------------------------------------------------------
    -- The journal of the logger before: none, damaged, unreadable
    -- ------------------------------------------------------------------
    os.remove(paths.journal)
    local noJournal, noState = Logger.readJournal(paths)
    check("no journal: nothing to recover, and that is no fault",
        noJournal == nil and noState == "none" and Logger.recoverNow(paths, log) == true)
    local cutJournal = '{"version":1,"session":"S1","pending":[{"kind":"time","date":"2026-03-10","li'
    Core.writeFileAtomic(paths.journal, cutJournal)
    local damagedOk = Logger.recoverNow(paths, log)
    local aside = nil
    for _, file in ipairs(utils.walkDirectory(scratch, { recursive = false, skipDotDirs = false }) or {}) do
        if file.name:find("time_tracker_state.damaged-", 1, true) == 1 then
            aside = file.path
        end
    end
    check("a damaged journal is set aside under another name, whole, and not removed",
        damagedOk == true and not utils.fileExists(paths.journal) and aside ~= nil and Core.readFile(aside) == cutJournal,
        aside)

    local two = rowsOf(2, base + 10800, "Gamma")
    local goodJournal = utils.encodeJSON({ version = 1, session = "S1", pending = two })
    Core.writeFileAtomic(paths.journal, goodJournal)
    unreadable(paths.journal)
    local pendingNow = {}
    local firstTry = Logger.recoverJournal(paths, pendingNow, log)
    local windowTry, _, windowWhy = Logger.recoverNow(paths, log)
    local ranUnread = false
    local _, _, _, unreadTiming = Dialog.withLoggerPaused(paths, false, function()
        ranUnread = true
        return nothing, nil
    end)
    check("a journal that cannot be read is left where it is, and nothing is taken from it or changed around it",
        firstTry == "unreadable" and #pendingNow == 0 and windowTry == false and windowWhy == "journal"
        and realRead(paths.journal) == goodJournal and not ranUnread
        and tostring(unreadTiming.refused):find("journal could not be read", 1, true) ~= nil, unreadTiming.refused)
    Core.readFile = realRead
    local secondTry = Logger.recoverJournal(paths, pendingNow, log)
    check("the same journal, readable again, gives its rows: a failed read is tried again, not given up on",
        secondTry == "ok" and #pendingNow == 2 and pendingNow[1].line == two[1].line and pendingNow[1].recovered == true,
        secondTry)
    os.remove(paths.journal)

    -- ------------------------------------------------------------------
    -- Idle time across midnight, and a clock that is set back
    -- ------------------------------------------------------------------
    local cfg = { idleSeconds = 300, trackFocus = true, checkpointSeconds = 900, gapSeconds = 120 }
    local night = os.time({ year = 2026, month = 3, day = 10, hour = 23, min = 50, sec = 0 })
    local lastInput = night + 480           -- 23:58:00
    local midnight = Core.nextMidnight(night)
    -- Samples every five seconds until endT, the last input at 23:58 and,
    -- when given, input again from resumeT on. Returns the seconds per day
    -- and state, and whether every row lies inside one day.
    local function overMidnight(endT, resumeT)
        local E, rows = Core.newEngine(), {}
        local function take(list)
            for _, row in ipairs(list) do
                rows[#rows + 1] = row
            end
        end
        for t = night, endT, 5 do
            local idle = 0
            if t > lastInput and not (resumeT and t >= resumeT) then
                idle = t - lastInput
            end
            take(Core.engineStep(E, { t = t, front = true, idle = idle, project = "Alpha", timeline = "T",
                page = "edit" }, cfg))
        end
        take(Core.engineClose(E, endT, "stopped"))
        local sums, oneDay = {}, true
        for _, row in ipairs(rows) do
            local key = Core.dayOf(row.start) .. " " .. row.state
            sums[key] = (sums[key] or 0) + (row.finish - row.start)
            oneDay = oneDay and Core.dayOf(row.start) == Core.dayOf(row.finish - 1)
        end
        return sums, oneDay
    end
    local idleSums, idleOneDay = overMidnight(midnight + 180)
    check("idle that starts before midnight is idle on both days: 120 s on the first, 180 s on the second",
        idleSums["2026-03-10 active"] == 480 and idleSums["2026-03-10 idle"] == 120
        and idleSums["2026-03-11 idle"] == 180 and idleSums["2026-03-11 active"] == nil and idleOneDay,
        tostring(idleSums["2026-03-10 active"]) .. " / " .. tostring(idleSums["2026-03-10 idle"]))
    local workSums, workOneDay = overMidnight(midnight + 120, midnight + 60)
    check("work that goes on after midnight is active on both days, and no row crosses midnight",
        workSums["2026-03-10 active"] == 600 and workSums["2026-03-11 active"] == 120
        and workSums["2026-03-10 idle"] == nil and workSums["2026-03-11 idle"] == nil and workOneDay,
        tostring(workSums["2026-03-10 active"]) .. " / " .. tostring(workSums["2026-03-11 active"]))

    -- The window's open span, while it still reaches back over midnight
    local empty = utils.joinPath(scratch, "empty")
    utils.createDirectory(empty)
    local openJournal = { lastT = midnight + 100,
        span = { start = midnight - 50, state = "active", project = "Alpha", timeline = "T", page = "edit" } }
    local openReport = Report.loadReport(empty, nil, nil, openJournal)
    local secondOnly = Report.loadReport(empty, "2026-03-11", "2026-03-11", openJournal)
    local perDay = {}
    for _, cell in ipairs(openReport.cells) do
        perDay[cell.date] = cell.seconds.active
    end
    check("an open span that reaches back over midnight counts on each day for its part",
        perDay["2026-03-10"] == 50 and perDay["2026-03-11"] == 100 and openReport.openSeconds == 150
        and openReport.firstDay == "2026-03-10" and openReport.lastDay == "2026-03-11"
        and secondOnly.total.active == 100 and secondOnly.openSeconds == 100, perDay["2026-03-10"])

    -- The clock is set back 30 s while logging: the rows before and after
    -- can share clock time (the one exception to "rows never overlap"), and
    -- their seconds are the time that was sampled, no more
    local E, clockRows = Core.newEngine(), {}
    local function tick(t)
        for _, row in ipairs(Core.engineStep(E, { t = t, front = true, idle = 0, project = "Alpha", timeline = "T",
            page = "edit" }, cfg)) do
            clockRows[#clockRows + 1] = row
        end
    end
    tick(base)
    tick(base + 5)
    for t = base - 25, base + 10, 5 do
        tick(t)
    end
    for _, row in ipairs(Core.engineClose(E, base + 10, "stopped")) do
        clockRows[#clockRows + 1] = row
    end
    check("a clock set back: the span ends as a gap, a new one starts, and the seconds are the time sampled",
        #clockRows == 2 and clockRows[1].reason == "gap" and clockRows[1].finish - clockRows[1].start == 5
        and clockRows[2].start == base - 25 and clockRows[2].finish - clockRows[2].start == 35, #clockRows)

    -- ------------------------------------------------------------------
    -- What the window says
    -- ------------------------------------------------------------------
    local function plain(html)
        return (html:gsub("<[^>]+>", ""):gsub("&nbsp;", " "))
    end
    local goodColor = Dialog.statusLine({ installed = true, running = true })
    local folderColor, folderFilled, folderText = Dialog.statusLine({ installed = true, running = true, outputError = "x" })
    local _, _, journalText = Dialog.statusLine({ installed = true, running = true, journalError = "x" })
    local _, _, apiText = Dialog.statusLine({ installed = true, waiting = true, apiDown = true })
    check("a logger that runs with something in its way is not shown as well: an amber ring and what it is",
        folderColor ~= goodColor and folderFilled == false and plain(folderText) == "Logging on  log folder unavailable"
        and plain(journalText) == "Logging on  journal not saved" and plain(apiText) == "Logging on  Resolve not answering",
        plain(folderText))
    check("the Export window tells time that is still being recorded, and a file it cannot read, from no time at all",
        Dialog.exportCardHtml("week", nil, nil, "open"):find("Nothing to export yet", 1, true) ~= nil
        and Dialog.exportCardHtml("week", nil, nil, "open"):find("within 15 minutes", 1, true) ~= nil
        and Dialog.exportCardHtml("week", nil, "Could not read x.csv.", "unreadable")
            :find("This period cannot be exported", 1, true) ~= nil
        and Dialog.exportCardHtml("week", nil, nil, nil):find("Nothing to export<", 1, true) ~= nil)

    -- Names in other scripts than the Latin one: three bytes a character here
    local a, i = "\227\129\130", "\227\129\132"
    local thirty = string.rep(a, 30)
    local forty = string.rep(a, 20) .. string.rep(i, 20)
    check("a long name is cut between characters, never inside one, and counted in characters",
        Core.shortenMiddle(thirty, 32) == thirty
        and Core.shortenMiddle(forty, 32) == string.rep(a, 14) .. "..." .. string.rep(i, 14)
        and Core.shortenMiddle("abcdefghij", 7) == "ab...ij" and Core.shortenMiddle("abc", 7) == "abc",
        Core.shortenMiddle(forty, 32))

    -- ------------------------------------------------------------------
    -- A pause that is kept alive, and the locks
    -- ------------------------------------------------------------------
    local function pauseStamp()
        return tonumber((Core.readFile(paths.stop) or ""):match("^(%d+) pause"))
    end
    Core.writeFileAtomic(paths.stop, (os.time() - 60) .. " pause\n")
    Logger.keepPaused(paths)
    local keptStamp = pauseStamp()
    Core.writeFileAtomic(paths.stop, "100\n")
    Logger.keepPaused(paths)
    local stopText = Core.readFile(paths.stop)
    os.remove(paths.stop)
    Logger.keepPaused(paths)
    check("a pause is written again while its window is at work; a stop stays a stop, and none stays none",
        keptStamp ~= nil and os.time() - keptStamp <= 2 and stopText == "100\n" and not utils.fileExists(paths.stop),
        keptStamp)

    check("a process stands in for the logger again", holdLock(paths))
    local refreshEvery = CONFIG.PAUSE_REFRESH_S
    CONFIG.PAUSE_REFRESH_S = 0
    Logger.writeHeartbeat(paths, "paused", "S1")
    local stampInside = nil
    Dialog.withLoggerPaused(paths, true, function(keep)
        Core.writeFileAtomic(paths.stop, (os.time() - 100) .. " pause\n")  -- the pause, grown old under a long change
        keep()
        stampInside = pauseStamp()
        Logger.writeHeartbeat(paths, "run", "S1")
        return nothing, nil
    end)
    CONFIG.PAUSE_REFRESH_S = refreshEvery
    check("a long change keeps its pause from running out",
        stampInside ~= nil and os.time() - stampInside <= 2 and not utils.fileExists(paths.stop), stampInside)
    releaseLock(paths)
    os.remove(paths.heartbeat)

    if Core.LOCKS then
        local mine = Core.claim(paths, "window")
        local again = Core.claim(paths, "window")
        local other = Core.claim(paths)     -- the logger's lock is another one
        Core.letGo(paths)
        Core.letGo(paths, "window")
        check("the window's lock: taken once per process, and apart from the logger's",
            mine == true and again == true and other == true)
    end
    if Core.LOCKS then
        check("a process stands in for an open window", holdLock(paths, false, "window"))
        local second, secondWhy = Core.claim(paths, "window")
        local waited = Core.claim(paths, "window", 0.3)
        local loggers = Core.claim(paths)   -- an open window does not stand in a logger's way
        Core.letGo(paths)
        check("while another process has the window's lock, a second window does not get it",
            second == false and secondWhy == (not WIN and "taken" or nil) and waited == false and loggers == true,
            secondWhy)
        releaseLock(paths, "window")
        check("once that process is gone the lock is free", Core.claim(paths, "window") == true)
        if not WIN then
            local _, noFolder = Core.claim({ dataDir = utils.joinPath(scratch, "no_such_folder") }, "window")
            check("Mac: a lock that cannot be had at all is told apart from one that is taken", noFolder == "unavailable",
                noFolder)
            -- A program started while the lock is held must not carry it on:
            -- the logger is started from the window and outlives it
            os.execute("/bin/sleep 3 >/dev/null 2>&1 &")
            Core.letGo(paths, "window")
            local free = os.execute("/usr/bin/lockf -k -s -t 0 " .. utils.shellQuote(utils.joinPath(scratch,
                "time_tracker_window.lock")) .. " /usr/bin/true")
            check("Mac: a program started from the window does not hold the window's lock after it",
                Core.execSucceeded(free))
        end
        Core.letGo(paths, "window")
    end

    log.close()     -- Windows removes no file that is open
    wipe(scratch, { "logs", "drive/logs", "drive", "moved", "own", "ours", "fresh",
        "days/" .. CONFIG.DELETED_FOLDER, "days", "exported", "empty", "held" })
    check("the release test folder is cleaned up", not utils.directoryExists(scratch))
end

-- The checks for the findings of the second release review: a change to the
-- daily files that the logger writes into, rows handed over by a journal
-- beyond the queue's limit, and a README of the user's own that looks like
-- the guide. A function of their own, run through pcall like the one above.
local function checkSecondReview(check)
    local scratch = os.tmpname()
    os.remove(scratch)
    utils.createDirectory(scratch)
    local paths = {
        dataDir = scratch, scriptPath = utils.joinPath(scratch, "no_such_script.lua"),
        settings = utils.joinPath(scratch, "user_preferences.json"),
        journal = utils.joinPath(scratch, "time_tracker_state.json"),
        heartbeat = utils.joinPath(scratch, "time_tracker_heartbeat"),
        stop = utils.joinPath(scratch, "time_tracker_stop"),
        log = utils.joinPath(scratch, "time_tracker.log"),
        held = utils.joinPath(scratch, "held"),
    }
    local noHook = utils.joinPath(scratch, "no_hook.scriptlib")
    Core.writeFileAtomic(paths.settings, utils.encodeJSON({ [Core.SETTINGS_KEY] = { outputDir = utils.joinPath(scratch, "logs") } }))
    local base = os.time({ year = 2026, month = 3, day = 10, hour = 12, min = 0, sec = 0 })
    local nothing = { rows = 0, renderRows = 0, seconds = {}, files = 0 }
    local folders = {}      -- every folder made in here, for the cleanup at the end

    -- The n-th five-second row of a day (0: the 10th of March, 1: the 11th)
    local function rowOf(day, n, project)
        local start = base + day * 86400 + (n - 1) * 5
        return Core.timeEntry({ start = start, finish = start + 5, state = "active", project = project,
            timeline = "Cut", page = "edit", reason = "change" }, "S1")
    end
    local function lineOf(day, n, project)
        return rowOf(day, n, project).line
    end
    -- A log folder with two days in it: Alpha, Beta, Alpha on the first and
    -- Alpha, Beta on the second
    local function twoDays(name)
        local folder = utils.joinPath(scratch, name)
        utils.createDirectory(folder)
        folders[#folders + 1] = name
        Core.flushPending({ rowOf(0, 1, "Alpha"), rowOf(0, 2, "Beta"), rowOf(0, 3, "Alpha"),
            rowOf(1, 1, "Alpha"), rowOf(1, 2, "Beta") }, folder)
        return folder, utils.joinPath(folder, "2026-03-10_time.csv"), utils.joinPath(folder, "2026-03-11_time.csv")
    end
    -- The data lines of a file, as one text
    local function rowsIn(path)
        local lines, isFirst = {}, true
        for line in (Core.readFile(path) or ""):gmatch("[^\r\n]+") do
            if not (isFirst and line:sub(1, 5) == "date,") then
                lines[#lines + 1] = line
            end
            isFirst = false
        end
        return table.concat(lines, "\n")
    end
    local function lines(...)
        return table.concat({ ... }, "\n")
    end
    -- The logger, back at work while a change is still running, writes five
    -- seconds of a project that the change has nothing to do with
    local function loggerWrites(folder)
        Core.flushPending({ rowOf(1, 3, "Gamma") }, folder)
    end
    -- What a change is given to call before each file. This one lets the
    -- logger write just before the second file is worked on: after that file
    -- was read, before it is replaced.
    local function writesBeforeSecondFile(folder, still)
        local calls = 0
        return function()
            calls = calls + 1
            if calls == 2 then
                loggerWrites(folder)
            end
            if still then
                return still()
            end
        end
    end
    local alphaOnly = { projects = { Alpha = true }, timelines = {} }
    local changedText = " was changed by something else in the meantime"

    -- ------------------------------------------------------------------
    -- Delete: the logger wrote into a file after it was read
    -- ------------------------------------------------------------------
    local delFolder, delOne, delTwo = twoDays("del")
    folders[#folders + 1] = "del/" .. CONFIG.DELETED_FOLDER
    local cut, cutErr = Report.deleteLoggedTime(delFolder, nil, nil, alphaOnly, writesBeforeSecondFile(delFolder))
    check("delete: a file the logger wrote into since it was read is not replaced, and the delete stops there",
        cut.files == 1 and cut.rows == 2 and tostring(cutErr) == delTwo .. changedText, cutErr)
    check("delete: the logger's row is in that file, once, beside every row that was there",
        rowsIn(delTwo) == lines(lineOf(1, 1, "Alpha"), lineOf(1, 2, "Beta"), lineOf(1, 3, "Gamma")), rowsIn(delTwo))
    check("delete: the file before it was changed, and only its rows are in the Deleted folder",
        rowsIn(delOne) == lineOf(0, 2, "Beta")
        and rowsIn(utils.joinPath(Report.deletedDir(delFolder), "2026-03-10_time.csv"))
            == lines(lineOf(0, 1, "Alpha"), lineOf(0, 3, "Alpha"))
        and not utils.fileExists(utils.joinPath(Report.deletedDir(delFolder), "2026-03-11_time.csv")), rowsIn(delOne))
    local again, againErr = Report.deleteLoggedTime(delFolder, nil, nil, alphaOnly)
    check("delete: asked again with the logger out of the way, the rest goes and the logger's row stays, once",
        againErr == nil and again.files == 1 and again.rows == 1
        and rowsIn(delTwo) == lines(lineOf(1, 2, "Beta"), lineOf(1, 3, "Gamma")), rowsIn(delTwo))

    -- ------------------------------------------------------------------
    -- Merge: the same
    -- ------------------------------------------------------------------
    local mergeFolder, mergeOne, mergeTwo = twoDays("mrg")
    local mergeKept = utils.joinPath(mergeFolder, CONFIG.MERGED_FOLDER)
    folders[#folders + 1] = "mrg/" .. CONFIG.MERGED_FOLDER
    local joined, joinedErr = Report.mergeLoggedTime(mergeFolder, { "Alpha", "Beta" }, "Alpha",
        writesBeforeSecondFile(mergeFolder))
    check("merge: a file the logger wrote into since it was read is not replaced, and the merge stops there",
        joined.files == 1 and joined.rows == 1 and tostring(joinedErr) == mergeTwo .. changedText, joinedErr)
    check("merge: the logger's row is in that file, once, and the rows there keep their names",
        rowsIn(mergeTwo) == lines(lineOf(1, 1, "Alpha"), lineOf(1, 2, "Beta"), lineOf(1, 3, "Gamma")), rowsIn(mergeTwo))
    check("merge: the file before it was merged, and only its row is in the Merged folder",
        rowsIn(mergeOne) == lines(lineOf(0, 1, "Alpha"), lineOf(0, 2, "Alpha"), lineOf(0, 3, "Alpha"))
        and rowsIn(utils.joinPath(mergeKept, "2026-03-10_time.csv")) == lineOf(0, 2, "Beta")
        and not utils.fileExists(utils.joinPath(mergeKept, "2026-03-11_time.csv")), rowsIn(mergeOne))
    local rejoined, rejoinedErr = Report.mergeLoggedTime(mergeFolder, { "Alpha", "Beta" }, "Alpha")
    check("merge: asked again with the logger out of the way, the rest is merged and the logger's row stays, once",
        rejoinedErr == nil and rejoined.files == 1 and rejoined.rows == 1
        and rowsIn(mergeTwo) == lines(lineOf(1, 1, "Alpha"), lineOf(1, 2, "Alpha"), lineOf(1, 3, "Gamma")),
        rowsIn(mergeTwo))

    -- ------------------------------------------------------------------
    -- The window says what happened, for a delete and for a merge
    -- ------------------------------------------------------------------
    local function placeOf(name, index)
        return { row = { key = name, label = name, seconds = { active = 15 }, children = {} }, rowIndex = index }
    end
    local winFolder, _, winTwo = twoDays("win")
    folders[#folders + 1] = "win/" .. CONFIG.DELETED_FOLDER
    local realDelete = Report.deleteLoggedTime
    Report.deleteLoggedTime = function(dir, fromDay, toDay, targets, still)
        return realDelete(dir, fromDay, toDay, targets, writesBeforeSecondFile(dir, still))
    end
    local ranDelete, deleteRun = pcall(Dialog.deletePlaced, paths, noHook, winFolder, nil, nil, "All time",
        { placeOf("Alpha", 1) }, function() return true end)
    Report.deleteLoggedTime = realDelete
    local said = ranDelete and deleteRun.problems and deleteRun.problems[1] or tostring(deleteRun)
    check("the window says that the delete stopped early, at which file and why, and what was deleted before",
        ranDelete and deleteRun.changed == true and deleteRun.note == nil and #deleteRun.problems == 1
        and said == "The delete stopped early: " .. winTwo .. changedText .. ". under 1m was deleted before that."
        and rowsIn(winTwo) == lines(lineOf(1, 1, "Alpha"), lineOf(1, 2, "Beta"), lineOf(1, 3, "Gamma")), said)

    local win2Folder, _, win2Two = twoDays("win2")
    folders[#folders + 1] = "win2/" .. CONFIG.MERGED_FOLDER
    local realMerge = Report.mergeLoggedTime
    Report.mergeLoggedTime = function(dir, projects, name, still)
        return realMerge(dir, projects, name, writesBeforeSecondFile(dir, still))
    end
    local ranMerge, mergeRun = pcall(Dialog.mergePlaced, paths, noHook, win2Folder,
        { placeOf("Alpha", 1), placeOf("Beta", 2) }, function() return "Alpha" end)
    Report.mergeLoggedTime = realMerge
    local mergeSaid = ranMerge and mergeRun.problems and mergeRun.problems[1] or tostring(mergeRun)
    check("the window says that the merge stopped early, at which file and why, and what was renamed before",
        ranMerge and mergeRun.changed == true and mergeRun.note == nil and #mergeRun.problems == 1
        and mergeSaid == "The merge stopped early: " .. win2Two .. changedText .. ". 1 row(s) were renamed before that."
        and rowsIn(win2Two) == lines(lineOf(1, 1, "Alpha"), lineOf(1, 2, "Beta"), lineOf(1, 3, "Gamma")), mergeSaid)

    -- ------------------------------------------------------------------
    -- The pause the window asked for is gone before the change is done
    -- ------------------------------------------------------------------
    local lostFolder, lostOne, lostTwo = twoDays("lost")
    local lostBefore = Core.readFile(lostOne) .. Core.readFile(lostTwo)
    local lost, lostErr = Report.deleteLoggedTime(lostFolder, nil, nil, alphaOnly, function() return false end)
    check("a change that is told the files are no longer its own writes nothing, and says why",
        lost.files == 0 and lost.rows == 0 and lostErr == "the logger went back to logging before the change was done"
        and Core.readFile(lostOne) .. Core.readFile(lostTwo) == lostBefore
        and not utils.directoryExists(Report.deletedDir(lostFolder)), lostErr)

    check("a process stands in for a logger that steps aside", holdLock(paths))
    Logger.writeHeartbeat(paths, "paused", "S1")
    local stoodBefore, stoodAfter, lockedInside = nil, nil, nil
    Dialog.withLoggerPaused(paths, true, function(still)
        stoodBefore = still()
        if not WIN and Core.LOCKS then
            -- What another process sees of the edit lock meanwhile
            lockedInside = not Core.execSucceeded(os.execute("/usr/bin/lockf -k -s -t 0 "
                .. utils.shellQuote(utils.joinPath(scratch, "time_tracker_edit.lock")) .. " /usr/bin/true"))
        end
        os.remove(paths.stop)       -- the pause ran out: a logger with no lock to ask by lets it
        stoodAfter = still()
        Logger.writeHeartbeat(paths, "run", "S1")
        return nothing, nil
    end)
    check("the window knows whether its pause still stands: before each file it asks, and is told once it is gone",
        stoodBefore == true and stoodAfter == false, tostring(stoodBefore) .. " / " .. tostring(stoodAfter))
    releaseLock(paths)
    os.remove(paths.heartbeat)
    if not WIN and Core.LOCKS then
        local freeAfter = Core.execSucceeded(os.execute("/usr/bin/lockf -k -s -t 0 "
            .. utils.shellQuote(utils.joinPath(scratch, "time_tracker_edit.lock")) .. " /usr/bin/true"))
        check("Mac: the window holds the edit lock for as long as its change runs, and no longer",
            lockedInside == true and freeAfter, tostring(lockedInside) .. " / " .. tostring(freeAfter))
    end

    -- ------------------------------------------------------------------
    -- The logger's side: a pause does not run out under a change that is
    -- still running, however old it is
    -- ------------------------------------------------------------------
    if Core.LOCKS then
        check("a process stands in for a window at work on the daily files", holdLock(paths, false, "edit"))
        Core.writeFileAtomic(paths.stop, (os.time() - CONFIG.PAUSE_EXPIRES_S - 5) .. " pause\n")
        local during = Logger.stopRequest(paths)
        local keptFile = utils.fileExists(paths.stop)
        local ranBusy = false
        local _, _, _, busy = Dialog.withLoggerPaused(paths, false, function()
            ranBusy = true
            return nothing, nil
        end)
        local stillHeld = Logger.stopRequest(paths)     -- the refusal let go of nothing that was not its own
        releaseLock(paths, "edit")
        local after = Logger.stopRequest(paths)
        check("a pause past its time stands for as long as a window is at work on the files",
            during == "pause" and keptFile and stillHeld == "pause", tostring(during) .. " / " .. tostring(stillHeld))
        check("and runs out once that window is done, or gone", after == nil and not utils.fileExists(paths.stop), after)
        check("a second change is refused while one is running, and nothing is touched",
            not ranBusy and tostring(busy.refused):find("being changed from another Time Tracker window", 1, true) ~= nil,
            busy.refused)
    end
    os.remove(paths.stop)

    -- ------------------------------------------------------------------
    -- The queue's limit: the oldest rows go only once neither folder took
    -- them. A limit of three here, where the logger's is MAX_PENDING_ROWS.
    -- ------------------------------------------------------------------
    local function fiveRows()
        local rows = {}
        for n = 1, 5 do
            rows[n] = rowOf(0, n, "Alpha")
            rows[n].recovered = true    -- as a journal hands them over
        end
        return rows
    end
    local queueLogs = utils.joinPath(scratch, "queue")
    utils.createDirectory(queueLogs)
    folders[#folders + 1] = "queue"
    local queue = fiveRows()
    local wrote, wroteErr, dropped = Logger.writeOut(paths, queue, queueLogs, 3)
    local five = fiveRows()
    check("more rows than the limit, and a log folder that takes them: every row is written, the oldest too",
        wrote == true and dropped == 0 and #queue == 0
        and rowsIn(utils.joinPath(queueLogs, "2026-03-10_time.csv"))
            == lines(five[1].line, five[2].line, five[3].line, five[4].line, five[5].line), wroteErr)
    local awayLogs = utils.joinPath(utils.joinPath(scratch, "no_drive"), "logs")    -- a drive that is not there
    queue = fiveRows()
    local heldOk, _, heldDropped = Logger.writeOut(paths, queue, awayLogs, 3)
    local heldFile = utils.joinPath(paths.held, "2026-03-10_time.csv")
    check("the log folder is away: every row is held, the oldest too, and none is dropped",
        heldOk == false and heldDropped == 0 and #queue == 0
        and rowsIn(heldFile) == lines(five[1].line, five[2].line, five[3].line, five[4].line, five[5].line),
        rowsIn(heldFile))
    os.remove(heldFile)
    os.remove(paths.held)
    Core.writeFileAtomic(paths.held, "a file where the folder of held rows would go\n")
    queue = fiveRows()
    local stuckOk, _, stuckDropped = Logger.writeOut(paths, queue, awayLogs, 3)
    check("neither folder takes rows: only then do the oldest go, down to the limit",
        stuckOk == false and stuckDropped == 2 and #queue == 3
        and queue[1].line == five[3].line and queue[3].line == five[5].line, stuckDropped)
    queue = fiveRows()
    local _, _, noneDropped = Logger.writeOut(paths, queue, awayLogs)
    check("and without a limit (what the window writes out for a logger that is gone) none goes",
        noneDropped == 0 and #queue == 5, noneDropped)
    os.remove(paths.held)

    -- ------------------------------------------------------------------
    -- A README of the user's own whose heading begins like the guide's, and
    -- a file of the user's own under the guide's other name
    -- ------------------------------------------------------------------
    local heading = Core.README_TEXT:match("^[^\n]*")
    local function folderWith(name, readme, guide)
        local folder = utils.joinPath(scratch, name)
        utils.createDirectory(folder)
        folders[#folders + 1] = name
        if readme then
            Core.writeFileAtomic(utils.joinPath(folder, "README.md"), readme)
        end
        if guide then
            Core.writeFileAtomic(utils.joinPath(folder, CONFIG.OWN_README), guide)
        end
        return folder, utils.joinPath(folder, "README.md"), utils.joinPath(folder, CONFIG.OWN_README)
    end
    local teamText = heading .. " for our team\n\nWho logs where, and what the projects are called.\n"
    local ownText = "Our own notes, under the name the guide would take.\n"

    local team, teamReadme, teamGuide = folderWith("team", teamText, ownText)
    local teamOk = Core.ensureReadme(team)      -- the logger's start, on first enable and after Change Folder
    Core.flushPending({ rowOf(0, 1, "Alpha") }, team)   -- and every write of rows
    local teamFiles = {}
    for _, file in ipairs(utils.walkDirectory(team, { recursive = true, skipDotDirs = false }) or {}) do
        teamFiles[#teamFiles + 1] = file.name
    end
    table.sort(teamFiles)
    check("a README whose heading only begins like the guide's, and a file of the user's own under the guide's "
        .. "other name: both stay byte for byte, the folder gets no guide and still takes rows",
        teamOk == true and Core.readFile(teamReadme) == teamText and Core.readFile(teamGuide) == ownText
        and table.concat(teamFiles, ", ") == "2026-03-10_time.csv, README.md, " .. CONFIG.OWN_README,
        table.concat(teamFiles, ", "))

    local alone, aloneReadme, aloneGuide = folderWith("alone", teamText, nil)
    Core.ensureReadme(alone)
    check("that README alone: it stays byte for byte, and the guide goes beside it",
        Core.readFile(aloneReadme) == teamText and Core.readFile(aloneGuide) == Core.README_TEXT)

    local older = heading .. "\r\n\r\nThe guide of an earlier version, with other line ends.\r\n"
    local earlier, earlierReadme, earlierGuide = folderWith("earlier", older, nil)
    Core.ensureReadme(earlier)
    local beside, besideReadme, besideGuide = folderWith("beside", "# Our project\n", heading .. "\n\nAn older guide.\n")
    Core.ensureReadme(beside)
    check("the guide of an earlier version is still brought up to date, under either name",
        Core.readFile(earlierReadme) == Core.README_TEXT and not utils.fileExists(earlierGuide)
        and Core.readFile(besideReadme) == "# Our project\n" and Core.readFile(besideGuide) == Core.README_TEXT)

    for _, file in ipairs(utils.walkDirectory(scratch, { recursive = true, skipDotDirs = false }) or {}) do
        os.remove(file.path)
    end
    table.sort(folders, function(a, b) return #a > #b end)     -- a folder inside another goes first
    for _, folder in ipairs(folders) do
        os.remove(utils.joinPath(scratch, folder))
    end
    os.remove(scratch)
    check("the second review's test folder is cleaned up", not utils.directoryExists(scratch))
end

-- The checks for page names, for time that was logged without a page and
-- for the pages under a project. A function of their own for the same
-- reason.
local function checkPagesAndShares(check)
    check("a page reads as Resolve writes it, and a missing one is named",
        Report.pageLabel("edit") == "Edit" and Report.pageLabel("fairlight") == "Fairlight"
        and Report.pageLabel("") == "(no page)" and Report.pageLabel(nil) == "(no page)")
    check("a sample without a page keeps the page before it",
        Logger.namedOr("color", "edit") == "color" and Logger.namedOr(nil, "edit") == "edit"
        and Logger.namedOr("", "edit") == "edit" and Logger.namedOr(nil, "") == "")
    check("a share reads as a whole percent", Report.shareText(62, 100) == "62%" and Report.shareText(1, 1000) == "<1%"
        and Report.shareText(0, 100) == "0%" and Report.shareText(100, 100) == "100%" and Report.shareText(5, 0) == "")

    -- Rows as a logger from before namedOr wrote them: no page while a
    -- render ran, and none for the odd sample
    local function row(seconds, state, timeline, page, session)
        return Core.csvLine({ "2026-03-10", "s", "e", seconds, state, "Job", timeline, page, session, "change" })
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
    local carry, pages = Report.pageCarrier(), {}
    for index, line in ipairs(lines) do
        pages[index] = carry(Core.parseCsvLine(line))[8]
    end
    check("a row without a page takes the page before it, inside its own session only",
        table.concat(pages, ",") == ",edit,edit,deliver,deliver,deliver,,color", table.concat(pages, ","))

    local folder = os.tmpname()
    os.remove(folder)
    utils.createDirectory(folder)
    local dayFile = utils.joinPath(folder, "2026-03-10_time.csv")
    local asLogged = Core.TIME_HEADER .. "\n" .. table.concat(lines, "\n") .. "\n"
    Core.writeFileAtomic(dayFile, asLogged)
    local report = Report.loadReport(folder, nil, nil, nil)
    local byLabel = {}
    for _, pageRow in ipairs(Report.reportView(report, "page").rows) do
        byLabel[pageRow.label] = pageRow.seconds
    end
    check("the table counts a render on the page it was started from, and the file stays as logged",
        byLabel.Deliver ~= nil and byLabel.Deliver.render == 900 and byLabel.Deliver.away == 60
        and byLabel.Deliver.active == 300 and byLabel.Edit.active == 605 and byLabel.Color.active == 120
        and byLabel["(no page)"].active == 70 and Core.readFile(dayFile) == asLogged)

    local exportDir = folder .. "_export"
    local exported = Report.runExport(folder, exportDir, nil, nil)
    local summary = exported and Core.readFile(utils.joinPath(exportDir, exported.files[1])) or ""
    local rowsText = exported and Core.readFile(utils.joinPath(exportDir, exported.files[2])) or ""
    check("the summary export counts the same way, and the rows export holds the rows as logged",
        summary:find("2026-03-10,Job,Cut,Deliver,0.083,0.250,0.000,0.017\n", 1, true) ~= nil
        and summary:find("2026-03-10,Job,Cut,,0.011,0.000,0.000,0.000\n", 1, true) ~= nil
        and rowsText == asLogged, summary)

    -- Under a project: working time is 1095 s active and 900 s render
    local job = Report.reportView(report, "project", nil, nil, "page").rows[1]
    local pageSum = 0
    for _, child in ipairs(job.children) do
        pageSum = pageSum + Report.loggedSeconds(child.seconds)
    end
    check("a project's pages: most worked first, each with its share of the project's working time",
        #job.children == 4 and job.children[1].label == "Deliver  60%" and job.children[2].label == "Edit  30%"
        and job.children[3].label == "Color  6%" and job.children[4].label == "(no page)  4%"
        and job.children[1].key == "deliver" and job.children[1].kind == "page"
        and job.children[1].seconds.render == 900 and pageSum == Report.loggedSeconds(job.seconds),
        job.children[1].label)
    check("left to itself a project lists its timelines, and each line says what it is",
        Report.reportView(report, "project").rows[1].children[1].label == "Cut"
        and Report.reportView(report, "project").rows[1].children[1].kind == "timeline"
        and Report.reportView(report, "project", nil, nil, "timeline").rows[1].children[2].label == "Grade"
        and Report.reportView(report, "project", nil, nil, "project").rows[1].children[1].kind == "timeline")
    -- What the rows of the other groupings open into
    local dayPages = Report.reportView(report, "day", nil, nil, "page").rows[1]
    local dayTimelines = Report.reportView(report, "day", nil, nil, "timeline").rows[1]
    local timelineSum = 0
    for _, child in ipairs(dayTimelines.children) do
        timelineSum = timelineSum + Report.loggedSeconds(child.seconds)
    end
    check("a day and a page open into projects, unless the settings ask for something else they can show",
        Report.reportView(report, "day").rows[1].children[1].label == "Job"
        and Report.reportView(report, "day").rows[1].children[1].kind == "project"
        and Report.reportView(report, "page").rows[1].children[1].kind == "project"
        and Report.reportView(report, "page", nil, nil, "page").rows[1].children[1].label == "Job"
        and dayPages.children[1].kind == "page" and dayPages.children[1].label == "Deliver  60%"
        and #dayPages.children == 4, dayPages.children[1].label)
    check("timelines under a day or a page are named with their project, and add up to the row",
        dayTimelines.children[1].kind == "timeline" and dayTimelines.children[1].label:find("^Job / ") ~= nil
        and timelineSum == Report.loggedSeconds(dayTimelines.seconds)
        and Report.reportView(report, "page", nil, nil, "timeline").rows[1].children[1].label:find("^Job / ") ~= nil,
        dayTimelines.children[1].label)
    local twoProjects = Report.newReport()
    Report.addSeconds(twoProjects, "2026-03-10", "One", "Timeline 1", "edit", "active", 600)
    Report.addSeconds(twoProjects, "2026-03-10", "Two", "Timeline 1", "edit", "active", 300)
    Report.addSeconds(twoProjects, "2026-03-10", "", "", "edit", "active", 60)
    local sameName = Report.reportView(twoProjects, "day", nil, nil, "timeline").rows[1].children
    check("two projects' timelines of one name stay two lines under a day",
        #sameName == 3 and sameName[1].label == "One / Timeline 1" and sameName[2].label == "Two / Timeline 1"
        and sameName[3].label == "(no project) / (no timeline)", sameName[1].label)
    local awayOnly = Report.newReport()
    Report.addSeconds(awayOnly, "2026-03-10", "Parked", "T", "edit", "away", 600)
    check("a project without working time lists its pages without a share",
        Report.reportView(awayOnly, "project", nil, nil, "page").rows[1].children[1].label == "Edit")

    -- A page line is never a timeline of that name
    local pageLine = { row = job, rowIndex = 1, child = job.children[2], childIndex = 2 }
    local picked = Dialog.pickDeleteTargets({ pageLine })
    check("a page under a project is not taken for a timeline",
        picked.pages == 1 and #picked.list == 0 and next(picked.targets.projects) == nil
        and next(picked.targets.timelines) == nil)
    local paths = { log = folder .. "_window.log" }
    local refused = Dialog.deletePlaced(paths, folder .. "_hook", folder, nil, nil, "All time",
        { { row = job, rowIndex = 1 }, pageLine }, function() error("the warning was shown") end)
    check("a selection holding a page deletes nothing, the project selected with it included",
        refused.note == "Set Then by to Timeline in Settings to delete a single timeline." and not refused.changed
        and Core.readFile(dayFile) == asLogged
        and (Core.readFile(paths.log) or ""):find("delete refused, 1 of the selected line(s) are pages", 1, true) ~= nil,
        refused.note)

    local kept = Core.normalizeSettings({ reportUnder = { project = "page", day = 3, page = "timeline" } }).reportUnder
    check("what each grouping opens into is remembered, a project's from before the others had the choice too",
        kept.project == "page" and kept.day == "" and kept.page == "timeline"
        and Core.normalizeSettings({ reportDetail = "page" }).reportUnder.project == "page"
        and Core.normalizeSettings({ reportDetail = "page", reportUnder = { project = "timeline" } }).reportUnder.project
            == "timeline"
        and Core.normalizeSettings(nil).reportUnder.project == "" and Core.normalizeSettings(nil).reportUnder.day == ""
        and Core.normalizeSettings({ reportDetail = "page" }).reportDetail == nil)
    check("a grouping opens into any level but its own, and into its own choice when left alone",
        Report.levelUnder("project", "") == "timeline" and Report.levelUnder("project", "page") == "page"
        and Report.levelUnder("project", "project") == "timeline"
        and Report.levelUnder("day", nil) == "project" and Report.levelUnder("day", "timeline") == "timeline"
        and Report.levelUnder("day", "page") == "page"
        and Report.levelUnder("page", "page") == "project" and Report.levelUnder("page", "timeline") == "timeline"
        and Report.levelUnder("nonsense", "nonsense") == "timeline"
        and #Report.REPORT_LEVELS == 3 and Report.REPORT_LEVELS[1].label == "Project"
        and Report.REPORT_LEVELS[2].label == "Timeline" and Report.REPORT_LEVELS[3].label == "Page"
        and Report.REPORT_GROUPS[1].id == "project" and Report.REPORT_GROUPS[2].under == "project")
    check("the main window: 640 by 600 on screen at its smallest and no largest size, with room for the first-run column",
        CONFIG.DIALOG_WIDTH + 20 == 640 and CONFIG.DIALOG_MIN_HEIGHT + 20 == 600
        and CONFIG.DIALOG_MAX_EXTRA_WIDTH == nil and CONFIG.DIALOG_MAX_EXTRA_HEIGHT == nil
        and CONFIG.COLUMN_WIDTH <= CONFIG.DIALOG_WIDTH - 2 * CONFIG.DIALOG_PADDING)
    -- Resolve puts 10 px around a window's content
    check("the Settings window is 476 by 470 on screen and the Export window 520 by 500",
        CONFIG.SETTINGS_DIALOG_WIDTH + 20 == 476 and CONFIG.SETTINGS_DIALOG_HEIGHT + 20 == 470
        and CONFIG.EXPORT_DIALOG_WIDTH + 20 == 520 and CONFIG.EXPORT_DIALOG_HEIGHT + 20 == 500)
    -- Two arrows of 32 with 6 to the days between them, 10, the menu, and
    -- at the right the gear and Export CSV in 141
    check("the row of the period fits the smallest window",
        32 + 6 + CONFIG.RANGE_LABEL_WIDTH + 6 + 32 + 10 + CONFIG.UNIT_MENU_WIDTH + 141
            <= CONFIG.DIALOG_WIDTH - 2 * CONFIG.DIALOG_PADDING)
    check("the settings no longer name an alignment for the hours: every cell stays at the left of its column",
        CONFIG.ALIGN_HOURS == nil and CONFIG.REPORT_TIME_LENGTH == nil)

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

-- The checks for the main window: the periods its arrows step through, the bar
-- under the total, and the bar over the table. A function of their own for
-- the same reason.
local function checkMainWindow(check)
    local dash = Core.GLYPHS.DASH
    local function range(unit, anchor)
        local from, to = Report.unitRange(unit, anchor)
        return tostring(from) .. ".." .. tostring(to)
    end
    -- 29 November 2026 is a Sunday
    check("a period is the day, the week from Monday or the month a day lies in; all time has no bounds",
        range("day", "2026-11-29") == "2026-11-29..2026-11-29" and range("week", "2026-11-29") == "2026-11-23..2026-11-29"
        and range("week", "2026-11-23") == "2026-11-23..2026-11-29" and range("month", "2026-11-29") == "2026-11-01..2026-11-30"
        and range("month", "2028-02-10") == "2028-02-01..2028-02-29" and range("week", "2027-01-01") == "2026-12-28..2027-01-03"
        and range("all", "2026-11-29") == "nil..nil" and range("week", "soon") == "nil..nil", range("week", "2027-01-01"))
    check("an arrow moves a day, a week or a month, over the ends of months and years",
        Report.stepAnchor("day", "2026-11-30", 1) == "2026-12-01" and Report.stepAnchor("day", "2027-01-01", -1) == "2026-12-31"
        and Report.stepAnchor("week", "2026-11-29", -1) == "2026-11-22" and Report.stepAnchor("week", "2026-12-30", 1) == "2027-01-06"
        and Report.stepAnchor("month", "2026-01-31", 1) == "2026-02-01" and Report.stepAnchor("month", "2026-01-15", -1) == "2025-12-01"
        and Report.stepAnchor("month", "2026-12-31", 1) == "2027-01-01" and Report.stepAnchor("all", "2026-11-29", 1) == "2026-11-29")
    check("the days of a period: a week, a week over two months, over two years, a day, a month",
        Report.rangeLabel("week", "2026-11-23", "2026-11-29") == "Mon 23 " .. dash .. " Sun 29 Nov 2026"
        and Report.rangeLabel("week", "2026-11-30", "2026-12-06") == "Mon 30 Nov " .. dash .. " Sun 6 Dec 2026"
        and Report.rangeLabel("week", "2026-12-28", "2027-01-03") == "28 Dec 2026 " .. dash .. " 3 Jan 2027"
        and Report.rangeLabel("day", "2026-11-29", "2026-11-29") == "Sun 29 Nov 2026"
        and Report.rangeLabel("month", "2026-11-01", "2026-11-30") == "November 2026",
        Report.rangeLabel("week", "2026-11-30", "2026-12-06"))
    check("all time is named by its first and last day, and by its name when there is none",
        Report.rangeLabel("all", "2026-10-23", "2026-11-29") == "23 Oct " .. dash .. " 29 Nov 2026"
        and Report.rangeLabel("all", "2025-10-23", "2026-11-29") == "23 Oct 2025 " .. dash .. " 29 Nov 2026"
        and Report.rangeLabel("all", "2026-11-29", "2026-11-29") == "29 Nov 2026"
        and Report.rangeLabel("all", nil, nil) == "All time" and Report.rangeLabel("week", nil, nil) == "",
        Report.rangeLabel("all", "2026-10-23", "2026-11-29"))
    check("what the total is the time of: the period today lies in by name, a past one by its days",
        Report.periodPhrase("day", "2026-11-29", "2026-11-29", "2026-11-29") == "today"
        and Report.periodPhrase("week", "2026-11-23", "2026-11-29", "2026-11-25") == "this week"
        and Report.periodPhrase("month", "2026-11-01", "2026-11-30", "2026-11-30") == "this month"
        and Report.periodPhrase("day", "2026-11-28", "2026-11-28", "2026-11-29") == "on Sat 28 Nov 2026"
        and Report.periodPhrase("week", "2026-11-16", "2026-11-22", "2026-11-29") == "Mon 16 " .. dash .. " Sun 22 Nov 2026"
        and Report.periodPhrase("month", "2026-10-01", "2026-10-31", "2026-11-29") == "in October 2026"
        and Report.periodPhrase("all", nil, nil, "2026-11-29") == "in total")
    check("the main window's periods: week first, then day, month and all time",
        Report.DEFAULT_UNIT == "week" and Report.PERIOD_UNITS[1].id == "week" and Report.PERIOD_UNITS[4].id == "all"
        and Report.PERIOD_UNITS[4].label == "All time" and Report.indexOfId(Report.PERIOD_UNITS, "month") == 3
        and Report.indexOfId(Report.PERIOD_UNITS, "this_month") == nil)

    -- The bar under the total: active time by page, then every render
    local worked = Report.newReport()
    local function add(project, page, state, seconds)
        Report.addSeconds(worked, "2026-11-25", project, "T", page, state, seconds)
    end
    add("A", "edit", "active", 1920)
    add("B", "edit", "active", 60)
    add("A", "color", "active", 1140)
    add("A", "fairlight", "active", 360)
    add("A", "deliver", "render", 120)
    add("A", "edit", "idle", 9999)
    add("A", "media", "away", 9999)
    local function names(parts)
        local out, total = {}, 0
        for index, part in ipairs(parts) do
            out[index] = part.label .. "=" .. part.seconds
            total = total + part.seconds
        end
        return table.concat(out, " "), total
    end
    local three, threeTotal = names(Report.pageBreakdown(worked, 3))
    check("the bar: pages by active time, most first, render last, idle and away left out",
        three == "Edit=1980 Color=1140 Fairlight=360 Render=120" and threeTotal == Report.workSeconds(worked.total),
        three)
    add("A", "deliver", "active", 90)
    local four = names(Report.pageBreakdown(worked, 3))
    check("a single page over the limit keeps its name", four == "Edit=1980 Color=1140 Fairlight=360 Deliver=90 Render=120",
        four)
    add("A", "fusion", "active", 30)
    add("A", "", "active", 45)
    local folded, foldedTotal = names(Report.pageBreakdown(worked, 3))
    local fewer = names(Report.pageBreakdown(worked, 2))
    check("more pages than that fold into Other, and the parts still add up to the working time",
        folded == "Edit=1980 Color=1140 Fairlight=360 Other=165 Render=120"
        and foldedTotal == Report.workSeconds(worked.total)
        and fewer == "Edit=1980 Color=1140 Other=525 Render=120", folded .. " // " .. fewer)
    check("a period without work has no parts, and one of renders only has one",
        #Report.pageBreakdown(Report.newReport(), 3) == 0
        and names(Report.pageBreakdown({ cells = { { page = "deliver", seconds = { render = 60, away = 5 } } } }, 3))
            == "Render=60")

    local style = Dialog.barStyle(Report.pageBreakdown(worked, 3), 524, "#282828", "#3C3C3C")
    local stops = {}
    for at, color in style:gmatch("stop:([%d%.]+) (#%x+)") do
        stops[#stops + 1] = { tonumber(at), color }
    end
    local rising, gaps = true, 0
    for index = 2, #stops do
        rising = rising and stops[index][1] >= stops[index - 1][1]
        if stops[index][2] == "#282828" and stops[index - 1][2] == "#282828" then
            gaps = gaps + 1
        end
    end
    check("the bar is drawn as one gradient: a stretch per part from end to end, a gap between two parts",
        style:find("qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0.0000 #E6E6E6", 1, true) ~= nil
        and #stops == 5 * 2 + 4 * 2 and rising and gaps == 4 and stops[1][1] == 0 and stops[#stops][1] == 1
        and stops[#stops][2] == "#505050", style)
    local tiny = Dialog.barStyle({ { seconds = 100000 }, { seconds = 1 } }, 500, "#282828", "#3C3C3C")
    local lastStart = tonumber(tiny:match("stop:([%d%.]+) #B4B4B4"))
    check("a part too small to see is still wide enough to be seen", lastStart ~= nil
        and math.abs((1 - lastStart) * 500 - 4) < 0.1, tiny)
    check("no work, no parts: the bar is one empty stretch",
        Dialog.barStyle({}, 524, "#282828", "#3C3C3C") == "QLabel { background-color: #3C3C3C; }"
        and Dialog.barStyle({ { seconds = 0 } }, 524, "#282828", "#3C3C3C"):find("qlineargradient", 1, true) == nil)
    local long = {}
    for index, name in ipairs({ "Fairlight", "Color", "Edit", "Other", "Render" }) do
        long[index] = { label = name, seconds = 36000 + 60 * index }
    end
    check("the line under the bar knows when its entries do not fit side by side",
        Dialog.legendFits(Report.pageBreakdown(worked, 3), 524) and not Dialog.legendFits(long, 524)
        and Dialog.legendFits(long, 1000) and Dialog.legendFits({}, 100))

    -- The bar over the table
    local one = Dialog.selectionSummary({ projects = 1 })
    local two = Dialog.selectionSummary({ projects = 2, timelines = 1 })
    local pagesOnly = Dialog.selectionSummary({ projects = 1, pages = 2 })
    local folds = Dialog.selectionSummary({ other = 1 })
    local all = Dialog.selectionSummary({ projects = 3, timelines = 2, other = 1 })
    check("one project selected: it can be deleted, and merging waits for a second",
        one.text == "1 project selected" and one.delete and not one.merge and one.mergeText == "Merge Projects")
    check("two projects and a timeline: both buttons, and the count on Merge",
        two.text == "2 projects and 1 timeline selected" and two.delete and two.merge
        and two.mergeText == "Merge 2 Projects", two.text)
    check("a page among the lines, or only a row that stands for several projects: nothing to delete",
        pagesOnly.text == "1 project and 2 pages selected" and not pagesOnly.delete
        and folds.text == "1 other row selected" and not folds.delete and not folds.merge
        and all.text == "3 projects, 2 timelines and 1 other row selected" and all.delete
        and all.mergeText == "Merge 3 Projects", all.text)

    -- Whether anything was ever logged, for the page shown before that
    local folder = os.tmpname()
    os.remove(folder)
    local before = Report.hasLoggedTime(folder)
    utils.createDirectory(folder)
    local empty = Report.hasLoggedTime(folder)
    local renders = utils.joinPath(folder, "2026-11-25_renders.csv")
    Core.writeFileAtomic(renders, Core.RENDER_HEADER .. "\n")
    local rendersOnly = Report.hasLoggedTime(folder)
    local day = utils.joinPath(folder, "2026-11-25_time.csv")
    Core.writeFileAtomic(day, Core.TIME_HEADER .. "\n"
        .. Core.csvLine({ "2026-11-25", "s", "e", 60, "active", "A", "T", "edit", "one", "change" }) .. "\n")
    local loaded = Report.loadReport(folder, nil, nil, nil)
    check("nothing was logged until there is a daily time file, and a report knows its first and last day",
        not before and not empty and not rendersOnly and Report.hasLoggedTime(folder)
        and loaded.firstDay == "2026-11-25" and loaded.lastDay == "2026-11-25"
        and Report.loadReport(folder, "2026-12-01", "2026-12-31", nil).firstDay == nil)
    os.remove(renders)
    os.remove(day)
    os.remove(folder)
    check("the main window test folder is cleaned up", not utils.directoryExists(folder))
end

local function addWindowsChecks()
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
        Core.writeFileAtomic(paths.settings, utils.encodeJSON({ [Core.SETTINGS_KEY] = { outputDir = logs } }))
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
        Core.writeFileAtomic(paths.journal, "{}")
        local poll, called = CONFIG.POLL_S, false
        local _, _, _, timing = Dialog.withLoggerPaused(paths, true, function()
            called = true
            return untouched()
        end)
        check("Windows: a logger that does not step aside stops the edit before it starts",
            timing.refused ~= nil and not called and not utils.fileExists(paths.stop)
            and Core.readFile(paths.journal) == "{}" and WIN.taken(paths), timing.refused)
        check("Windows: a logger that was silent already is not waited for at length",
            timing.pause >= CONFIG.SILENT_WAIT_S and timing.pause < CONFIG.SILENT_WAIT_S + 2, timing.pause)
        Logger.writeHeartbeat(paths, "run", "S1")
        CONFIG.POLL_S = -1     -- pauseLogger waits POLL_S + 5 s for an answer: four seconds here
        local _, _, _, patient = Dialog.withLoggerPaused(paths, true, function()
            called = true
            return untouched()
        end)
        CONFIG.POLL_S = poll
        os.remove(paths.heartbeat)
        check("Windows: one that was heard from a moment ago gets the whole wait, and the same refusal",
            patient.refused ~= nil and not called and not utils.fileExists(paths.stop)
            and patient.pause > CONFIG.SILENT_WAIT_S + 1, patient.pause)
        local _, _, _, noHook = Dialog.withLoggerPaused(paths, false, function()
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
        local own = Core.buildPaths()
        local loggerStart = own and WIN.fuscript()
            and (WIN.loggerCommand({ scriptPath = own.scriptPath }, WIN.fuscript()) .. "0") or nil
        local function startRealLogger()
            WIN.setEnv("TIME_TRACKER_DATA_DIR", scratch)
            local started = loggerStart ~= nil and WIN.start(loggerStart)
            WIN.setEnv("TIME_TRACKER_DATA_DIR", nil)
            return started
        end
        local startedInside, wroteInside = false, true
        Dialog.withLoggerPaused(paths, false, function()
            startedInside = startRealLogger()
            utils.sleep(1.5)
            wroteInside = utils.fileExists(paths.log)
            return untouched()
        end)
        check("Windows: a logger started in the middle of an edit does not get to run",
            startedInside and not wroteInside)
        -- The same start once the edit is over. The stop request makes it
        -- say one line and end, whether or not Resolve is running.
        Core.writeFileAtomic(paths.stop, tostring(os.time()) .. "\n")
        local ranAfter = startRealLogger() and Logger.waitFor(8, function()
            return (Core.readFile(paths.log) or ""):find("logger not started", 1, true) ~= nil
        end)
        Logger.waitFor(5, function() return not WIN.taken(paths) end)
        check("Windows: the same logger runs once the edit is over", ranAfter, Core.readFile(paths.log))
        for _, path in ipairs({ paths.stop, paths.log, paths.bootLog, paths.heartbeat, paths.journal }) do
            os.remove(path)
        end

        -- One-step replacement, and an edit that stops at a file it cannot have
        local function day(date, project)
            return table.concat({ Core.TIME_HEADER, Core.csvLine({ date, date .. "T09:00:00+10:00", date .. "T09:10:00+10:00",
                "600", "active", project, "T1", "edit", "S1", "change" }) }, "\n") .. "\n"
        end
        local dayOne, dayTwo = logs .. "/2026-03-10_time.csv", logs .. "/2026-03-11_time.csv"
        Core.writeFileAtomic(dayOne, day("2026-03-10", "Beta"))
        Core.writeFileAtomic(dayTwo, day("2026-03-11", "Beta"))
        local dayTwoText = Core.readFile(dayTwo)
        standIn = WIN.testHold(scratch, dayTwo)    -- "Excel" has the second day open
        local replaced, replaceErr = Core.writeFileAtomic(dayTwo, "NEW")
        check("Windows: a file open elsewhere is not replaced, stays as it was, and no temporary file is left",
            standIn and not replaced and replaceErr ~= nil and Core.readFile(dayTwo) == dayTwoText
            and not utils.fileExists(dayTwo .. ".editorscripts-tmp"), replaceErr)
        local stopped, stoppedErr = Report.mergeLoggedTime(logs, { "Alpha", "Beta" }, "Alpha")
        check("Windows: a merge stops at the day it cannot have, says how far it got, and leaves that day alone",
            stopped.files == 1 and stopped.rows == 1 and stoppedErr ~= nil and Core.readFile(dayTwo) == dayTwoText
            and (Core.readFile(dayOne) or ""):find(",Alpha,", 1, true) ~= nil, stoppedErr)
        WIN.testRelease(scratch)
        local finished, finishedErr = Report.mergeLoggedTime(logs, { "Alpha", "Beta" }, "Alpha")
        check("Windows: asked again with that file closed, the merge finishes",
            finished.files == 1 and finishedErr == nil and (Core.readFile(dayTwo) or ""):find(",Alpha,", 1, true) ~= nil
            and not (Core.readFile(dayTwo) or ""):find(",Beta,", 1, true), finishedErr)

        -- The heartbeat's second line, and the startup hook for a path with
        -- spaces and brackets
        local beatFile = io.open(paths.heartbeat, "wb")
        if beatFile then
            beatFile:write(tostring(os.time()), " run S1\npid=4242 journal=disk full\n")
            beatFile:close()
        end
        local beat = Logger.readHeartbeat(paths) or {}
        check("Windows: the heartbeat's second line is read, and its first line as before",
            beat.marker == "run" and beat.extra == "S1" and beat.pid == "4242" and beat.journalError == "disk full"
            and Logger.loggerState(paths) == "run", beat.pid)
        local copy = {
            scriptPath = "C:\\Users\\x\\Scripts\\Edit (v2)\\Time Tracker.lua",
            dataDir = "C:/Users/x/Scripts/Edit (v2)/.data",
            heartbeat = "C:/Users/x/Scripts/Edit (v2)/.data/time_tracker_heartbeat",
        }
        local hook = Logger.buildHookContent(copy, "C:\\Users\\x\\Scripts\\time_tracker.scriptlib")
        local command = WIN.loggerCommand(copy, "C:\\Program Files\\Resolve\\fuscript.exe")
        check("Windows: the hook is valid Lua, names its copy, and starts nothing through a console",
            loadstring(hook) ~= nil and Logger.hookDataDir(hook) == copy.dataDir and Logger.hookOwnerOf(hook, copy) == "this"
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
        local E, rows = engine or Core.newEngine(), {}
        for t = fromT, toT, 5 do
            local s = { t = t, front = true, idle = 0, rendering = false, project = "P", timeline = "T1", page = "edit" }
            for k, v in pairs(shape(t) or {}) do
                if v == "NIL" then s[k] = nil else s[k] = v end
            end
            for _, row in ipairs(Core.engineStep(E, s, config or cfg)) do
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
    local midnight = Core.nextMidnight(late)
    E, rows = drive(late, late + 120, function() return {} end)
    check("midnight splits the span", #rows == 1 and rows[1].reason == "midnight"
        and rows[1].finish == midnight and E.span.start == midnight)
    check("midnight is 00:00:00 the next day", os.date("%H:%M:%S", midnight) == "00:00:00"
        and Core.dayOf(midnight) == "2026-03-11")

    -- Sleep: wake time lands between two polls
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    Core.engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = Core.engineStep(E, { t = base + 3600, front = true, idle = 0, wake = base + 3590, project = "P", page = "edit" }, cfg)
    check("sleep closes at the last sample", #rows == 1 and rows[1].reason == "sleep" and rows[1].finish == base + 5)
    check("nothing is credited across sleep", E.span.start == base + 3600)

    -- Background wakes: the computer wakes three times with nobody there
    -- (the last input stays at base + 5), then someone comes back
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    Core.engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = {}
    for wakeNumber = 1, 3 do
        local wake = base + wakeNumber * 1000
        for _, t in ipairs({ wake + 2, wake + 7, wake + 12 }) do
            local sample = { t = t, front = false, idle = t - (base + 5), wake = wake, project = "P", page = "edit" }
            for _, row in ipairs(Core.engineStep(E, sample, cfg)) do
                rows[#rows + 1] = row
            end
        end
    end
    check("wakes without input log nothing", #rows == 1 and rows[1].reason == "sleep"
        and rows[1].finish == base + 5 and E.span == nil, #rows)
    rows = Core.engineStep(E, { t = base + 5000, front = true, idle = 1, wake = base + 4990, project = "P", page = "edit" }, cfg)
    check("input after a wake resumes logging", #rows == 0 and E.span ~= nil and E.span.start == base + 5000
        and E.span.state == "active" and E.wokeAfter == 4)

    -- A render counts as someone being there
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    Core.engineStep(E, { t = base + 2000, front = false, idle = 2000, wake = base + 1990, rendering = true,
        project = "P", page = "deliver" }, cfg)
    check("a render after a wake is logged", E.span ~= nil and E.span.state == "render")

    -- No idle reading: there is no way to tell, so nothing is held back
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    Core.engineStep(E, { t = base + 2000, front = false, wake = base + 1990, project = "P", page = "edit" }, cfg)
    check("no idle reading: logging resumes at once", E.span ~= nil and E.span.start == base + 2000)

    -- Unexplained gap
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    Core.engineStep(E, { t = base + 5, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = Core.engineStep(E, { t = base + 500, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    check("long unexplained hole is a gap", #rows == 1 and rows[1].reason == "gap"
        and rows[1].finish == base + 5 and E.span.start == base + 500)

    -- Short stall (blocked API call) is bridged
    E = Core.newEngine()
    Core.engineStep(E, { t = base, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = Core.engineStep(E, { t = base + 60, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    check("short stall is bridged", #rows == 0 and E.span.start == base)

    -- engineClose across midnight
    E = Core.newEngine()
    Core.engineStep(E, { t = late, front = true, idle = 0, project = "P", page = "edit" }, cfg)
    rows = Core.engineClose(E, late + 120, "recovered")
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
    for _, row in ipairs(Core.engineClose(E, base + 7200, "stopped")) do rows[#rows + 1] = row end
    local total, clean = 0, true
    for i, row in ipairs(rows) do
        total = total + (row.finish - row.start)
        if i > 1 and row.start ~= rows[i - 1].finish then clean = false end
    end
    check("rows are contiguous and never overlap", clean)
    check("seconds sum to the elapsed time", total == 7200, total)

    -- CSV round trip
    local tricky = { 'Acme, "Spring" Campaign', "line\nbreak", " padded ", "plain", "" }
    local parsed = Core.parseCsvLine(Core.csvLine(tricky))
    check("CSV quoting round trip", #parsed == 5 and parsed[1] == tricky[1] and parsed[2] == "line break"
        and parsed[3] == " padded " and parsed[4] == "plain" and parsed[5] == "")
    check("CSV record is one physical line", not Core.csvLine(tricky):find("\n"))

    -- Timestamps
    local iso = Core.isoTime(base)
    check("ISO timestamp carries the UTC offset", iso:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$") ~= nil, iso)
    -- The offset itself, against local time minus UTC, for a date in
    -- January and one in July: where the clocks change, the two differ
    local offsetsMatch = true
    for _, month in ipairs({ 1, 7 }) do
        local t = os.time({ year = 2026, month = month, day = 15, hour = 12 })
        local sign, hh, mm = Core.isoTime(t):match("([+-])(%d%d):(%d%d)$")
        local here, utc = os.date("*t", t), os.date("!*t", t)
        utc.isdst = here.isdst
        if not sign or (tonumber(hh) * 3600 + tonumber(mm) * 60) * (sign == "-" and -1 or 1)
                ~= os.difftime(os.time(here), os.time(utc)) then
            offsetsMatch = false
        end
    end
    check("the UTC offset written is the real one, in January and in July", offsetsMatch,
        Core.isoTime(os.time({ year = 2026, month = 1, day = 15, hour = 12 })))

    -- Journal round trip through the JSON helpers
    local journal = utils.decodeJSON(utils.encodeJSON({
        version = 1, lastT = base + 10, span = { start = base, state = "active", project = "P", timeline = "", page = "edit" },
        pending = { { kind = "time", date = "2026-03-10", line = 'a,"b,c",d' } },
    }))
    check("journal survives a JSON round trip", type(journal) == "table" and journal.span.start == base
        and journal.pending[1].line == 'a,"b,c",d' and journal.lastT == base + 10)

    -- Formatting
    check("durations format", Core.formatDuration(59) == "under 1m" and Core.formatDuration(2700) == "45m"
        and Core.formatDuration(11520) == "3h 12m")

    -- Startup hook: an installed copy has spaces and brackets in its path
    local copy = {
        scriptPath = "/Scripts/Edit (v2)/Time Tracker.lua",
        dataDir = "/Scripts/Edit (v2)/.data",
        heartbeat = "/Scripts/Edit (v2)/.data/time_tracker_heartbeat",
        lock = "/Scripts/Edit (v2)/.data/time_tracker.lock",
        bootLog = "/Scripts/Edit (v2)/.data/time_tracker_boot.log",
    }
    local hook = Logger.buildHookContent(copy, "/Scripts/time_tracker.scriptlib")
    check("generated hook is valid Lua", loadstring(hook) ~= nil)
    check("a hook names the copy it belongs to", Logger.hookOwnerOf(hook, copy) == "this")
    local owner, ownerDataDir = Logger.hookOwnerOf(hook, { dataDir = "/Elsewhere/.data" })
    check("another copy's hook is recognised", owner == "other" and ownerDataDir == copy.dataDir, ownerDataDir)
    check("no hook has no owner", Logger.hookOwnerOf(nil, copy) == "none")
    check("kill pattern is this copy's full path, escaped",
        Logger.killCommand(copy) == [[/usr/bin/pkill -9 -f '/Scripts/Edit \(v2\)/Time Tracker\.lua run$']], Logger.killCommand(copy))

    -- A hook whose script is gone removes itself and starts nothing
    local hookFile = os.tmpname()
    local orphan = {
        scriptPath = hookFile .. "_missing.lua", dataDir = hookFile .. "_data",
        heartbeat = hookFile .. "_data/time_tracker_heartbeat", lock = hookFile .. "_data/time_tracker.lock",
        bootLog = hookFile .. "_data/time_tracker_boot.log",
    }
    local orphanHook = Logger.buildHookContent(orphan, hookFile)
    Core.writeFileAtomic(hookFile, orphanHook)
    local runHook = loadstring(orphanHook)
    if runHook then
        runHook()
    end
    check("a hook removes itself when its script is gone",
        Core.readFile(hookFile) == nil and not utils.directoryExists(orphan.dataDir))
    os.remove(hookFile)

    -- Periods (21 November 2026 is a Saturday)
    local function range(id, year, month, dayOfMonth)
        local from, to = Report.periodRange(id, os.time({ year = year, month = month, day = dayOfMonth, hour = 9 }))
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
    check("no folder chosen means the default folder", Core.logDir(Core.normalizeSettings(nil)) == Core.defaultLogDir()
        and Core.defaultLogDir("/Users/x") == "/Users/x/Documents/Resolve Time Tracker", Core.defaultLogDir("/Users/x"))
    check("a chosen folder is used as it is",
        Core.logDir(Core.normalizeSettings({ outputDir = "/Volumes/Work/Logs" })) == "/Volumes/Work/Logs")
    local tidy = Core.normalizeSettings({ hideUnderMinutes = "7.9", exportDir = 5 })
    check("hide setting: off by default, whole minutes, within its limits",
        Core.normalizeSettings(nil).hideUnderMinutes == 0 and tidy.hideUnderMinutes == 7
        and Core.normalizeSettings({ hideUnderMinutes = -3 }).hideUnderMinutes == 0
        and Core.normalizeSettings({ hideUnderMinutes = 99999 }).hideUnderMinutes == CONFIG.MAX_HIDE_MINUTES,
        tidy.hideUnderMinutes)
    check("the last export folder is kept as text", tidy.exportDir == ""
        and Core.normalizeSettings({ exportDir = "/Volumes/Out" }).exportDir == "/Volumes/Out")
    local sized = Core.normalizeSettings({ windowWidth = "912.6", windowHeight = -4, reportSort = { day = "work", page = 7 },
        reportUnit = "month", reportPeriod = "last_month" })
    check("window size: none by default, whole pixels, never negative",
        Core.normalizeSettings(nil).windowWidth == 0 and Core.normalizeSettings(nil).windowHeight == 0
        and sized.windowWidth == 912 and sized.windowHeight == 0, sized.windowWidth)
    check("a sort is kept per grouping, and the length of the period; the old period names are let go", sized.reportSort.day == "work"
        and sized.reportSort.page == "" and sized.reportSort.project == ""
        and Core.normalizeSettings({ reportSort = "work" }).reportSort.project == ""
        and sized.reportUnit == "month" and Core.normalizeSettings(nil).reportUnit == ""
        and sized.reportPeriod == nil and sized.exportPeriod == nil)

    -- Report: one cell per day, project, timeline and page
    local timeLines = {
        Core.csvLine({ "2026-03-10", "s", "e", 1800, "active", "Acme, Spring", "Cut 1", "edit", "id", "change" }),
        Core.csvLine({ "2026-03-10", "s", "e", 5400, "active", "Acme, Spring", "Cut 1", "color", "id", "change" }),
        Core.csvLine({ "2026-03-10", "s", "e", 3600, "active", "Acme, Spring", "Cut 1", "edit", "id", "checkpoint" }),
        Core.csvLine({ "2026-03-10", "s", "e", 900, "render", "Acme, Spring", "Cut 1", "deliver", "id", "change" }),
        Core.csvLine({ "2026-03-10", "s", "e", 600, "away", "Acme, Spring", "Cut 2", "edit", "id", "change" }),
        Core.csvLine({ "2026-03-11", "s", "e", 3600, "idle", "Other", "", "edit", "id", "stopped" }),
        Core.csvLine({ "2026-03-11", "s", "e", 7200, "active", "Other", "", "edit", "id", "stopped" }),
    }
    local report = Report.newReport()
    for _, line in ipairs(timeLines) do
        Report.addToReport(report, Core.parseCsvLine(line))
    end
    check("report keeps one cell per day, project, timeline and page", #report.cells == 5 and report.rows == 7,
        #report.cells)
    check("report totals hold every second", report.total.active == 18000 and report.total.render == 900
        and report.total.away == 600 and report.total.idle == 3600)

    local summaryText = Report.summaryCsv(report)
    check("summary carries the page, written with its capital",
        summaryText:find(Core.SUMMARY_HEADER .. "\n", 1, true) == 1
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
        for _, state in ipairs(Core.STATE_ORDER) do
            if (sums[state] or 0) ~= (report.total[state] or 0) then
                return false
            end
        end
        return true
    end

    local byProject = Report.reportView(report, "project")
    check("by project: most worked first, timelines underneath", #byProject.rows == 2
        and byProject.rows[1].label == "Acme, Spring" and Report.workSeconds(byProject.rows[1].seconds) == 11700
        and #byProject.rows[1].children == 2 and byProject.rows[1].children[1].label == "Cut 1"
        and byProject.rows[1].children[2].seconds.away == 600)
    check("a row without a timeline is named", byProject.rows[2].children[1].label == "(no timeline)",
        byProject.rows[2].children[1].label)

    local byDay = Report.reportView(report, "day")
    check("by day: newest first, named so that the names sort by the day, projects underneath",
        #byDay.rows == 2 and byDay.rows[1].key == "2026-03-11"
        and byDay.rows[1].label:match("^2026%-03%-11  %a+$") ~= nil and #byDay.rows[2].children == 1
        and byDay.rows[2].children[1].label == "Acme, Spring", byDay.rows[1].label)

    local byPage = Report.reportView(report, "page")
    check("by page: most worked first, projects underneath", #byPage.rows == 3 and byPage.rows[1].label == "Edit"
        and byPage.rows[1].key == "edit"
        and Report.workSeconds(byPage.rows[1].seconds) == 12600 and byPage.rows[2].label == "Color"
        and byPage.rows[3].label == "Deliver" and byPage.rows[1].children[1].label == "Other")
    check("every view adds up to the report total", addsUp(byProject) and addsUp(byDay) and addsUp(byPage))
    local folded = Report.foldRows(byPage.rows, 1, "More pages")
    check("a long view folds its tail into one row", #folded == 2 and folded[1].label == "Edit"
        and folded[2].label == "More pages (2)" and folded[2].seconds.active == 5400
        and folded[2].seconds.render == 900 and #folded[2].children == 0
        and Report.foldRows(byPage.rows, 3, "More pages") == byPage.rows, folded[2] and folded[2].label)

    -- Sorting. "Acme, Spring" was worked on 10 March, "Other" on 11 March.
    local function order(view)
        local keys = {}
        for _, row in ipairs(view.rows) do
            keys[#keys + 1] = row.key
        end
        return table.concat(keys, " > ")
    end
    check("a view left to itself keeps each grouping's own order",
        order(Report.reportView(report, "project", "work")) == order(byProject)
        and order(Report.reportView(report, "day", "newest")) == order(byDay)
        and order(Report.reportView(report, "page", "work")) == order(byPage))
    check("a row knows its first and last day", byProject.rows[1].first == "2026-03-10"
        and byProject.rows[1].last == "2026-03-10" and byProject.rows[2].first == "2026-03-11"
        and byPage.rows[1].first == "2026-03-10" and byPage.rows[1].last == "2026-03-11")
    check("projects, newest first: by the day they started",
        order(Report.reportView(report, "project", "newest")) == "Other > Acme, Spring"
        and order(Report.reportView(report, "project", "oldest")) == "Acme, Spring > Other",
        order(Report.reportView(report, "project", "newest")))
    local earlier = Report.reportView(report, "project", "newest", { Other = "2026-01-05" })
    check("a start day from the whole log beats the first day in the period",
        order(earlier) == "Acme, Spring > Other" and earlier.rows[2].started == "2026-01-05"
        and earlier.rows[1].started == "2026-03-10", order(earlier))
    check("by name ignores how much was worked",
        order(Report.reportView(report, "page", "name")) == "color > deliver > edit"
        and order(Report.reportView(report, "project", "name")) == "Acme, Spring > Other",
        order(Report.reportView(report, "page", "name")))
    check("days: oldest first, most worked first, and by name means by date",
        order(Report.reportView(report, "day", "oldest")) == "2026-03-10 > 2026-03-11"
        and order(Report.reportView(report, "day", "work")) == "2026-03-10 > 2026-03-11"
        and order(Report.reportView(report, "day", "name")) == "2026-03-10 > 2026-03-11"
        and order(Report.reportView(report, "day", "newest")) == "2026-03-11 > 2026-03-10")
    check("the short day label", Report.shortDayLabel("2026-03-05"):match("^05 %a+ 2026$") ~= nil
        and Report.shortDayLabel("soon") == "soon", Report.shortDayLabel("2026-03-05"))

    -- Hiding projects with little working time: "Acme, Spring" has 3h 15m
    -- of it here, "Other" exactly 2h
    local everything, nothingHidden = Report.hideSmallProjects(report, 0)
    check("a hide setting of 0 shows every project", everything == report and nothingHidden.projects == 0)
    local atLimit, noneSmall = Report.hideSmallProjects(report, 120 * 60)
    check("a project at the limit stays", atLimit == report and noneSmall.projects == 0)
    local kept, hidden = Report.hideSmallProjects(report, 121 * 60)
    check("a project under the limit leaves the report", hidden.projects == 1 and #kept.cells == 4
        and kept.total.active == 10800 and kept.total.render == 900 and kept.total.idle == nil
        and hidden.seconds.active == 7200 and hidden.seconds.idle == 3600, hidden.projects)
    local function shownPlusHidden(groupBy)
        local sums = {}
        for _, row in ipairs(Report.reportView(kept, groupBy).rows) do
            for state, seconds in pairs(row.seconds) do
                sums[state] = (sums[state] or 0) + seconds
            end
        end
        for _, state in ipairs(Core.STATE_ORDER) do
            if (sums[state] or 0) + (hidden.seconds[state] or 0) ~= (report.total[state] or 0) then
                return false
            end
        end
        return true
    end
    check("shown plus hidden is the whole period in every view",
        shownPlusHidden("project") and shownPlusHidden("day") and shownPlusHidden("page"))
    check("a day with only hidden projects leaves the day view", #Report.reportView(kept, "day").rows == 1
        and #Report.reportView(kept, "project").rows == 1)
    check("hiding leaves the full report as it was", #report.cells == 5 and report.total.active == 18000
        and report.total.idle == 3600)
    local nothingLeft, allHidden = Report.hideSmallProjects(report, 24 * 3600)
    check("every project can be hidden", #nothingLeft.cells == 0 and allHidden.projects == 2
        and Report.workSeconds(allHidden.seconds) == 18900)
    local workLine, noteLine = Dialog.workLine(report.total), Dialog.hiddenNote(hidden, 121)
    local totalLine = Dialog.summaryHtml(report.total, "this week", hidden, 121):gsub("<[^>]+>", ""):gsub("&nbsp;", " ")
    check("the total stays the whole period and the note names what is hidden",
        workLine == "Work 5h 15m (active 5h 00m + render 15m)" and noteLine == "1 project under 121m hidden"
        and totalLine == "5h 15m   worked this week (1 project under 121m hidden)", workLine .. " // " .. totalLine)
    check("nothing hidden, nothing said about it",
        Dialog.hiddenNote(nothingHidden, 0) == nil
        and Dialog.summaryHtml(report.total, "today", nothingHidden, 0):find("hidden", 1, true) == nil)
    check("a period without work, and one without anything",
        Dialog.workLine({ idle = 60 }) == "No working time in this period"
        and Dialog.workLine({}) == "No time logged in this period"
        and Dialog.summaryHtml({}, "today", nil, 0):find(">0m<", 1, true) ~= nil
        and Dialog.summaryHtml({ active = 30 }, "today", nil, 0):find("&lt;1m", 1, true) ~= nil)

    -- The span a running logger still has open
    local openJournal = {
        lastT = base + 600,
        span = { start = base, state = "active", project = "P", timeline = "T", page = "edit" },
    }
    local open = Report.openSpan(openJournal)
    check("the open span is read from the journal", open ~= nil and open.seconds == 600
        and open.date == "2026-03-10" and open.project == "P" and open.page == "edit")
    check("no open span, nothing to add", Report.openSpan(nil) == nil and Report.openSpan({ lastT = base }) == nil
        and Report.openSpan({ lastT = base, span = { start = base, state = "active" } }) == nil)

    -- Daily files on disk: report, open span and export
    local logFolder = os.tmpname()
    os.remove(logFolder)
    utils.createDirectory(logFolder)
    local dayOne, dayTwo = { Core.TIME_HEADER }, { Core.TIME_HEADER }
    for index, line in ipairs(timeLines) do
        local target = index <= 5 and dayOne or dayTwo
        target[#target + 1] = line
    end
    Core.writeFileAtomic(utils.joinPath(logFolder, "2026-03-10_time.csv"), table.concat(dayOne, "\n") .. "\n")
    Core.writeFileAtomic(utils.joinPath(logFolder, "2026-03-11_time.csv"), table.concat(dayTwo, "\n") .. "\n")

    local fromDisk = Report.loadReport(logFolder, nil, nil, nil)
    check("report from daily files", fromDisk ~= nil and fromDisk.days == 2 and fromDisk.rows == 7
        and fromDisk.total.active == 18000 and fromDisk.openSeconds == 0, fromDisk and fromDisk.rows)
    local oneDay = Report.loadReport(logFolder, "2026-03-10", "2026-03-10", openJournal)
    check("a range reads its own days, plus the open span inside it", oneDay ~= nil and oneDay.days == 1
        and oneDay.total.active == 10800 + 600 and oneDay.openSeconds == 600, oneDay and oneDay.total.active)
    local otherDay = Report.loadReport(logFolder, "2026-03-11", "2026-03-11", openJournal)
    check("an open span outside the range is left out", otherDay ~= nil and otherDay.total.active == 7200
        and otherDay.openSeconds == 0)
    local nowhere = Report.loadReport(logFolder .. "_missing", nil, nil, nil)
    check("a log folder that does not exist yet is an empty report", nowhere ~= nil and nowhere.rows == 0
        and #nowhere.cells == 0)

    -- The day each project was started, from the whole log folder
    local starts = Report.projectStartDays(logFolder)
    check("start days come from the daily files", starts["Acme, Spring"] == "2026-03-10"
        and starts["Other"] == "2026-03-11", tostring(starts["Other"]))
    check("no log folder, no start days", next(Report.projectStartDays(logFolder .. "_missing")) == nil)
    local startFolder = logFolder .. "_starts"
    utils.createDirectory(startFolder)
    Core.writeFileAtomic(utils.joinPath(startFolder, "2026-02-01_time.csv"), table.concat({ Core.TIME_HEADER,
        Core.csvLine({ "2026-02-01", "s", "e", 600, "away", "Late", "", "edit", "id", "change" }),
        Core.csvLine({ "2026-02-01", "s", "e", 600, "idle", "Never", "", "edit", "id", "change" }),
    }, "\n") .. "\n")
    Core.writeFileAtomic(utils.joinPath(startFolder, "2026-02-03_time.csv"), table.concat({ Core.TIME_HEADER,
        Core.csvLine({ "2026-02-03", "s", "e", 600, "render", "Late", "", "deliver", "id", "change" }),
        Core.csvLine({ "2026-02-03", "s", "e", 600, "away", "Never", "", "edit", "id", "change" }),
    }, "\n") .. "\n")
    local lateStarts = Report.projectStartDays(startFolder)
    check("a project starts on its first day of work, not the day it was first opened",
        lateStarts["Late"] == "2026-02-03", tostring(lateStarts["Late"]))
    check("a project never worked on starts on its first logged day", lateStarts["Never"] == "2026-02-01",
        tostring(lateStarts["Never"]))
    os.remove(utils.joinPath(startFolder, "2026-02-01_time.csv"))
    os.remove(utils.joinPath(startFolder, "2026-02-03_time.csv"))
    os.remove(startFolder)

    -- What the Export dialog says a period holds
    local preview = Report.exportPreview(logFolder, nil, nil)
    check("the export preview: range, days, projects and hours", preview ~= nil and preview.from == "2026-03-10"
        and preview.to == "2026-03-11" and preview.days == 2 and preview.projects == 2
        and preview.total.active == 18000 and preview.total.render == 900 and preview.renders == 0,
        preview and preview.days)
    local monthPreview = Report.exportPreview(logFolder, Report.periodRange("this_month", base))
    check("a bounded period previews its own range", monthPreview ~= nil and monthPreview.from == "2026-03-01"
        and monthPreview.to == "2026-03-31" and monthPreview.days == 2, monthPreview and monthPreview.from)
    local laterDay = Core.dayOf(base + 30 * 86400)
    check("an empty period has no preview", Report.exportPreview(logFolder, laterDay, laterDay) == nil)

    -- Export into a chosen folder, outside the log folder
    local exportDir = logFolder .. "_export"
    check("nothing to export is known before a folder is chosen",
        Report.exportSources(logFolder, laterDay, laterDay) == nil
        and Report.exportSources(logFolder .. "_missing", nil, nil) == nil
        and Report.exportSources(logFolder, nil, nil) ~= nil)
    check("export of a period without logs writes nothing",
        Report.runExport(logFolder, exportDir, laterDay, laterDay) == nil
        and not utils.directoryExists(exportDir))
    local exported, exportErr = Report.runExport(logFolder, exportDir, nil, nil)
    local exportedSummary = Core.readFile(utils.joinPath(exportDir, "time_summary_all.csv")) or ""
    local exportedRows = Core.readFile(utils.joinPath(exportDir, "time_rows_all.csv")) or ""
    check("export writes the summary and the rows into the chosen folder", exported ~= nil
        and exported.dir == exportDir and exported.timeRows == 7
        and exported.days == 2 and #exported.files == 2 and exportedSummary == summaryText
        and exportedRows == Core.TIME_HEADER .. "\n" .. table.concat(timeLines, "\n") .. "\n", exportErr)
    check("export leaves the log folder alone",
        not utils.directoryExists(utils.joinPath(logFolder, CONFIG.EXPORT_FOLDER))
        and Report.loadReport(logFolder, nil, nil, nil).rows == 7)

    for _, name in ipairs({ "time_summary_all.csv", "time_rows_all.csv" }) do
        os.remove(utils.joinPath(exportDir, name))
    end

    -- An export of some of the files only
    local onlySummary = Report.runExport(logFolder, exportDir, "2026-03-10", "2026-03-10",
        { summary = true, timeRows = false, renderRows = true })
    check("an export writes the files that were chosen and no other, and still knows the hours",
        onlySummary ~= nil and #onlySummary.files == 1 and onlySummary.files[1] == "time_summary_2026-03-10.csv"
        and onlySummary.timeRows == 0 and Report.workSeconds(onlySummary.summary.total) > 0
        and utils.fileExists(utils.joinPath(exportDir, "time_summary_2026-03-10.csv"))
        and not utils.fileExists(utils.joinPath(exportDir, "time_rows_2026-03-10.csv")),
        onlySummary and #onlySummary.files)
    os.remove(utils.joinPath(exportDir, "time_summary_2026-03-10.csv"))
    local onlyRows = Report.runExport(logFolder, exportDir, "2026-03-10", "2026-03-10", { timeRows = true })
    local nothingChosen, nothingErr = Report.runExport(logFolder, exportDir, nil, nil,
        { summary = false, timeRows = false, renderRows = true })
    check("the rows alone can be exported, and nothing chosen is said, not written",
        onlyRows ~= nil and #onlyRows.files == 1 and onlyRows.files[1] == "time_rows_2026-03-10.csv"
        and onlyRows.timeRows > 0 and nothingChosen == nil and nothingErr == "No file was chosen to export.",
        nothingErr)
    os.remove(utils.joinPath(exportDir, "time_rows_2026-03-10.csv"))
    os.remove(exportDir)
    os.remove(utils.joinPath(logFolder, "2026-03-10_time.csv"))
    os.remove(utils.joinPath(logFolder, "2026-03-11_time.csv"))
    os.remove(logFolder)
    check("the test folders are cleaned up", not utils.directoryExists(logFolder)
        and not utils.directoryExists(exportDir) and not utils.directoryExists(startFolder))

    -- Deleting time: rows leave the daily files and are kept in Deleted
    local function aTimeRow(date, seconds, state, project, timeline)
        return Core.csvLine({ date, "s", "e", seconds, state, project, timeline, "edit", "id", "change" })
    end
    local function aRenderRow(date, project, timeline)
        return Core.csvLine({ date, "s", "e", 60, "Complete", project, timeline, "job", "/out/a.mov", "preset",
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
    local tornRow = "2026-03-10,s,e,40,active,Junk"     -- cut short after the project: the main window counts it
    local tornLine = "2026-03-10,s,e"                   -- cut short before the seconds: no row at all
    local junkAlone = aTimeRow("2026-03-11", 900, "render", "Junk", "T1")
    local junkRender, keepRender = aRenderRow("2026-03-10", "Junk", "T1"), aRenderRow("2026-03-10", keepName, "Main")

    local delFolder = os.tmpname()
    os.remove(delFolder)
    utils.createDirectory(delFolder)
    local keptFolder = Report.deletedDir(delFolder)
    local febFile, marFile = fileOf(Core.TIME_HEADER, { febJunk, febKeep }),
        fileOf(Core.TIME_HEADER, { junkOne, keepMain, junkTwo, keepScratch, keepNamedJunk, tornLine, tornRow })
    Core.writeFileAtomic(utils.joinPath(delFolder, "2026-02-27_time.csv"), febFile)
    Core.writeFileAtomic(utils.joinPath(delFolder, "2026-03-10_time.csv"), marFile)
    Core.writeFileAtomic(utils.joinPath(delFolder, "2026-03-11_time.csv"), fileOf(Core.TIME_HEADER, { junkAlone }))
    Core.writeFileAtomic(utils.joinPath(delFolder, "2026-03-10_renders.csv"), fileOf(Core.RENDER_HEADER, { junkRender, keepRender }))

    local noTargets = { projects = { Missing = true }, timelines = { Junk = { Missing = true } } }
    local untouched, untouchedErr = Report.deleteLoggedTime(delFolder, nil, nil, noTargets)
    check("deleting something that is not there changes nothing", untouchedErr == nil and untouched.rows == 0
        and untouched.files == 0 and Core.readFile(utils.joinPath(delFolder, "2026-03-10_time.csv")) == marFile
        and not utils.directoryExists(keptFolder), untouchedErr)

    local junkTargets = { projects = { Junk = true }, timelines = {} }
    local gone, goneErr = Report.deleteLoggedTime(delFolder, "2026-03-01", "2026-03-31", junkTargets)
    check("a deleted project: its time rows and render rows in the period, counted by state",
        goneErr == nil and gone.rows == 4 and gone.renderRows == 1 and gone.files == 3
        and gone.seconds.active == 1240 and gone.seconds.idle == 100 and gone.seconds.render == 900
        and Report.loggedSeconds(gone.seconds) == 2240, goneErr or gone.rows)
    check("the other rows stay as the text they were, in their order, a line that is no row among them",
        Core.readFile(utils.joinPath(delFolder, "2026-03-10_time.csv"))
            == fileOf(Core.TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine })
        and Core.readFile(utils.joinPath(delFolder, "2026-03-10_renders.csv")) == fileOf(Core.RENDER_HEADER, { keepRender }))
    check("days outside the period are not touched",
        Core.readFile(utils.joinPath(delFolder, "2026-02-27_time.csv")) == febFile)
    check("a daily file left without rows is removed",
        not utils.fileExists(utils.joinPath(delFolder, "2026-03-11_time.csv")))
    check("deleted rows are kept in the Deleted folder, in files named like the daily ones",
        Core.readFile(utils.joinPath(keptFolder, "2026-03-10_time.csv")) == fileOf(Core.TIME_HEADER, { junkOne, junkTwo, tornRow })
        and Core.readFile(utils.joinPath(keptFolder, "2026-03-11_time.csv")) == fileOf(Core.TIME_HEADER, { junkAlone })
        and Core.readFile(utils.joinPath(keptFolder, "2026-03-10_renders.csv")) == fileOf(Core.RENDER_HEADER, { junkRender }))
    local afterDelete = Report.loadReport(delFolder, nil, nil, nil)
    check("the main window and exports never read the Deleted folder", afterDelete ~= nil and afterDelete.days == 2
        and afterDelete.total.active == 600 + 300 + 700 + 30 and afterDelete.total.render == nil
        and Report.exportPreview(delFolder, nil, nil).days == 2, afterDelete and afterDelete.total.active)

    local scratchTargets = { projects = {}, timelines = { [keepName] = { Scratch = true } } }
    local oneTimeline, timelineErr = Report.deleteLoggedTime(delFolder, nil, nil, scratchTargets)
    check("a deleted timeline takes only its own time out of its project", timelineErr == nil
        and oneTimeline.rows == 1 and oneTimeline.seconds.away == 50 and oneTimeline.renderRows == 0
        and Core.readFile(utils.joinPath(delFolder, "2026-03-10_time.csv"))
            == fileOf(Core.TIME_HEADER, { keepMain, keepNamedJunk, tornLine }), timelineErr)
    check("a second delete adds to the same file in Deleted, under its one header",
        Core.readFile(utils.joinPath(keptFolder, "2026-03-10_time.csv"))
            == fileOf(Core.TIME_HEADER, { junkOne, junkTwo, tornRow, keepScratch }))
    local noProject = { projects = { [""] = true }, timelines = {} }
    check("time with no project can be a target, a line that is no row never is",
        Report.isDeleteTarget(noProject, Core.parseCsvLine(aTimeRow("2026-03-10", 5, "active", "", "")), "time")
        and not Report.isDeleteTarget(noProject, Core.parseCsvLine(tornLine), "time")
        and not Report.isDeleteTarget(noProject, Core.parseCsvLine("2026-03-10,s,e,60,Complete"), "renders")
        and Report.isDeleteTarget(noProject, Core.parseCsvLine(aRenderRow("2026-03-10", "", "")), "renders"))
    check("a timeline named like a deleted project is not that project",
        not Report.isDeleteTarget(junkTargets, Core.parseCsvLine(keepNamedJunk), "time")
        and Report.isDeleteTarget({ projects = {}, timelines = { [keepName] = { Junk = true } } },
            Core.parseCsvLine(keepNamedJunk), "time"))

    -- No room for the kept rows: the daily file must stay whole
    local blockedFolder = delFolder .. "_blocked"
    utils.createDirectory(blockedFolder)
    Core.writeFileAtomic(utils.joinPath(blockedFolder, "2026-03-10_time.csv"), marFile)
    Core.writeFileAtomic(Report.deletedDir(blockedFolder), "a file where the folder should be")
    local blocked, blockedErr = Report.deleteLoggedTime(blockedFolder, nil, nil, junkTargets)
    check("rows that cannot be kept are not deleted", blockedErr ~= nil and blocked.rows == 0
        and Core.readFile(utils.joinPath(blockedFolder, "2026-03-10_time.csv")) == marFile, blockedErr)

    for _, name in ipairs({ "2026-03-10_time.csv", "2026-03-11_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(keptFolder, name))
    end
    os.remove(keptFolder)
    for _, name in ipairs({ "2026-02-27_time.csv", "2026-03-10_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(delFolder, name))
    end
    os.remove(delFolder)
    os.remove(utils.joinPath(blockedFolder, "2026-03-10_time.csv"))
    os.remove(Report.deletedDir(blockedFolder))
    os.remove(blockedFolder)
    check("the delete test folders are cleaned up", not utils.directoryExists(delFolder)
        and not utils.directoryExists(blockedFolder))

    -- The warning before a delete
    local oneProject = { { label = "Junk", project = "Junk", seconds = { active = 3600, idle = 600 } } }
    check("the warning names one project, its hours and the period",
        Dialog.deleteWarningText(oneProject, "This month", false) == "Junk\nThis month: 1h 10m logged, 1h 00m of it work.\n\n"
            .. "Kept in the Deleted folder.",
        Dialog.deleteWarningText(oneProject, "This month", false))
    local longName = { { label = "AB012_260303_SpringOutdoorCampaign_Master", project = "x", seconds = { active = 60 } } }
    local longText = Dialog.deleteWarningText(longName, "Today", true)
    check("one long name is cut to a line of the dialog, and the open project is called out without its name",
        longText == "AB012_260303_S...ampaign_Master\nToday: 1m logged, all of it work.\n\n"
            .. "Kept in the Deleted folder.\nIt is open in Resolve and starts logging again from zero."
        and #longText:match("^[^\n]*") <= 32, longText)
    local several = { oneProject[1] }
    for index = 1, 7 do
        several[#several + 1] = { label = "Job / Cut " .. index, project = "Job", timeline = "Cut " .. index,
            seconds = { away = 60 } }
    end
    local severalText, severalSeconds = Dialog.deleteWarningText(several, "All time", true)
    check("several rows: counted and never named, the open one called out",
        severalText == "1 project and 7 timelines, all time\n1h 17m logged, 1h 00m of it work.\n\n"
            .. "Kept in the Deleted folder.\nOne of them is open in Resolve and starts logging again from zero."
        and severalSeconds == 4620, severalText)
    local eight = {}
    for index = 1, 8 do
        eight[index] = { label = "AB0" .. index .. "_A_Long_Project_Name_That_Would_Break_In_Two", project = "P" .. index,
            seconds = { active = 150, away = 495 } }
    end
    local eightText = Dialog.deleteWarningText(eight, "All time", false)
    local _, eightBreaks = eightText:gsub("\n", "")
    check("eight projects take the same four lines as two",
        eightText == "8 projects, all time\n1h 26m logged, 20m of it work.\n\nKept in the Deleted folder."
        and eightBreaks == 3, eightText)
    check("the warning says when none or all of the time is work",
        Dialog.deleteWarningText({ several[2] }, "Today", false):find("Today: 1m logged, none of it work.", 1, true) ~= nil
        and Dialog.deleteWarningText({ { label = "A", seconds = { render = 120 } } }, "Today", false)
            :find("2m logged, all of it work.", 1, true) ~= nil)

    local dated = Dialog.deleteWarningText(eight, "Mon 23 " .. Core.GLYPHS.DASH .. " Sun 29 Nov 2026", false)
    check("a period named by its days keeps its capitals in the warning",
        dated:find("8 projects, Mon 23 " .. Core.GLYPHS.DASH .. " Sun 29 Nov 2026\n", 1, true) == 1, dated)

    -- What a selection takes
    local rowA = { key = "A", label = "A", seconds = { active = 100 }, children = {
        { key = "A", label = "A", seconds = { active = 60 }, kind = "timeline" },
        { key = "", label = "(no timeline)", seconds = { active = 40 }, kind = "timeline" },
    } }
    local rowNone = { key = "", label = "(no project)", seconds = { idle = 5 }, children = {
        { key = "Cut", label = "Cut", seconds = { idle = 5 }, kind = "timeline" },
    } }
    local restRow = { label = "More projects (3)", seconds = {}, children = {} }
    local mixed = Dialog.pickDeleteTargets({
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
    local timelineOnly = Dialog.pickDeleteTargets({ { row = rowA, rowIndex = 1, child = rowA.children[1], childIndex = 1 } })
    check("a timeline named like its project takes the timeline, not the project",
        timelineOnly.targets.projects.A == nil and timelineOnly.targets.timelines.A.A == true
        and #timelineOnly.list == 1 and timelineOnly.list[1].label == "A / A")
    local unnamed = Dialog.pickDeleteTargets({ { row = rowA, rowIndex = 1, child = rowA.children[2], childIndex = 2 } })
    check("time with no timeline can be taken on its own", unnamed.targets.timelines.A[""] == true
        and unnamed.list[1].timeline == "")

    -- The whole delete as the window runs it, here with logging off
    local runFolder = os.tmpname()
    os.remove(runFolder)
    utils.createDirectory(runFolder)
    local runDay = utils.joinPath(runFolder, "2026-03-10_time.csv")
    Core.writeFileAtomic(runDay, marFile)
    local noLogger = {
        dataDir = runFolder .. "_data", heartbeat = runFolder .. "_data/time_tracker_heartbeat",
        journal = runFolder .. "_data/time_tracker_state.json", stop = runFolder .. "_data/time_tracker_stop",
        log = runFolder .. "_window.log",
    }
    utils.createDirectory(noLogger.dataDir)     -- the logger's lock is a file in there on the Mac
    local runHook = runFolder .. "_hook"
    local junkPlaced = { { row = { key = "Junk", label = "Junk", seconds = { active = 1240, idle = 100 },
        children = {} }, rowIndex = 1 } }
    local function neverAsked()
        error("the warning was shown")
    end
    local askedText = nil
    local cancelled = Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced, function(text)
        askedText = text
        return false
    end)
    check("a cancelled delete touches nothing",
        tostring(askedText):find("Junk\nAll time: 22m logged, 20m of it work.", 1, true) == 1
        and next(cancelled) == nil and Core.readFile(runDay) == marFile, askedText)
    local confirmedRun = Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced,
        function() return true end)
    check("a confirmed delete takes the time and says how much", confirmedRun.changed == true
        and confirmedRun.note == "Deleted 22m. The rows are in the Deleted folder." and #confirmedRun.problems == 0
        and Core.readFile(runDay) == fileOf(Core.TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine })
        and not utils.fileExists(noLogger.stop), confirmedRun.note)
    local repeated = Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", junkPlaced,
        function() return true end)
    check("time that is no longer in the files: said so, no error",
        repeated.note == "Nothing was deleted: that time was not in the log files." and #repeated.problems == 0)
    local foldedOnly = Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time",
        { { row = restRow, rowIndex = 1 } }, neverAsked)
    check("a folded row alone gets a hint and no warning", not foldedOnly.changed
        and foldedOnly.note == "That row stands for several projects and cannot be deleted as one.")
    check("nothing selected, nothing said",
        next(Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", {}, neverAsked)) == nil)

    local otherData = runFolder .. "_other"
    utils.createDirectory(otherData)
    Core.writeFileAtomic(runHook, Logger.buildHookContent({
        scriptPath = otherData .. "/time_tracker.lua", dataDir = otherData,
        heartbeat = otherData .. "/time_tracker_heartbeat", lock = otherData .. "/time_tracker.lock",
        bootLog = otherData .. "/time_tracker_boot.log",
    }, runHook))
    local keepPlaced = { { row = { key = keepName, label = keepName, seconds = { active = 730 }, children = {} },
        rowIndex = 1 } }
    local refusedRun = Dialog.deletePlaced(noLogger, runHook, runFolder, nil, nil, "All time", keepPlaced, neverAsked)
    check("logging from another copy: refused before anything is asked or touched", refusedRun.refused ~= nil
        and not refusedRun.changed
        and Core.readFile(runDay) == fileOf(Core.TIME_HEADER, { keepMain, keepScratch, keepNamedJunk, tornLine }))

    local windowLog = Core.readFile(noLogger.log) or ""
    check("the log keeps what the window was asked to delete and what came of it",
        windowLog:find("  Window: delete cancelled: Junk\n", 1, true) ~= nil
        and windowLog:find("  Window: deleted 22m from all time, 3 time row(s) and 0 render row(s) in 1 file(s): Junk\n",
            1, true) ~= nil
        and windowLog:find("  Window: deleted nothing from all time, 0 time row(s)", 1, true) ~= nil
        and windowLog:find("  Window: delete refused, logging runs from another copy: " .. keepName .. "\n", 1, true)
            ~= nil, windowLog)
    Dialog.logFromWindow({}, "no log file named: nothing written, nothing raised")
    os.remove(noLogger.log)
    os.remove(utils.joinPath(noLogger.dataDir, "time_tracker.lock"))
    os.remove(utils.joinPath(noLogger.dataDir, "time_tracker_edit.lock"))
    os.remove(noLogger.dataDir)
    os.remove(runHook)
    os.remove(otherData)
    os.remove(utils.joinPath(Report.deletedDir(runFolder), "2026-03-10_time.csv"))
    os.remove(Report.deletedDir(runFolder))
    os.remove(runDay)
    os.remove(runFolder)
    check("the delete run folders are cleaned up", not utils.directoryExists(runFolder)
        and not utils.directoryExists(otherData) and not utils.fileExists(runHook)
        and not utils.directoryExists(noLogger.dataDir))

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
    local mergeKept = Report.mergedDir(mergeFolder)
    local mergeFeb = utils.joinPath(mergeFolder, "2026-02-27_time.csv")
    local mergeMar = utils.joinPath(mergeFolder, "2026-03-10_time.csv")
    local mergeRenders = utils.joinPath(mergeFolder, "2026-03-10_renders.csv")
    Core.writeFileAtomic(mergeFeb, fileOf(Core.TIME_HEADER, { oldFeb }))
    Core.writeFileAtomic(mergeMar, fileOf(Core.TIME_HEADER, { oldMar, newMar, otherMar, tornLine }))
    Core.writeFileAtomic(mergeRenders, fileOf(Core.RENDER_HEADER, { oldRender, keepRender }))
    local oneRecord = { "Old Name", quotedOld, "New Name" }

    check("the name logged last is the one in the latest row",
        Report.latestProject(mergeFolder, oneRecord, nil) == "New Name"
        and Report.latestProject(mergeFolder, { "Old Name", quotedOld }, nil) == quotedOld,
        Report.latestProject(mergeFolder, oneRecord, nil))
    check("the project the logger is in right now counts as the latest; names never logged fall back to the first",
        Report.latestProject(mergeFolder, oneRecord, { lastT = base + 600,
            span = { start = base, state = "active", project = "Old Name", timeline = "T", page = "edit" } }) == "Old Name"
        and Report.latestProject(mergeFolder, { "Never", "Logged" }, nil) == "Never")

    local merged, mergeErr = Report.mergeLoggedTime(mergeFolder, oneRecord, "New Name")
    check("a merge renames the other names' time rows and render rows, in every daily file",
        mergeErr == nil and merged.rows == 2 and merged.renderRows == 1 and merged.files == 3
        and merged.seconds.active == 600 and merged.seconds.idle == 100, mergeErr or merged.rows)
    check("renamed rows keep their place and all but the name; the other rows keep their exact text",
        Core.readFile(mergeFeb) == fileOf(Core.TIME_HEADER, { aTimeRow("2026-02-27", 600, "active", "New Name", "T1") })
        and Core.readFile(mergeMar) == fileOf(Core.TIME_HEADER,
            { aTimeRow("2026-03-10", 100, "idle", "New Name", "T2"), newMar, otherMar, tornLine })
        and Core.readFile(mergeRenders) == fileOf(Core.RENDER_HEADER, { aRenderRow("2026-03-10", "New Name", "T1"), keepRender }),
        Core.readFile(mergeMar))
    check("the rows as they were are kept in the Merged folder, in files named like the daily ones",
        Core.readFile(utils.joinPath(mergeKept, "2026-02-27_time.csv")) == fileOf(Core.TIME_HEADER, { oldFeb })
        and Core.readFile(utils.joinPath(mergeKept, "2026-03-10_time.csv")) == fileOf(Core.TIME_HEADER, { oldMar })
        and Core.readFile(utils.joinPath(mergeKept, "2026-03-10_renders.csv")) == fileOf(Core.RENDER_HEADER, { oldRender }))
    local afterMerge = Report.reportView(Report.loadReport(mergeFolder, nil, nil, nil), "project")
    check("the merged project is one record, from its first day on, and Merged is never read",
        #afterMerge.rows == 2 and afterMerge.rows[1].key == "New Name" and afterMerge.rows[1].seconds.active == 1300
        and afterMerge.rows[1].seconds.idle == 100 and afterMerge.rows[1].first == "2026-02-27", #afterMerge.rows)

    local again, againErr = Report.mergeLoggedTime(mergeFolder, { "New Name", keepName }, keepName)
    check("a name that needs quoting goes in as a CSV field, and a second merge adds to the Merged files",
        againErr == nil and again.rows == 3 and again.renderRows == 1
        and Core.readFile(mergeMar) == fileOf(Core.TIME_HEADER, { aTimeRow("2026-03-10", 100, "idle", keepName, "T2"),
            aTimeRow("2026-03-10", 700, "active", keepName, "T1"), otherMar, tornLine })
        and Core.readFile(utils.joinPath(mergeKept, "2026-03-10_time.csv")) == fileOf(Core.TIME_HEADER,
            { oldMar, aTimeRow("2026-03-10", 100, "idle", "New Name", "T2"), newMar }), againErr or again.rows)
    check("names without rows are nothing to merge",
        (Report.mergeLoggedTime(mergeFolder, { "Nobody", "No one" }, "Nobody")).files == 0)
    check("the merge dialog counts the projects and says where their rows are kept",
        Dialog.mergeWarningText({ "A", "B" }) == "2 projects become one, in every period.\n\n"
            .. "The rows as they were are kept in the Merged folder.",
        Dialog.mergeWarningText({ "A", "B" }))

    -- The whole merge as the window runs it, with logging off
    local mergePaths = {
        dataDir = mergeFolder .. "_data", heartbeat = mergeFolder .. "_data/time_tracker_heartbeat",
        journal = mergeFolder .. "_data/time_tracker_state.json", stop = mergeFolder .. "_data/time_tracker_stop",
        log = mergeFolder .. "_window.log",
    }
    utils.createDirectory(mergePaths.dataDir)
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
    local cancelledMerge = Dialog.mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function(text, name)
        mergeText, mergeDefault = text, name
        return nil
    end)
    check("the merge dialog opens with the name logged last; cancelled, nothing changes",
        next(cancelledMerge) == nil and mergeDefault == keepName
        and tostring(mergeText):find("2 projects become one, in every period.\n", 1, true) == 1
        and (Core.readFile(mergeMar) or ""):find("Final", 1, true) == nil, mergeDefault)
    local unnamedMerge = Dialog.mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function() return "   " end)
    check("no name typed, nothing merged", not unnamedMerge.changed
        and unnamedMerge.note == "Type the name to merge under. Nothing was merged.")
    local mergedRun = Dialog.mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, function() return "  Final\tCut " end)
    check("a typed name is tidied and every selected project goes under it", mergedRun.changed == true
        and #mergedRun.problems == 0
        and mergedRun.note == "Merged 2 projects into Final Cut. The rows as they were are in the Merged folder."
        and Core.readFile(mergeFeb) == fileOf(Core.TIME_HEADER, { aTimeRow("2026-02-27", 600, "active", "Final Cut", "T1") })
        and not utils.fileExists(mergePaths.stop), mergedRun.note)
    check("one project, with timelines and folded rows around it, is nothing to merge",
        Dialog.mergePlaced(mergePaths, mergeHook, mergeFolder, { twoPlaced[1], twoPlaced[3], twoPlaced[4] }, neverAsked).note
            == "Select two or more projects to merge.")

    local mergeOther = mergeFolder .. "_other"
    utils.createDirectory(mergeOther)
    Core.writeFileAtomic(mergeHook, Logger.buildHookContent({
        scriptPath = mergeOther .. "/time_tracker.lua", dataDir = mergeOther,
        heartbeat = mergeOther .. "/time_tracker_heartbeat", lock = mergeOther .. "/time_tracker.lock",
        bootLog = mergeOther .. "/time_tracker_boot.log",
    }, mergeHook))
    check("logging from another copy: the merge is refused before anything is asked",
        Dialog.mergePlaced(mergePaths, mergeHook, mergeFolder, twoPlaced, neverAsked).refused ~= nil)
    local mergeLog = Core.readFile(mergePaths.log) or ""
    check("the log keeps what was merged into what",
        mergeLog:find("  Window: merge cancelled: Extra, " .. keepName .. "\n", 1, true) ~= nil
        and mergeLog:find("  Window: merged into Final Cut, 4 time row(s) and 2 render row(s) in 3 file(s): Extra, "
            .. keepName .. "\n", 1, true) ~= nil
        and mergeLog:find("  Window: merge refused, logging runs from another copy: ", 1, true) ~= nil, mergeLog)

    os.remove(mergePaths.log)
    os.remove(utils.joinPath(mergePaths.dataDir, "time_tracker.lock"))
    os.remove(utils.joinPath(mergePaths.dataDir, "time_tracker_edit.lock"))
    os.remove(mergePaths.dataDir)
    os.remove(mergeHook)
    os.remove(mergeOther)
    for _, name in ipairs({ "2026-02-27_time.csv", "2026-03-10_time.csv", "2026-03-10_renders.csv" }) do
        os.remove(utils.joinPath(mergeKept, name))
        os.remove(utils.joinPath(mergeFolder, name))
    end
    os.remove(mergeKept)
    os.remove(mergeFolder)
    check("the merge test folders are cleaned up", not utils.directoryExists(mergeFolder)
        and not utils.directoryExists(mergeOther) and not utils.fileExists(mergeHook)
        and not utils.directoryExists(mergePaths.dataDir))

    -- The stop file: a stop stays, a pause runs out
    local stopFile = os.tmpname()
    local stopPaths = { stop = stopFile, dataDir = stopFile .. "_no_such_folder" }
    local function stopFileWith(text)
        Core.writeFileAtomic(stopFile, text)
        return Logger.stopRequest(stopPaths)
    end
    check("a stop is a stop however old it is", stopFileWith("100\n") == "stop" and Core.readFile(stopFile) ~= nil
        and stopFileWith("") == "stop")
    check("a fresh pause is a pause", stopFileWith(os.time() .. " pause\n") == "pause"
        and Core.readFile(stopFile) ~= nil)
    check("a pause left behind runs out and is cleared",
        stopFileWith((os.time() - CONFIG.PAUSE_EXPIRES_S - 5) .. " pause\n") == nil and Core.readFile(stopFile) == nil)
    check("no stop file, nothing asked", Logger.stopRequest(stopPaths) == nil)
    os.remove(stopFile)

    checkPauseAndColumns(check)
    checkPagesAndShares(check)
    checkMainWindow(check)
    -- An error in these would end the run without a word: it is a failed check
    local ranToEnd, problem = pcall(checkReleaseFixes, check)
    check("the checks of the review's findings ran to their end", ranToEnd, problem)
    ranToEnd, problem = pcall(checkSecondReview, check)
    check("the checks of the second review's findings ran to their end", ranToEnd, problem)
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
-- ENTRY POINTS (called by the entry script)
-- ============================================================================

-- Runs every check. True when all of them passed.
function SelfTest.run(parts)
    adopt(parts)
    if WIN then
        addHoldHelpers()
        addWindowsChecks()
    end
    return runSelfTest()
end

-- The "holdlock" argument, Windows only: stands in for a logger that is
-- alive and says nothing. Takes the mutex, keeps the file named by the
-- second argument open if there is one, and stays until time_tracker_release
-- appears in the data folder (a minute at most). With "window" as its last
-- argument it stands in for an open window instead and takes that mutex,
-- with "edit" for a window at work on the daily files.
-- P: the entry script's paths.
function SelfTest.holdLock(parts, P)
    adopt(parts)
    local which = nil
    for _, word in ipairs({ "window", "edit" }) do
        if arg[2] == word or arg[3] == word then
            which = word
        end
    end
    if WIN and P and WIN.claim(P, 0, which) then
        local kept = type(arg[2]) == "string" and arg[2] ~= "" and arg[2] ~= which and io.open(arg[2], "rb") or nil
        local holding = io.open(P.dataDir .. "/time_tracker_holding", "wb")
        if holding then
            holding:close()
        end
        for _ = 1, 600 do
            if utils.fileExists(P.dataDir .. "/time_tracker_release") then
                break
            end
            utils.sleep(0.1)
        end
        if kept then
            kept:close()
        end
        os.remove(P.dataDir .. "/time_tracker_holding")
    end
end

return SelfTest
