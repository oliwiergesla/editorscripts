-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    dialog.lua - Time Tracker: the window

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    The control dialog: the Hours, Export, Status and Settings pages, the
    Hours table, and deleting and merging time from it.
--]]

local Core = require("modules.time_tracker.core")
local Report = require("modules.time_tracker.report")
local Logger = require("modules.time_tracker.logger")
local utils, CONFIG, WIN = Core.utils, Core.CONFIG, Core.WIN
local STYLES, COLORS = utils.STYLES, utils.COLORS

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
    local dir = Core.logDir(prefs)
    local name = dir:match("([^/\\]+)[/\\]?$") or dir
    return string.format(
        '<span style="font-size:14px; color:%s;">%s</span><br/>'
        .. '<span style="font-size:11px; color:%s;">%s</span>',
        COLORS.textPrimary, escapeHtml(Core.shortenMiddle(name, 60)),
        COLORS.textHint, escapeHtml(Core.shortenMiddle(dir, 84)))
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
    local line2, line2Color = Logger.loggerLine(status), COLORS.textHint
    local line3, line3Color = status.totals, COLORS.textHint
    if status.otherCopy then
        line1 = "Automatic logging runs from another copy"
        line2 = Core.shortenMiddle(status.otherDir or "of Time Tracker", 84)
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
    return Core.formatDuration(seconds)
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
        line = "Work " .. Core.formatDuration(active + render)
        if active > 0 and render > 0 then
            line = line .. string.format("   (active %s + render %s)", Core.formatDuration(active), Core.formatDuration(render))
        end
    end

    local notes = {}
    if hidden and hidden.projects > 0 then
        local work = Report.workSeconds(hidden.seconds)
        notes[#notes + 1] = string.format("%d project%s under %dm hidden (%s).",
            hidden.projects, hidden.projects == 1 and "" or "s", hideMinutes or 0,
            work > 0 and (Core.formatDuration(work) .. " of work") or "no working time")
    end
    local left = {}
    if idle > 0 then
        left[#left + 1] = "idle " .. Core.formatDuration(idle)
    end
    if away > 0 then
        left[#left + 1] = "away " .. Core.formatDuration(away)
    end
    if #left > 0 then
        notes[#notes + 1] = "Not counted: " .. table.concat(left, ", ") .. "."
    end
    if report.openSeconds > 0 then
        notes[#notes + 1] = Core.formatDuration(report.openSeconds) .. " still in progress, not in exports yet."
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

    local logged, work = Report.loggedSeconds(seconds), Report.workSeconds(seconds)
    local workText = Core.formatDuration(work) .. " of it work"
    if work <= 0 then
        workText = "none of it work"
    elseif work >= logged then
        workText = "all of it work"
    end
    local hours = string.format("%s logged, %s.", Core.formatDuration(logged), workText)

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
        lines[#lines + 1] = Core.shortenMiddle(list[1] and list[1].label or "", 32)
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
    local mark = Core.clockNow()
    local ownMutex = false
    if WIN then
        local held
        if logging then
            held = Logger.pauseLogger(P)
        else
            held = WIN.claim(P) and "gone" or "stuck"
        end
        if held == "stuck" then
            timing.pause = Core.clockNow() - mark
            timing.refused = WIN.stuckText(P, "Nothing was changed.")
            return { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil, nil, timing
        end
        ownMutex = held == "gone"
        if ownMutex and utils.fileExists(P.journal) then
            Logger.recoverNow(P, Logger.openLog(P))
        end
        timing.held = logging and held or nil
    elseif logging then
        timing.held = Logger.pauseLogger(P)
        -- Rows left by a logger that had to be killed. Never while the
        -- logger sits the pause out: its journal is its own, and reading it
        -- back would write its running render jobs out as interrupted.
        if timing.held == "gone" and utils.fileExists(P.journal) then
            Logger.recoverNow(P, Logger.openLog(P))
        end
    end
    timing.pause, mark = Core.clockNow() - mark, Core.clockNow()

    local ran, result, changeErr = pcall(change, ...)
    timing.change, mark = Core.clockNow() - mark, Core.clockNow()

    if ownMutex then
        WIN.letGo(P)    -- the change is done: only now can a logger start
    end
    local started, startErr = true, nil
    if logging and not (timing.held == "paused" and Logger.resumeLogger(P)) then
        started, startErr = Logger.startLogger(P)
    end
    timing.back = Core.clockNow() - mark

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
    local owner = Logger.hookOwner(P, hookPath)
    if owner == "other" then
        local refused = "Automatic logging runs from another copy of Time Tracker. "
            .. "Delete the time from that copy's window."
        utils.printWarning(refused)
        logFromWindow(P, "delete refused, logging runs from another copy: " .. names)
        return { refused = refused }
    end

    local alive = Logger.loggerState(P) ~= nil
    local open = alive and Report.openSpan(utils.readJSONFile(P.journal)) or nil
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

    local result, deleteErr, startErr, timing = withLoggerPaused(P, owner == "this" or alive, Report.deleteLoggedTime,
        outputDir, fromDay, toDay, picked.targets)
    if timing.refused then
        utils.printWarning(timing.refused)
        logFromWindow(P, "delete refused, the logger did not step aside: " .. names)
        return { refused = timing.refused }
    end

    local outcome = { changed = true, problems = {} }
    local rows = result.rows + result.renderRows
    local deleted = Core.formatDuration(Report.loggedSeconds(result.seconds))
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
    local owner = Logger.hookOwner(P, hookPath)
    if owner == "other" then
        local refused = "Automatic logging runs from another copy of Time Tracker. "
            .. "Merge the projects from that copy's window."
        utils.printWarning(refused)
        logFromWindow(P, "merge refused, logging runs from another copy: " .. names)
        return { refused = refused }
    end

    local alive = Logger.loggerState(P) ~= nil
    local journal = alive and utils.readJSONFile(P.journal) or nil
    local answer = ask(mergeWarningText(labels), Report.latestProject(outputDir, projects, journal))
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

    local result, mergeErr, startErr, timing = withLoggerPaused(P, owner == "this" or alive, Report.mergeLoggedTime,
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
            #projects, Core.shortenMiddle(name, 40))
        -- A project that was renamed away and is open in Resolve goes on
        -- being logged under the name it has there
        local open = Report.openSpan(journal)
        if open and open.project ~= name and selected[open.project] then
            outcome.note = outcome.note .. " " .. Core.shortenMiddle(open.project, 40)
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
        line1 = Report.dayLabel(preview.from)
        if preview.to ~= preview.from then
            line1 = line1 .. " to " .. Report.dayLabel(preview.to)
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
            local started = Core.clockNow()
            d.reload()
            logFromWindow(d.P, string.format("table read and filled again in %.2f s", Core.clockNow() - started))
        end
        if outcome.note then
            d.note.Text = outcome.note
        end
        if outcome.refused then
            utils.showWarningDialog(d.ui, d.dispatcher, outcome.refused, Core.SCRIPT_INFO.NAME)
        end
        for _, problem in ipairs(outcome.problems or {}) do
            utils.showErrorDialog(d.ui, d.dispatcher, problem, Core.SCRIPT_INFO.NAME)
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
        if busy or (endedAt and Core.clockNow() - endedAt < 0.5) or not d.onHoursPage() then
            return
        end
        busy = true
        utils.runWithDialogBusy(dialog, action, route)
        busy = false
        endedAt = Core.clockNow()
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
-- constant of this file that runDialog names is one (the other files cost
-- one each, however much of them is used). Logic that needs many of them
-- goes into a function out here (as dialogPages and wireRowActions do), or
-- the script stops loading with "has more than 60 upvalues".
local function runDialog(ctx, P)
    local ui, dispatcher, fusion = ctx.ui, ctx.dispatcher, ctx.fusion
    local prefs = Core.loadPrefs()
    local hookPath = Logger.hookFilePath(fusion)

    -- Keep this copy's hook in step with the script's version, and clear
    -- away one left behind by a copy that no longer exists. A hook that
    -- belongs to another copy of the script is left alone.
    local owner = Logger.hookOwner(P, hookPath)
    if owner == "this" then
        Logger.installHook(P, hookPath)
    elseif owner == "stale" then
        os.remove(hookPath)
    end

    local pages = dialogPages(ui, prefs)

    local dialog = dispatcher:AddWindow({
        ID = 'TimeTrackerDialog',
        WindowTitle = Core.SCRIPT_INFO.NAME,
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
            scriptName = Core.SCRIPT_INFO.NAME,
            version = Core.SCRIPT_INFO.VERSION,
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

    for _, period in ipairs(Report.PERIODS) do
        periodCombo:AddItem(period.label)
    end
    periodCombo.CurrentIndex = (Report.indexOfId(Report.PERIODS, prefs.reportPeriod)
        or Report.indexOfId(Report.PERIODS, Report.DEFAULT_PERIOD)) - 1  -- CurrentIndex is 0-based
    for _, group in ipairs(Report.REPORT_GROUPS) do
        groupCombo:AddItem(group.label)
    end
    groupCombo.CurrentIndex = (Report.indexOfId(Report.REPORT_GROUPS, prefs.reportGroup)
        or Report.indexOfId(Report.REPORT_GROUPS, Report.DEFAULT_GROUP)) - 1
    for _, period in ipairs(Report.PERIODS) do
        exportPeriodCombo:AddItem(period.label)
    end
    exportPeriodCombo.CurrentIndex = (Report.indexOfId(Report.PERIODS, prefs.exportPeriod)
        or Report.indexOfId(Report.PERIODS, Report.DEFAULT_PERIOD)) - 1

    local function selectedPeriod()
        return Report.PERIODS[(tonumber(periodCombo.CurrentIndex) or 0) + 1] or Report.PERIODS[1]
    end

    local function selectedGroup()
        return Report.REPORT_GROUPS[(tonumber(groupCombo.CurrentIndex) or 0) + 1] or Report.REPORT_GROUPS[1]
    end

    local function selectedExportPeriod()
        return Report.PERIODS[(tonumber(exportPeriodCombo.CurrentIndex) or 0) + 1] or Report.PERIODS[1]
    end

    -- Each grouping keeps its own sort: the one last used with it, or its default
    local function sortFor(groupId)
        local saved = prefs.reportSort[groupId]
        return Report.indexOfId(Report.REPORT_SORTS, saved) and saved or Report.DEFAULT_SORT[groupId]
    end

    for _, sort in ipairs(Report.REPORT_SORTS) do
        sortCombo:AddItem(sort.label)
    end
    sortCombo.CurrentIndex = Report.indexOfId(Report.REPORT_SORTS, sortFor(selectedGroup().id)) - 1

    local function selectedSort()
        return Report.REPORT_SORTS[(tonumber(sortCombo.CurrentIndex) or 0) + 1] or Report.REPORT_SORTS[1]
    end

    -- The Show menu: what the lines under a row show, for a grouping that
    -- has the choice. One grouping has it, so the menu is filled once, with
    -- that grouping's details.
    local detailChoices = {}
    for _, group in ipairs(Report.REPORT_GROUPS) do
        if group.details then
            detailChoices = group.details
            break
        end
    end
    for _, detail in ipairs(detailChoices) do
        detailCombo:AddItem(detail.label)
    end
    detailCombo.CurrentIndex = (Report.indexOfId(detailChoices, prefs.reportDetail) or 1) - 1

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
        Core.savePrefs(prefs)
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
            item.Text[1] = (not parent and row.started) and Report.shortDayLabel(row.started) or ""
            column = 2
        end
        item.Text[column] = cellDuration(Report.workSeconds(row.seconds))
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
        shownRows, shownLines = Report.foldRows(view.rows, CONFIG.REPORT_MAX_ROWS, group.rest), {}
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
        local started = Core.clockNow()
        local wasRead = false
        if reload or not shown.report or shown.period ~= period.id then
            local fromDay, toDay = Report.periodRange(period.id, os.time())
            local journal = Logger.loggerState(P) and utils.readJSONFile(P.journal) or nil
            local report, err = Report.loadReport(Core.logDir(prefs), fromDay, toDay, journal)
            if not report then
                utils.printWarning("Could not read the log folder: " .. tostring(err))
                report = Report.newReport()
            end
            shown.report = report
            shown.fromDay, shown.toDay = fromDay, toDay
            wasRead = true
        end
        local readDone = Core.clockNow()

        -- Small projects leave the table; the total line stays the whole period
        local report = shown.report
        local sort = selectedSort()
        local visible, hidden = Report.hideSmallProjects(report, prefs.hideUnderMinutes * 60)
        -- Newest and oldest go by the day a project was started, which can
        -- lie before the period shown: one more pass, over every daily file
        local byStart = group.id == "project" and (sort.id == "newest" or sort.id == "oldest")
        if byStart and (wasRead or not shown.startDays) then
            shown.startDays = Report.projectStartDays(Core.logDir(prefs))
        end
        local detail = selectedDetail()
        showDetailMenu(detail ~= nil)
        local view = Report.reportView(visible, group.id, sort.id, byStart and shown.startDays or nil, detail and detail.id)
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
            lines, (Core.clockNow() - readDone) * 1000,
            hidden.projects > 0 and string.format("; %d project(s) hidden", hidden.projects) or ""))
    end

    -- ------------------------------------------------------------------
    -- Export page
    -- ------------------------------------------------------------------

    local shownExportPeriod = nil   -- the period the page describes now

    -- Say what the chosen period holds before anything is written
    local function refreshExportPage()
        local period = selectedExportPeriod()
        local preview, reason = Report.exportPreview(Core.logDir(prefs), period.id, os.time())
        shownExportPeriod = period.id
        exportCard.Text = exportCardHtml(preview, reason)
        exportFiles.Text = exportFilesHtml(preview)
        exportButton.Enabled = preview ~= nil
        exportButton.StyleSheet = preview and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
        local hint = "Asks where to save."
        if prefs.exportDir ~= "" then
            hint = hint .. " Last time: " .. Core.shortenMiddle(prefs.exportDir, 64)
        end
        exportHint.StyleSheet = "color: " .. COLORS.textHint .. ";"
        exportHint.Text = hint
        exportNote.Text = prefs.hideUnderMinutes > 0 and "Projects hidden on the Hours page are exported too." or ""
    end

    -- Nothing to export is said before a folder is asked for
    local function exportLogs()
        collectAndSave()
        local period = selectedExportPeriod()
        local sources, err = Report.exportSources(Core.logDir(prefs), period.id, os.time())
        if not sources then
            utils.printWarning(err)
            utils.showWarningDialog(ui, dispatcher, err, Core.SCRIPT_INFO.NAME)
            return
        end

        local lastFolder = prefs.exportDir ~= "" and utils.directoryExists(prefs.exportDir) and prefs.exportDir or nil
        local folder = utils.promptForOutputDirectory(fusion, lastFolder)
        if not folder then
            print("Export cancelled: no folder chosen")
            return
        end
        prefs.exportDir = folder
        Core.savePrefs(prefs)

        local result, exportErr = Report.runExport(Core.logDir(prefs), folder, period.id, os.time())
        if not result then
            utils.printWarning(exportErr)
            utils.showWarningDialog(ui, dispatcher, exportErr, Core.SCRIPT_INFO.NAME)
            return
        end
        Report.printExportResult(period, result)
        utils.openFolder(result.dir)
        refreshExportPage()
        -- Said in the window too, in place of the hint: the folder that
        -- opens can come up behind it. The hint is back with the next refresh.
        exportHint.StyleSheet = "color: " .. COLORS.accentSuccess .. ";"
        exportHint.Text = string.format("Exported %d files to %s", #result.files, Core.shortenMiddle(result.dir, 64))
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
            sortCombo.CurrentIndex = Report.indexOfId(Report.REPORT_SORTS, sortFor(group.id)) - 1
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
        local status = Logger.getStatus(P, hookPath, prefs)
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
        local hookOwnedBy = Logger.hookOwner(P, hookPath)
        if hookOwnedBy == "other" or (enableOnly and hookOwnedBy == "this") then
            refreshStatus()  -- the hook changed hands while this dialog was open
            return
        end
        if hookOwnedBy == "this" then
            local _, stillRunning = Logger.uninstall(P, hookPath)
            utils.printSuccess("Automatic logging disabled")
            if stillRunning then
                utils.printWarning(stillRunning)
                refreshStatus()
                utils.showWarningDialog(ui, dispatcher, stillRunning, Core.SCRIPT_INFO.NAME)
                return
            end
        else
            collectAndSave()  -- the logger reads the options from the settings file
            local ok, err = Core.ensureOutputDir(Core.logDir(prefs))
            if ok then
                ok, err = Logger.installHook(P, hookPath)
            end
            if ok then
                utils.printSuccess("Startup hook installed: " .. hookPath)
                ok, err = Logger.startLogger(P)
            end
            if not ok then
                utils.printError(err)
                refreshStatus()
                utils.showErrorDialog(ui, dispatcher, err, Core.SCRIPT_INFO.NAME)
                return
            end
            utils.printSuccess("Automatic logging enabled, logger started")
            print("Log folder: " .. Core.logDir(prefs))
        end
        local status = refreshStatus()
        if status.outputError then
            utils.showWarningDialog(ui, dispatcher,
                utils.IS_MACOS
                    and ("The logger cannot write to the log folder. Check that the folder exists and that macOS allows "
                        .. "DaVinci Resolve to access it (System Settings > Privacy & Security > Files and Folders).")
                    or "The logger cannot write to the log folder. Check that the folder exists and can be written to.",
                Core.SCRIPT_INFO.NAME)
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
        logFolder = function() return Core.logDir(prefs) end,
        periodLabel = function()
            return (Report.PERIODS[Report.indexOfId(Report.PERIODS, shown.period) or 0] or selectedPeriod()).label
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
        prefs.outputDir = path ~= Core.defaultLogDir() and path or ""
        collectAndSave()
        print("Log folder: " .. Core.logDir(prefs))
        folderCard.Text = folderCardHtml(prefs)
        shown.report, shown.startDays = nil, nil  -- the Hours page reads the new folder
    end

    local function openLogFolder()
        local dir = Core.logDir(prefs)
        local ok, err = Core.ensureOutputDir(dir)  -- the folder may not exist before logging is first enabled
        if not ok then
            utils.printWarning(err)
            utils.showWarningDialog(ui, dispatcher, err, Core.SCRIPT_INFO.NAME)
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
    print(Logger.installLine(status))
    print(Logger.loggerLine(status))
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
-- EXPORTS
-- ============================================================================

return {
    runDialog = runDialog,

    -- For the self-test only
    statusAlert = statusAlert,
    statusCardHtml = statusCardHtml,
    totalLines = totalLines,
    logFromWindow = logFromWindow,
    deleteWarningText = deleteWarningText,
    pickDeleteTargets = pickDeleteTargets,
    withLoggerPaused = withLoggerPaused,
    timingLine = timingLine,
    deletePlaced = deletePlaced,
    mergeWarningText = mergeWarningText,
    mergePlaced = mergePlaced,
    reportLayout = reportLayout,
}
