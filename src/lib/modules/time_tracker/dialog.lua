-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    dialog.lua - Time Tracker: the windows

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    The control dialog: the main window with the hours of a period in a
    table, the page in its place before anything was logged, the Settings
    window and the Export window, and deleting and merging time from the
    table.
--]]

local Core = require("modules.time_tracker.core")
local Report = require("modules.time_tracker.report")
local Logger = require("modules.time_tracker.logger")
local utils, CONFIG, WIN = Core.utils, Core.CONFIG, Core.WIN
local STYLES, COLORS = utils.STYLES, utils.COLORS

-- ============================================================================
-- CONTROL DIALOG
-- One main window: the period between its two arrows, the working time of
-- that period over a bar that splits it by page, and a table that takes the
-- rest of the window. Nothing else is on screen for good. An alert comes up
-- above the period while logging is off, and a bar under the table while
-- rows are selected in it. While logging is off and nothing was ever logged,
-- a first-run page takes the place of all of that.
-- The gear opens the Settings window (what the table shows, and the
-- logging), Export CSV the Export window. Both float over the main window,
-- have one size and no footer.
-- The main window can be dragged as large as the user likes and remembers
-- its size: the table takes the extra room.
-- ============================================================================

local PAGE_HOURS, PAGE_FIRST_RUN = 1, 2     -- positions in the page list

local UNBOUNDED = 16777215  -- largest size Qt accepts; "no maximum" in a MaximumSize pair

local PAD = CONFIG.DIALOG_PADDING
local CONTROL_HEIGHT = 32   -- main window: a button or a menu in a row of controls
local CHOICE_HEIGHT = 28    -- Settings window: a button, a field, and the least height of a row
local ACTIONS_WIDTH = 141   -- main window: the gear and Export CSV together. The alert's button stands
local ACTIONS_GAP = 6       -- right above the two and is as wide; the gap is the one between them.
local BANNER_HEIGHT = 40    -- the alert above the period, without the gap under it

-- Text sizes in px: the toolkit's own 12 for everything but the days of the
-- period and a box's first line, the total of the period, and the two
-- arrows, which are one small sign each. The boxes of the Settings window
-- are small ones: 12 for their first line, 10 for what is under it.
local FONT = { BODY = 12, TITLE = 14, TOTAL = 33, SMALL = 10, ARROW = 16 }

local WARNING_COLOR = "rgb(220, 170, 90)"   -- amber: something for the user to act on
local STRONG_COLOR = "rgb(255, 255, 255)"   -- the total of the period, and the Work column
local QUIET_COLOR = "rgb(160, 160, 160)"    -- the second line of a box; idle and away in the table

-- The bar under the total: the colors of its parts, in the order the parts
-- come, and its measures in px
local BAR_COLORS = { "#E6E6E6", "#B4B4B4", "#8C8C8C", "#6E6E6E", "#505050" }
local BAR_HEIGHT, BAR_GAP, BAR_MIN_PART = 8, 2, 4
local LEGEND_SQUARE, LEGEND_SQUARE_GAP, LEGEND_GAP = 9, 6, 18

-- Settings window: a row is its title in a column at the left and its
-- control after a gap, so that every control starts at the same place
local SETTINGS_TITLE_WIDTH, SETTINGS_TITLE_GAP, SETTINGS_ROW_GAP = 84, 10, 12
local SETTINGS_BUTTON_WIDTH = 72    -- the buttons beside its two boxes
local SETTINGS_BESIDE_GAP = 12      -- between the main window and the Settings window beside it
local SMALL_SCREEN_WIDTH = 1280     -- the width any screen is counted on to have (see settingsWindow)
local SETTINGS_BOX_HEIGHT = 50      -- the least height of those boxes
-- The boxes are narrow, with some 196 px for their text: about this many
-- characters of a first line fit, and of the smaller lines under it. A path
-- gets fewer than a line of words: it has no spaces, which are narrow.
local BOX_TITLE_CHARS, BOX_LINE_CHARS, BOX_PATH_CHARS = 30, 38, 34

local SUBTLE_STYLE = "color: " .. COLORS.textSubtle .. ";"  -- section labels, the titles of rows, descriptions

-- A box of text: a Label with a border, padded by vertical and horizontal
-- px. border is its color (left out: the plain one).
local function cardStyle(vertical, horizontal, border)
    return string.format("QLabel { background-color: %s; border: 1px solid %s; border-radius: 4px;"
        .. " padding: %dpx %dpx; }", COLORS.btn2Bg, border or COLORS.btn2Border, vertical, horizontal)
end
-- The alert above the period: a box of one line, in amber
local BANNER_STYLE = [[
    QLabel {
        color: ]] .. WARNING_COLOR .. [[;
        background-color: ]] .. COLORS.btn2Bg .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 4px;
        padding: 0px 14px;
    }
]]
-- The button that enables logging from an alert: filled with the alert's
-- amber, so that the two read as one
local AMBER_BUTTON_STYLE = [[
    QPushButton {
        background-color: ]] .. WARNING_COLOR .. [[;
        border: 1px solid ]] .. WARNING_COLOR .. [[;
        border-radius: 4px;
        padding: 0px;
        color: rgb(30, 30, 30);
        font-weight: 600;
    }
    QPushButton:hover {
        background-color: rgb(232, 186, 112);
        border: 1px solid rgb(232, 186, 112);
    }
    QPushButton:pressed {
        background-color: rgb(200, 152, 76);
        border: 1px solid rgb(200, 152, 76);
    }
    QPushButton:disabled {
        background-color: ]] .. COLORS.disabledBg .. [[;
        border: 1px solid ]] .. COLORS.disabledBorder .. [[;
        color: ]] .. COLORS.textDisabled .. [[;
    }
]]
-- A button that holds one sign or an icon: no padding, so that the sign
-- gets all the room (the two arrows, the gear)
local ICON_BUTTON_STYLE = STYLES.BUTTON_TERTIARY .. " QPushButton { padding: 0px; }"
-- Settings window: one of a row of small buttons, on and off. Of Group by
-- and of Then by one is on, the chosen one; of Columns every one whose
-- column shows. The shared button styles in the shape of the row: one
-- corner for both, and next to no padding, since every button is given the
-- width its text needs (see settingsContent).
local CHOICE_SHAPE = " QPushButton { padding: 0px 2px; border-radius: 4px; }"
local CHOICE_ON = STYLES.BUTTON_PRIMARY .. CHOICE_SHAPE
local CHOICE_OFF = STYLES.BUTTON_TERTIARY .. CHOICE_SHAPE
-- ...and its plain buttons, which are lower than their padding allows for
local SETTINGS_BUTTON_STYLE = STYLES.BUTTON_TERTIARY .. " QPushButton { padding: 0px 6px; }"

-- The menu of the period: a menu without its box. It shows as its text and,
-- where the image can be loaded, an up and a down chevron after it; while
-- its list is open it has a background lighter than the window's. chevrons
-- is the image's path (see utils.controlImagePath); without one the menu
-- keeps the arrow Resolve draws.
-- The text has the menu's width less its padding AND less the width of the
-- part with the arrow: the padding at the right is only the gap between
-- the two, not room for the arrow.
-- No background under the pointer: once an entry is picked the menu goes on
-- counting as under the pointer, wherever the pointer is, until the pointer
-- has been over it and left again. A background for that state stays on.
local function popupStyle(chevrons)
    local arrow = ""
    if chevrons then
        arrow = string.format(' QComboBox::down-arrow { image: url("%s"); width: 8px; height: 12px; }', chevrons)
    end
    return string.format([[
        QComboBox {
            background-color: transparent;
            border: none;
            border-radius: 4px;
            padding: 0px 4px 0px 8px;
            color: %s;
        }
        QComboBox:on { background-color: %s; }
        QComboBox::drop-down {
            subcontrol-origin: padding;
            subcontrol-position: center right;
            width: 22px;
            border: none;
            background-color: transparent;
        }
    ]], COLORS.textPrimary, COLORS.btnBg) .. arrow
end

local function escapeHtml(text)
    return (tostring(text):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

-- A box's text: a first line, and under it one line per { text, color,
-- size in px (left out: the size of plain text) }. titleSize is the size of
-- the first line in px (left out: that of a title).
local function boxHtml(title, titleColor, lines, titleSize)
    local html = string.format('<span style="font-size:%dpx; color:%s;">%s</span>',
        titleSize or FONT.TITLE, titleColor, escapeHtml(title))
    for _, line in ipairs(lines) do
        html = html .. string.format('<br/><span style="font-size:%dpx; color:%s;">%s</span>',
            line[3] or FONT.BODY, line[2], escapeHtml(line[1]))
    end
    return html
end

-- A box of the Settings window: its look, with border as the color of its
-- border (left out: the plain one), and its text, a first line in the size
-- of plain text over small ones (lines as boxHtml takes them, less the size)
local function settingsBoxStyle(border)
    return cardStyle(6, 14, border)
end
local function settingsBoxHtml(title, titleColor, lines)
    local sized = {}
    for index, line in ipairs(lines) do
        sized[index] = { line[1], line[2], FONT.SMALL }
    end
    return boxHtml(title, titleColor, sized, FONT.BODY)
end

-- How high such a box has to be for its text. The lines of the status box
-- wrap, and a label does not ask for the height of text that wraps, so the
-- lines are counted from the characters (see BOX_TITLE_CHARS).
local function boxHeight(title, lines)
    local function wrapped(text, perLine)
        return math.max(1, math.ceil(#tostring(text) / perLine))
    end
    local height = 17 * wrapped(title, BOX_TITLE_CHARS)
    for _, line in ipairs(lines) do
        height = height + 14 * wrapped(line[1], BOX_LINE_CHARS)
    end
    return math.max(SETTINGS_BOX_HEIGHT, height + 16)   -- its padding, its border, and a little air
end

-- A path as a box shows it: the home folder as "~", and the middle cut out
-- of what is still too long, since a label does not cut a path off itself
local function displayPath(path, maxChars)
    local home = os.getenv("HOME")
    path = tostring(path)
    if home and #home > 1 and path:sub(1, #home + 1) == home .. "/" then
        path = "~" .. path:sub(#home + 1)
    end
    return Core.shortenMiddle(path, maxChars)
end

-- The box of the log folder in the Settings window: the folder's name, and
-- under it where the folder is. Returns the text, then the whole path, for
-- the box's tip.
local function folderCardHtml(prefs)
    local dir = Core.logDir(prefs)
    local name = dir:match("([^/\\]+)[/\\]?$") or dir
    return settingsBoxHtml(Core.shortenMiddle(name, BOX_TITLE_CHARS), COLORS.textPrimary,
        { { displayPath(dir, BOX_PATH_CHARS), QUIET_COLOR } }), dir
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

-- The box beside "Status" in the Settings window: whether automatic logging
-- is on and what the logger is doing. A third line comes only with something
-- to act on. The box is narrow, so its lines are short ones.
-- Returns the text, then the height the box needs for it (see boxHeight).
local function statusCardHtml(status)
    local line1, line1Color = "Automatic logging is on", COLORS.textPrimary
    local line2, line2Color = "Logger is not running", QUIET_COLOR
    local line3 = nil
    if status.otherCopy then
        line1 = "Logging on in another copy"
        line2 = displayPath(status.otherDir or "of Time Tracker", BOX_PATH_CHARS)
        line3 = "Disable it there first."
    else
        if status.running then
            line2 = status.since and ("Logger running since " .. status.since) or "Logger running"
            line2Color = COLORS.accentSuccess
        elseif status.waiting then
            line2 = status.apiDown and "Resolve is not answering scripts" or "Waiting for a project to open"
            line2Color = status.apiDown and WARNING_COLOR or COLORS.textDim
        end
        local alert = statusAlert(status)
        if alert == "off" then
            -- The alert. A logger left running from before keeps its own line.
            line1, line1Color = "Automatic logging is off", WARNING_COLOR
            if not status.running and not status.waiting then
                line2, line2Color = "Time in Resolve is not being recorded.", COLORS.textBody
            end
        elseif alert == "stuck" then
            -- The same alert: logging is on, yet nothing is being recorded.
            -- Windows never ends a logger itself, so the way out is named.
            line1, line1Color = "The logger is not responding", WARNING_COLOR
            line2, line2Color = "Nothing is being recorded.", COLORS.textDim
            line3 = "If it stays that way, end fuscript.exe"
                .. (status.loggerPid and (" (process " .. status.loggerPid .. ")") or "")
                .. " in Task Manager."
        elseif status.journalError then
            line3 = "The logger cannot save its journal in the script's .data folder."
        elseif status.outputError then
            line3 = "The logger cannot write to the log folder."
        elseif status.apiDown then
            line3 = "Set External scripting to Local in Preferences > System."
        end
    end
    local lines = { { line2, line2Color } }
    if line3 then
        lines[2] = { line3, WARNING_COLOR }
    end
    return settingsBoxHtml(line1, line1Color, lines), boxHeight(line1, lines)
end

-- What stands in the way of a logger that is running, in a few words, or
-- nil: it cannot save its journal, it cannot write to the log folder (the
-- time is kept and written when it can), or Resolve gives it no answers
-- (nothing is recorded meanwhile)
local function statusProblem(status)
    if status.journalError then
        return "journal not saved"
    elseif status.outputError then
        return "log folder unavailable"
    elseif status.apiDown then
        return "Resolve not answering"
    end
    return nil
end

-- The state of the logging for the right end of the total's line. Returns
-- the color of the dot in front of it, whether the dot is filled (a ring
-- otherwise), and the text; nothing while there is an alert, which says it
-- above the period instead (see statusAlert). A logger that runs with
-- something in its way is not shown as well: an amber ring, and what it is.
local function statusLine(status)
    local function words(text, more, moreColor)
        local html = string.format('<span style="color:%s;">%s</span>', COLORS.textBody, escapeHtml(text))
        if more then
            html = html .. string.format('&nbsp;&nbsp;<span style="color:%s;">%s</span>',
                moreColor or COLORS.textSubtle, escapeHtml(more))
        end
        return html
    end
    if statusAlert(status) then
        return nil
    elseif status.otherCopy then
        return COLORS.textSubtle, false, words("Logging on", "in another copy")
    elseif status.running or status.waiting then
        local problem = statusProblem(status)
        if problem then
            return WARNING_COLOR, false, words("Logging on", problem, WARNING_COLOR)
        end
        return COLORS.accentSuccess, true, words("Logging on")
    end
    return COLORS.textSubtle, false, words("Logging on", "logger not running")
end

-- The dot in front of that text: a Label as high as it is wide, rounded
-- into a circle. Drawn, because the font has no such character everywhere.
local function dotStyle(color, filled)
    return string.format("QLabel { background-color: %s; border: 1px solid %s; border-radius: 4px; }",
        filled and color or "transparent", color)
end

-- How large a time is, by how it is written: 0 for nothing (a dash), 1 for
-- under ten minutes ("<1m", "5m"), 2 for under an hour ("45m"), then one
-- more for every digit of its hours ("3h 12m" is 3, "10h 26m" is 4).
local TIME_LEVELS = 6   -- the level of "9999h 59m": what a time is padded up to when no column is named
local function timeLevel(seconds)
    seconds = seconds or 0
    if seconds <= 0 then
        return 0
    end
    local minutes = math.floor(seconds / 60)
    if minutes < 10 then
        return 1
    elseif minutes < 60 then
        return 2
    end
    return 2 + #tostring(math.floor(minutes / 60))
end

-- A table cell: "3h 12m", "45m", "<1m", or a dash for nothing.
-- The table sorts itself by the TEXT of its cells, and as text "10h 26m"
-- comes before "9h 05m". So a time gets padding in front, one for every
-- level it is short of the largest time in its column (top, see
-- timeTops): a padding comes before every digit, which puts a smaller
-- time before a larger one. Times of one level are of one length, or a
-- "<" against a digit, and sort as they read.
-- The padding is in front, where it pushes the text to the right, and a
-- cell cannot be set at the right of its column to hide that (the table
-- takes `TextAlignment` and changes nothing). Hence as little of it as
-- sorts, and as thin as there is (Core.GLYPHS.TIME_PAD).
local function cellDuration(seconds, top)
    seconds = seconds or 0
    local text = Core.GLYPHS.DASH
    if seconds >= 60 then
        text = Core.formatDuration(seconds)
    elseif seconds > 0 then
        text = "<1m"
    end
    return string.rep(Core.GLYPHS.TIME_PAD, math.max(0, (top or TIME_LEVELS) - timeLevel(seconds))) .. text
end

-- The largest level among the times of each column, for the rows of a
-- table and the lines under them: what cellDuration pads up to. One for the
-- whole column, so that a time reads the same wherever it stands in it.
-- Returns { work, active, render, idle, away }.
local function timeTops(rows)
    local tops = { work = 0, active = 0, render = 0, idle = 0, away = 0 }
    local function take(row)
        tops.work = math.max(tops.work, timeLevel(Report.workSeconds(row.seconds)))
        for _, state in ipairs({ "active", "render", "idle", "away" }) do
            tops[state] = math.max(tops[state], timeLevel(row.seconds[state]))
        end
    end
    for _, row in ipairs(rows) do
        take(row)
        for _, child in ipairs(row.children or {}) do
            take(child)
        end
    end
    return tops
end

-- The working time of a period in words, for the box of the Export window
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

-- What the bar under the table says about the lines selected in it. counts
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
-- periodLabel names the period the time is deleted from, as the main window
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
-- counts the lines underneath that are not timelines (Then by in the
-- Settings window put a project's pages there): none of them is ever a
-- target, because a page taken for a timeline of that name would delete the
-- wrong time.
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
-- Who may touch the files is strict. The daily files and the journal change
-- only with the logger's "paused" in hand, or with its lock in the window's:
-- then no logger is alive, what the last one left is written out first, and
-- the lock is kept until the change has finished, so the startup hook
-- cannot start one halfway. That holds without a hook too (logging false),
-- for a logger that outlived a Disable. A logger that is alive and does not
-- step aside is force-quit on the Mac and never ended on Windows.
--
-- A running logger is kept out for as long as the change takes. It lets a
-- pause run out by itself, which is how logging comes back after a window
-- that died, so the window holds the edit lock from before it asks until it
-- is done: with that lock taken, the logger waits however long the change
-- lasts (see stopRequest in logger.lua).
--
-- Nothing is changed, and timing.refused carries what to tell the user,
--   - while another process holds the edit lock: a change is running there
--   - while a logger is alive and does not step aside (Windows; on the Mac
--     only when its lock stays taken after it was force-quit)
--   - when the pause could not be asked for
--   - while logged time has not reached the log folder: rows that are held
--     because it could not be written to, a journal that could not be read,
--     or a logger that cannot save its journal. Changed now, the daily
--     files would get that time afterwards, under the names it was logged
--     with: deleted time would be back, and merged projects apart again.
-- change gets one more argument after its own: a function to call before
-- each of its steps. It returns false once the daily files are no longer the
-- window's alone (the pause it asked for is gone), and the change must then
-- stop before it writes anything more.
local function withLoggerPaused(P, logging, change, ...)
    local timing = { pause = 0, change = 0, back = 0 }
    local mark = Core.clockNow()
    -- A lock that cannot be had at all (no data folder to keep it in)
    -- holds nothing up: the pause then lasts as long as it is kept alive
    local editing, whyNot = Core.claim(P, "edit")
    local held, asked = nil, false      -- asked: a pause file was written
    if not editing and whyNot ~= "unavailable" then
        held = "busy"
    elseif logging then
        held, asked = Logger.pauseLogger(P), true
    elseif Core.LOCKS then
        -- No logger is expected. Its lock says whether that is so.
        if Core.claim(P) then
            held = "gone"
        elseif WIN then
            held = "stuck"
        else
            held, asked = Logger.pauseLogger(P), true
        end
    end

    local refused = nil
    if held == "busy" then
        refused = "The log files are being changed from another Time Tracker window. Nothing was changed."
    elseif held == "stuck" then
        refused = WIN and WIN.stuckText(P, "Nothing was changed.")
            or "Nothing was changed. The logger is not responding and could not be stopped."
    elseif held == "failed" then
        asked = false
        refused = "Could not write to the script's data folder (" .. tostring(P.dataDir) .. "). Nothing was changed."
    else
        -- Never while the logger sits the pause out: its journal is its
        -- own, and reading it back would write its running render jobs out
        -- as interrupted
        local written, _, unread = true, nil, nil
        if held == "gone" and (utils.fileExists(P.journal) or Logger.heldRows(P)) then
            local log = Logger.openLog(P)
            written, _, unread = Logger.recoverNow(P, log)
            log.close()
        end
        local beat = held == "paused" and Logger.readHeartbeat(P) or nil
        if not written and unread == "journal" then
            refused = "The logger's journal could not be read, and it may hold time that is not in the log files yet. "
                .. "Nothing was changed."
        elseif not written or Logger.heldRows(P) then
            refused = "Some logged time has not reached the log folder yet, because the folder could not be written to. "
                .. "Nothing was changed. Check the log folder in Settings."
        elseif beat and beat.journalError then
            refused = "The logger cannot save its journal in the script's data folder. Nothing was changed."
        end
    end
    timing.held = logging and held or nil
    timing.pause, mark = Core.clockNow() - mark, Core.clockNow()

    local ran, result, changeErr = true, { rows = 0, renderRows = 0, seconds = {}, files = 0 }, nil
    if not refused then
        -- With the logger's lock in hand no logger is alive. One that sits
        -- a pause out is only kept away for as long as the pause stands.
        local function stillPaused()
            return held ~= "paused" or Logger.keepPaused(P)
        end
        local count, args = select("#", ...), { ... }
        args[count + 1] = stillPaused
        ran, result, changeErr = pcall(change, unpack(args, 1, count + 1))
    end
    timing.change, mark = Core.clockNow() - mark, Core.clockNow()

    if held == "gone" then
        Core.letGo(P)   -- the change is done: only now can a logger start
    end
    local started, startErr = true, nil
    if held == "paused" then
        if not Logger.resumeLogger(P) and logging then
            started, startErr = Logger.startLogger(P)
        end
    elseif held == "gone" and asked then
        if logging then
            started, startErr = Logger.startLogger(P)
        else
            Logger.clearStop(P)     -- one that ran without a hook: logging is off, and stays off
        end
    end
    if editing then
        Core.letGo(P, "edit")
    end
    timing.back = Core.clockNow() - mark
    timing.refused = refused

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
        return { note = "Set Then by to Timeline in Settings to delete a single timeline." }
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
        logFromWindow(P, "delete refused (" .. timing.refused .. "): " .. names)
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
        -- With no file changed, it says so: a file that could not be read
        -- stops the delete before it starts
        outcome.note, outcome.quiet = nil, nil
        outcome.problems[#outcome.problems + 1] = (rows > 0 and "The delete stopped early: " or "Nothing was deleted: ")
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
        logFromWindow(P, "merge refused (" .. timing.refused .. "): " .. names)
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
        outcome.problems[#outcome.problems + 1] = (rows > 0 and "The merge stopped early: " or "Nothing was merged: ")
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

-- A tip for an element, where the UI takes one
local function setTip(element, text)
    if element then
        pcall(function() element.ToolTip = text end)
    end
end

-- A small element of a set size, for a row that is higher than it. A row
-- puts such an element at its top, so it is held in the middle by a gap of
-- equal pull above and below. A fixed gap above it sets it one pixel lower
-- than that, level with the middle of the small letters beside it. With
-- raised the gap goes below it instead and sets it one pixel higher: an
-- element as high as a capital letter (9 px beside 12 px text) then stands
-- on the line the letters stand on and ends where the capitals end.
local function midRow(ui, element, raised)
    local column = { Weight = 0, Spacing = 0, ui:VGap(0, 1) }
    if not raised then
        column[#column + 1] = ui:VGap(2)
    end
    column[#column + 1] = element
    if raised then
        column[#column + 1] = ui:VGap(2)
    end
    column[#column + 1] = ui:VGap(0, 1)
    return ui:VGroup(column)
end

-- A button of a set size. pixelSize is for a button whose text is one small
-- sign.
local function sizedButton(ui, id, text, width, height, style, pixelSize)
    return ui:Button{
        ID = id,
        Text = text,
        Weight = 0,
        MinimumSize = {width, height},
        MaximumSize = {width, height},
        Font = ui:Font{ PixelSize = pixelSize or FONT.BODY },
        StyleSheet = style,
    }
end

-- A button that opens the Settings window: a gear and nothing else. The
-- gear is an image, which a button takes once it exists (see
-- dressGearButton); until then, and without the image, it reads "...".
local function gearButton(ui, id, size)
    return sizedButton(ui, id, "...", size, size, ICON_BUTTON_STYLE)
end

-- Put the gear on a button built by gearButton, and its tip. gear is the
-- image's path, nil when there is none. The text goes last: a button that
-- would not take the image keeps its three dots.
local function dressGearButton(ui, button, gear)
    setTip(button, "Settings")
    if button and gear then
        pcall(function()
            button.Icon = ui:Icon{ File = gear }
            button.IconSize = {16, 16}
            button.Text = ""
        end)
    end
end

-- The alert above the period (see statusAlert), whose text and button are
-- set to match what it is about. The gap underneath belongs to it, so both
-- go when it is hidden. It takes its height from the table. The button is
-- as wide as the gear and Export CSV in the row under it, and stands over
-- the two.
local function loggingBanner(ui)
    return ui:VGroup{
        ID = "LoggingBanner",
        Weight = 0,
        Spacing = 0,
        Hidden = true,
        ui:HGroup{
            Weight = 0,
            Spacing = 10,
            ui:Label{
                ID = "BannerText",
                Text = "Logging off. Nothing is being recorded.",
                Font = ui:Font{ PixelSize = FONT.BODY },
                MinimumSize = {100, BANNER_HEIGHT},
                MaximumSize = {UNBOUNDED, BANNER_HEIGHT},
                StyleSheet = BANNER_STYLE,
                Weight = 1,
            },
            sizedButton(ui, "BannerButton", "Enable Logging", ACTIONS_WIDTH, BANNER_HEIGHT, AMBER_BUTTON_STYLE),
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
            }, true),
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

-- The hours, top to bottom: the alert, the period, the total with its bar,
-- the table, which takes all the height that is left, and the bar for the
-- rows selected in it. images holds the paths of the gear and of the
-- menu's chevrons, each nil when there is none.
local function hoursPage(ui, images)
    return {
        loggingBanner(ui),

        -- The period: an arrow to either side of the days it covers, and how
        -- long a period is. At the right the gear, which opens the Settings
        -- window, and Export CSV, which exports what is on screen.
        ui:HGroup{
            Weight = 0,
            Spacing = 0,
            sizedButton(ui, "PrevButton", Core.GLYPHS.PREVIOUS, CONTROL_HEIGHT, CONTROL_HEIGHT, ICON_BUTTON_STYLE,
                FONT.ARROW),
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
            sizedButton(ui, "NextButton", Core.GLYPHS.NEXT, CONTROL_HEIGHT, CONTROL_HEIGHT, ICON_BUTTON_STYLE,
                FONT.ARROW),
            ui:HGap(10),
            ui:ComboBox{
                ID = "UnitCombo",
                MinimumSize = {CONFIG.UNIT_MENU_WIDTH, CONTROL_HEIGHT},
                MaximumSize = {CONFIG.UNIT_MENU_WIDTH, CONTROL_HEIGHT},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = popupStyle(images.chevrons),
                Weight = 0,
            },
            ui:HGap(0, 1),
            gearButton(ui, "SettingsButton", CONTROL_HEIGHT),
            ui:HGap(ACTIONS_GAP),
            sizedButton(ui, "ExportButton", "Export CSV", ACTIONS_WIDTH - CONTROL_HEIGHT - ACTIONS_GAP, CONTROL_HEIGHT,
                STYLES.BUTTON_PRIMARY),
        },

        ui:VGap(PAD),

        -- The total of the period, and at the right end of its line the
        -- state of the logging: a dot and a few words, level with the words
        -- beside the total. They go while an alert says it instead.
        ui:HGroup{
            Weight = 0,
            Spacing = 0,
            ui:Label{
                ID = "SummaryLine",
                Text = "",
                MinimumSize = {100, 46},
                MaximumSize = {UNBOUNDED, 46},
                Weight = 1,
            },
            ui:VGroup{
                ID = "StatusGroup",
                Weight = 0,
                Spacing = 0,
                ui:VGap(0, 1),
                ui:HGroup{
                    Weight = 0,
                    Spacing = 0,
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
                },
                ui:VGap(6),
            },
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

        ui:VGap(PAD + 12),

        ui:Tree{
            ID = "ReportTree",
            Weight = 1,              -- the page's stretch element: the table grows with the window
            SortingEnabled = false,  -- on once the rows are in: a click on a heading sorts (see fillReportTree)
            Font = ui:Font{ PixelSize = FONT.BODY },
            MinimumSize = {300, CONFIG.REPORT_TREE_MIN_HEIGHT},
            -- Rows and headings of a set height, the same on every
            -- system. The heights are for the text alone: the
            -- padding and the border that STYLES.TREE gives a row (3 px
            -- above and below) and a heading (4 px above and below, 1 px
            -- line) come on top.
            StyleSheet = STYLES.TREE .. string.format(
                " QTreeWidget::item { height: %dpx; } QHeaderView::section { min-height: %dpx; }",
                CONFIG.REPORT_ROW_HEIGHT - 6, CONFIG.REPORT_HEADER_HEIGHT - 9),
            Events = {
                ItemExpanded = true,            -- the lines under a row are added when it is first opened
                ItemSelectionChanged = true,    -- the bar under the table follows what is selected
            },
        },

        -- What can be done with the rows selected in the table (see
        -- wireRowActions). The bar shows only while there are any, and
        -- takes its height from the table, as does the gap above it, which
        -- belongs to it.
        ui:VGroup{
            ID = "SelectionBar",
            Weight = 0,
            Spacing = 0,
            Hidden = true,
            ui:VGap(14),
            ui:HGroup{
                Weight = 0,
                Spacing = 6,
                ui:Label{
                    ID = "SelectionLabel",
                    Text = "",
                    Font = ui:Font{ PixelSize = FONT.BODY },
                    MinimumSize = {100, CONTROL_HEIGHT},
                    MaximumSize = {UNBOUNDED, CONTROL_HEIGHT},
                    StyleSheet = "color: " .. COLORS.textPrimary .. ";",
                    Weight = 1,
                },
                sizedButton(ui, "ClearButton", "Clear", 64, CONTROL_HEIGHT, STYLES.BUTTON_TERTIARY),
                sizedButton(ui, "DeleteButton", "Delete", 70, CONTROL_HEIGHT, STYLES.BUTTON_TERTIARY),
                sizedButton(ui, "MergeButton", "Merge Projects", 136, CONTROL_HEIGHT, STYLES.BUTTON_DISABLED),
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

-- The page in the place of the hours while logging is off and nothing was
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
            StyleSheet = cardStyle(14, 18, WARNING_COLOR),
            Weight = 0,
        },

        ui:VGap(PAD),

        -- Enabling, and beside it the way into the Settings window
        ui:HGroup{
            Weight = 0,
            Spacing = 8,
            ui:Button{
                ID = "FirstRunButton",
                Text = "Enable Automatic Logging",
                MinimumSize = {300, 44},
                MaximumSize = {UNBOUNDED, 44},
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = STYLES.BUTTON_PRIMARY,
                Weight = 1,
            },
            gearButton(ui, "FirstRunSettings", 44),
        },

        ui:VGap(PAD),

        sectionLabel(ui, "What Gets Logged"),

        ui:VGap(10),

        ui:Label{
            ID = "LoggedCard",
            Text = loggedCardHtml(prefs),
            MinimumSize = {330, 150},
            StyleSheet = cardStyle(14, 18),
            Weight = 0,
        },
    }
end

-- The pages of the main window, in the order of PAGE_HOURS and
-- PAGE_FIRST_RUN: what utils.wireSidebarPages needs to size the window and
-- to put one in the other's place. The window has no sidebar and no buttons
-- for them: which one shows follows from the logging and the logs.
local function dialogPages()
    return {
        { id = "PageHours", stretch = { id = "ReportTree", height = CONFIG.REPORT_TREE_HEIGHT } },
        { id = "PageFirstRun" },
    }
end

-- The main window's MainContent: its two pages, one of them showing. It is
-- laid out the way utils.createSidebarLayout lays out a fixed-size dialog,
-- so that utils.wireSidebarPages can size it: every page is a hidden group
-- that fills the height, the spare height of the hours goes to their table,
-- and the first-run page keeps its content at its natural height in a group
-- named <page ID>Body. That content is a column of a set width in the
-- middle of the page, which stays as wide in a wider window.
local function mainContent(ui, prefs, images)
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

            page("PageHours", hoursPage(ui, images)),
            -- In the middle of the window, both ways
            page("PageFirstRun", {
                ui:VGap(0, 1),
                column("PageFirstRunBody", firstRunPage(ui, prefs)),
                ui:VGap(0, 1),
            }),

            ui:VGap(PAD),
        },
        ui:HGap(PAD),
    }
end

-- The ID of the Settings window's button for a column that can be left out
-- of the table (one of Report.OPTIONAL_COLUMNS)
local function columnButtonId(column)
    return "Column" .. column.label .. "Button"
end

-- The IDs of the Settings window's buttons for a grouping (one of
-- Report.REPORT_GROUPS) and for what its rows open into (one of
-- Report.REPORT_LEVELS)
local function groupButtonId(group)
    return "Group" .. group.label .. "Button"
end
local function levelButtonId(level)
    return "Under" .. level.label .. "Button"
end

-- The content of the Settings window, top to bottom: what the main window
-- shows, and under a line how time is recorded. Every row is its title at
-- the left and its control after it, so the titles have a column to
-- themselves. statusHeight is the height of the status box (see
-- statusCardHtml).
local function settingsContent(ui, prefs, statusHeight)
    -- The width of a small button: its text, the padding to either side of
    -- it (10 px; 8 px for the columns, of which there are five in a row),
    -- its border, and 4 px to spare for a system whose letters run wider
    local CHOICE_WIDTHS = {
        Project = 66, Day = 48, Page = 54, Timeline = 74,
        Started = 63, Active = 56, Render = 63, Idle = 43, Away = 52,
    }

    -- A row: its title, then its controls. A row puts an element lower
    -- than itself at its top, so buttons, fields and boxes are all of the
    -- row's height, and words and check boxes are held in its middle (see
    -- centered). The title has no height of its own and stands in the
    -- middle of whatever the row comes to.
    local function row(title, controls, titleId)
        local group = {
            Weight = 0,
            Spacing = 0,
            ui:Label{
                ID = titleId,
                Text = title,
                Alignment = { AlignLeft = true, AlignVCenter = true },
                Font = ui:Font{ PixelSize = FONT.BODY },
                StyleSheet = SUBTLE_STYLE,
                MinimumSize = {SETTINGS_TITLE_WIDTH, CHOICE_HEIGHT},
                MaximumSize = {SETTINGS_TITLE_WIDTH, UNBOUNDED},
                Weight = 0,
            },
            ui:HGap(SETTINGS_TITLE_GAP),
        }
        for _, control in ipairs(controls) do
            group[#group + 1] = control
        end
        return ui:HGroup(group)
    end
    -- An element as wide as its text, in the middle of its row. It gets
    -- no least size for that: an element without a weight that is given one
    -- is made exactly that wide, however long its text is. Hence the gaps
    -- of equal pull above and below it instead.
    local function centered(element)
        return ui:VGroup{
            Weight = 0,
            Spacing = 0,
            ui:VGap(0, 1),
            element,
            ui:VGap(0, 1),
        }
    end
    local function words(text, id)
        return centered(ui:Label{
            ID = id,
            Text = text,
            Font = ui:Font{ PixelSize = FONT.BODY },
            Weight = 0,
        })
    end
    local function minutesEdit(id, value)
        return ui:LineEdit{
            ID = id,
            Text = tostring(value),
            MinimumSize = {46, CHOICE_HEIGHT},
            MaximumSize = {46, CHOICE_HEIGHT},
            Font = ui:Font{ PixelSize = FONT.BODY },
            StyleSheet = STYLES.INPUT .. " QLineEdit { padding: 0px 8px; }",
            Weight = 0,
            -- While it is typed in, and once the typing is over (Return, or the field is left)
            Events = { TextChanged = true, EditingFinished = true },
        }
    end
    -- A row of small buttons, one for each entry of a list. Which of them
    -- are on is shown once the window exists (see settingsWindow).
    local function choices(list, idOf)
        local controls = {}
        for index, entry in ipairs(list) do
            if index > 1 then
                controls[#controls + 1] = ui:HGap(4)
            end
            controls[#controls + 1] = sizedButton(ui, idOf(entry), entry.label,
                CHOICE_WIDTHS[entry.label] or (7 * #entry.label + 22), CHOICE_HEIGHT, CHOICE_OFF)
        end
        controls[#controls + 1] = ui:HGap(0, 1)
        return controls
    end
    -- A box of two lines, which takes the width its button leaves. Its own
    -- text size is the small one, so that a line is as high as its letters.
    -- Only the status box wraps (wraps): it can have a long third line.
    local function box(id, height, wraps)
        return ui:Label{
            ID = id,
            Text = "",
            WordWrap = wraps,
            Font = ui:Font{ PixelSize = FONT.SMALL },
            MinimumSize = {100, height},
            MaximumSize = {UNBOUNDED, height},
            StyleSheet = settingsBoxStyle(),
            Weight = 1,
        }
    end
    -- The two buttons beside the folder's box, one over the other, are
    -- together as high as the box
    local halfHeight = (SETTINGS_BOX_HEIGHT - 2) / 2

    return {
        -- What the rows of the table are, what they open into, and which
        -- columns the table has beside the names and Work
        row("Group by", choices(Report.REPORT_GROUPS, groupButtonId)),
        ui:VGap(SETTINGS_ROW_GAP),
        row("Then by", choices(Report.REPORT_LEVELS, levelButtonId)),
        ui:VGap(SETTINGS_ROW_GAP),
        row("Columns", choices(Report.OPTIONAL_COLUMNS, columnButtonId)),
        ui:VGap(SETTINGS_ROW_GAP),
        row("Hide projects", {
            words("under"),
            ui:HGap(8),
            minutesEdit("HideEdit", prefs.hideUnderMinutes),
            ui:HGap(8),
            words("minutes of work", "HideWords"),
            ui:HGap(0, 1),
        }, "HideTitle"),

        -- A line between what the table shows and how time is recorded
        ui:VGap(SETTINGS_ROW_GAP + 10),
        ui:Label{
            Weight = 0,
            MinimumSize = {10, 1},
            MaximumSize = {UNBOUNDED, 1},
            StyleSheet = "background-color: " .. COLORS.divider .. ";",
        },
        ui:VGap(SETTINGS_ROW_GAP + 10),

        -- The box says what is the case, the button beside it changes it.
        -- The button is as high as the box.
        row("Status", {
            box("StatusCard", statusHeight, true),
            ui:HGap(8),
            sizedButton(ui, "InstallButton", "Enable", SETTINGS_BUTTON_WIDTH, statusHeight, SETTINGS_BUTTON_STYLE),
        }),
        ui:VGap(SETTINGS_ROW_GAP),
        row("Log folder", {
            box("FolderCard", SETTINGS_BOX_HEIGHT, false),
            ui:HGap(8),
            ui:VGroup{
                Weight = 0,
                Spacing = 2,
                sizedButton(ui, "ChooseButton", "Change", SETTINGS_BUTTON_WIDTH, halfHeight, SETTINGS_BUTTON_STYLE),
                sizedButton(ui, "OpenButton", "Open", SETTINGS_BUTTON_WIDTH, halfHeight, SETTINGS_BUTTON_STYLE),
            },
        }),
        -- More room than between other rows: the two boxes read as one
        -- pair, the two small options as another
        ui:VGap(SETTINGS_ROW_GAP + 8),
        row("Idle after", {
            minutesEdit("IdleEdit", prefs.idleMinutes),
            ui:HGap(8),
            words("minutes without input", "IdleWords"),
            ui:HGap(0, 1),
        }, "IdleTitle"),
        ui:VGap(SETTINGS_ROW_GAP),
        row("Other apps", {
            centered(ui:CheckBox{
                ID = "FocusCheck",
                Text = "Count as away",
                Checked = prefs.trackFocus,
                Font = ui:Font{ PixelSize = FONT.BODY },
                Weight = 0,
            }),
            ui:HGap(0, 1),
        }, "FocusTitle"),
    }
end

-- What the script keeps in hand of the table's layout: the widths of its
-- columns.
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
-- shows and not by where it sits, because columns come and go (Started
-- with the grouping, and every one but the names and Work with the
-- settings): name, started, work, active, render, idle, away. A column
-- that is not there keeps its width for when it is back. saved holds the
-- widths the table was left with last time (prefs.columnWidths; 0 or
-- missing: the normal width).
--
-- The table stretches its last column to its own edge whatever the script
-- asks, and never makes that column narrower than it was last set or
-- dragged to. So:
--   - while there is empty space to show, the table ends in one column
--     more, with no heading and nothing in it, which takes that space. The
--     last of the hours then has an edge of its own to drag.
--   - otherwise the last of the hours is the table's last column, and takes
--     what the others leave: the room a scroll bar is not using, and space
--     too narrow for a column of its own. Its own width cannot be read back
--     then, and stays as it was.
--   - a last column dragged out past the table's edge stays out until it is
--     given its width again. A resize does that when it finds the columns
--     wider than the table, and every fill does.
--
-- P is for the log. measure, when given, returns the table's width in place
-- of the table's own Size(), which is out of date while the table's page is
-- not the one in front.
-- Returns { capture(), apply(columns, headings), resized(), saved() }.
local function reportLayout(tree, saved, P, measure)
    local hours = CONFIG.REPORT_COLUMN_WIDTHS
    local normal = {
        name = UNBOUNDED,   -- wider than a window can be: the names have all the room there is
        started = CONFIG.REPORT_STARTED_WIDTH,
        work = hours.work, active = hours.active, render = hours.render, idle = hours.idle, away = hours.away,
    }
    local widths = {}       -- the width each column has of its own, by what it shows
    for role, width in pairs(normal) do
        local kept = type(saved) == "table" and tonumber(saved[role]) or 0
        widths[role] = kept > 0 and kept or width
    end

    local layout = nil      -- what the columns show now, left to right: "name" first, then the hours
    local headings = nil    -- the headings over them
    local spare = false     -- the table ends in the empty column now
    local columnCount = nil -- how many columns the table was last given
    local keepsColumns = false
    local nameSet = nil     -- the width the name column was last given or found with
    local foundTotal = nil  -- the columns' widths together as they were last read, nil when one of them was not
    local tableWidth = nil  -- the table's width when the columns were last set
    local unreadable = false

    -- The table's width now; the one it opens with while it is not laid out yet
    local function readTableWidth()
        local width = measure and measure() or nil
        if not width then
            local ok, size = pcall(function() return tree:Size() end)
            width = ok and type(size) == "table" and tonumber(size[1]) or nil
        end
        if not width or width < 300 then
            width = CONFIG.DIALOG_WIDTH - 2 * PAD
        end
        return width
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
        local final = #layout - 1                   -- the column the last of the hours is in
        local last = spare and final + 1 or final   -- the table's last column, which the table stretches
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
        local final = #layout - 1   -- the column the last of the hours is in

        local ending = all or wantSpare ~= spare    -- the table's last column is not the one it was
        if ending then
            spare = wantSpare
            setHeadings()
        end
        if all then
            for column = 1, final - 1 do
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
            tree.ColumnWidth[final] = widths[layout[#layout]]
            if spare then
                -- as narrow as the table lets a column be: it is stretched from there
                tree.ColumnWidth[final + 1] = 1
            end
        end
        foundTotal = nil
    end

    -- Set the table up for a fill. columns says what each column shows,
    -- left to right, the names first (see Report.tableColumns); labels are
    -- the headings over them.
    local function apply(columns, labels)
        layout = columns
        headings = labels
        tableWidth = readTableWidth()
        foundTotal = nil
        place(true)
    end

    -- The window was resized: the columns follow the change in width by the
    -- rule above
    local function resized()
        if not layout then
            return
        end
        capture()   -- a column dragged since the last time stays as it was dragged
        tableWidth = readTableWidth()
        place(false)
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

    return { capture = capture, apply = apply, resized = resized, saved = savedWidths }
end

-- How the table looks beyond its texts: the Work column standing out, idle
-- and away held back, and a line's whole name as its tip, for a name the
-- column cuts short. P is for the log.
-- Every cell stays at the left of its column, as its heading does: the
-- table does not give out its heading line (tree:HeaderItem() comes back
-- empty), and a cell's `TextAlignment` is taken without an error and moves
-- nothing.
-- Returns { line(item, at, isUnder, name) }.
local function tableLook(P)
    local strong, plain, quiet = treeColor(STRONG_COLOR), treeColor(COLORS.textPrimary), treeColor(QUIET_COLOR)
    local cannotTip = false

    -- at says which column shows what: at.work, at.idle and at.away, the
    -- last two only while the table has them. isUnder says the line sits
    -- under a row. Call once the line has joined the table.
    local function line(item, at, isUnder, name)
        local work = isUnder and plain or strong
        if work and at.work then
            item.TextColor[at.work] = work
        end
        if quiet then
            -- Idle and away are not working time
            if at.idle then
                item.TextColor[at.idle] = quiet
            end
            if at.away then
                item.TextColor[at.away] = quiet
            end
        end
        if name and not cannotTip and not pcall(function() item.ToolTip[0] = name end) then
            cannotTip = true
            logFromWindow(P, "the table does not take a tip for a line; a name cut short stays cut short")
        end
    end

    return { line = line }
end

-- The hours above their table: the days of the period between the two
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

-- The box of the Export window: what the period holds (from exportPreview),
-- or why there is nothing to export. kind "unreadable": there is time, and
-- a daily file that cannot be read keeps it from being exported (reason
-- names the file). kind "open": the only time of the period is the stretch
-- the logger has not written to a daily file yet.
local function exportCardHtml(unit, preview, reason, kind)
    if not preview then
        if kind == "unreadable" then
            return boxHtml("This period cannot be exported", COLORS.textPrimary, {
                { reason or "A daily file could not be read.", WARNING_COLOR },
            })
        elseif kind == "open" then
            return boxHtml("Nothing to export yet", COLORS.textPrimary, {
                { string.format("The time so far is still being recorded. It can be exported once it is saved, "
                    .. "within %d minutes.", math.floor(CONFIG.CHECKPOINT_S / 60)), QUIET_COLOR },
            })
        end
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

-- The Export window, opened by Export CSV in the main window. It says what
-- the period on screen holds, lets the files be chosen, and writes them
-- into a folder that is asked for. It stays open after an export and says
-- what was written, in the line under its box, since the folder that opens
-- can come up behind it. The main window waits meanwhile.
-- d holds: ui, dispatcher, fusion, prefs, and the period: unit (a
-- PERIOD_UNITS ID), unitLabel, fromDay, toDay (nil, nil: all time), and
-- openSeconds: how much of the period's time in the main window is not in
-- a daily file yet, and so not in an export.
local function showExportDialog(d)
    local ui, dispatcher, prefs = d.ui, d.dispatcher, d.prefs
    local logFolder = Core.logDir(prefs)
    local preview, reason, kind = Report.exportPreview(logFolder, d.fromDay, d.toDay)
    if kind == "unreadable" then
        -- The file's name, cut to the box: the whole path is in the Console
        utils.printWarning(tostring(reason))
        local name = tostring(reason):match("([^/\\:]+%.csv)") or "a daily file"
        reason = "Could not read " .. Core.shortenMiddle(name, 40) .. "."
    elseif not preview and (d.openSeconds or 0) > 0 then
        kind = "open"
    end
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
                -- One line, cut off at the right when too long: a label
                -- demands room for its whole text unless it is given a
                -- least width. The weight gives it the rest of the row,
                -- where without one it would get that least width only.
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
                    Text = exportCardHtml(d.unit, preview, reason, kind),
                    MinimumSize = {330, 80},
                    StyleSheet = cardStyle(12, 18),
                    Weight = 0,
                },
                ui:VGap(8),
                -- Two lines high: what an export says of itself can be long
                ui:Label{
                    ID = "ExportNote",
                    Text = "The period shown in the main window."
                        .. (prefs.hideUnderMinutes > 0 and " Hidden projects are exported too." or "")
                        .. ((preview and (d.openSeconds or 0) > 0) and " Time still being recorded is not included." or ""),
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

-- Deleting and merging: everything that acts on the rows selected in the
-- table, and the bar under the table that shows while there are any.
-- d holds the window's pieces:
--   dialog, ui, dispatcher, P, hookPath
--   tree            the table
--   bar             the bar under it (SelectionLabel, ClearButton,
--                   DeleteButton, MergeButton), with the gap above it
--   shown           what the table shows now (group, detail, fromDay, toDay)
--   rows()          the rows the table was filled with, then its lines
--                   (see shownRows and shownLines in runDialog)
--   logFolder(), periodLabel()
--   onHours()       whether the hours are the page in front
--   busy(fn, ...)   run fn with the script's windows greyed out
--   reload()        read the logs again after they changed
-- Returns { listChanged = call it once the table was filled again }.
local function wireRowActions(d)
    local dialog, tree = d.dialog, d.tree
    local selectionLabel = dialog:Find("SelectionLabel")
    local deleteButton = dialog:Find("DeleteButton")
    local mergeButton = dialog:Find("MergeButton")

    local BLANK = {}    -- stands for a line without a name, which is none of the list's

    -- The numbers a line of the table carries (see addReportLine): its
    -- row's, and for a line under a row its own among that row's. nil, nil
    -- for a line that carries none.
    local function lineNumbers(item)
        local rowIndex, childIndex = tostring(item:GetData(0, "UserRole")):match("^(%d+)/?(%d*)$")
        return tonumber(rowIndex), tonumber(childIndex)
    end

    -- One selected line as { row, rowIndex, child, childIndex }; child is
    -- nil for a project. The table sorts its lines itself, so a line is
    -- known by the numbers it carries and never by where it sits. Its name
    -- has to be that of the row, or of the line under it, that the numbers
    -- lead to. Raises when the line cannot be placed.
    local function placeItem(item)
        local rowIndex, childIndex = lineNumbers(item)
        local row = rowIndex and d.rows()[rowIndex]
        if not row then
            error("a line does not say which row it is", 0)
        end
        local label = tostring(item.Text[0])
        if not childIndex then
            if label ~= row.label then
                error("a line is not the row it says it is", 0)
            end
            return { row = row, rowIndex = rowIndex }
        end
        local child = row.children[childIndex]
        if not child or child.label ~= label then
            error("a line is not the line under its row that it says it is", 0)
        end
        return { row = row, rowIndex = rowIndex, child = child, childIndex = childIndex }
    end

    -- The same without the numbers a line carries: by its name,
    -- and where several lines carry that name, by which of them the selected
    -- line is. Raises when that leaves no line, or more than one.
    local function placeItemByName(item)
        local text, matches = item.Text[0], {}
        if text == nil or tostring(text) == "" then
            return BLANK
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

    -- Which row or line under a row each selected line is: by the numbers
    -- it carries first, worked out from the names when it gives none.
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
        logFromWindow(d.P, string.format("lines placed: %d by number, %d by name", byPosition, byName))
        return placed, nil
    end

    local function clearSelection()
        for _, item in ipairs(selectedItems() or {}) do
            pcall(function() item.Selected = false end)
        end
    end

    -- What is selected, for the bar under the table: how many projects, how
    -- many lines under a project (timelines, or pages when the settings
    -- put those there), and how many rows that stand for several projects.
    -- A line that is none of the list's is let go of again.
    local function countSelected()
        local rows = d.rows()
        local counts = { projects = 0, timelines = 0, pages = 0, other = 0, lines = 0 }
        for _, item in ipairs(selectedItems() or {}) do
            local ok, rowIndex, childIndex = pcall(lineNumbers, item)
            local row = ok and rowIndex and rows[rowIndex] or nil
            if not ok then
                counts.other = counts.other + 1     -- the line would not say: nothing is done with it
            elseif not row then
                pcall(function() item.Selected = false end)
            elseif childIndex then
                if d.shown.detail == "page" then
                    counts.pages = counts.pages + 1
                else
                    counts.timelines = counts.timelines + 1
                end
            elseif row.key ~= nil then
                counts.projects = counts.projects + 1
            else
                counts.other = counts.other + 1
            end
        end
        counts.lines = counts.projects + counts.timelines + counts.pages + counts.other
        return counts
    end

    -- A selected line stays in sight when the table gets lower. The first
    -- one stands for all of them.
    local cannotScroll = false
    local function keepSelectedInView()
        local item = (selectedItems() or {})[1]
        if item and not cannotScroll and not pcall(function() tree:ScrollToItem(item) end) then
            cannotScroll = true
            logFromWindow(d.P, "the table does not scroll to a line; a selected one can end up out of sight")
        end
    end

    -- The bar comes up under the table while lines are selected, and goes
    -- when none are. The window keeps its size: the table gives the height
    -- and takes it back. Only the Project grouping has the bar: time is
    -- deleted and merged by project.
    local barShown = false
    local function showBar(wanted)
        if wanted ~= barShown then
            barShown = wanted
            d.bar.Hidden = not wanted
            dialog:RecalcLayout()
            if wanted then
                keepSelectedInView()
            end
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
        if busy or (endedAt and Core.clockNow() - endedAt < 0.5) or not d.onHours() then
            return
        end
        busy = true
        d.busy(action, route)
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

    -- Clear lets go of the selected rows, and the bar goes with them. It
    -- is set right from here as well: a row let go of by the script may
    -- not be reported as a change of selection.
    function dialog.On.ClearButton.Clicked(ev)
        clearSelection()
        updateBar()
    end

    -- A click on the window itself (its background or its plain text) lets
    -- go of the selected rows. Clicks on rows, buttons and menus are taken
    -- by those and never get here, and neither is a click on the table's
    -- own blank space: there Clear in the bar under the table lets go, or a
    -- Command-click on the line.
    function dialog.On.TimeTrackerDialog.MousePress(ev)
        clearSelection()
        updateBar()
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

-- The grouping the settings ask for (one of Report.REPORT_GROUPS), and what
-- its rows open into (the ID of one of Report.REPORT_LEVELS)
local function chosenView(prefs)
    local group = Report.REPORT_GROUPS[Report.indexOfId(Report.REPORT_GROUPS, prefs.reportGroup)
        or Report.indexOfId(Report.REPORT_GROUPS, Report.DEFAULT_GROUP)]
    return group, Report.levelUnder(group.id, prefs.reportUnder[group.id])
end

-- The Settings window, opened by a gear of the main window. It floats over
-- the main window, which stays in use meanwhile: the table can be seen
-- regrouping as the buttons here are clicked. There is nothing to confirm,
-- every change counts at once. It is built on the first click on a gear and
-- only hidden and shown from then on.
-- d holds the main window's side of it:
--   ui, dispatcher, prefs
--   mainWindow       the main window
--   status           the state of the logging as last read (Logger.getStatus)
--   viewChanged()    what the table shows was changed
--   optionChanged()  an option of the logger was changed
--   toggleLogging()  the button beside the status box
--   chooseFolder(), openFolder()    the buttons beside the folder's box
--   busy(fn)         run fn with both windows greyed out
-- Returns { window, show(status), refresh(status), folderChanged(),
-- close(), isOpen() }.
local function settingsWindow(d)
    local ui, dispatcher, prefs = d.ui, d.dispatcher, d.prefs
    local WIDTH = CONFIG.SETTINGS_DIALOG_WIDTH
    local _, boxHeightNow = statusCardHtml(d.status)   -- the height the status box has

    -- The window is as high as CONFIG says while the status box has its
    -- usual two lines, and higher by what the box needs beyond them
    local function windowHeight(statusHeight)
        return CONFIG.SETTINGS_DIALOG_HEIGHT + statusHeight - SETTINGS_BOX_HEIGHT
    end

    local column = { Weight = 1, Spacing = 0, ui:VGap(PAD) }
    for _, element in ipairs(settingsContent(ui, prefs, boxHeightNow)) do
        column[#column + 1] = element
    end
    column[#column + 1] = ui:VGap(0, 1)
    column[#column + 1] = ui:VGap(PAD)

    local win = dispatcher:AddWindow({
        ID = 'TimeTrackerSettings',
        WindowTitle = Core.SCRIPT_INFO.NAME .. " Settings",
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
        Events = {
            Close = true,
            MousePress = true,  -- a click on the window itself ends the typing in a field
        },
    }, ui:VGroup{
        ID = 'DialogContent',
        -- One size, so the root is given it outright
        MinimumSize = {WIDTH, windowHeight(boxHeightNow)},
        MaximumSize = {WIDTH, windowHeight(boxHeightNow)},
        Spacing = 0,

        ui:HGroup{
            ID = 'MainContent',
            Weight = 1,
            Spacing = 0,
            ui:HGap(PAD),
            ui:VGroup(column),
            ui:HGap(PAD),
        },
        -- No footer: the window it was opened from shows one
    })

    utils.applyDialogPlatformAttributes(win)

    local items = win:GetItems()
    local root = items.DialogContent
    local isOpen = false
    local wasShown = false

    -- What a hint under the control said before: it is the control's tip now
    for _, id in ipairs({ "IdleTitle", "IdleEdit", "IdleWords", "FocusTitle", "FocusCheck" }) do
        setTip(items[id], "Idle and away time is logged but not counted as work.")
    end
    for _, id in ipairs({ "HideTitle", "HideEdit", "HideWords" }) do
        setTip(items[id], "0 shows every project.")
    end
    -- The buttons beside the folder's box are short of words
    setTip(items.ChooseButton, "Change log folder")
    setTip(items.OpenButton, "Open log folder")

    -- Where the window first comes up: beside the main window, so that the
    -- table can be watched while the buttons here are clicked, and so that
    -- a click on the main window does not bury this one. To the right of
    -- the main window where even a small screen has the room for that, and
    -- over its right-hand part otherwise: how wide the screen is cannot be
    -- asked, so only SMALL_SCREEN_WIDTH around its middle is counted on.
    -- From then on the window stays where it is dragged to. Without the
    -- screen's middle it comes up wherever a window does.
    local function place()
        local centered = utils.centerDialogOnScreen(win, ui, dispatcher)   -- its place in the middle of the screen
        pcall(function()
            local size, mainPos, mainSize = win:Size(), d.mainWindow:Pos(), d.mainWindow:Size()
            local width = tonumber(size[1])
            local middle = centered.x + width / 2
            local beside = tonumber(mainPos[1]) + tonumber(mainSize[1]) + SETTINGS_BESIDE_GAP
            local furthest = middle + SMALL_SCREEN_WIDTH / 2 - width
            win:Move({ math.floor(math.min(beside, furthest) + 0.5), math.floor(tonumber(mainPos[2]) + 0.5) })
        end)
    end

    -- The small buttons. Of Group by and of Then by the chosen one stands
    -- out, and the level the table is grouped by cannot be chosen again
    -- for what its rows open into. Of Columns every one stands out whose
    -- column the table has.
    local function showChoices()
        local group, under = chosenView(prefs)
        for _, entry in ipairs(Report.REPORT_GROUPS) do
            items[groupButtonId(entry)].StyleSheet = entry.id == group.id and CHOICE_ON or CHOICE_OFF
        end
        for _, level in ipairs(Report.REPORT_LEVELS) do
            local button = items[levelButtonId(level)]
            button.Enabled = level.id ~= group.id
            button.StyleSheet = level.id == under and CHOICE_ON or CHOICE_OFF
        end
        for _, column in ipairs(Report.OPTIONAL_COLUMNS) do
            items[columnButtonId(column)].StyleSheet = prefs.showColumns[column.id] and CHOICE_ON or CHOICE_OFF
        end
    end

    local function showFolder()
        local html, path = folderCardHtml(prefs)
        items.FolderCard.Text = html
        setTip(items.FolderCard, path)
    end

    -- The status box got more or fewer lines: the box, the button beside
    -- it and the window follow. A window never shrinks by itself, so it is
    -- told its size, frame and all: the frame is what the window has now
    -- beyond its content.
    local function resize(statusHeight)
        boxHeightNow = statusHeight
        local frameWidth, frameHeight = 0, 0
        pcall(function()
            local outer, inner = win:Size(), root:Size()
            local width, height = outer[1] - inner[1], outer[2] - inner[2]
            if width >= 0 and width <= 100 and height >= 0 and height <= 100 then
                frameWidth, frameHeight = width, height
            end
        end)
        local height = windowHeight(statusHeight)
        items.StatusCard.MinimumSize = {100, statusHeight}
        items.StatusCard.MaximumSize = {UNBOUNDED, statusHeight}
        items.InstallButton.MinimumSize = {SETTINGS_BUTTON_WIDTH, statusHeight}
        items.InstallButton.MaximumSize = {SETTINGS_BUTTON_WIDTH, statusHeight}
        root.MinimumSize = {WIDTH, height}
        root.MaximumSize = {WIDTH, height}
        win:Resize({WIDTH + frameWidth, height + frameHeight})
        win:RecalcLayout()
    end

    -- The status box and the button beside it, for the state of the logging
    local function refresh(status)
        local card, statusHeight = statusCardHtml(status)
        items.StatusCard.Text = card
        items.StatusCard.StyleSheet = settingsBoxStyle(statusAlert(status) and WARNING_COLOR or nil)
        -- One word on the button, the rest in its tip
        local button = items.InstallButton
        if status.installed then
            button.Text = "Disable"
            button.Enabled = true
            button.StyleSheet = SETTINGS_BUTTON_STYLE
            setTip(button, "Disable logging. It starts with Resolve every time; disabling keeps your logs.")
        else
            local canEnable = not status.otherCopy
            button.Text = "Enable"
            button.Enabled = canEnable
            button.StyleSheet = canEnable and AMBER_BUTTON_STYLE or STYLES.BUTTON_DISABLED
            setTip(button, canEnable and "Enable logging. Once enabled, it starts with Resolve every time." or "")
        end
        if statusHeight ~= boxHeightNow then
            resize(statusHeight)
        end
    end

    for _, entry in ipairs(Report.REPORT_GROUPS) do
        win.On[groupButtonId(entry)].Clicked = function(ev)
            if chosenView(prefs).id ~= entry.id then
                prefs.reportGroup = entry.id
                showChoices()
                d.viewChanged()
            end
        end
    end

    for _, level in ipairs(Report.REPORT_LEVELS) do
        win.On[levelButtonId(level)].Clicked = function(ev)
            local group, under = chosenView(prefs)
            if level.id ~= under and level.id ~= group.id then
                prefs.reportUnder[group.id] = level.id
                showChoices()
                d.viewChanged()
            end
        end
    end

    -- A column's button puts it into the table and takes it out again
    for _, column in ipairs(Report.OPTIONAL_COLUMNS) do
        win.On[columnButtonId(column)].Clicked = function(ev)
            prefs.showColumns[column.id] = not prefs.showColumns[column.id]
            showChoices()
            d.viewChanged()
        end
    end

    -- The two fields show the values in use: what the table hides and the
    -- logger counts by, whatever was last typed into them
    local function showMinutes()
        for field, value in pairs({ HideEdit = prefs.hideUnderMinutes, IdleEdit = prefs.idleMinutes }) do
            if items[field].Text ~= tostring(value) then
                items[field].Text = tostring(value)
            end
        end
    end

    -- The typing in a field is over. A number past a limit becomes the
    -- limit and is taken; anything that is no number is let go of. Either
    -- way the field then shows the value in use, never a number that was
    -- typed and not taken.
    local function settle(field, least, most, whole, inUse, take)
        local typed = tonumber(items[field].Text)
        if typed then
            local value = math.max(least, math.min(most, whole and math.floor(typed) or typed))
            if value ~= inUse() then
                take(value)
            end
        end
        showMinutes()
    end

    function win.On.HideEdit.EditingFinished(ev)
        settle("HideEdit", 0, CONFIG.MAX_HIDE_MINUTES, true, function() return prefs.hideUnderMinutes end,
            function(value)
                prefs.hideUnderMinutes = value
                d.viewChanged()
            end)
    end

    function win.On.IdleEdit.EditingFinished(ev)
        settle("IdleEdit", CONFIG.MIN_IDLE_MINUTES, CONFIG.MAX_IDLE_MINUTES, false, function() return prefs.idleMinutes end,
            function(value)
                prefs.idleMinutes = value
                d.optionChanged()
            end)
    end

    -- While it is typed: a number that is not one, or out of range, changes nothing
    function win.On.HideEdit.TextChanged(ev)
        local hide = tonumber(items.HideEdit.Text)
        if hide and hide >= 0 and hide <= CONFIG.MAX_HIDE_MINUTES and math.floor(hide) ~= prefs.hideUnderMinutes then
            prefs.hideUnderMinutes = math.floor(hide)
            d.viewChanged()
        end
    end

    function win.On.IdleEdit.TextChanged(ev)
        local minutes = tonumber(items.IdleEdit.Text)
        if minutes and minutes >= CONFIG.MIN_IDLE_MINUTES and minutes <= CONFIG.MAX_IDLE_MINUTES
            and minutes ~= prefs.idleMinutes then
            prefs.idleMinutes = minutes
            d.optionChanged()
        end
    end

    -- A click on the window itself (its background or its plain text) takes
    -- the keyboard away from a field, which ends the typing in it as Return
    -- does: EditingFinished follows. A click on a field, a button or the
    -- check box is taken by that and never gets here.
    function win.On.TimeTrackerSettings.MousePress(ev)
        for _, field in ipairs({ "HideEdit", "IdleEdit" }) do
            pcall(function() items[field]:ClearFocus() end)
        end
    end

    function win.On.FocusCheck.Clicked(ev)
        prefs.trackFocus = items.FocusCheck.Checked and true or false
        d.optionChanged()
    end

    function win.On.InstallButton.Clicked(ev)
        d.busy(d.toggleLogging)
    end

    function win.On.ChooseButton.Clicked(ev)
        d.busy(d.chooseFolder)
    end

    function win.On.OpenButton.Clicked(ev)
        d.busy(d.openFolder)
    end

    -- Closing only hides it: the main window's loop goes on
    function win.On.TimeTrackerSettings.Close(ev)
        isOpen = false
        win:Hide()
    end

    showChoices()
    showFolder()
    refresh(d.status)
    -- A size of its own before it is first shown: its place on screen is
    -- worked out from it (see place). The root's size is what counts once
    -- it shows.
    win:Resize({WIDTH, windowHeight(boxHeightNow)})
    win:RecalcLayout()

    return {
        window = win,
        -- Put the window on screen, or in front when it is there already
        show = function(status)
            refresh(status)
            showMinutes()
            if not isOpen then
                if not wasShown then
                    wasShown = true
                    place()
                end
                isOpen = true
                win:Show()
            end
            pcall(function() win:Raise() end)
            pcall(function() win:ActivateWindow() end)
        end,
        refresh = function(status)
            if isOpen then
                refresh(status)
            end
        end,
        folderChanged = showFolder,
        close = function()
            if isOpen then
                isOpen = false
                win:Hide()
            end
        end,
        isOpen = function() return isOpen end,
    }
end

-- LuaJIT gives one function at most 60 upvalues, and every function or
-- constant of this file that runDialog names is one (the other files cost
-- one each, however much of them is used). Logic that needs many of them
-- goes into a function out here (as mainContent, summaryView, settingsWindow
-- and wireRowActions do), or the script stops loading with "has more than 60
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
    -- The two images of the window are files on disk; nil for one that
    -- could not be written, which the window then does without
    local images = { gear = utils.controlImagePath("gear"), chevrons = utils.controlImagePath("chevrons") }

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

        -- One window size for both pages, so MainContent takes all the
        -- height above the footer and no stretch gap follows
        mainContent(ui, prefs, images),

        utils.createFooter(ui, {
            scriptName = Core.SCRIPT_INFO.NAME,
            version = Core.SCRIPT_INFO.VERSION,
        }),
    })  -- closes DialogContent VGroup

    utils.applyDialogPlatformAttributes(dialog)
    dressGearButton(ui, dialog:Find("SettingsButton"), images.gear)
    dressGearButton(ui, dialog:Find("FirstRunSettings"), images.gear)

    local statusGroup = dialog:Find("StatusGroup")
    local statusDot = dialog:Find("StatusDot")
    local statusText = dialog:Find("StatusText")
    local unitCombo = dialog:Find("UnitCombo")
    local reportTree = dialog:Find("ReportTree")
    local selectionBar = dialog:Find("SelectionBar")
    local banner = dialog:Find("LoggingBanner")

    for _, unit in ipairs(Report.PERIOD_UNITS) do
        unitCombo:AddItem(unit.label)
    end
    unitCombo.CurrentIndex = (Report.indexOfId(Report.PERIOD_UNITS, prefs.reportUnit)
        or Report.indexOfId(Report.PERIOD_UNITS, Report.DEFAULT_UNIT)) - 1  -- CurrentIndex is 0-based

    -- The period on screen is one unit long and holds this day. The window
    -- always opens on the period today lies in; the arrows move the day.
    local anchor = Core.dayOf(os.time())

    local function selectedUnit()
        return Report.PERIOD_UNITS[(tonumber(unitCombo.CurrentIndex) or 0) + 1] or Report.PERIOD_UNITS[1]
    end

    -- How the table is sorted. A click on a heading sorts it, which is the
    -- table's own doing: the script is not told, and asks the table before
    -- it fills it again and before it saves. The table says which column.
    -- Which way round shows by where the marker sits, a hidden line with
    -- nothing in it: the table puts it first when the smallest comes
    -- first, and after other lines when the largest does. Each grouping
    -- keeps its own sort (prefs.reportSort, see Report.tableSort).
    local sorting = {
        group = nil,        -- the grouping the table is filled for
        column = nil,       -- what the sorted column shows: "work", "name", ...
        descending = false,
        roles = {},         -- what the table's columns show, left to right
        at = {},            -- ...and the column each of those is in, counted from 0
        marker = nil,       -- the hidden line
        rows = 0,           -- how many rows the table holds
        showsMarker = false,
        paintsAnyway = false,   -- painting could not be held back during a fill (logged once)
        tops = {},          -- the largest time of each hours column, which its cells are padded up to (see timeTops)
    }

    -- Ask the table how it is sorted now, and keep that as its grouping's own
    local function rememberSort()
        if not sorting.group then
            return
        end
        local ok, column = pcall(function() return tonumber(reportTree:SortColumn()) end)
        local role = ok and column and sorting.roles[column + 1] or nil
        if role then    -- none for the empty column a wide table ends in
            sorting.column = role
            if sorting.marker and sorting.rows > 0 then
                local found, index = pcall(function()
                    return tonumber(reportTree:IndexOfTopLevelItem(sorting.marker))
                end)
                if found and index and index >= 0 then
                    sorting.descending = index > 0
                end
            end
        end
        prefs.reportSort[sorting.group] = Report.tableSortText(sorting.column, sorting.descending)
    end

    -- The settings are saved the moment one changes: the running logger
    -- re-reads the settings file on its next poll. The Settings window
    -- writes its own into prefs; the period's unit and the table's sort are
    -- the main window's.
    -- Returns whether they were saved, and why not. A save that failed is
    -- said once per window, unless quiet: the caller then says it itself,
    -- or the window is closing.
    local saveTold = false
    local function save(quiet)
        prefs.reportUnit = selectedUnit().id
        rememberSort()
        local saved, saveErr = Core.savePrefs(prefs)
        if not saved and not quiet and not saveTold then
            saveTold = true
            utils.showErrorDialog(ui, dispatcher, "The settings could not be saved, so changes made in this window "
                .. "are not kept.\n\n" .. tostring(saveErr), Core.SCRIPT_INFO.NAME)
        end
        return saved, saveErr
    end

    -- ------------------------------------------------------------------
    -- The hours: the period, the total and the table
    -- ------------------------------------------------------------------

    -- The column widths: the ones the table was left with last time, and
    -- from here on whatever the user drags them to (see reportLayout).
    --
    -- Widths are worked out from the window's content, the one element whose
    -- size is right at all times. The table's own is not: it is out of date
    -- while the first-run page is in front.
    local content = dialog:Find("DialogContent")
    local bannerKind = nil      -- the alert the banner shows now, nil while it is hidden
    local bannerText = nil      -- ...and what it says
    local unreadNote = nil      -- what the hours on screen are short of: daily files that could not be read
    local updateBanner = nil    -- set further down, once the state of the logging is read
    local function pageWidth()
        local ok, size = pcall(function() return content:Size() end)
        local width = ok and type(size) == "table" and tonumber(size[1]) or nil
        if not width or width < CONFIG.DIALOG_WIDTH then
            width = CONFIG.DIALOG_WIDTH     -- not sized yet: the width it opens with
        end
        return width - 2 * PAD
    end
    local layout = reportLayout(reportTree, prefs.columnWidths, P, pageWidth)
    local look = tableLook(P)
    local summary = summaryView(dialog, pageWidth)
    reportTree.AlternatingRowColors = true
    -- In this mode a click on the table's empty area clears the selection,
    -- as in a Finder list
    reportTree.SelectionMode = "ExtendedSelection"

    -- What the table shows now. A combo box echoes a change made from code
    -- as an event, so its handler compares against this before working.
    -- unit and anchor say which period (see anchor above); fromDay and
    -- toDay are the days the report was read for (nil, nil: all). group is
    -- the grouping, detail what its rows open into (see chosenView).
    local shown = { unit = nil, anchor = nil, group = nil, detail = nil, report = nil, startDays = nil,
        fromDay = nil, toDay = nil }

    -- The rows the table was last filled with, by the number each of their
    -- lines carries: what a selected line is traced back to when time is
    -- deleted. The table sorts the lines itself, so their order there is
    -- not this one.
    -- shownLines holds the lines themselves the same way, one
    -- { item, children = { [position among the row's children] = item } }
    -- per row, with only the lines that are in the table.
    local shownRows, shownLines = {}, {}
    local rowActions = nil  -- deleting and merging, wired once the pages below exist

    -- The script runs in its own process, so every cell written is a round
    -- trip to Resolve. The table therefore starts with as little as it can:
    -- each row gets only the first line underneath it, enough to make it
    -- openable, and the rest are added when the row is opened.
    local unopened = {}  -- row label -> { item, children, held, rowIndex } still waiting to be added

    -- Text goes on before the line joins the tree, its look after. id is
    -- what the line is known by once the table has sorted it: the number
    -- of its row, and for a line under a row that number, a slash and its
    -- own among the row's (see wireRowActions).
    local function addReportLine(row, parent, id)
        local item = reportTree:NewItem()
        for index, role in ipairs(sorting.roles) do
            local text
            if role == "name" then
                text = row.label
            elseif role == "started" then
                -- The day a project was started, as 2026-11-03: a text that
                -- sorts by the day. The lines underneath have none.
                text = (not parent and row.started) or ""
            elseif role == "work" then
                text = cellDuration(Report.workSeconds(row.seconds), sorting.tops.work)
            else
                text = cellDuration(row.seconds[role], sorting.tops[role])
            end
            item.Text[index - 1] = text
        end
        item:SetData(0, "UserRole", id)
        if parent then
            parent:AddChild(item)
        else
            reportTree:AddTopLevelItem(item)
        end
        look.line(item, sorting.at, parent ~= nil, row.label)
        return item
    end

    -- Empty the table and put the view's rows in it, sorted the way
    -- `sorting` says. columns and headings are the table's, see
    -- Report.tableColumns. Returns the number of lines added.
    local function putReportLines(view, group, columns, headings)
        -- Off while the lines go in, or the table sorts again for each of them
        reportTree.SortingEnabled = false
        reportTree:Clear()
        sorting.roles, sorting.at = columns, {}
        for index, role in ipairs(columns) do
            sorting.at[role] = index - 1
        end
        layout.apply(columns, headings)

        -- The marker goes in first: among lines with nothing in the sorted
        -- column it then stays the first
        sorting.marker = nil
        if not sorting.showsMarker then
            local marker = reportTree:NewItem()
            reportTree:AddTopLevelItem(marker)
            if pcall(function() marker.Hidden = true end) then
                sorting.marker = marker
            else
                sorting.showsMarker = true
                logFromWindow(P, "the table does not hide a line: one empty line stays in it, and the way "
                    .. "round a sort was left is not remembered")
            end
        end

        -- The rows go in already in the table's order: sorting them then
        -- moves nothing
        unopened = {}
        shownRows, shownLines = Report.sortedForTable(Report.foldRows(view.rows, CONFIG.REPORT_MAX_ROWS, group.rest),
            sorting.column, sorting.descending, cellDuration), {}
        sorting.tops = timeTops(shownRows)
        local lines = 0
        for rowIndex, row in ipairs(shownRows) do
            local item = addReportLine(row, nil, tostring(rowIndex))
            local held = { item = item, children = {} }
            shownLines[rowIndex] = held
            lines = lines + 1
            if row.children[1] then
                held.children[1] = addReportLine(row.children[1], item, rowIndex .. "/1")
                lines = lines + 1
            end
            if #row.children > 1 then
                unopened[row.label] = { item = item, children = row.children, held = held.children, rowIndex = rowIndex }
            end
        end
        sorting.rows = #shownRows

        -- From here the table keeps itself sorted, and a click on a heading
        -- sorts it. Switched on, it sorts by the heading it was last sorted
        -- by, which can be another grouping's: so it is told the sort
        -- before as well as after.
        local column = sorting.at[sorting.column] or 0
        local order = sorting.descending and "DescendingOrder" or "AscendingOrder"
        reportTree:SortByColumn(column, order)
        reportTree.SortingEnabled = true
        reportTree:SortByColumn(column, order)
        return lines
    end

    -- The table has the columns the settings ask for, Started among them
    -- only withStarted. Returns the number of lines added.
    local function fillReportTree(view, group, withStarted)
        layout.capture()    -- before the table is emptied: a column the user dragged keeps its width
        rememberSort()      -- ...and a heading the user clicked stays the sort
        local columns, headings = Report.tableColumns(group.label, withStarted, prefs.showColumns)
        -- The grouping's own sort, which for the grouping the table is in
        -- is the one just remembered. A sort by a column that has left the
        -- table gives way to the one the grouping opens with.
        sorting.group = group.id
        sorting.column, sorting.descending = Report.tableSort(prefs.reportSort[group.id], group.id, columns)
        -- The table is not painted until it is whole again. Its lines go in
        -- one at a time, each a round trip, and it would show every step:
        -- empty, filling up, then sorted. It is painted again whatever
        -- happens in between, or it would stay as it was for good.
        if not pcall(function() reportTree.UpdatesEnabled = false end) and not sorting.paintsAnyway then
            sorting.paintsAnyway = true
            logFromWindow(P, "the table cannot be kept from painting while it is filled")
        end
        local ok, lines = pcall(putReportLines, view, group, columns, headings)
        pcall(function() reportTree.UpdatesEnabled = true end)
        if not ok then
            error(lines, 0)
        end
        return lines
    end

    -- A row is opened: the first time, the lines that were left out are
    -- added, and the table sorts them in
    function dialog.On.ReportTree.ItemExpanded(ev)
        local label = ev.item and tostring(ev.item.Text[0])
        local waiting = label and unopened[label]
        if waiting then
            unopened[label] = nil
            for index = 2, #waiting.children do
                waiting.held[index] = addReportLine(waiting.children[index], waiting.item,
                    waiting.rowIndex .. "/" .. index)
            end
        end
    end

    -- The window was resized: the table's columns and the bar follow its
    -- width
    function dialog.On.TimeTrackerDialog.Resize(ev)
        layout.resized()
        summary.resized()
    end

    -- Fill the hours for the period chosen and the grouping the settings
    -- ask for. reload reads the daily files again; without it the report in
    -- memory is regrouped.
    local function showReport(reload)
        local unit = selectedUnit()
        local group, under = chosenView(prefs)
        local started = Core.clockNow()
        local wasRead = false
        if reload or not shown.report or shown.unit ~= unit.id or shown.anchor ~= anchor then
            local fromDay, toDay = Report.unitRange(unit.id, anchor)
            local journal = Logger.loggerState(P) and utils.readJSONFile(P.journal) or nil
            local report, err = Report.loadReport(Core.logDir(prefs), fromDay, toDay, journal)
            -- Time that could not be read is never shown as no time: the
            -- alert above the period says what is missing (see updateBanner)
            if not report then
                utils.printWarning("Could not read the log folder: " .. tostring(err))
                logFromWindow(P, "the log folder could not be read: " .. tostring(err))
                report = Report.newReport()
                unreadNote = "The log folder could not be read. No time can be shown."
            else
                local missing = #report.unread
                unreadNote = missing > 0 and string.format("%d day%s could not be read. %s time is missing below.",
                    missing, missing == 1 and "" or "s", missing == 1 and "Its" or "Their") or nil
                for _, file in ipairs(report.unread) do
                    utils.printWarning(file.error)
                    logFromWindow(P, "a daily file could not be read: " .. file.error)
                end
            end
            shown.report = report
            shown.fromDay, shown.toDay = fromDay, toDay
            wasRead = true
        end
        local readDone = Core.clockNow()

        -- Small projects leave the table; the total stays the whole period
        local report = shown.report
        local visible, hidden = Report.hideSmallProjects(report, prefs.hideUnderMinutes * 60)
        -- Projects have a Started column, unless the settings leave it
        -- out: the day a project was first worked on, which can lie before
        -- the period shown. That is one more pass, over every daily file,
        -- made once and again after the logs changed; a project that is
        -- new since then shows its first day in the period.
        local withStarted = group.id == "project" and prefs.showColumns.started
        if withStarted and not shown.startDays then
            shown.startDays = Report.projectStartDays(Core.logDir(prefs))
        end
        -- In the order the grouping opens with, which says what a long list
        -- keeps (see foldRows); the table sorts what it is given
        local view = Report.reportView(visible, group.id, nil, withStarted and shown.startDays or nil, under)
        local lines = fillReportTree(view, group, withStarted)
        shown.unit, shown.anchor = unit.id, anchor
        shown.group, shown.detail = group.id, under
        if rowActions then
            rowActions.listChanged()
        end
        summary.show({ report = report, hidden = hidden, hideMinutes = prefs.hideUnderMinutes,
            unit = unit.id, fromDay = shown.fromDay, toDay = shown.toDay })
        if updateBanner then
            updateBanner()
        end

        print(string.format("Hours: %s (%s) by %s then %s, sorted %s. %d day(s), %d row(s)%s; %d line(s) shown in %.0f ms%s",
            unit.label, shown.fromDay and (shown.fromDay .. " to " .. shown.toDay) or "every day",
            group.label:lower(), under,
            Report.tableSortText(sorting.column, sorting.descending), report.days, report.rows,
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
            save()
        end
    end

    -- ------------------------------------------------------------------
    -- The state of the logging: beside the total, or the alert above the
    -- period, and the box of the Settings window
    -- ------------------------------------------------------------------

    local pageSwitch = nil      -- the page switcher, set once the pages are wired
    local settings = nil        -- the Settings window, once a gear was clicked (see settingsWindow)
    local alert = nil           -- as of the last status read: "off", "stuck" or nil, see statusAlert
    local statusShown = nil     -- the text beside the total now, false for none; nil until the state was first read

    -- The alert above the period: it asks for logging to be enabled, or
    -- points to the Settings window for a logger that is not responding.
    -- With neither of those to say, it says when the hours on screen are
    -- short of days that could not be read ("unread"), and its button reads
    -- them again. It takes its height from the table; the window keeps its
    -- size.
    updateBanner = function()
        local wanted = nil
        if pageSwitch ~= nil then   -- not before the pages are sized
            wanted = alert or (unreadNote and "unread") or nil
        end
        local text, button = nil, nil
        if wanted == "stuck" then
            text, button = "The logger is not responding. Nothing is being recorded.", "Open Settings"
        elseif wanted == "off" then
            text, button = "Logging off. Nothing is being recorded.", "Enable Logging"
        elseif wanted == "unread" then
            text, button = unreadNote, "Try Again"
        end
        if wanted ~= bannerKind or text ~= bannerText then
            bannerKind, bannerText = wanted, text
            if wanted then
                dialog:Find("BannerText").Text = text
                dialog:Find("BannerButton").Text = button
            end
            banner.Hidden = not wanted
            dialog:RecalcLayout()
        end
    end

    local function refreshStatus()
        local status = Logger.getStatus(P, hookPath, prefs)
        alert = statusAlert(status)

        -- Beside the total, unless the alert says it
        local dotColor, dotFilled, line = statusLine(status)
        if dotColor then
            statusDot.StyleSheet = dotStyle(dotColor, dotFilled)
        end
        if (line or false) ~= statusShown then
            -- A label keeps the width of the text it had until the window
            -- is laid out again
            statusShown = line or false
            if line then
                statusText.Text = line
            end
            statusGroup.Hidden = line == nil
            dialog:RecalcLayout()
        end

        if settings then
            settings.refresh(status)
        end
        updateBanner()
        return status
    end

    -- Both windows are greyed out while something is at work or a dialog
    -- is up: a click in the one must not start a second thing while the
    -- other is busy with the first
    local function runBusy(fn, ...)
        if settings and settings.isOpen() then
            utils.runWithDialogBusy(settings.window, utils.runWithDialogBusy, dialog, fn, ...)
        else
            utils.runWithDialogBusy(dialog, fn, ...)
        end
    end

    -- enableOnly: from the main window, which never turns logging off
    local function toggleInstall(enableOnly)
        local hookOwnedBy = Logger.hookOwner(P, hookPath)
        if hookOwnedBy == "other" or (enableOnly and hookOwnedBy == "this") then
            refreshStatus()  -- the hook changed hands while this dialog was open
            return
        end
        if hookOwnedBy == "this" then
            local hookGone, stillRunning, waiting = Logger.uninstall(P, hookPath)
            if not hookGone then
                -- Logging is not off while the hook is there: the next
                -- script run starts the logger again
                local problem = "The startup hook could not be removed, so logging starts again with Resolve. "
                    .. "Delete this file by hand:\n\n" .. tostring(hookPath)
                utils.printError(problem)
                refreshStatus()
                utils.showErrorDialog(ui, dispatcher, problem, Core.SCRIPT_INFO.NAME)
                return
            end
            utils.printSuccess("Automatic logging disabled")
            local toSay = stillRunning or waiting
            if toSay then
                utils.printWarning(toSay)
                refreshStatus()
                utils.showWarningDialog(ui, dispatcher, toSay, Core.SCRIPT_INFO.NAME)
                return
            end
        else
            -- The logger reads the options from the settings file: unsaved,
            -- it would log by other options and into another folder
            local ok, err = save(true)
            if not ok then
                err = "Logging was not enabled: the settings could not be saved (" .. tostring(err) .. ")."
            end
            if ok then
                ok, err = Core.ensureOutputDir(Core.logDir(prefs))
            end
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
    -- The two pages
    -- ------------------------------------------------------------------

    -- A page that comes to the front shows current numbers
    local function refreshPage(index)
        if index == PAGE_HOURS then
            showReport(true)
        elseif index == PAGE_FIRST_RUN then
            dialog:Find("LoggedCard").Text = loggedCardHtml(prefs)  -- it names the idle minutes of the settings
        end
    end

    -- Read everything again and show it: the first-run page while logging
    -- is off and nothing was ever logged, the hours from then on
    local function showMain()
        refreshStatus()
        local target = (alert == "off" and not Report.hasLoggedTime(Core.logDir(prefs))) and PAGE_FIRST_RUN
            or PAGE_HOURS
        if pageSwitch.current() == target then
            refreshPage(target)
        else
            pageSwitch.show(target)     -- and through its onShow, refreshPage
        end
    end

    -- Enabled from the main window, by the alert's button or the first-run
    -- page's: the logger's first minutes show from here on
    local function enableLogging()
        runBusy(function()
            toggleInstall(true)
            showMain()
        end)
    end

    function dialog.On.FirstRunButton.Clicked(ev)
        enableLogging()
    end

    -- ------------------------------------------------------------------
    -- Deleting and merging
    -- ------------------------------------------------------------------

    rowActions = wireRowActions({
        dialog = dialog, ui = ui, dispatcher = dispatcher, P = P, hookPath = hookPath,
        tree = reportTree, shown = shown, bar = selectionBar, busy = runBusy,
        rows = function() return shownRows, shownLines end,
        logFolder = function() return Core.logDir(prefs) end,
        periodLabel = function()
            return Report.rangeLabel(shown.unit, shown.fromDay, shown.toDay)
        end,
        onHours = function() return pageSwitch ~= nil and pageSwitch.current() == PAGE_HOURS end,
        reload = function()
            shown.report, shown.startDays = nil, nil
            showReport(true)
            refreshStatus()
        end,
    })

    -- ------------------------------------------------------------------
    -- The Settings window and the Export window
    -- ------------------------------------------------------------------

    local function chooseFolder()
        local path = utils.promptForOutputDirectory(fusion)
        if not path then
            return
        end
        local before = prefs.outputDir
        -- The default folder is stored as "no choice", see logDir
        prefs.outputDir = path ~= Core.defaultLogDir() and path or ""
        local saved, saveErr = save(true)
        if not saved then
            -- The logger reads the folder from the settings file: unsaved,
            -- it goes on writing to the old one, and so does this window
            prefs.outputDir = before
            local problem = "The log folder was not changed: the settings could not be saved ("
                .. tostring(saveErr) .. ")."
            utils.printError(problem)
            utils.showErrorDialog(ui, dispatcher, problem, Core.SCRIPT_INFO.NAME)
            return
        end
        -- Rows the old folder did not take go where the logs go now
        local waiting = prefs.outputDir ~= before and Logger.heldRows(P)
        print("Log folder: " .. Core.logDir(prefs))
        settings.folderChanged()
        shown.report, shown.startDays = nil, nil
        showMain()  -- the hours of that folder, or the first-run page for one with nothing in it
        if waiting then
            utils.showWarningDialog(ui, dispatcher, "Time that could not be written to the old log folder is "
                .. "being written to this one.", Core.SCRIPT_INFO.NAME)
        end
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

    -- A gear: the Settings window comes up, in front when it is up already
    local function openSettings()
        local status = refreshStatus()
        if not settings then
            settings = settingsWindow({
                ui = ui, dispatcher = dispatcher, prefs = prefs, mainWindow = dialog, status = status, busy = runBusy,
                -- The table follows at once
                viewChanged = function()
                    if pageSwitch.current() == PAGE_HOURS then
                        showReport(true)
                    end
                    save()
                end,
                optionChanged = function()
                    save()
                    if pageSwitch.current() == PAGE_FIRST_RUN then
                        refreshPage(PAGE_FIRST_RUN)
                    end
                end,
                toggleLogging = function()
                    toggleInstall(false)
                    showMain()
                end,
                chooseFolder = chooseFolder,
                openFolder = openLogFolder,
            })
        end
        settings.show(status)
    end

    function dialog.On.SettingsButton.Clicked(ev)
        openSettings()
    end

    function dialog.On.FirstRunSettings.Clicked(ev)
        openSettings()
    end

    function dialog.On.BannerButton.Clicked(ev)
        if bannerKind == "stuck" then
            openSettings()  -- the box there says what to do about it
        elseif bannerKind == "unread" then
            runBusy(showMain)   -- read the daily files again
        else
            enableLogging()
        end
    end

    -- Export CSV exports the period on screen
    function dialog.On.ExportButton.Clicked(ev)
        runBusy(showExportDialog, {
            ui = ui, dispatcher = dispatcher, fusion = fusion, prefs = prefs,
            unit = shown.unit, unitLabel = selectedUnit().label, fromDay = shown.fromDay, toDay = shown.toDay,
            openSeconds = shown.report and shown.report.openSeconds or 0,
        })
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
        save(true)      -- on the way out: nothing is said
        if settings then
            settings.close()
        end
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

    -- The window gets one size for both pages: its smallest, or the size it
    -- was left at last time. The pages are wired with the hours in front,
    -- so that the parts of them that start hidden can be laid out.
    local leftAt = nil
    if prefs.windowWidth > 0 and prefs.windowHeight > 0 then
        leftAt = { prefs.windowWidth, prefs.windowHeight }
    end
    pageSwitch = utils.wireSidebarPages(dialog, CONFIG.DIALOG_WIDTH, pages, {
        fixedSize = true,
        fallbackHeight = CONFIG.DIALOG_MIN_HEIGHT,
        minHeight = CONFIG.DIALOG_MIN_HEIGHT,
        maxExtraWidth = math.huge,      -- no largest size, either way
        maxExtraHeight = math.huge,
        openSize = leftAt,
        initial = PAGE_HOURS,
        onShow = refreshPage,
    })
    utils.prewarmDialogSections(dialog, { banner, selectionBar })  -- hidden until now: laid out once before they can show
    -- Shows the alert when there is one, and fills the hours or puts the
    -- first-run page in front
    showMain()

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
    logFromWindow(P, string.format("window opened: content %s (smallest height %s), with its frame %s, table %s",
        sizeText(content), tostring(pageSwitch.height), sizeText(dialog), sizeText(reportTree)))

    dispatcher:RunLoop()
    if settings then
        settings.close()
    end
    dialog:Hide()
end

-- A second launch found this copy's window open already (the entry script
-- holds the lock that says so): bring that window to the front. Windows of
-- every script live in Resolve itself and are found by their ID. True when
-- it was found.
local function raiseOpenWindow(ui)
    local found, open = pcall(function() return ui:FindWindow("TimeTrackerDialog") end)
    if not found or not open then
        return false
    end
    pcall(function() open:Show() end)
    pcall(function() open:Raise() end)
    pcall(function() open:ActivateWindow() end)
    return true
end

-- ============================================================================
-- EXPORTS
-- ============================================================================

return {
    runDialog = runDialog,
    raiseOpenWindow = raiseOpenWindow,

    -- For the self-test only
    statusAlert = statusAlert,
    statusCardHtml = statusCardHtml,
    statusLine = statusLine,
    exportCardHtml = exportCardHtml,
    displayPath = displayPath,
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
    cellDuration = cellDuration,
    timeTops = timeTops,
}
