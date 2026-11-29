-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    report.lua - Time Tracker: reports, changes to logged time, export

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    Reads the daily files and adds them up for a period, deletes and merges
    logged time, and writes the export files.
--]]

local Core = require("modules.time_tracker.core")
local utils, CONFIG = Core.utils, Core.CONFIG

-- ============================================================================
-- REPORT & EXPORT
-- The daily files are the store. A report adds them up for a period: the
-- main window shows it, and an export writes it out as one small summary file
-- next to one file of every row. Picking the period, adding up and grouping
-- are pure functions.
-- ============================================================================

-- The periods the "export" argument takes, by name
local PERIODS = {
    { id = "today", label = "Today" },
    { id = "this_week", label = "This week" },
    { id = "last_week", label = "Last week" },
    { id = "this_month", label = "This month" },
    { id = "last_month", label = "Last month" },
    { id = "all", label = "All time" },
}
local DEFAULT_PERIOD = "this_month"

-- The periods the main window steps through: a unit, and a day that lies in
-- the period shown (see unitRange). "all" is every day there is, with
-- nothing to step to.
local PERIOD_UNITS = {
    { id = "week", label = "Week" },
    { id = "day", label = "Day" },
    { id = "month", label = "Month" },
    { id = "all", label = "All time" },
}
local DEFAULT_UNIT = "week"

-- How the table of the main window groups a report (Group by in Settings).
-- Every row has a second level underneath, which shows when the row is
-- opened; under is what that level holds until another is chosen (Then by
-- in Settings, see REPORT_LEVELS).
local REPORT_GROUPS = {
    { id = "project", label = "Project", rest = "More projects", under = "timeline" },
    { id = "day", label = "Day", rest = "Earlier days", under = "project" },
    { id = "page", label = "Page", rest = "More pages", under = "project" },
}
-- What the second level can hold. A grouping takes any of them but its own:
-- projects do not open into projects.
local REPORT_LEVELS = {
    { id = "project", label = "Project" },
    { id = "timeline", label = "Timeline" },
    { id = "page", label = "Page" },
}
local DEFAULT_GROUP = "project"

-- How the rows of the main window's table are ordered. Newest and oldest go by the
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

-- How the main window's table is sorted, which a click on a column heading
-- changes: the column, named by what it shows, and whether the largest
-- comes first. The settings keep it as text, "work:desc", one per grouping.
local TABLE_SORT_COLUMNS = {
    name = true, started = true, work = true, active = true, render = true, idle = true, away = true,
}
-- The sort each grouping opens with. The names of the Day grouping are its days.
local DEFAULT_TABLE_SORT = { project = "work:desc", day = "name:desc", page = "work:desc" }
-- What the settings held while the sort was picked from a menu (REPORT_SORTS IDs)
local MENU_TABLE_SORT = { work = "work:desc", newest = "started:desc", oldest = "started:asc", name = "name:asc" }

local function tableSortText(column, descending)
    return column .. ":" .. (descending and "desc" or "asc")
end

-- The table's columns left to right, each named by what it shows, with
-- its heading. The names come first, under the grouping's own heading.
local TABLE_COLUMN_ORDER = {
    { id = "name" }, { id = "started", label = "Started" }, { id = "work", label = "Work" },
    { id = "active", label = "Active" }, { id = "render", label = "Render" },
    { id = "idle", label = "Idle" }, { id = "away", label = "Away" },
}
-- The columns that can be left out of the table, which the Settings window
-- has a button for each of: all but the names and Work
local OPTIONAL_COLUMNS = {}
for _, column in ipairs(TABLE_COLUMN_ORDER) do
    if column.id ~= "name" and column.id ~= "work" then
        OPTIONAL_COLUMNS[#OPTIONAL_COLUMNS + 1] = column
    end
end

-- The columns the table has, left to right, and the headings over them.
-- shown says which of OPTIONAL_COLUMNS are wanted, by ID (the settings'
-- showColumns). Started is there only withStarted as well: for a grouping
-- whose rows have a first day.
local function tableColumns(nameHeading, withStarted, shown)
    shown = shown or {}
    local columns, headings = {}, {}
    for _, column in ipairs(TABLE_COLUMN_ORDER) do
        local there = column.id == "name" or column.id == "work" or shown[column.id] == true
        if column.id == "started" and not withStarted then
            there = false
        end
        if there then
            columns[#columns + 1] = column.id
            headings[#headings + 1] = column.label or nameHeading
        end
    end
    return columns, headings
end

-- A saved sort as its column and whether the largest comes first; the
-- grouping's own when nothing usable is saved. Only projects have a Started
-- column: a day started on the day it is, so there it is the name, and a
-- page has no start. columns, when given, are the ones the table has (see
-- tableColumns): a sort by one it has not is not usable.
local function tableSort(saved, groupId, columns)
    local function read(text)
        text = MENU_TABLE_SORT[text] or text
        local column, order = tostring(text or ""):match("^(%a+):(%a+)$")
        if not TABLE_SORT_COLUMNS[column] or (order ~= "asc" and order ~= "desc") then
            return nil
        end
        if column == "started" and groupId ~= "project" then
            if groupId ~= "day" then
                return nil
            end
            column = "name"
        end
        if columns then
            local there = false
            for _, shown in ipairs(columns) do
                there = there or shown == column
            end
            if not there then
                return nil
            end
        end
        return column, order == "desc"
    end
    local column, descending = read(saved)
    if not column then
        column, descending = read(DEFAULT_TABLE_SORT[groupId] or DEFAULT_TABLE_SORT.project)
    end
    return column, descending
end

-- Position of an entry in PERIODS, PERIOD_UNITS or REPORT_GROUPS; nil for an
-- unknown ID
local function indexOfId(list, id)
    for i, entry in ipairs(list) do
        if entry.id == id then
            return i
        end
    end
    return nil
end

-- What the rows of a grouping open into: wanted (a REPORT_LEVELS ID) when
-- the grouping can take it, the grouping's own choice otherwise. Returns the
-- level's ID.
local function levelUnder(groupId, wanted)
    local group = REPORT_GROUPS[1]
    for _, entry in ipairs(REPORT_GROUPS) do
        if entry.id == groupId then
            group = entry
        end
    end
    for _, level in ipairs(REPORT_LEVELS) do
        if level.id == wanted and level.id ~= group.id then
            return level.id
        end
    end
    return group.under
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

-- A day ("YYYY-MM-DD") as numbers: year, month, day. nil when it is not one.
local function dayParts(date)
    local year, month, day = tostring(date):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if not year then
        return nil
    end
    return tonumber(year), tonumber(month), tonumber(day)
end

-- Noon on a day, as a time. os.time normalizes days and months that run
-- over (day 0 is the last day of the month before); noon keeps clear of
-- daylight saving shifts.
local function noonOf(year, month, day)
    return os.time({ year = year, month = month, day = day, hour = 12 })
end

local function dayAt(year, month, day)
    return os.date("%Y-%m-%d", noonOf(year, month, day))
end

-- First and last day of the period of one unit (a PERIOD_UNITS ID) that
-- anchor lies in. Weeks run Monday to Sunday. "all" has no bounds and
-- returns nil, nil, and so does an anchor that is not a day.
local function unitRange(unit, anchor)
    local year, month, day = dayParts(anchor)
    if unit == "all" or not year then
        return nil, nil
    end
    if unit == "day" then
        return dayAt(year, month, day), dayAt(year, month, day)
    elseif unit == "month" then
        return dayAt(year, month, 1), dayAt(year, month + 1, 0)
    end
    local monday = day - (os.date("*t", noonOf(year, month, day)).wday + 5) % 7  -- wday: 1 is Sunday
    return dayAt(year, month, monday), dayAt(year, month, monday + 6)
end

-- A day in the period delta periods on from the one anchor lies in (-1: the
-- period before). "all" has nowhere to go and gives the anchor back.
local function stepAnchor(unit, anchor, delta)
    local year, month, day = dayParts(anchor)
    if unit == "all" or not year then
        return anchor
    end
    if unit == "day" then
        return dayAt(year, month, day + delta)
    elseif unit == "month" then
        return dayAt(year, month + delta, 1)
    end
    return dayAt(year, month, day + 7 * delta)
end

-- Two days as one line: "Mon 23 - Sun 29 Nov 2026", across two months
-- "Mon 30 Nov - Sun 6 Dec 2026", one day alone "Sun 29 Nov 2026". Across
-- two years the weekdays are left out, so that the line stays as short as
-- the others: "28 Dec 2026 - 3 Jan 2027". The dash is Core.GLYPHS.DASH.
local function spanLabel(fromDay, toDay, weekdays)
    local fromYear, fromMonth, fromDate = dayParts(fromDay)
    local toYear, toMonth, toDate = dayParts(toDay)
    if not fromYear or not toYear then
        return ""
    end
    if fromYear ~= toYear then
        weekdays = false
    end
    local function part(year, month, day, withMonth, withYear)
        local at = noonOf(year, month, day)
        return (weekdays and (os.date("%a", at) .. " ") or "") .. day
            .. (withMonth and (" " .. os.date("%b", at)) or "")
            .. (withYear and (" " .. year) or "")
    end
    if fromDay == toDay then
        return part(toYear, toMonth, toDate, true, true)
    end
    return part(fromYear, fromMonth, fromDate, fromMonth ~= toMonth or fromYear ~= toYear, fromYear ~= toYear)
        .. " " .. Core.GLYPHS.DASH .. " " .. part(toYear, toMonth, toDate, true, true)
end

-- The days a period covers, as the main window names them: a day and a week
-- with their weekdays, a month by its name ("November 2026"). For "all",
-- fromDay and toDay are the first and the last day with logged time, and
-- with none the label is "All time".
local function rangeLabel(unit, fromDay, toDay)
    if not dayParts(fromDay) or not dayParts(toDay) then
        return unit == "all" and "All time" or ""
    end
    if unit == "month" then
        return os.date("%B %Y", noonOf(dayParts(fromDay)))
    end
    return spanLabel(fromDay, toDay, unit ~= "all")
end

-- What follows "worked" beside the main window's total: "today", "this week",
-- "this month" for the period today lies in, "in total" for all time, and
-- the days themselves for a period that is over.
local function periodPhrase(unit, fromDay, toDay, today)
    if unit == "all" or not fromDay or not toDay then
        return "in total"
    end
    if today >= fromDay and today <= toDay then
        return unit == "day" and "today" or ("this " .. unit)
    end
    local label = rangeLabel(unit, fromDay, toDay)
    if unit == "day" then
        return "on " .. label
    elseif unit == "month" then
        return "in " .. label
    end
    return label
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

-- Read daily files into memory (file.text), for a job that must know it has
-- all of them before it writes or changes anything. Returns true, or nil and
-- an error that names the first file that could not be read.
local function readLogFiles(files)
    for _, file in ipairs(files) do
        if not file.text then
            local text, readErr = Core.readFile(file.path)
            if not text then
                return nil, "Could not read " .. file.path .. ": " .. tostring(readErr)
            end
            file.text = text
        end
    end
    return true, nil
end

-- Every data line of daily files, oldest file first. Each daily file opens
-- with its own header line, which is skipped. Returns the number of lines.
-- A file that cannot be read is never taken for an empty one: it stops the
-- pass, which returns nil and an error naming the file. With unread (a
-- list), the pass goes on instead and the file is noted there, as
-- { date, path, error }. A file read before (file.text, see readLogFiles)
-- is not read again.
local function eachLogRow(files, onLine, unread)
    local count = 0
    for _, file in ipairs(files) do
        local text, readErr = file.text, nil
        if not text then
            text, readErr = Core.readFile(file.path)
        end
        if not text then
            local problem = "Could not read " .. file.path .. ": " .. tostring(readErr)
            if not unread then
                return nil, problem
            end
            unread[#unread + 1] = { date = file.date, path = file.path, error = problem }
        else
            local isFirstLine = true
            for line in text:gmatch("[^\r\n]+") do
                local isHeader = isFirstLine and line:sub(1, 5) == "date,"
                isFirstLine = false
                if not isHeader then
                    count = count + 1
                    onLine(line)
                end
            end
        end
    end
    return count, nil
end

-- A report holds seconds per state in one cell per day, project, timeline
-- and page: the finest grain a view or an export needs, and small enough to
-- regroup at once.
local function newReport()
    return {
        cells = {}, byKey = {}, total = {},
        rows = 0,           -- time rows added
        days = 0,           -- daily files read
        unread = {},        -- daily files that could not be read: their time is missing (see eachLogRow)
        openSeconds = 0,    -- part of the total that is not in a daily file yet
        firstDay = nil,     -- the first and the last day with logged time (loadReport)
        lastDay = nil,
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
-- not in a daily file yet. Returns nil when there is none. start and finish
-- are its two ends: it lies inside one day but for an active span shortly
-- after midnight, which can reach back over it (see engineStep, step 6).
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
        date = Core.dayOf(start), seconds = lastT - start, state = span.state,
        project = span.project or "", timeline = span.timeline or "", page = span.page or "",
        start = start, finish = lastT,
    }
end

-- Add up the daily time files of a range of days (nil, nil: all of them),
-- plus the span still open, each day's part of it when that day falls
-- inside the range. A log folder that does not exist yet gives an empty
-- report. Returns the report or nil, error. Daily files that could not be
-- read are left out and listed in report.unread: the report is then short
-- of their time, and whoever shows it has to say so.
local function loadReport(outputDir, fromDay, toDay, journal)
    local report = newReport()
    if utils.directoryExists(outputDir) then
        local files, err = listLogFiles(outputDir, "time", fromDay, toDay)
        if not files then
            return nil, err
        end
        report.days = #files
        if #files > 0 then
            report.firstDay, report.lastDay = files[1].date, files[#files].date
        end
        local carryPage = pageCarrier()
        eachLogRow(files, function(line)
            addToReport(report, carryPage(Core.parseCsvLine(line)))
        end, report.unread)
    end
    local open = openSpan(journal)
    local from = open and open.start
    while open and from < open.finish do
        local to = math.min(open.finish, Core.nextMidnight(from))
        local date = Core.dayOf(from)
        if (not fromDay or date >= fromDay) and (not toDay or date <= toDay) then
            addSeconds(report, date, open.project, open.timeline, open.page, open.state, to - from)
            report.openSeconds = report.openSeconds + (to - from)
            if not report.firstDay or date < report.firstDay then
                report.firstDay = date
            end
            if not report.lastDay or date > report.lastDay then
                report.lastDay = date
            end
        end
        from = to
    end
    return report, nil
end

-- Whether the log folder holds any daily time file: false for a folder that
-- nothing was ever logged to, and for one that is not there
local function hasLoggedTime(outputDir)
    if not utils.directoryExists(outputDir) then
        return false
    end
    local files = listLogFiles(outputDir, "time", nil, nil)
    return files ~= nil and #files > 0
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
        local fields = Core.parseCsvLine(line)
        local date, state, project = fields[1], fields[5], fields[6] or ""
        if date and date ~= "" then
            seen[project] = seen[project] or date
            if not worked[project] and (state == "active" or state == "render") then
                worked[project] = date
            end
        end
    end, {})    -- a file that cannot be read is passed over: these days are a guide, the hours are not read here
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
    shown.firstDay, shown.lastDay = report.firstDay, report.lastDay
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

-- "2026-11-23" as "2026-11-23  Mon": the name of a day in the main window's
-- table, which sorts by text, so the day is written the way that sorts
local function dayLabel(date)
    local year, month, day = date:match("^(%d+)-(%d+)-(%d+)$")
    if not year then
        return date
    end
    return date .. "  " .. os.date("%a", os.time({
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

-- A part of a whole as text, for a line of the table: "62%", "<1%".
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

-- A report regrouped for the table of the main window. groupBy is a
-- REPORT_GROUPS ID, sortId a REPORT_SORTS ID (left out: the grouping's own,
-- DEFAULT_SORT). startDays, from projectStartDays, gives the projects their
-- real start; without it a row starts on its first day in the report. under
-- is what the rows open into, a REPORT_LEVELS ID (left out, or one the
-- grouping cannot take: the grouping's own, see levelUnder). Pages
-- underneath carry their share of the row's working time in their label
-- ("Edit  62%"). Timelines under anything but their project are named with
-- it ("Spring / Cut"), since two projects can each have a "Timeline 1".
-- Returns { rows = { { key, label, seconds, first, last, started,
-- children = { { key, label, seconds, kind } } } }, total = seconds }. kind
-- says what a line underneath stands for: "timeline", "page" or "project".
-- The level underneath always comes most worked first.
local function reportView(report, groupBy, sortId, startDays, under)
    local childKind = levelUnder(groupBy, under)
    local SEPARATOR = "\31"     -- between a project and its timeline in one key: in no name
    local function keysOf(cell)
        local key = cell.project
        if groupBy == "day" then
            key = cell.date
        elseif groupBy == "page" then
            key = cell.page
        end
        if childKind == "page" then
            return key, cell.page
        elseif childKind == "project" then
            return key, cell.project
        elseif groupBy == "project" then
            return key, cell.timeline
        end
        return key, cell.project .. SEPARATOR .. cell.timeline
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
            elseif childKind == "timeline" and groupBy ~= "project" then
                local project, timeline = child.key:match("^(.-)" .. SEPARATOR .. "(.*)$")
                child.label = (project ~= "" and project or EMPTY_NAMES.project) .. " / "
                    .. (timeline ~= "" and timeline or EMPTY_NAMES.timeline)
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

-- Rows in the order the table will sort them into, by a column of
-- TABLE_SORT_COLUMNS. The table is given its rows that way round, so that
-- it never shows them in another order first. Rows that are level keep the
-- order they came in, which is what the table does with them too. The
-- table compares what its cells say, so two times are level when they
-- read the same: cellText gives the text of a time in seconds. Names are
-- compared without their case, which comes close to how the table compares
-- them. Returns a new list.
local function sortedForTable(rows, column, descending, cellText)
    local keyed = {}
    for index, row in ipairs(rows) do
        local key, level
        if column == "name" then
            key = tostring(row.label or ""):lower()
        elseif column == "started" then
            key = tostring(row.started or "")
        else
            key = column == "work" and workSeconds(row.seconds) or row.seconds[column] or 0
            level = cellText and cellText(key)
        end
        keyed[index] = { row = row, key = key, level = level or key, index = index }
    end
    table.sort(keyed, function(a, b)
        if a.level ~= b.level then
            if descending then
                return a.key > b.key
            end
            return a.key < b.key
        end
        return a.index < b.index
    end)
    local sorted = {}
    for index, entry in ipairs(keyed) do
        sorted[index] = entry.row
    end
    return sorted
end

-- The working time of a report by where it was spent, for the main window's
-- bar: the active time on each Resolve page, the most first, and after the
-- pages every render as one part, whichever page it ran on. A page without
-- active time is left out. Only the first maxPages pages are named: the
-- ones after them are one part, "Other". A single page left over keeps its
-- name, since "Other" in its place would say less in the same room.
-- Returns { { label, seconds, kind = "page", "other" or "render" } }, at
-- most maxPages + 2 parts, which add up to the report's working time.
local function pageBreakdown(report, maxPages)
    local pages, byPage, render = {}, {}, 0
    for _, cell in ipairs(report.cells) do
        local active = cell.seconds.active or 0
        if active > 0 then
            local page = byPage[cell.page]
            if not page then
                page = { key = cell.page, seconds = 0 }
                byPage[cell.page] = page
                pages[#pages + 1] = page
            end
            page.seconds = page.seconds + active
        end
        render = render + (cell.seconds.render or 0)
    end
    table.sort(pages, function(a, b)
        if a.seconds ~= b.seconds then
            return a.seconds > b.seconds
        end
        return a.key < b.key
    end)

    local parts, other = {}, 0
    local named = #pages > maxPages + 1 and maxPages or #pages
    for index, page in ipairs(pages) do
        if index <= named then
            parts[#parts + 1] = { label = pageLabel(page.key), seconds = page.seconds, kind = "page" }
        else
            other = other + page.seconds
        end
    end
    if other > 0 then
        parts[#parts + 1] = { label = "Other", seconds = other, kind = "other" }
    end
    if render > 0 then
        parts[#parts + 1] = { label = "Render", seconds = render, kind = "render" }
    end
    return parts
end

-- Copy the rows of daily files into one file under a single header. onRow,
-- when given, sees every row as parsed fields. Returns the row count or
-- nil, error.
local function mergeLogFiles(files, header, outPath, onRow)
    local count
    local ok, err = Core.writeFileAtomic(outPath, function(out)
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
                onRow(Core.parseCsvLine(line))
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
-- Every daily file of the range is read before the first one changes: a
-- file that cannot be read would otherwise be passed over as if it held no
-- such rows, and the change would look done. A file is then written from
-- what was read of it, so a row that reached it since would be lost. Two
-- things stop the change before that can happen: onFile, when given, is
-- called before each file is worked on and returns false once the files are
-- no longer the caller's alone (the window's pause has ended, see
-- withLoggerPaused in dialog.lua); and a file that no longer reads as it did
-- is left as it is.
-- Returns { rows, renderRows, seconds = { state = seconds }, files, dir },
-- and an error as second value when it had to stop early: the counts then
-- say how far it got.
local function rewriteLoggedTime(outputDir, fromDay, toDay, targets, change, onFile)
    local result = { rows = 0, renderRows = 0, seconds = {}, files = 0,
        dir = utils.joinPath(outputDir, change.folder) }
    local kinds = {}
    for _, kind in ipairs({ "time", "renders" }) do
        local files, listErr = listLogFiles(outputDir, kind, fromDay, toDay)
        if not files then
            return result, listErr
        end
        local read, readErr = readLogFiles(files)
        if not read then
            return result, readErr
        end
        kinds[#kinds + 1] = { kind = kind, files = files }
    end
    local function unchanged(file)
        if Core.readFile(file.path) == file.text then
            return true, nil
        end
        return false, file.path .. " was changed by something else in the meantime"
    end
    for _, set in ipairs(kinds) do
        local kind = set.kind
        for _, file in ipairs(set.files) do
            if onFile and onFile() == false then
                return result, "the logger went back to logging before the change was done"
            end
            local header = kind == "time" and Core.TIME_HEADER or Core.RENDER_HEADER
            local lines, taken, takenSeconds = {}, {}, {}
            local isFirstLine = true
            for line in file.text:gmatch("[^\r\n]+") do
                if isFirstLine and line:sub(1, 5) == "date," then
                    header = line   -- the file's own header goes back as it was
                else
                    local fields = Core.parseCsvLine(line)
                    if isDeleteTarget(targets, fields, kind) then
                        taken[#taken + 1] = line
                        takenSeconds[#takenSeconds + 1] = { state = fields[5], seconds = tonumber(fields[4]) or 0 }
                        if change.project then
                            fields[6] = change.project
                            lines[#lines + 1] = Core.csvLine(fields)
                        end
                    else
                        lines[#lines + 1] = line
                    end
                end
                isFirstLine = false
            end

            if #taken > 0 then
                -- Asked twice: before anything of this file is touched, and
                -- again right before it is replaced
                local same, changedErr = unchanged(file)
                if not same then
                    return result, changedErr
                end
                utils.createDirectory(result.dir)
                local keptPath = utils.joinPath(result.dir, file.date .. "_" .. kind .. ".csv")
                local copied, copyErr = Core.appendCsv(keptPath, header, table.concat(taken, "\n"))
                if not copied then
                    return result, copyErr
                end
                same, changedErr = unchanged(file)
                if not same then
                    return result, changedErr
                end
                local rewritten, rewriteErr
                if #lines == 0 then
                    rewritten, rewriteErr = os.remove(file.path)
                else
                    rewritten, rewriteErr = Core.writeFileAtomic(file.path,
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
local function deleteLoggedTime(outputDir, fromDay, toDay, targets, onFile)
    return rewriteLoggedTime(outputDir, fromDay, toDay, targets, { folder = CONFIG.DELETED_FOLDER }, onFile)
end

-- Put every row of some projects under one project name, in all daily
-- files. Rows that already carry the name are left alone; the others are
-- kept, as they were, in the Merged folder.
local function mergeLoggedTime(outputDir, projects, name, onFile)
    local targets = { projects = {}, timelines = {} }
    for _, project in ipairs(projects) do
        if project ~= name then
            targets.projects[project] = true
        end
    end
    return rewriteLoggedTime(outputDir, nil, nil, targets, { folder = CONFIG.MERGED_FOLDER, project = name }, onFile)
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
            local fields = Core.parseCsvLine(line)
            local project = fields[6] or ""
            if fields[1] and fields[1] ~= "" and wanted[project] then
                latest = project
            end
        end, {})    -- a file that cannot be read is passed over: this only fills in a name to start from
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
-- The page is written as the main window shows it ("Edit"); none stays empty.
local function summaryCsv(report)
    table.sort(report.cells, function(a, b)
        if a.date ~= b.date then return a.date < b.date end
        if a.project ~= b.project then return a.project < b.project end
        if a.timeline ~= b.timeline then return a.timeline < b.timeline end
        return a.page < b.page
    end)
    local lines = { Core.SUMMARY_HEADER }
    for _, cell in ipairs(report.cells) do
        local s = cell.seconds
        lines[#lines + 1] = Core.csvLine({
            cell.date, cell.project, cell.timeline, cell.page ~= "" and pageLabel(cell.page) or "",
            hoursText(s.active), hoursText(s.render), hoursText(s.idle), hoursText(s.away),
        })
    end
    return table.concat(lines, "\n") .. "\n"
end

-- The daily files an export of a range of days reads (nil, nil: all of
-- them). Returns { fromDay, toDay, time = files, renders = files }, or nil,
-- error when there is nothing to export.
local function exportSources(outputDir, fromDay, toDay)
    if not utils.directoryExists(outputDir) then
        return nil, "No time has been logged yet."
    end
    local timeFiles, err = listLogFiles(outputDir, "time", fromDay, toDay)
    if not timeFiles then
        return nil, err
    end
    if #timeFiles == 0 then
        return nil, "No time was logged in that period."
    end
    local renderFiles, renderErr = listLogFiles(outputDir, "renders", fromDay, toDay)
    if not renderFiles then
        return nil, renderErr
    end
    return { fromDay = fromDay, toDay = toDay, time = timeFiles, renders = renderFiles }, nil
end

-- What an export of a range of days would hold, for the Export dialog:
-- { from, to, days, projects, total = { state = seconds }, renders = <daily
-- render files> }, or nil, error when there is nothing to export. Read from
-- the daily files only, as the export is, so it matches the exported files.
-- A daily file that cannot be read gives nil, the error and "unreadable":
-- there is time, and it cannot be exported as things are.
local function exportPreview(outputDir, fromDay, toDay)
    local sources, err = exportSources(outputDir, fromDay, toDay)
    if not sources then
        return nil, err
    end
    local report = newReport()
    local rows, readErr = eachLogRow(sources.time, function(line)
        addToReport(report, Core.parseCsvLine(line))
    end)
    if not rows then
        return nil, readErr, "unreadable"
    end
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

-- Write the export files for a range of days (nil, nil: every day) into
-- exportDir; a later export of the same range into the same folder replaces
-- them. Only rows already in the daily files are exported, so the summary
-- always adds up to the rows file. files says which to write:
-- { summary, timeRows, renderRows }, each true or false; left out, all
-- three. The render rows are never written for a range without renders.
-- Returns { dir, from, to, days, files, summary, timeRows, renderRows } or
-- nil, error. summary is the report of the range, written or not.
local function runExport(outputDir, exportDir, fromDay, toDay, files)
    local sources, err = exportSources(outputDir, fromDay, toDay)
    if not sources then
        return nil, err
    end
    local wanted = files or { summary = true, timeRows = true, renderRows = true }
    local timeFiles, renderFiles = sources.time, sources.renders
    local writeRenders = wanted.renderRows and #renderFiles > 0
    if not (wanted.summary or wanted.timeRows or writeRenders) then
        return nil, "No file was chosen to export."
    end

    -- Every daily file is read before anything is written. One that cannot
    -- be read stops the export here, with the file named and an earlier
    -- export of the period still whole: an export short of a day would look
    -- like any other.
    local read, readErr = readLogFiles(timeFiles)
    if read and writeRenders then
        read, readErr = readLogFiles(renderFiles)
    end
    if not read then
        return nil, readErr
    end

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
        files = {},
        summary = newReport(),
        timeRows = 0,
        renderRows = 0,
    }

    -- The rows file holds the rows as they were logged; the summary counts
    -- a row without a page on the page before it, as the main window does
    local carryPage = pageCarrier()
    local function addToSummary(fields)
        addToReport(result.summary, carryPage(fields))
    end
    local rows, writeErr
    if wanted.timeRows then
        rows, writeErr = mergeLogFiles(timeFiles, Core.TIME_HEADER, utils.joinPath(exportDir, names.timeRows),
            addToSummary)
        if not rows then
            return nil, writeErr
        end
        result.timeRows = rows
    else
        eachLogRow(timeFiles, function(line)
            addToSummary(Core.parseCsvLine(line))
        end)
    end

    if wanted.summary then
        local ok
        ok, writeErr = Core.writeFileAtomic(utils.joinPath(exportDir, names.summary), summaryCsv(result.summary))
        if not ok then
            return nil, writeErr
        end
        result.files[#result.files + 1] = names.summary
    end
    if wanted.timeRows then
        result.files[#result.files + 1] = names.timeRows
    end

    if writeRenders then
        rows, writeErr = mergeLogFiles(renderFiles, Core.RENDER_HEADER, utils.joinPath(exportDir, names.renderRows))
        if not rows then
            return nil, writeErr
        end
        result.renderRows = rows
        result.files[#result.files + 1] = names.renderRows
    end
    return result, nil
end

-- Hours per project for the console, the most worked-on project first
local function printExportResult(label, result)
    local function duration(seconds)
        return (seconds or 0) > 0 and Core.formatDuration(seconds) or "-"
    end
    local view = reportView(result.summary, "project")

    print(string.format("%s: %s to %s, %d day(s) with logged time",
        label, result.from, result.to, result.days))
    local rowFormat = "  %-36s %10s active %10s render"
    for _, row in ipairs(view.rows) do
        print(string.format(rowFormat, Core.shortenMiddle(row.label, 36),
            duration(row.seconds.active), duration(row.seconds.render)))
    end
    print(string.format(rowFormat, "Total", duration(view.total.active), duration(view.total.render)))
    utils.printSuccess(#result.files .. (#result.files == 1 and " file" or " files") .. " written to " .. result.dir)
    for _, name in ipairs(result.files) do
        print("  " .. name)
    end
end

-- ============================================================================
-- EXPORTS
-- ============================================================================

return {
    PERIODS = PERIODS,
    DEFAULT_PERIOD = DEFAULT_PERIOD,
    PERIOD_UNITS = PERIOD_UNITS,
    DEFAULT_UNIT = DEFAULT_UNIT,
    REPORT_GROUPS = REPORT_GROUPS,
    DEFAULT_GROUP = DEFAULT_GROUP,
    REPORT_LEVELS = REPORT_LEVELS,
    levelUnder = levelUnder,
    REPORT_SORTS = REPORT_SORTS,
    DEFAULT_SORT = DEFAULT_SORT,
    tableSort = tableSort,
    tableSortText = tableSortText,
    tableColumns = tableColumns,
    OPTIONAL_COLUMNS = OPTIONAL_COLUMNS,
    indexOfId = indexOfId,
    periodRange = periodRange,
    unitRange = unitRange,
    stepAnchor = stepAnchor,
    rangeLabel = rangeLabel,
    periodPhrase = periodPhrase,
    newReport = newReport,
    openSpan = openSpan,
    loadReport = loadReport,
    hasLoggedTime = hasLoggedTime,
    listLogFiles = listLogFiles,
    projectStartDays = projectStartDays,
    workSeconds = workSeconds,
    hideSmallProjects = hideSmallProjects,
    dayLabel = dayLabel,
    shortDayLabel = shortDayLabel,
    reportView = reportView,
    foldRows = foldRows,
    sortedForTable = sortedForTable,
    pageBreakdown = pageBreakdown,
    deleteLoggedTime = deleteLoggedTime,
    mergeLoggedTime = mergeLoggedTime,
    latestProject = latestProject,
    loggedSeconds = loggedSeconds,
    exportSources = exportSources,
    exportPreview = exportPreview,
    defaultExportDir = defaultExportDir,
    runExport = runExport,
    printExportResult = printExportResult,

    -- For the self-test only
    addSeconds = addSeconds,
    addToReport = addToReport,
    pageCarrier = pageCarrier,
    pageLabel = pageLabel,
    shareText = shareText,
    deletedDir = deletedDir,
    isDeleteTarget = isDeleteTarget,
    mergedDir = mergedDir,
    summaryCsv = summaryCsv,
}
