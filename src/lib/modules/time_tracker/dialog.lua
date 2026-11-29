-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    dialog.lua - Time Tracker: the window

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    The control dialog: the Dashboard with its table, the Settings page, the
    page shown before anything was logged, the Export dialog, and deleting
    and merging time from the table.
--]]

local Core = require("modules.time_tracker.core")
local Report = require("modules.time_tracker.report")
local Logger = require("modules.time_tracker.logger")
local utils, CONFIG, WIN = Core.utils, Core.CONFIG, Core.WIN
local STYLES, COLORS = utils.STYLES, utils.COLORS

-- ============================================================================
-- CONTROL DIALOG
-- Two pages behind two buttons at the top left: the Dashboard (the hours of
-- a period, in a table) and Settings (turning automatic logging on or off,
-- the options and the log folder). The state of the logging stands at the
-- top right of both. While logging is off and nothing was ever logged, a
-- first-run page takes the Dashboard's place. Export CSV opens a dialog of
-- its own. One window size for every page, which the user can drag larger
-- and which is remembered: the table takes the extra room.
-- ============================================================================

local PAGE_DASHBOARD, PAGE_FIRST_RUN, PAGE_SETTINGS = 1, 2, 3  -- positions in the page list

local UNBOUNDED = 16777215  -- largest size Qt accepts; "no maximum" in a MaximumSize pair

local PAD = CONFIG.DIALOG_PADDING
local CONTROL_HEIGHT = 32   -- a button, a menu or a field in a row of controls

-- Text sizes in px: the toolkit's own 12 for everything but a box's first
-- line, the total of the period, the two hint lines on the Settings page and
-- the two arrows, which are one small sign each
local FONT = { BODY = 12, TITLE = 14, TOTAL = 33, HINT = 11, ARROW = 16 }

local WARNING_COLOR = "rgb(220, 170, 90)"   -- amber: something for the user to act on
local STRONG_COLOR = "rgb(255, 255, 255)"   -- the total of the period, and the Work column
local QUIET_COLOR = "rgb(160, 160, 160)"    -- the second line of a box; idle and away in the table

-- The bar under the total: the colors of its parts, in the order the parts
-- come, and its measures in px
local BAR_COLORS = { "#E6E6E6", "#B4B4B4", "#8C8C8C", "#6E6E6E", "#505050" }
local BAR_HEIGHT, BAR_GAP, BAR_MIN_PART = 8, 2, 4
local BANNER_HEIGHT = 34    -- the alert at the top of the Dashboard, without the gap under it
local LEGEND_SQUARE, LEGEND_SQUARE_GAP, LEGEND_GAP = 9, 6, 18

local SUBTLE_STYLE = "color: " .. COLORS.textSubtle .. ";"  -- section labels, labels beside menus, hints
local CARD_STYLE = [[
    QLabel {
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. COLORS.btn2Border .. [[;
        border-radius: 6px;
        padding: 10px 14px;
    }
]]
-- A box that raises an alert: logging is off, or the logger is not answering
local ALERT_CARD_STYLE = [[
    QLabel {
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 6px;
        padding: 10px 14px;
    }
]]
-- The same alert as one line at the top of the Dashboard
local BANNER_STYLE = [[
    QLabel {
        color: ]] .. WARNING_COLOR .. [[;
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 6px;
        padding: 0px 12px;
    }
]]
-- The two page buttons: the page on screen, and the other. The shared toggle
-- styles with less padding, for a button of CONTROL_HEIGHT.
local NAV_PADDING = " QPushButton { padding: 0px 14px; }"
local NAV_ON = STYLES.TOGGLE_ACTIVE .. NAV_PADDING
local NAV_OFF = STYLES.TOGGLE_INACTIVE .. NAV_PADDING
-- The two arrows beside the period: square, so the sign gets all the room
local ARROW_STYLE = STYLES.BUTTON_TERTIARY .. " QPushButton { padding: 0px; }"

local function escapeHtml(text)
    return (tostring(text):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

-- A box's text: a first line, and under it one line per { text, color }
local function boxHtml(title, titleColor, lines)
    local html = string.format('<span style="font-size:%dpx; color:%s;">%s</span>',
        FONT.TITLE, titleColor, escapeHtml(title))
    for _, line in ipairs(lines) do
        html = html .. string.format('<br/><span style="font-size:%dpx; color:%s;">%s</span>',
            FONT.BODY, line[2], escapeHtml(line[1]))
    end
    return html
end

local function folderCardHtml(prefs)
    local dir = Core.logDir(prefs)
    local name = dir:match("([^/\\]+)[/\\]?$") or dir
    return boxHtml(Core.shortenMiddle(name, 60), COLORS.textPrimary, { { Core.shortenMiddle(dir, 72), QUIET_COLOR } })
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

-- The box on the Settings page: whether automatic logging is on and what the
-- logger is doing. A third line comes only with something to act on.
-- Returns the text, then whether it has that third line.
local function statusCardHtml(status)
    local line1, line1Color = "Automatic logging is on", COLORS.textPrimary
    local line2, line2Color = Logger.loggerLine(status), QUIET_COLOR
    local line3 = nil
    if status.otherCopy then
        line1 = "Automatic logging runs from another copy"
        line2 = Core.shortenMiddle(status.otherDir or "of Time Tracker", 56)
        line3 = "Disable it there before enabling it here"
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
        elseif alert == "stuck" then
            -- The same alert: logging is on, yet nothing is being recorded.
            -- Windows never ends a logger itself, so the way out is named.
            line1, line1Color = "The logger is not responding", WARNING_COLOR
            line2, line2Color = "Time in Resolve is not being recorded.", COLORS.textDim
            line3 = "If it stays that way, end fuscript.exe"
                .. (status.loggerPid and (" (process " .. status.loggerPid .. ")") or "")
                .. " in Task Manager."
        elseif status.journalError then
            line3 = "The logger cannot save its journal in the script's .data folder"
        elseif status.outputError then
            line3 = "The logger cannot write to the log folder"
        elseif status.apiDown then
            line3 = "Set External scripting to Local in Preferences > System"
        end
    end
    local lines = { { line2, line2Color } }
    if line3 then
        lines[2] = { line3, WARNING_COLOR }
    end
    return boxHtml(line1, line1Color, lines), line3 ~= nil
end

-- The state of the logging for the top right of every page. Returns the
-- color of the dot in front of it, whether the dot is filled (a ring
-- otherwise), and the text.
local function statusLine(status)
    local function words(color, text, more)
        local html = string.format('<span style="color:%s;">%s</span>', color, escapeHtml(text))
        if more then
            html = html .. string.format('&nbsp;&nbsp;<span style="color:%s;">%s</span>',
                COLORS.textSubtle, escapeHtml(more))
        end
        return html
    end
    local alert = statusAlert(status)
    if alert == "stuck" then
        return WARNING_COLOR, false, words(WARNING_COLOR, "Logger not responding")
    elseif alert == "off" then
        return WARNING_COLOR, false, words(WARNING_COLOR, "Logging off")
    elseif status.otherCopy then
        return COLORS.textSubtle, false, words(COLORS.textPrimary, "Logging on", "in another copy")
    elseif status.running or status.waiting then
        return COLORS.accentSuccess, true,
            words(COLORS.textPrimary, "Logging on", status.since and ("since " .. status.since) or nil)
    end
    return COLORS.textSubtle, false, words(COLORS.textPrimary, "Logging on", "logger not running")
end

-- The dot in front of that text: a Label as high as it is wide, rounded
-- into a circle. Drawn, because the font has no such character everywhere.
local function dotStyle(color, filled)
    return string.format("QLabel { background-color: %s; border: 1px solid %s; border-radius: 4px; }",
        filled and color or "transparent", color)
end

-- A table cell: "3h 12m", "45m", "<1m", or a dash for nothing
local function cellDuration(seconds)
    seconds = seconds or 0
    if seconds <= 0 then
        return Core.GLYPHS.DASH
    elseif seconds < 60 then
        return "<1m"
    end
    return Core.formatDuration(seconds)
end

-- The working time of a period in words, for the box of the Export dialog
local function workLine(total)
    local active, render = total.active or 0, total.render or 0
    if active + render + (total.idle or 0) + (total.away or 0) <= 0 then
        return "No time logged in this period"
    elseif active + render <= 0 then
        return "No working time in this period"
    end
    local line = "Work " .. Core.formatDuration(active + render)
    if active > 0 and render > 0 then
        line = line .. string.format(" (active %s + render %s)", Core.formatDuration(active), Core.formatDuration(render))
    end
    return line
end

-- What hideSmallProjects took off the table, in words; nil when nothing
local function hiddenNote(hidden, hideMinutes)
    if not hidden or (hidden.projects or 0) <= 0 then
        return nil
    end
    return string.format("%d project%s under %dm hidden", hidden.projects, hidden.projects == 1 and "" or "s",
        hideMinutes or 0)
end

-- The line over the bar: the working time of the whole period, large, and
-- beside it what it is the time of ("worked this week"). The total counts
-- the projects that are hidden from the table, and the line says so.
local function summaryHtml(total, phrase, hidden, hideMinutes)
    local work = Report.workSeconds(total)
    local big = work >= 60 and Core.formatDuration(work) or (work > 0 and "<1m" or "0m")
    local words = "worked " .. phrase
    local note = hiddenNote(hidden, hideMinutes)
    if note then
        words = words .. " (" .. note .. ")"
    end
    return string.format('<span style="font-size:%dpx; color:%s;">%s</span>'
        .. '<span style="font-size:%dpx; color:%s;">&nbsp;&nbsp;&nbsp;%s</span>',
        FONT.TOTAL, STRONG_COLOR, escapeHtml(big), FONT.BODY, COLORS.textSubtle, escapeHtml(words))
end

-- One entry of the line under the bar: what a part of the bar stands for
-- and its time. The square in front of it is a Label of its own.
local function legendText(part)
    return part.label, part.seconds >= 60 and Core.formatDuration(part.seconds) or "<1m"
end

local function legendHtml(part)
    local name, time = legendText(part)
    return string.format('<span style="color:%s;">%s</span>&nbsp;&nbsp;<span style="color:%s;">%s</span>',
        COLORS.textBody, escapeHtml(name), COLORS.textPrimary, escapeHtml(time))
end

-- Whether the entries for these parts fit side by side in width px. Counted
-- from the characters at a width a character never exceeds, so an answer of
-- yes holds; a no can be a close call.
local function legendFits(parts, width)
    local needed = 0
    for index, part in ipairs(parts) do
        local name, time = legendText(part)
        needed = needed + LEGEND_SQUARE + LEGEND_SQUARE_GAP + 7 * (#name + 2 + #time)
            + (index > 1 and LEGEND_GAP or 0)
    end
    return needed <= width
end

-- The style sheet that draws the bar in one Label: a gradient from left to
-- right whose colors change at once, a stretch per part as wide as its share
-- of the whole, and between two parts a gap in the window's color. A gradient
-- is measured in shares of the Label's width, so the bar keeps its shares
-- when the window is resized; width, the Label's width in px, only sets how
-- wide a gap and the smallest part come out. Without parts the bar is one
-- stretch of emptyColor.
local function barStyle(parts, width, gapColor, emptyColor)
    local total = 0
    for _, part in ipairs(parts) do
        total = total + part.seconds
    end
    if #parts == 0 or total <= 0 then
        return "QLabel { background-color: " .. emptyColor .. "; }"
    end
    width = math.max(100, width or 0)
    local gap, least = BAR_GAP / width, BAR_MIN_PART / width
    local room = 1 - gap * (#parts - 1)

    -- A part too small to see gets the least width, taken from the others
    local shares, small, large = {}, 0, 0
    for index, part in ipairs(parts) do
        shares[index] = part.seconds / total * room
        if shares[index] < least then
            small = small + 1
        else
            large = large + shares[index]
        end
    end
    if small > 0 and large > 0 then
        local left = room - small * least
        for index, share in ipairs(shares) do
            shares[index] = share < least and least or share / large * left
        end
    end

    local edge = 0.0001     -- the stretch over which one color turns into the next: under a pixel
    local stops, at = {}, 0
    for index in ipairs(parts) do
        local color = BAR_COLORS[index] or BAR_COLORS[#BAR_COLORS]
        local last = index == #parts
        stops[#stops + 1] = string.format("stop:%.4f %s", at, color)
        at = last and 1 or (at + shares[index])
        stops[#stops + 1] = string.format("stop:%.4f %s", at, color)
        if not last then
            stops[#stops + 1] = string.format("stop:%.4f %s", at + edge, gapColor)
            at = at + gap
            stops[#stops + 1] = string.format("stop:%.4f %s", at - edge, gapColor)
        end
    end
    return "QLabel { background: qlineargradient(x1:0, y1:0, x2:1, y2:0, " .. table.concat(stops, ", ") .. "); }"
end

-- What the bar over the table says about the lines selected in it. counts
-- holds how many of each are selected: { projects, timelines, pages, other }
-- (other: a row that stands for several projects). Returns { text, delete,
-- merge, mergeText }: delete and merge say whether the buttons can be
-- pressed. A page under a project is never deleted, and with one among the
-- lines nothing of the selection is (see pickDeleteTargets).
local function selectionSummary(counts)
    local parts = {}
    local function add(count, one, many)
        if (count or 0) > 0 then
            parts[#parts + 1] = count .. " " .. (count == 1 and one or many)
        end
    end
    add(counts.projects, "project", "projects")
    add(counts.timelines, "timeline", "timelines")
    add(counts.pages, "page", "pages")
    add(counts.other, "other row", "other rows")
    local text = table.concat(parts, ", ", 1, math.max(0, #parts - 1))
    if #parts > 1 then
        text = text .. " and "
    end
    text = text .. (parts[#parts] or "Nothing") .. " selected"

    local projects = counts.projects or 0
    return {
        text = text,
        delete = (counts.pages or 0) == 0 and projects + (counts.timelines or 0) > 0,
        merge = projects >= 2,
        mergeText = projects >= 2 and ("Merge " .. projects .. " Projects") or "Merge Projects",
    }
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
-- order: { { label, seconds, timeline = <set for a timeline> } }.
-- periodLabel names the period the time is deleted from, as the Dashboard
-- shows it. isOpen says the logger is working in one of the entries right
-- now.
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
        -- A period named in words ("All time") reads on in small letters;
        -- one named by its days keeps the capitals of those
        lines[#lines + 1] = table.concat(counts, " and ") .. ", "
            .. (periodLabel:find("%d") and periodLabel or periodLabel:lower())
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

-- What a delete takes, from the lines selected in the table. placed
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
-- note = what came of it in one line, quiet = the note only says that it
-- worked (the table shows as much), caution = something to tell the user
-- although it worked, refused = a warning to show, problems = { errors to
-- show } }, each only when it applies.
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
    -- The period for the Console and the log, which stay plain text
    local span = fromDay and (fromDay == toDay and fromDay or (fromDay .. " to " .. toDay)) or "all time"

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
            deleted, span, result.rows, result.renderRows, result.files))
        print("The rows are kept in: " .. tostring(result.dir))
        outcome.note, outcome.quiet = "Deleted " .. deleted .. ". The rows are in the Deleted folder.", true
    else
        outcome.note = "Nothing was deleted: that time was not in the log files."
    end
    if deleteErr then
        outcome.note, outcome.quiet = nil, nil
        outcome.problems[#outcome.problems + 1] = "The delete stopped early: "
            .. (tostring(deleteErr):gsub("[%.%s]*$", "")) .. "."
            .. (rows > 0 and (" " .. deleted .. " was deleted before that.") or "")
    end
    if startErr then
        outcome.problems[#outcome.problems + 1] = startErr
    end
    logFromWindow(P, string.format("deleted %s from %s, %d time row(s) and %d render row(s) in %d file(s): %s",
        rows > 0 and deleted or "nothing", span, result.rows, result.renderRows, result.files, names))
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
        outcome.quiet = true
        -- A project that was renamed away and is open in Resolve goes on
        -- being logged under the name it has there
        local open = Report.openSpan(journal)
        if open and open.project ~= name and selected[open.project] then
            outcome.caution = Core.shortenMiddle(open.project, 40)
                .. " is open in Resolve, so new time is still logged under that name."
            outcome.note = outcome.note .. " " .. outcome.caution
        end
    else
        outcome.note = "Nothing was merged: that time was not in the log files."
    end
    if mergeErr then
        outcome.note, outcome.quiet, outcome.caution = nil, nil, nil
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
        Font = ui:Font{ PixelSize = FONT.BODY },
        StyleSheet = SUBTLE_STYLE,
        Weight = 0,
    }
end

-- One line of text with a fixed height. A label normally demands room for
-- its whole text; the explicit minimum width lifts that, so a line that is
-- too long is cut off at the right edge instead of widening the window.
local function lineLabel(ui, id, pixelSize, style, text)
    return ui:Label{
        ID = id,
        Text = text or "",
        Font = ui:Font{ PixelSize = pixelSize },
        MinimumSize = {100, 20},
        MaximumSize = {UNBOUNDED, 20},
        StyleSheet = style,
        Weight = 0,
    }
end

-- A small element of a set size, for a row that is higher than it. A row
-- puts such an element at its top, so it is held in the middle by a gap of
-- equal pull above and below. The fixed gap sets it one pixel lower than
-- that, level with the middle of the small letters beside it.
local function midRow(ui, element)
    return ui:VGroup{
        Weight = 0,
        Spacing = 0,
        ui:VGap(0, 1),
        ui:VGap(2),
        element,
        ui:VGap(0, 1),
    }
end

-- A button of a row of controls: as high as the menus beside it, and as
-- wide as given. pixelSize is for a button whose text is one small sign.
local function rowButton(ui, id, text, width, style, pixelSize)
    return ui:Button{
        ID = id,
        Text = text,
        Weight = 0,
        MinimumSize = {width, CONTROL_HEIGHT},
        MaximumSize = {width, CONTROL_HEIGHT},
        Font = ui:Font{ PixelSize = pixelSize or FONT.BODY },
        StyleSheet = style,
    }
end

-- A menu with its label in front. groupId names the pair, for a menu that
-- is hidden at times together with its label.
local function menuWithLabel(ui, text, id, width, groupId)
    return ui:HGroup{
        ID = groupId,
        Weight = 0,
        Spacing = 8,
        ui:Label{
            Text = text,
            Font = ui:Font{ PixelSize = FONT.BODY },
            StyleSheet = SUBTLE_STYLE,
            Weight = 0,
        },
        ui:ComboBox{
            ID = id,
            MinimumSize = {width, CONTROL_HEIGHT},
            MaximumSize = {width, CONTROL_HEIGHT},
            Weight = 0,
        },
    }
end

-- The row at the top of every page: the two page buttons, and at the right
-- the state of the logging, a dot and a line of text
local function topRow(ui)
    local function pageButton(id, text)
        return ui:Button{
            ID = id,
            Text = text,
            Weight = 0,
            MinimumSize = {104, CONTROL_HEIGHT},
            MaximumSize = {104, CONTROL_HEIGHT},
            Font = ui:Font{ PixelSize = FONT.BODY },
            StyleSheet = NAV_OFF,
        }
    end
    return ui:HGroup{
        Weight = 0,
        Spacing = 0,
        pageButton("NavDashboard", "Dashboard"),
        ui:HGap(6),
        pageButton("NavSettings", "Settings"),
        ui:HGap(0, 1),
        midRow(ui, ui:Label{
            ID = "StatusDot",
            Weight = 0,
            MinimumSize = {8, 8},
            MaximumSize = {8, 8},
        }),
        ui:HGap(8),
        ui:Label{
            ID = "StatusText",
            Text = "",
            Font = ui:Font{ PixelSize = FONT.BODY },
            Weight = 0,
        },
    }
end

-- The alert at the top of the Dashboard (see statusAlert), which sets the
-- text and the button to match. The gap underneath belongs to it, so both
-- go when it is hidden. It takes its height from the table.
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
                Text = "Logging is off. Nothing is being recorded.",
                Font = ui:Font{ PixelSize = FONT.BODY },
                MinimumSize = {100, BANNER_HEIGHT},
                MaximumSize = {UNBOUNDED, BANNER_HEIGHT},
                StyleSheet = BANNER_STYLE,
                Weight = 1,
            },
            ui:Button{
                ID = "BannerButton",
                Text = "Enable Logging",
                MinimumSize = {128, BANNER_HEIGHT},
                MaximumSize = {128, BANNER_HEIGHT},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_PRIMARY,
                Weight = 0,
            },
        },
        ui:VGap(PAD),
    }
end

-- The line under the bar: for each part the bar can have, a square in the
-- part's color and what it stands for. An entry without a part is hidden.
local function legendRow(ui)
    local row = {
        Weight = 0,
        Spacing = 0,
        MinimumSize = {100, 18},
        MaximumSize = {UNBOUNDED, 18},
    }
    for index, color in ipairs(BAR_COLORS) do
        row[#row + 1] = ui:HGroup{
            ID = "LegendEntry" .. index,
            Weight = 0,
            Spacing = 0,
            midRow(ui, ui:Label{
                Weight = 0,
                MinimumSize = {LEGEND_SQUARE, LEGEND_SQUARE},
                MaximumSize = {LEGEND_SQUARE, LEGEND_SQUARE},
                StyleSheet = "background-color: " .. color .. ";",
            }),
            ui:HGap(LEGEND_SQUARE_GAP),
            ui:Label{
                ID = "LegendText" .. index,
                Text = "",
                Font = ui:Font{ PixelSize = FONT.BODY },
                Weight = 0,
            },
            ui:HGap(LEGEND_GAP),
        }
    end
    row[#row + 1] = ui:HGap(0, 1)
    return ui:HGroup(row)
end

-- The Dashboard, top to bottom: the alert, the period, the total with its
-- bar, the menus of the table (or the bar for the lines selected in it) and
-- the table, which takes all the height that is left
local function dashboardPage(ui)
    return {
        loggingBanner(ui),

        -- The period: an arrow to either side of the days it covers, and how
        -- long a period is. Export CSV exports what is on screen.
        ui:HGroup{
            Weight = 0,
            Spacing = 0,
            rowButton(ui, "PrevButton", Core.GLYPHS.PREVIOUS, CONTROL_HEIGHT, ARROW_STYLE, FONT.ARROW),
            ui:HGap(6),
            ui:Label{
                ID = "RangeLabel",
                Text = "",
                Alignment = { AlignHCenter = true, AlignVCenter = true },
                Font = ui:Font{ PixelSize = FONT.TITLE },
                -- A set width: the arrow after it stays where it is while
                -- the periods are stepped through
                MinimumSize = {CONFIG.RANGE_LABEL_WIDTH, CONTROL_HEIGHT},
                MaximumSize = {CONFIG.RANGE_LABEL_WIDTH, CONTROL_HEIGHT},
                StyleSheet = "color: " .. COLORS.textPrimary .. ";",
                Weight = 0,
            },
            ui:HGap(6),
            rowButton(ui, "NextButton", Core.GLYPHS.NEXT, CONTROL_HEIGHT, ARROW_STYLE, FONT.ARROW),
            ui:HGap(14),
            ui:ComboBox{
                ID = "UnitCombo",
                MinimumSize = {92, CONTROL_HEIGHT},
                MaximumSize = {92, CONTROL_HEIGHT},
                Weight = 0,
            },
            ui:HGap(0, 1),
            rowButton(ui, "ExportButton", "Export CSV", 104, STYLES.BUTTON_PRIMARY),
        },

        ui:VGap(PAD),

        ui:Label{
            ID = "SummaryLine",
            Text = "",
            MinimumSize = {100, 46},
            MaximumSize = {UNBOUNDED, 46},
            Weight = 0,
        },

        ui:VGap(12),

        ui:Label{
            ID = "BreakdownBar",
            Text = "",
            MinimumSize = {100, BAR_HEIGHT},
            MaximumSize = {UNBOUNDED, BAR_HEIGHT},
            Weight = 0,
        },

        ui:VGap(12),

        legendRow(ui),

        ui:VGap(PAD),

        -- Two rows that share one place over the table, of the same height,
        -- so that the table stays where it is when one takes the other's
        -- place: the menus, and while lines of the table are selected what
        -- can be done with them (see wireRowActions)
        ui:HGroup{
            ID = "TableControls",
            Weight = 0,
            Spacing = 14,
            menuWithLabel(ui, "Group by", "GroupCombo", 100),
            menuWithLabel(ui, "Sort by", "SortCombo", 118),
            -- What the lines under a row show. Only a grouping with details
            -- has the choice (see REPORT_GROUPS), and the menu shows only
            -- then: it is the last one so that the others stay where they
            -- are when it comes and goes.
            menuWithLabel(ui, "Show", "DetailCombo", 100, "DetailGroup"),
            ui:HGap(0, 1),
        },
        ui:HGroup{
            ID = "SelectionBar",
            Weight = 0,
            Spacing = 6,
            Hidden = true,
            ui:Label{
                ID = "SelectionLabel",
                Text = "",
                Font = ui:Font{ PixelSize = FONT.BODY },
                MinimumSize = {100, CONTROL_HEIGHT},
                MaximumSize = {UNBOUNDED, CONTROL_HEIGHT},
                StyleSheet = "color: " .. COLORS.textPrimary .. ";",
                Weight = 1,
            },
            rowButton(ui, "ClearButton", "Clear", 64, STYLES.BUTTON_TERTIARY),
            rowButton(ui, "DeleteButton", "Delete", 70, STYLES.BUTTON_TERTIARY),
            rowButton(ui, "MergeButton", "Merge Projects", 136, STYLES.BUTTON_DISABLED),
        },

        ui:VGap(14),

        ui:Tree{
            ID = "ReportTree",
            Weight = 1,              -- the page's stretch element: the table grows with the window
            SortingEnabled = false,  -- rows are sorted before they are added: Tree sorting compares text
            Font = ui:Font{ PixelSize = FONT.BODY },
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
                ItemSelectionChanged = true,    -- the bar over the table follows what is selected
            },
        },
    }
end

-- What the four states mean, for the page shown before anything was logged.
-- A table, so that the meanings line up under each other.
local function loggedCardHtml(prefs)
    local function heading(text)
        return string.format('<tr><td colspan="2" style="color:%s;">%s</td></tr>', QUIET_COLOR, text)
    end
    local function state(name, meaning)
        return string.format('<tr><td width="64" style="color:%s;">%s</td><td style="color:%s;">%s</td></tr>',
            COLORS.textPrimary, name, COLORS.textBody, escapeHtml(meaning))
    end
    local idle = tonumber(prefs.idleMinutes) or CONFIG.DEFAULT_IDLE_MINUTES
    return string.format('<table cellspacing="0" cellpadding="2" style="font-size:%dpx;">', FONT.BODY)
        .. heading("Counted as work")
        .. state("Active", "You are working in Resolve.")
        .. state("Render", "A render job is running.")
        .. '<tr><td colspan="2" style="font-size:4px;">&nbsp;</td></tr>'
        .. heading("Logged but not counted")
        .. state("Idle", string.format("No input for %s minute%s.", string.format("%g", idle), idle == 1 and "" or "s"))
        .. state("Away", prefs.trackFocus and "Another app is in front."
            or "Not marked: turned off in Settings.")
        .. "</table>"
end

-- The page in the Dashboard's place while logging is off and nothing was
-- ever logged
local function firstRunPage(ui, prefs)
    return {
        ui:Label{
            ID = "FirstRunCard",
            Text = boxHtml("No time logged yet", WARNING_COLOR, {
                { "Automatic logging is off.", COLORS.textBody },
                { "Enable it once and it starts with Resolve every time.", QUIET_COLOR },
            }),
            MinimumSize = {330, 84},
            StyleSheet = ALERT_CARD_STYLE,
            Weight = 0,
        },

        ui:VGap(PAD),

        ui:HGroup{
            Weight = 0,
            ui:Button{
                ID = "FirstRunButton",
                Text = "Enable Automatic Logging",
                MinimumSize = {325, 44},
                MaximumSize = {UNBOUNDED, 44},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_PRIMARY,
            },
        },

        ui:VGap(PAD),

        sectionLabel(ui, "What Gets Logged"),

        ui:VGap(10),

        ui:Label{
            ID = "LoggedCard",
            Text = loggedCardHtml(prefs),
            MinimumSize = {330, 150},
            StyleSheet = CARD_STYLE,
            Weight = 0,
        },
    }
end

local function settingsPage(ui, prefs)
    local function minutesEdit(id, value)
        return ui:LineEdit{
            ID = id,
            Text = tostring(value),
            MinimumSize = {56, CONTROL_HEIGHT},
            MaximumSize = {56, CONTROL_HEIGHT},
            Font = ui:Font{ PixelSize = FONT.BODY },
            StyleSheet = STYLES.INPUT .. " QLineEdit { padding: 0px 8px; }",
            Weight = 0,
        }
    end
    local function words(text, weight)
        return ui:Label{
            Text = text,
            Font = ui:Font{ PixelSize = FONT.BODY },
            Weight = weight,
        }
    end
    return {
        sectionLabel(ui, "Automatic Logging"),

        ui:VGap(8),

        -- The box says what is the case, the button beside it changes it.
        -- The button is as high as the box.
        ui:HGroup{
            Weight = 0,
            Spacing = 8,
            ui:Label{
                ID = "StatusCard",
                Text = "",
                WordWrap = true,
                MinimumSize = {200, 58},
                StyleSheet = CARD_STYLE,
                Weight = 1,
            },
            ui:Button{
                ID = "InstallButton",
                Text = "Enable Logging",
                MinimumSize = {132, 58},
                MaximumSize = {132, UNBOUNDED},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_PRIMARY,
                Weight = 0,
            },
        },

        ui:VGap(8),

        lineLabel(ui, "InstallHint", FONT.HINT, SUBTLE_STYLE),

        ui:VGap(PAD - 4),

        sectionLabel(ui, "Options"),

        ui:VGap(10),

        ui:HGroup{
            Weight = 0,
            Spacing = 10,
            words("Count as idle after", 0),
            minutesEdit("IdleEdit", prefs.idleMinutes),
            words("minutes without input", 1),
        },

        ui:VGap(10),

        ui:VGroup{
            Weight = 0,
            ui:CheckBox{
                ID = "FocusCheck",
                Text = "Mark time in other apps as away",
                Checked = prefs.trackFocus,
                Font = ui:Font{ PixelSize = FONT.BODY },
            },
        },

        ui:VGap(10),

        ui:HGroup{
            Weight = 0,
            Spacing = 10,
            words("Hide projects under", 0),
            minutesEdit("HideEdit", prefs.hideUnderMinutes),
            words("minutes of work on the Dashboard", 1),
        },

        ui:VGap(10),

        lineLabel(ui, "OptionsHint", FONT.HINT, SUBTLE_STYLE,
            "Idle and away time is logged but not counted as work. 0 shows every project."),

        ui:VGap(PAD - 4),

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
            Spacing = 12,
            ui:Button{
                ID = "ChooseButton",
                Text = "Change Folder",
                MinimumSize = {150, 36},
                MaximumSize = {UNBOUNDED, 36},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_SECONDARY,
                Weight = 1,
            },
            ui:Button{
                ID = "OpenButton",
                Text = "Open Folder",
                MinimumSize = {150, 36},
                MaximumSize = {UNBOUNDED, 36},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_TERTIARY,
                Weight = 1,
            },
        },
    }
end

-- The pages, in the order of PAGE_DASHBOARD, PAGE_FIRST_RUN, PAGE_SETTINGS:
-- what utils.wireSidebarPages needs to size the window and to switch them.
-- The window has its own two buttons in place of a sidebar, and the first
-- two pages share one of them.
local function dialogPages()
    return {
        { id = "PageDashboard", stretch = { id = "ReportTree", height = CONFIG.REPORT_TREE_HEIGHT } },
        { id = "PageFirstRun" },
        { id = "PageSettings" },
    }
end

-- The dialog's MainContent: the top row and under it the pages, one of them
-- showing. It is laid out the way utils.createSidebarLayout lays out a
-- fixed-size dialog, so that utils.wireSidebarPages can size it: every page
-- is a hidden group that fills the height, the Dashboard's spare height
-- goes to its table, and the other two keep their content at its natural
-- height in a group named <page ID>Body. That content is a column of a set
-- width in the middle of the page, which stays as wide in a wider window.
local function mainContent(ui, prefs)
    local function page(id, elements)
        local group = { ID = id, Weight = 1, Spacing = 0, Hidden = true }
        for _, element in ipairs(elements) do
            group[#group + 1] = element
        end
        return ui:VGroup(group)
    end
    local function column(id, elements)
        local inner = {
            Weight = 0,
            Spacing = 0,
            MinimumSize = {CONFIG.COLUMN_WIDTH, 10},
            MaximumSize = {CONFIG.COLUMN_WIDTH, UNBOUNDED},
        }
        for _, element in ipairs(elements) do
            inner[#inner + 1] = element
        end
        return ui:HGroup{
            ID = id,
            Weight = 0,
            Spacing = 0,
            ui:HGap(0, 1),
            ui:VGroup(inner),
            ui:HGap(0, 1),
        }
    end

    return ui:HGroup{
        ID = 'MainContent',
        Weight = 1,
        Spacing = 0,

        ui:HGap(PAD),
        ui:VGroup{
            Weight = 1,
            Spacing = 0,

            ui:VGap(PAD),
            topRow(ui),
            ui:VGap(PAD),

            page("PageDashboard", dashboardPage(ui)),
            -- In the middle of the page, both ways
            page("PageFirstRun", {
                ui:VGap(0, 1),
                column("PageFirstRunBody", firstRunPage(ui, prefs)),
                ui:VGap(0, 1),
            }),
            -- In the middle sideways, at the top
            page("PageSettings", {
                column("PageSettingsBody", settingsPage(ui, prefs)),
                ui:VGap(0, 1),
            }),

            ui:VGap(PAD),
        },
        ui:HGap(PAD),
    }
end

-- What the script keeps in hand of the table's layout: the widths of
-- its columns, and the empty rows under its list.
--
-- Column widths. They follow the rule of a Finder list. Every column has a
-- width of its own, which the user drags. A window wider than the columns
-- together leaves them as they are, with empty space after the last one.
-- Once the window's edge reaches the last column, the hours stay at that
-- edge and the names give way, down to their least width. From then on the
-- hours stay at the edge however wide the window gets, the names taking
-- the room, until the name column is dragged narrower again. That is also
-- how the table starts out: the names with all the room there is.
--
-- Nothing tells the script about a drag, so the widths are read back from
-- the table before they are next needed. They are held by what a column
-- shows and not by where it sits, because the Started column comes and
-- goes: name, started, work, active, render, idle, away. saved holds the
-- widths the table was left with last time (prefs.columnWidths; 0 or
-- missing: the normal width).
--
-- The table stretches its last column to its own edge whatever the script
-- asks, and never makes that column narrower than it was last set or
-- dragged to. So:
--   - while there is empty space to show, the table ends in one column
--     more, with no heading and nothing in it, which takes that space. Away
--     then has an edge of its own to drag.
--   - otherwise Away is the last column, and takes what the others leave:
--     the room a scroll bar is not using, and space too narrow for a column
--     of its own. Its own width cannot be read back then, and stays as it
--     was.
--   - a last column dragged out past the table's edge stays out until it is
--     given its width again. A resize does that when it finds the columns
--     wider than the table, and every fill does.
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
-- P is for the log. measure, when given, returns the table's width and
-- height in place of the table's own Size(), which is out of date while the
-- table's page is not the one in front, and for a moment after anything
-- above the table came or went; either of the two can be nil, for "ask the
-- table".
-- Returns { capture(), apply(startedShown, headings), resized(), saved(),
-- cleared(), lines(count) }.
local function reportLayout(tree, saved, P, measure)
    local hours = CONFIG.REPORT_COLUMN_WIDTHS
    local normal = {
        name = CONFIG.REPORT_COLUMN_MAX_WIDTH,  -- wider than any window: the names have all the room there is
        started = CONFIG.REPORT_STARTED_WIDTH,
        work = hours.work, active = hours.active, render = hours.render, idle = hours.idle, away = hours.away,
    }
    local widths = {}       -- the width each column has of its own, by what it shows
    for role, width in pairs(normal) do
        local kept = type(saved) == "table" and tonumber(saved[role]) or 0
        widths[role] = kept > 0 and kept or width
    end

    local layout = nil      -- what the columns show now, left to right: "name" first, "away" last
    local headings = nil    -- the headings over them
    local spare = false     -- the table ends in the empty column now
    local columnCount = nil -- how many columns the table was last given
    local keepsColumns = false
    local nameSet = nil     -- the width the name column was last given or found with
    local foundTotal = nil  -- the columns' widths together as they were last read, nil when one of them was not
    local tableWidth = nil  -- the table's size when the columns were last set
    local tableHeight = nil
    local unreadable = false

    local blanks = {}       -- the empty rows under the list, top to bottom: { item, hidden }
    local listLines = 0     -- the lines the list shows now
    local cannotHide = false

    -- The table's width and height now; the size it opens with while it
    -- is not laid out yet
    local function readTableSize()
        local width, height = nil, nil
        if measure then
            width, height = measure()
        end
        if not width or not height then
            local ok, size = pcall(function() return tree:Size() end)
            width = width or (ok and type(size) == "table" and tonumber(size[1]) or nil)
            height = height or (ok and type(size) == "table" and tonumber(size[2]) or nil)
        end
        if not width or width < 300 then
            width = CONFIG.DIALOG_WIDTH - 2 * PAD
        end
        if not height or height < CONFIG.REPORT_TREE_MIN_HEIGHT then
            height = CONFIG.REPORT_TREE_HEIGHT
        end
        return width, height
    end

    -- Make the empty rows fit: what the table has room for under the list,
    -- and never fewer than one
    local function fitBlanks()
        local room = math.floor((tableHeight - CONFIG.REPORT_FRAME_SIZE - CONFIG.REPORT_HEADER_HEIGHT)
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

    -- Take the widths as the table has them now: whatever was dragged since
    -- they were last set stays that way
    local function capture()
        if not layout then
            return
        end
        local away = #layout - 1                    -- the column Away is in
        local last = spare and away + 1 or away     -- the table's last column, which the table stretches
        local found, total = {}, 0
        for column = 0, last do
            found[column] = readWidth(column)
            total = total and found[column] and total + found[column] or nil
        end
        foundTotal = total
        for column = 1, last - 1 do
            if found[column] then
                widths[layout[column + 1]] = found[column]
            end
        end
        -- The names are given less than their own width while the table has
        -- no room for it, so only a drag changes that width
        if found[0] and found[0] ~= nameSet then
            widths.name, nameSet = found[0], found[0]
        end
    end

    -- The headings, followed by the empty column's or not. Header labels
    -- add the columns they need but never take one away.
    local function setHeadings()
        local labels = headings
        if spare then
            labels = {}
            for index, label in ipairs(headings) do
                labels[index] = label
            end
            labels[#labels + 1] = ""
        end
        if columnCount and #labels < columnCount then
            local ok, err = pcall(function() tree.ColumnCount = #labels end)
            if not ok and not keepsColumns then
                keepsColumns = true
                logFromWindow(P, "the table does not give up a column (" .. tostring(err)
                    .. "); one that is no longer used stays at its end")
            end
        end
        columnCount = #labels
        tree:SetHeaderLabels(labels)
    end

    -- Give the columns the widths the rule comes to for the table's width.
    -- all is for a table that is being filled: its headings and every
    -- column are set. Without it, only what has changed is.
    local function place(all)
        local others = 0    -- every column but the names, at its own width
        for index = 2, #layout do
            others = others + widths[layout[index]]
        end
        local room = math.floor(tableWidth - CONFIG.REPORT_EDGE_WIDTH - others)    -- what the names can have
        if room <= widths.name then
            -- The table's edge has reached the last column: the names are
            -- back to having all the room there is, whatever it comes to
            widths.name = normal.name
        end
        local name = math.max(CONFIG.REPORT_NAME_MIN_WIDTH, math.min(widths.name, room))
        local wantSpare = room - widths.name >= CONFIG.REPORT_SPARE_MIN_WIDTH
        local away = #layout - 1

        local ending = all or wantSpare ~= spare    -- the table's last column is not the one it was
        if ending then
            spare = wantSpare
            setHeadings()
        end
        if all then
            for column = 1, away - 1 do
                tree.ColumnWidth[column] = widths[layout[column + 1]]
            end
        end
        if all or name ~= nameSet then
            nameSet = name
            tree.ColumnWidth[0] = name
        end
        -- The last column is given its width again when it is a new one,
        -- and when the columns were found wider than the table: it was
        -- dragged out past the edge, or the window has just become narrower
        if ending or (foundTotal and foundTotal > tableWidth - CONFIG.REPORT_FRAME_SIZE) then
            tree.ColumnWidth[away] = widths.away
            if spare then
                -- as narrow as the table lets a column be: it is stretched from there
                tree.ColumnWidth[away + 1] = 1
            end
        end
        foundTotal = nil
    end

    -- Set the table up for a fill: headings are the texts over the columns,
    -- the names' first, then Started's when startedShown, then the five of
    -- the hours.
    local function apply(startedShown, labels)
        layout = startedShown and { "name", "started", "work", "active", "render", "idle", "away" }
            or { "name", "work", "active", "render", "idle", "away" }
        headings = labels
        tableWidth, tableHeight = readTableSize()
        foundTotal = nil
        place(true)
    end

    -- The window was resized: the columns follow the change in width by the
    -- rule above, and the empty rows the change in height
    local function resized()
        if not layout then
            return
        end
        capture()   -- a column dragged since the last time stays as it was dragged
        tableWidth, tableHeight = readTableSize()
        place(false)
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

-- How the table looks beyond its texts: the hours at the right of their
-- columns, the Work column standing out, idle and away held back, and a
-- line's whole name as its tip, for a name the column cuts short. P is for
-- the log.
-- A cell's alignment and the table's heading line are only touched with
-- CONFIG.ALIGN_HOURS on. They are then tried once and left alone when the
-- table does not take them: the hours stay at the left of their columns. A
-- line is written to the log before the first try of each, so that a
-- failure there names itself.
-- Returns { line(item, firstHours, isUnder, name), heading(firstHours) }.
local function tableLook(tree, P)
    local strong, plain, quiet = treeColor(STRONG_COLOR), treeColor(COLORS.textPrimary), treeColor(QUIET_COLOR)
    local headingColor = treeColor(COLORS.textBody)
    -- Right and centered in its height: Qt's flags by name, then as their number
    local RIGHT = { { AlignRight = true, AlignVCenter = true }, 130 }
    local alignWith, cannotAlign = nil, not CONFIG.ALIGN_HOURS
    local cannotTip, headingTried, cannotHead = false, false, not CONFIG.ALIGN_HOURS

    local function alignCell(item, column)
        if cannotAlign then
            return
        end
        if alignWith then
            pcall(function() item.TextAlignment[column] = alignWith end)
            return
        end
        logFromWindow(P, "[TRY] item.TextAlignment[column], to put the hours at the right of their columns")
        for _, value in ipairs(RIGHT) do
            if pcall(function() item.TextAlignment[column] = value end) then
                alignWith = value
                logFromWindow(P, "the table took a cell's alignment as "
                    .. (type(value) == "table" and "a table of flags" or ("the number " .. value)))
                return
            end
        end
        cannotAlign = true
        logFromWindow(P, "the table does not align a cell; the hours stay at the left of their columns")
    end

    -- firstHours is the column Work is in; isUnder says the line sits under
    -- a row. Call once the line has joined the table.
    local function line(item, firstHours, isUnder, name)
        local work = isUnder and plain or strong
        if work then
            item.TextColor[firstHours] = work
        end
        if quiet then
            -- Idle and away are not working time
            item.TextColor[firstHours + 3] = quiet
            item.TextColor[firstHours + 4] = quiet
        end
        for column = firstHours, firstHours + 4 do
            alignCell(item, column)
        end
        if name and not cannotTip and not pcall(function() item.ToolTip[0] = name end) then
            cannotTip = true
            logFromWindow(P, "the table does not take a tip for a line; a name cut short stays cut short")
        end
    end

    -- The headings over the hours, once a fill has set them: at the right
    -- like their cells, and Work a little brighter than the others
    local function heading(firstHours)
        if cannotHead then
            return
        end
        if not headingTried then
            headingTried = true
            logFromWindow(P, "[TRY] tree:HeaderItem(), to align the headings over the hours")
        end
        local ok, err = pcall(function()
            local item = tree:HeaderItem()
            if alignWith then
                for column = firstHours, firstHours + 4 do
                    item.TextAlignment[column] = alignWith
                end
            end
            if headingColor then
                item.TextColor[firstHours] = headingColor
            end
        end)
        if not ok then
            cannotHead = true
            logFromWindow(P, "the table does not give its heading line (" .. tostring(err)
                .. "); the headings stay as they are")
        end
    end

    return { line = line, heading = heading }
end

-- The Dashboard above its table: the days of the period between the two
-- arrows, the total, the bar and the line under the bar.
-- barWidth() gives the width the bar has, in px.
-- Returns { show(state), resized() }. state is what to draw: { report,
-- hidden, hideMinutes, unit, fromDay, toDay }, the report being that of the
-- whole period (hidden is what the table leaves out of it). resized() is
-- for a window that changed its width: the bar's gaps are a set number of
-- pixels, and the line under it may now have room for one entry more or
-- less.
local function summaryView(dialog, barWidth)
    local items = dialog:GetItems()
    local bar = items.BreakdownBar
    local state = nil       -- what was last shown
    local drawnWidth = nil  -- the bar's width when it was last drawn
    local entryHidden = {}  -- for each entry of the line under the bar: whether it is hidden

    local function draw()
        local width = barWidth()
        drawnWidth = width
        -- One page fewer by name when the entries would not fit side by side
        local parts = Report.pageBreakdown(state.report, CONFIG.BREAKDOWN_PAGES)
        if not legendFits(parts, width) then
            parts = Report.pageBreakdown(state.report, CONFIG.BREAKDOWN_PAGES - 1)
        end
        bar.StyleSheet = barStyle(parts, width, COLORS.windowBg, COLORS.btn3Border)
        for index = 1, #BAR_COLORS do
            local part = parts[index]
            if part then
                items["LegendText" .. index].Text = legendHtml(part)
            end
            local hide = part == nil
            if hide ~= entryHidden[index] then
                entryHidden[index] = hide
                items["LegendEntry" .. index].Hidden = hide
            end
        end
        -- A label keeps the width of the text it had until the window is
        -- laid out again: without this the entries stand where the last
        -- period's left them, and a longer text is cut off
        dialog:RecalcLayout()
    end

    local function show(newState)
        state = newState
        local unit, report = state.unit, state.report
        local today = Core.dayOf(os.time())
        -- All time has no days of its own: it shows the first and the last
        -- one with logged time
        items.RangeLabel.Text = Report.rangeLabel(unit, state.fromDay or report.firstDay, state.toDay or report.lastDay)
        -- No way on from the period today lies in, and none either way for all time
        items.PrevButton.Enabled = unit ~= "all"
        items.NextButton.Enabled = unit ~= "all" and state.toDay ~= nil and state.toDay < today
        items.SummaryLine.Text = summaryHtml(report.total,
            Report.periodPhrase(unit, state.fromDay, state.toDay, today), state.hidden, state.hideMinutes)
        draw()
    end

    local function resized()
        if state and barWidth() ~= drawnWidth then
            draw()
        end
    end

    return { show = show, resized = resized }
end

-- The box of the Export dialog: what the period holds (from exportPreview),
-- or why there is nothing to export
local function exportCardHtml(unit, preview, reason)
    if not preview then
        return boxHtml("Nothing to export", COLORS.textPrimary, {
            { reason or "No time was logged in that period.", QUIET_COLOR },
        })
    end
    return boxHtml(Report.rangeLabel(unit, preview.from, preview.to), COLORS.textPrimary, {
        { string.format("%d day%s with logged time, %d project%s", preview.days, preview.days == 1 and "" or "s",
            preview.projects, preview.projects == 1 and "" or "s"), QUIET_COLOR },
        { workLine(preview.total), QUIET_COLOR },
    })
end

-- The Export dialog: a window of its own, opened by Export CSV on the
-- Dashboard. It says what the period on screen holds, lets the files be
-- chosen, and writes them into a folder that is asked for. It stays open
-- after an export and says what was written, in the line under its box,
-- since the folder that opens can come up behind it.
-- d holds: ui, dispatcher, fusion, prefs, and the period: unit (a
-- PERIOD_UNITS ID), unitLabel, fromDay, toDay (nil, nil: all time).
local function showExportDialog(d)
    local ui, dispatcher, prefs = d.ui, d.dispatcher, d.prefs
    local logFolder = Core.logDir(prefs)
    local preview, reason = Report.exportPreview(logFolder, d.fromDay, d.toDay)
    local hasRenders = preview ~= nil and preview.renders > 0
    local CHECK_INDENT = 22     -- from a check box's left edge to its text

    -- A file to tick, and under it a line that says what the file holds
    local function fileChoice(id, name, description, enabled)
        return ui:VGroup{
            Weight = 0,
            Spacing = 2,
            ui:CheckBox{
                ID = id,
                Text = name,
                Checked = enabled,
                Enabled = enabled,
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = "QCheckBox { color: " .. COLORS.textPrimary .. "; }"
                    .. " QCheckBox:disabled { color: " .. COLORS.textDisabled .. "; }",
            },
            ui:HGroup{
                Weight = 0,
                Spacing = 0,
                ui:HGap(CHECK_INDENT),
                -- One line, cut off at the right when too long (see
                -- lineLabel); the weight gives it the rest of the row,
                -- where without one it would get its least width only
                ui:Label{
                    ID = id .. "Text",
                    Text = description,
                    Font = ui:Font{ PixelSize = FONT.BODY },
                    MinimumSize = {100, 20},
                    MaximumSize = {UNBOUNDED, 20},
                    StyleSheet = SUBTLE_STYLE,
                    Weight = 1,
                },
            },
        }
    end

    local win = dispatcher:AddWindow({
        ID = 'TimeTrackerExport',
        WindowTitle = Core.SCRIPT_INFO.NAME,
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
        Events = { Close = true },
    }, ui:VGroup{
        ID = 'DialogContent',
        -- One size, so the root is given it outright
        MinimumSize = {CONFIG.EXPORT_DIALOG_WIDTH, CONFIG.EXPORT_DIALOG_HEIGHT},
        MaximumSize = {CONFIG.EXPORT_DIALOG_WIDTH, CONFIG.EXPORT_DIALOG_HEIGHT},
        Spacing = 0,

        ui:HGroup{
            ID = 'MainContent',
            Weight = 1,
            Spacing = 0,
            ui:HGap(PAD),
            ui:VGroup{
                Weight = 1,
                Spacing = 0,

                ui:VGap(PAD),

                sectionLabel(ui, "Period"),
                ui:VGap(8),
                ui:Label{
                    ID = "ExportCard",
                    Text = exportCardHtml(d.unit, preview, reason),
                    MinimumSize = {330, 80},
                    StyleSheet = CARD_STYLE,
                    Weight = 0,
                },
                ui:VGap(8),
                -- Two lines high: what an export says of itself can be long
                ui:Label{
                    ID = "ExportNote",
                    Text = "The period shown on the Dashboard."
                        .. (prefs.hideUnderMinutes > 0 and " Hidden projects are exported too." or ""),
                    Font = ui:Font{ PixelSize = FONT.BODY },
                    WordWrap = true,
                    Alignment = { AlignLeft = true, AlignTop = true },
                    MinimumSize = {100, 36},
                    MaximumSize = {UNBOUNDED, 36},
                    StyleSheet = SUBTLE_STYLE,
                    Weight = 0,
                },

                ui:VGap(PAD - 8),

                sectionLabel(ui, "Files"),
                ui:VGap(10),
                fileChoice("SummaryCheck", "time_summary",
                    "Hours per day, project, timeline and page, for a spreadsheet.", preview ~= nil),
                ui:VGap(12),
                fileChoice("RowsCheck", "time_rows",
                    "Every logged stretch of time, as in the daily files.", preview ~= nil),
                ui:VGap(12),
                fileChoice("RendersCheck", "render_rows",
                    (preview and not hasRenders) and "Not written: no renders in this period."
                        or "Every render job in the period.", hasRenders),

                ui:VGap(0, 1),

                ui:HGroup{
                    Weight = 0,
                    Spacing = 12,
                    ui:Button{
                        ID = "ExportCancel",
                        Text = "Cancel",
                        MinimumSize = {150, 40},
                        MaximumSize = {UNBOUNDED, 40},
                        Font = ui:Font{ PixelSize = FONT.BODY },
                        StyleSheet = STYLES.BUTTON_TERTIARY,
                        Weight = 1,
                    },
                    ui:Button{
                        ID = "ExportConfirm",
                        Text = "Export CSV",
                        MinimumSize = {150, 40},
                        MaximumSize = {UNBOUNDED, 40},
                        Font = ui:Font{ PixelSize = FONT.BODY },
                        StyleSheet = STYLES.BUTTON_PRIMARY,
                        Weight = 1,
                    },
                },

                ui:VGap(PAD),
            },
            ui:HGap(PAD),
        },
        -- No footer: the window it was opened from shows one
    })

    utils.applyDialogPlatformAttributes(win)

    local items = win:GetItems()

    -- The files that are ticked, as runExport takes them
    local function ticked()
        return {
            summary = items.SummaryCheck.Checked and true or false,
            timeRows = items.RowsCheck.Checked and true or false,
            renderRows = hasRenders and items.RendersCheck.Checked and true or false,
        }
    end

    -- Nothing ticked, nothing to export
    local function updateConfirm()
        local files = ticked()
        local can = preview ~= nil and (files.summary or files.timeRows or files.renderRows)
        items.ExportConfirm.Enabled = can
        items.ExportConfirm.StyleSheet = can and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
    end

    local function say(text, color)
        items.ExportNote.StyleSheet = "color: " .. color .. ";"
        items.ExportNote.Text = text
    end

    local function export()
        local folder = utils.promptForOutputDirectory(d.fusion,
            prefs.exportDir ~= "" and utils.directoryExists(prefs.exportDir) and prefs.exportDir or nil)
        if not folder then
            print("Export cancelled: no folder chosen")
            return
        end
        prefs.exportDir = folder
        Core.savePrefs(prefs)

        local result, exportErr = Report.runExport(logFolder, folder, d.fromDay, d.toDay, ticked())
        if not result then
            utils.printWarning(exportErr)
            say(tostring(exportErr), WARNING_COLOR)
            return
        end
        Report.printExportResult(d.unitLabel, result)
        utils.openFolder(result.dir)
        say(string.format("Exported %d file%s to %s", #result.files, #result.files == 1 and "" or "s",
            Core.shortenMiddle(result.dir, 56)), COLORS.accentSuccess)
        items.ExportCancel.Text = "Close"
    end

    function win.On.SummaryCheck.Clicked(ev) updateConfirm() end
    function win.On.RowsCheck.Clicked(ev) updateConfirm() end
    function win.On.RendersCheck.Clicked(ev) updateConfirm() end

    function win.On.ExportConfirm.Clicked(ev)
        utils.runWithDialogBusy(win, export)
    end

    function win.On.ExportCancel.Clicked(ev)
        dispatcher:ExitLoop()
    end

    function win.On.TimeTrackerExport.Close(ev)
        dispatcher:ExitLoop()
    end

    updateConfirm()
    win:RecalcLayout()
    utils.centerDialogOnScreen(win, ui, dispatcher)
    win:Show()
    dispatcher:RunLoop()
    win:Hide()
end

-- Deleting and merging on the Dashboard: everything that acts on the rows
-- selected in the table, and the bar over the table that shows while there
-- are any. d holds the window's pieces:
--   dialog, ui, dispatcher, P, hookPath
--   tree            the table
--   controls        the row of menus over it
--   bar             the bar that takes that row's place (SelectionLabel,
--                   ClearButton, DeleteButton, MergeButton)
--   shown           what the table shows now (group, detail, fromDay, toDay)
--   rows()          the rows the table was filled with, then its lines
--                   (see shownRows and shownLines in runDialog)
--   logFolder(), periodLabel()
--   onDashboard()   whether the Dashboard is the page in front
--   reload()        read the logs again after they changed
-- Returns { listChanged = call it once the table was filled again }.
local function wireRowActions(d)
    local dialog, tree = d.dialog, d.tree
    local selectionLabel = dialog:Find("SelectionLabel")
    local deleteButton = dialog:Find("DeleteButton")
    local mergeButton = dialog:Find("MergeButton")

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

    -- What is selected, for the bar over the table: how many projects, how
    -- many lines under a project (timelines, or pages when the Show menu has
    -- put those there), and how many rows that stand for several projects.
    -- An empty row that a range swept up is let go of again.
    local function countSelected()
        local rows = d.rows()
        local counts = { projects = 0, timelines = 0, pages = 0, other = 0, lines = 0 }
        for _, item in ipairs(selectedItems() or {}) do
            local ok, index = pcall(function() return tonumber(tree:IndexOfTopLevelItem(item)) end)
            if ok and index and index >= 0 then
                local row = rows[index + 1]
                if not row then
                    pcall(function() item.Selected = false end)
                elseif row.key ~= nil then
                    counts.projects = counts.projects + 1
                else
                    counts.other = counts.other + 1
                end
            elseif ok and index then
                -- a line underneath a row
                if d.shown.detail == "page" then
                    counts.pages = counts.pages + 1
                else
                    counts.timelines = counts.timelines + 1
                end
            end
        end
        counts.lines = counts.projects + counts.timelines + counts.pages + counts.other
        return counts
    end

    -- The bar takes the place of the table's menus while lines are
    -- selected, and gives it back when none are. Both are of one height, so
    -- the table stays where it is. Only the Project grouping has it: time is
    -- deleted and merged by project.
    local barShown = false
    local function showBar(wanted)
        if wanted ~= barShown then
            barShown = wanted
            if wanted then
                d.controls.Hidden = true
                d.bar.Hidden = false
            else
                d.bar.Hidden = true
                d.controls.Hidden = false
            end
            dialog:RecalcLayout()
        end
    end

    local function updateBar()
        local counts = countSelected()
        if d.shown.group ~= "project" or counts.lines == 0 then
            showBar(false)
            return
        end
        local summary = selectionSummary(counts)
        selectionLabel.Text = summary.text
        deleteButton.Enabled = summary.delete
        mergeButton.Text = summary.mergeText
        mergeButton.Enabled = summary.merge
        mergeButton.StyleSheet = summary.merge and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
        showBar(true)
    end

    -- The key that does what the Delete button does. Command-Delete,
    -- because Resolve has a command of its own on the plain Delete key:
    -- once the user has clicked in the timeline, Resolve keeps that key and
    -- acts on it there, whichever window is in front, and only the Command
    -- combination still arrives here. On Windows the combination is
    -- Ctrl-Delete.
    pcall(function()
        deleteButton.ToolTip = (utils.IS_MACOS and "Command" or "Ctrl") .. "-Delete does the same."
    end)

    -- What the window does with the outcome of deletePlaced or mergePlaced.
    -- Time that was deleted or merged shows in the table, which is read
    -- again; what was not done, and what the user has to know, is said in a
    -- dialog.
    local function apply(outcome)
        if outcome.changed then
            local started = Core.clockNow()
            d.reload()
            logFromWindow(d.P, string.format("table read and filled again in %.2f s", Core.clockNow() - started))
        end
        local toSay = outcome.caution or (not outcome.quiet and outcome.note) or nil
        if toSay then
            utils.showWarningDialog(d.ui, d.dispatcher, toSay, Core.SCRIPT_INFO.NAME)
        end
        if outcome.refused then
            utils.showWarningDialog(d.ui, d.dispatcher, outcome.refused, Core.SCRIPT_INFO.NAME)
        end
        for _, problem in ipairs(outcome.problems or {}) do
            utils.showErrorDialog(d.ui, d.dispatcher, problem, Core.SCRIPT_INFO.NAME)
        end
    end

    -- The places of the selected lines for an action, or nil after saying
    -- in the log, and on screen where it is news, why there are none
    local function placesFor(action, route)
        local items = selectedItems()
        logFromWindow(d.P, string.format("%s asked by the %s: %s line(s) selected, grouped by %s", action, route,
            items and #items or "unreadable", tostring(d.shown.group)))
        if d.shown.group ~= "project" then
            return nil  -- the key, in a grouping that has no bar: nothing to delete here
        end
        local placed, reason = placeSelected(items)
        if not placed then
            utils.printWarning(action .. ": " .. reason .. ". Nothing was changed.")
            logFromWindow(d.P, action .. " refused, a line could not be placed: " .. reason)
            utils.showWarningDialog(d.ui, d.dispatcher, "Could not tell which rows are selected. Nothing was changed.",
                Core.SCRIPT_INFO.NAME)
            return nil
        end
        return placed
    end

    -- The Delete button and its key: warn, then take the time of the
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

    -- One way in for the key and the buttons. A key held down repeats: only
    -- the first press counts.
    local function run(action, route)
        if busy or (endedAt and Core.clockNow() - endedAt < 0.5) or not d.onDashboard() then
            return
        end
        busy = true
        utils.runWithDialogBusy(dialog, action, route)
        busy = false
        endedAt = Core.clockNow()
        updateBar()     -- an action that was cancelled leaves its lines selected
    end

    -- Delete, with or without Command: both arrive here as the same key
    function dialog.On.TimeTrackerDialog.KeyPress(ev)
        local key = ev and tonumber(ev.Key)
        if key and (key == utils.KEY_CODES.BACKSPACE or key == utils.KEY_CODES.DELETE) then
            run(deleteSelected, "key")
        end
    end

    function dialog.On.DeleteButton.Clicked(ev)
        run(deleteSelected, "button")
    end

    function dialog.On.MergeButton.Clicked(ev)
        run(mergeSelected, "button")
    end

    -- Clear lets go of the selected rows, which brings the menus back. The
    -- bar is set right from here as well: a row let go of by the script may
    -- not be reported as a change of selection.
    function dialog.On.ClearButton.Clicked(ev)
        clearSelection()
        updateBar()
    end

    -- A click on the window itself (its background or its plain text) lets
    -- go of the selected rows. Clicks on rows, buttons and menus are taken
    -- by those and never get here, and neither is a click on the table's
    -- own blank space, which is why the list ends in empty rows.
    function dialog.On.TimeTrackerDialog.MousePress(ev)
        clearSelection()
        updateBar()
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
            updateBar()
        end
    end

    function dialog.On.ReportTree.ItemSelectionChanged(ev)
        updateBar()
    end

    -- For when a click on blank space does not do what is expected of it
    local read, mode = pcall(function() return tree.SelectionMode end)
    logFromWindow(d.P, "window opened, table selection mode: " .. tostring(read and mode or "unreadable"))

    return {
        -- A freshly filled table has nothing selected
        listChanged = function()
            showBar(false)
        end,
    }
end

-- LuaJIT gives one function at most 60 upvalues, and every function or
-- constant of this file that runDialog names is one (the other files cost
-- one each, however much of them is used). Logic that needs many of them
-- goes into a function out here (as mainContent, summaryView and
-- wireRowActions do), or the script stops loading with "has more than 60
-- upvalues".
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

    local pages = dialogPages()

    local dialog = dispatcher:AddWindow({
        ID = 'TimeTrackerDialog',
        WindowTitle = Core.SCRIPT_INFO.NAME,
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
        Events = {
            Close = true,
            Resize = true,      -- the table's name column and the bar follow the window's width
            MousePress = true,  -- a click on the window itself lets go of the selected rows
            KeyPress = true,    -- Command-Delete removes the time of the selected rows
        },
    }, ui:VGroup{
        ID = 'DialogContent',
        MinimumSize = {CONFIG.DIALOG_WIDTH, 0},
        MaximumSize = {CONFIG.DIALOG_WIDTH, UNBOUNDED},  -- sized and locked by wireSidebarPages
        Spacing = 0,

        -- One window size for every page, so MainContent takes all the
        -- height above the footer and no stretch gap follows
        mainContent(ui, prefs),

        utils.createFooter(ui, {
            scriptName = Core.SCRIPT_INFO.NAME,
            version = Core.SCRIPT_INFO.VERSION,
        }),
    })  -- closes DialogContent VGroup

    utils.applyDialogPlatformAttributes(dialog)

    local navDashboard = dialog:Find("NavDashboard")
    local navSettings = dialog:Find("NavSettings")
    local statusDot = dialog:Find("StatusDot")
    local statusText = dialog:Find("StatusText")
    local unitCombo = dialog:Find("UnitCombo")
    local groupCombo = dialog:Find("GroupCombo")
    local sortCombo = dialog:Find("SortCombo")
    local detailCombo = dialog:Find("DetailCombo")
    local detailGroup = dialog:Find("DetailGroup")
    local reportTree = dialog:Find("ReportTree")
    local selectionBar = dialog:Find("SelectionBar")
    local statusCard = dialog:Find("StatusCard")
    local installButton = dialog:Find("InstallButton")
    local installHint = dialog:Find("InstallHint")
    local banner = dialog:Find("LoggingBanner")
    local idleEdit = dialog:Find("IdleEdit")
    local focusCheck = dialog:Find("FocusCheck")
    local hideEdit = dialog:Find("HideEdit")
    local folderCard = dialog:Find("FolderCard")

    for _, unit in ipairs(Report.PERIOD_UNITS) do
        unitCombo:AddItem(unit.label)
    end
    unitCombo.CurrentIndex = (Report.indexOfId(Report.PERIOD_UNITS, prefs.reportUnit)
        or Report.indexOfId(Report.PERIOD_UNITS, Report.DEFAULT_UNIT)) - 1  -- CurrentIndex is 0-based
    for _, group in ipairs(Report.REPORT_GROUPS) do
        groupCombo:AddItem(group.label)
    end
    groupCombo.CurrentIndex = (Report.indexOfId(Report.REPORT_GROUPS, prefs.reportGroup)
        or Report.indexOfId(Report.REPORT_GROUPS, Report.DEFAULT_GROUP)) - 1

    -- The period on screen is one unit long and holds this day. The window
    -- always opens on the period today lies in; the arrows move the day.
    local anchor = Core.dayOf(os.time())

    local function selectedUnit()
        return Report.PERIOD_UNITS[(tonumber(unitCombo.CurrentIndex) or 0) + 1] or Report.PERIOD_UNITS[1]
    end

    local function selectedGroup()
        return Report.REPORT_GROUPS[(tonumber(groupCombo.CurrentIndex) or 0) + 1] or Report.REPORT_GROUPS[1]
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
        prefs.reportUnit = selectedUnit().id
        prefs.reportGroup = selectedGroup().id
        prefs.reportSort[prefs.reportGroup] = selectedSort().id
        local detail = selectedDetail()
        if detail then
            prefs.reportDetail = detail.id
        end
        Core.savePrefs(prefs)
    end

    -- ------------------------------------------------------------------
    -- Dashboard
    -- ------------------------------------------------------------------

    local startedShown = false  -- the table has its Started column now

    -- The column widths: the ones the table was left with last time, and
    -- from here on whatever the user drags them to. The name column takes
    -- what the others leave of the table's width, which follows the window.
    -- And the empty rows under the list, which fill what room the list
    -- leaves in the table.
    --
    -- Sizes are worked out from the window's content, the one element whose
    -- size is right at all times. The table's own is not: it is out of date
    -- while another page is in front, and for a moment after the banner
    -- above it came or went. aroundTable is what the window has above and
    -- below the table while the banner is hidden, measured once the pages
    -- are sized (see below); bannerKind says whether the banner shows.
    local content = dialog:Find("DialogContent")
    local aroundTable = nil
    local bannerKind = nil      -- the alert the banner shows now, nil while it is hidden
    local function contentSize()
        local ok, size = pcall(function() return content:Size() end)
        local width = ok and type(size) == "table" and tonumber(size[1]) or nil
        local height = ok and type(size) == "table" and tonumber(size[2]) or nil
        if not width or width < CONFIG.DIALOG_WIDTH then
            width = CONFIG.DIALOG_WIDTH     -- not sized yet: the width it opens with
        end
        return width, height
    end
    local function pageWidth()
        return (contentSize()) - 2 * PAD
    end
    local function tableSize()
        local width, height = contentSize()
        if not aroundTable or not height then
            return width - 2 * PAD, nil
        end
        return width - 2 * PAD, height - aroundTable - (bannerKind and (BANNER_HEIGHT + PAD) or 0)
    end
    local layout = reportLayout(reportTree, prefs.columnWidths, P, tableSize)
    local look = tableLook(reportTree, P)
    local summary = summaryView(dialog, pageWidth)
    reportTree.AlternatingRowColors = true
    -- In this mode a click on the table's empty area clears the selection,
    -- as in a Finder list
    reportTree.SelectionMode = "ExtendedSelection"

    -- What the table shows now. A combo box echoes a change made from code
    -- as an event, so the handlers compare against this before working.
    -- unit and anchor say which period (see anchor above); fromDay and
    -- toDay are the days the report was read for (nil, nil: all). detail is
    -- what the lines under a row show, nil for a grouping without the
    -- choice.
    local shown = { unit = nil, anchor = nil, group = nil, sort = nil, detail = nil, report = nil, startDays = nil,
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

    -- Text goes on before the line joins the tree, its look after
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
        look.line(item, column, parent ~= nil, row.label)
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
        layout.apply(startedShown, labels)

        unopened = {}
        open = { children = {}, rows = {}, lines = 0 }
        shownRows, shownLines = Report.foldRows(view.rows, CONFIG.REPORT_MAX_ROWS, group.rest), {}
        local lines = 0
        for rowIndex, row in ipairs(shownRows) do
            local item = addReportLine(row, nil)
            local held = { item = item, children = {} }
            shownLines[rowIndex] = held
            lines = lines + 1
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
        -- After the rows: how a cell is aligned is found out on the first of them
        look.heading(startedShown and 2 or 1)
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

    -- The window was resized: the table's columns and the bar follow its
    -- width, and extra height goes to empty rows
    function dialog.On.TimeTrackerDialog.Resize(ev)
        layout.resized()
        summary.resized()
    end

    -- Fill the Dashboard for the period, grouping and sort chosen. reload
    -- reads the daily files again; without it the report in memory is
    -- regrouped.
    local function showReport(reload)
        local unit, group = selectedUnit(), selectedGroup()
        local started = Core.clockNow()
        local wasRead = false
        if reload or not shown.report or shown.unit ~= unit.id or shown.anchor ~= anchor then
            local fromDay, toDay = Report.unitRange(unit.id, anchor)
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

        -- Small projects leave the table; the total stays the whole period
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
        shown.unit, shown.anchor = unit.id, anchor
        shown.group, shown.sort, shown.detail = group.id, sort.id, detail and detail.id
        if rowActions then
            rowActions.listChanged()
        end
        summary.show({ report = report, hidden = hidden, hideMinutes = prefs.hideUnderMinutes,
            unit = unit.id, fromDay = shown.fromDay, toDay = shown.toDay })

        print(string.format("Dashboard: %s (%s) by %s%s, %s. %d day(s), %d row(s)%s; %d line(s) shown in %.0f ms%s",
            unit.label, shown.fromDay and (shown.fromDay .. " to " .. shown.toDay) or "every day",
            group.label:lower(), detail and (" with " .. detail.label:lower()) or "",
            sort.label:lower(), report.days, report.rows,
            wasRead and string.format(" read in %.0f ms", (readDone - started) * 1000) or "",
            lines, (Core.clockNow() - readDone) * 1000,
            hidden.projects > 0 and string.format("; %d project(s) hidden", hidden.projects) or ""))
    end

    -- An arrow: the period before, or the one after. There is none after
    -- the period today lies in, and none either way for all time.
    local function stepPeriod(delta)
        local unit = selectedUnit().id
        if unit == "all" or (delta > 0 and shown.toDay and shown.toDay >= Core.dayOf(os.time())) then
            return
        end
        anchor = Report.stepAnchor(unit, anchor, delta)
        showReport(true)
    end

    function dialog.On.PrevButton.Clicked(ev)
        stepPeriod(-1)
    end

    function dialog.On.NextButton.Clicked(ev)
        stepPeriod(1)
    end

    -- Another unit starts at the period today lies in
    function dialog.On.UnitCombo.CurrentIndexChanged(ev)
        if selectedUnit().id ~= shown.unit then
            anchor = Core.dayOf(os.time())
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

    -- Export CSV exports the period on screen
    function dialog.On.ExportButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, showExportDialog, {
            ui = ui, dispatcher = dispatcher, fusion = fusion, prefs = prefs,
            unit = shown.unit, unitLabel = selectedUnit().label, fromDay = shown.fromDay, toDay = shown.toDay,
        })
    end

    -- ------------------------------------------------------------------
    -- The state of the logging: top right, the banner, the Settings box
    -- ------------------------------------------------------------------

    local pageSwitch = nil      -- the page switcher, set once the pages are wired
    local alert = nil           -- as of the last status read: "off", "stuck" or nil, see statusAlert
    local cardIsTall = false    -- the Settings box has its third line now
    local statusShown = nil     -- the text at the top right now

    -- The banner at the top of the Dashboard: it asks for logging to be
    -- enabled, or points to Settings for a logger that is not responding.
    -- It takes its height from the table; the window keeps its size.
    local function updateBanner()
        local wanted = pageSwitch ~= nil and alert or nil   -- not before the pages are sized
        if wanted ~= bannerKind then
            bannerKind = wanted
            if wanted then
                local stuck = wanted == "stuck"
                dialog:Find("BannerText").Text = stuck and "The logger is not responding. Nothing is being recorded."
                    or "Logging is off. Nothing is being recorded."
                dialog:Find("BannerButton").Text = stuck and "Show Settings" or "Enable Logging"
            end
            banner.Hidden = not wanted
            dialog:RecalcLayout()
            layout.resized()    -- the table is lower or higher now: the empty rows under its list follow
        end
    end

    local function refreshStatus()
        local status = Logger.getStatus(P, hookPath, prefs)
        alert = statusAlert(status)

        local dotColor, dotFilled, line = statusLine(status)
        statusDot.StyleSheet = dotStyle(dotColor, dotFilled)
        if line ~= statusShown then
            -- A label keeps the width of the text it had until the window
            -- is laid out again
            statusShown = line
            statusText.Text = line
            dialog:RecalcLayout()
        end

        local card, tall = statusCardHtml(status)
        statusCard.Text = card
        statusCard.StyleSheet = alert and ALERT_CARD_STYLE or CARD_STYLE
        if tall ~= cardIsTall then
            -- A third line, which may take two: a label does not ask for
            -- the height of text that wraps
            cardIsTall = tall
            statusCard.MinimumSize = {200, tall and 96 or 58}
            dialog:RecalcLayout()
        end
        if status.installed then
            installButton.Text = "Disable Logging"
            installButton.Enabled = true
            installButton.StyleSheet = STYLES.BUTTON_TERTIARY
            installHint.Text = "Starts with Resolve every time. Disabling it keeps your logs."
        else
            local canEnable = not status.otherCopy
            installButton.Text = "Enable Logging"
            installButton.Enabled = canEnable
            installButton.StyleSheet = canEnable and STYLES.BUTTON_PRIMARY or STYLES.BUTTON_DISABLED
            installHint.Text = canEnable and "Enable it once and it starts with Resolve every time." or ""
        end
        updateBanner()
        return status
    end

    -- enableOnly: from the Dashboard, which never turns logging off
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

    -- ------------------------------------------------------------------
    -- The two page buttons
    -- ------------------------------------------------------------------

    -- A page that comes to the front shows current numbers
    local function refreshPage(index)
        if index == PAGE_DASHBOARD then
            showReport(true)
        elseif index == PAGE_FIRST_RUN then
            dialog:Find("LoggedCard").Text = loggedCardHtml(prefs)  -- it names the idle minutes of the Settings page
        end
    end

    -- Go to Settings, or to what the Dashboard button stands for: the
    -- first-run page while logging is off and nothing was ever logged, the
    -- Dashboard from then on. A click on the button of the page in front
    -- reads everything again.
    local function goTo(settings)
        refreshStatus()
        local target = PAGE_SETTINGS
        if not settings then
            target = (alert == "off" and not Report.hasLoggedTime(Core.logDir(prefs))) and PAGE_FIRST_RUN
                or PAGE_DASHBOARD
        end
        navDashboard.StyleSheet = settings and NAV_OFF or NAV_ON
        navSettings.StyleSheet = settings and NAV_ON or NAV_OFF
        if pageSwitch.current() == target then
            refreshPage(target)
        else
            pageSwitch.show(target)     -- and through its onShow, refreshPage
        end
    end

    function dialog.On.NavDashboard.Clicked(ev)
        goTo(false)
    end

    function dialog.On.NavSettings.Clicked(ev)
        goTo(true)
    end

    function dialog.On.InstallButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, toggleInstall)
    end

    function dialog.On.BannerButton.Clicked(ev)
        if bannerKind == "stuck" then
            goTo(true)  -- the box there says what to do about it
            return
        end
        utils.runWithDialogBusy(dialog, function()
            toggleInstall(true)
            showReport(true)  -- the logger's first minutes show from here on
        end)
    end

    -- Enabled from the first-run page: on to the Dashboard, which is where
    -- the hours will show
    function dialog.On.FirstRunButton.Clicked(ev)
        utils.runWithDialogBusy(dialog, function()
            toggleInstall(true)
            goTo(false)
        end)
    end

    -- ------------------------------------------------------------------
    -- Deleting and merging (Dashboard)
    -- ------------------------------------------------------------------

    rowActions = wireRowActions({
        dialog = dialog, ui = ui, dispatcher = dispatcher, P = P, hookPath = hookPath,
        tree = reportTree, shown = shown,
        controls = dialog:Find("TableControls"), bar = selectionBar,
        rows = function() return shownRows, shownLines end,
        logFolder = function() return Core.logDir(prefs) end,
        periodLabel = function()
            return Report.rangeLabel(shown.unit, shown.fromDay, shown.toDay)
        end,
        onDashboard = function() return pageSwitch ~= nil and pageSwitch.current() == PAGE_DASHBOARD end,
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
        shown.report, shown.startDays = nil, nil  -- the Dashboard reads the new folder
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
    function dialog.On.HideEdit.TextChanged(ev) collectAndSave() end  -- the Dashboard applies it on its next visit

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
        local width, height = pageSwitch.size()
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

    -- The window gets one size for every page: its smallest, or the size it
    -- was left at last time. The pages are wired with the Dashboard in
    -- front, so that the parts of it that start hidden can be laid out.
    local leftAt = nil
    if prefs.windowWidth > 0 and prefs.windowHeight > 0 then
        leftAt = { prefs.windowWidth, prefs.windowHeight }
    end
    pageSwitch = utils.wireSidebarPages(dialog, CONFIG.DIALOG_WIDTH, pages, {
        fixedSize = true,
        fallbackHeight = CONFIG.DIALOG_MIN_HEIGHT,
        minHeight = CONFIG.DIALOG_MIN_HEIGHT,
        maxExtraWidth = CONFIG.DIALOG_MAX_EXTRA_WIDTH,
        maxExtraHeight = CONFIG.DIALOG_MAX_EXTRA_HEIGHT,
        openSize = leftAt,
        initial = PAGE_DASHBOARD,
        onShow = refreshPage,
    })
    utils.prewarmDialogSections(dialog, { banner, selectionBar })  -- hidden until now: laid out once before they can show
    -- What the window has around the table: the Dashboard is in front, laid
    -- out and without its banner, so the table's own size is right just now
    do
        local _, height = contentSize()
        local ok, size = pcall(function() return reportTree:Size() end)
        local tableHeight = ok and type(size) == "table" and tonumber(size[2]) or nil
        if height and tableHeight and tableHeight >= CONFIG.REPORT_TREE_MIN_HEIGHT and height > tableHeight then
            aroundTable = height - tableHeight
        end
    end
    -- Marks the Dashboard button, shows the banner when there is an alert,
    -- and fills the Dashboard or puts the first-run page in front
    goTo(false)

    utils.centerDialogOnScreen(dialog, ui, dispatcher)
    dialog:Show()
    -- From here the edges can be dragged, between the window's smallest
    -- size and the limits above
    pageSwitch.allowResize()

    -- For the log: the sizes the window came out at, to check a layout
    -- that looks off against
    local function sizeText(element)
        local ok, size = pcall(function() return element:Size() end)
        return (ok and type(size) == "table") and (tostring(size[1]) .. " x " .. tostring(size[2])) or "unreadable"
    end
    logFromWindow(P, string.format("window opened: content %s (smallest height %s), with its frame %s, table %s, "
        .. "%s px around the table",
        sizeText(content), tostring(pageSwitch.height), sizeText(dialog), sizeText(reportTree), tostring(aroundTable)))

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
    statusLine = statusLine,
    workLine = workLine,
    hiddenNote = hiddenNote,
    summaryHtml = summaryHtml,
    legendFits = legendFits,
    barStyle = barStyle,
    selectionSummary = selectionSummary,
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
