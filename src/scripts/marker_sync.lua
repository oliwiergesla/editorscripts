local SCRIPT_INFO = {
    NAME = "Marker Sync",
    VERSION = "1.0.5",
    MIN_RESOLVE = "20.0",
}

-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla / EditorScripts

--[[

    Marker Sync

    Synchronize markers between timelines with advanced options for conflict resolution
    and frame rate conversion.

    Features:
        - Copy all markers from a single source timeline
        - Paste or overwrite markers to multiple destination timelines
        - Handle frame rate differences between timelines
        - Resolve marker conflicts at the same frame position

    Usage:
        1. Run the script to open the persistent Marker Sync window
        2. Select a single timeline in the Media Pool
        3. Click "Copy Markers" to copy all markers from that timeline
        4. Select one or more destination timelines
        5. Choose conflict resolution and frame rate conversion options
        6. Click "Paste Markers" to add or "Overwrite Markers" to replace

--]]

local utils = require("ResolveKit")
local STYLES, COLORS = utils.STYLES, utils.COLORS

-- ============================================================================
-- CONFIGURATION
-- ============================================================================

local CONFIG = {
    -- Dialog window dimensions
    DIALOG_WIDTH = 420,
    DIALOG_FALLBACK_HEIGHT = 330,  -- only used if fitDialogHeight fails

    -- Conflict resolution modes
    CONFLICT_MODES = {
        "Skip existing markers",
        "Overwrite existing"
    },

    -- Frame rate conversion modes
    FRAME_CONVERSION = {
        "Preserve time position",
        "Keep frame numbers"
    }
}


-- ============================================================================
-- MODULE-LEVEL STORAGE
-- ============================================================================

-- Store copied markers between operations
local copiedMarkers = nil
local sourceFrameRate = nil

-- Session statistics
local sessionStats = {
    copiesPerformed = 0,
    timelinesProcessed = 0,
    markersAdded = 0,
    markersSkipped = 0,
    markersOverwritten = 0,
    markersDeleted = 0
}

-- ============================================================================
-- FRAME RATE CONVERSION
-- ============================================================================

-- Marker frame IDs are offsets from the start of each timeline. Convert both
-- endpoints of a range so its duration stays in step with its start.
-- A marker that cannot be pasted is left out and counted: one that starts
-- outside the destination (Resolve accepts frames past the end, where the
-- marker is invisible), one with no name (AddMarker refuses it), and one that
-- lands on a frame an earlier marker already took after conversion. A range
-- that starts inside the destination but runs past its end is shortened.
local function planMarkers(source, ratio, length)
    local frames = {}
    for frame in pairs(source) do frames[#frames + 1] = frame end
    table.sort(frames)
    local planned, occupied, rejected = {}, {}, 0
    for _, frame in ipairs(frames) do
        local marker = source[frame]
        local duration = tonumber(marker.duration) or 1
        local first = math.floor(frame * ratio + 0.5)
        -- A plain marker (one frame) stays one frame at any frame rate; only
        -- a range is scaled, or a doubled rate would turn every marker into one
        local last = first + 1
        if duration > 1 then
            last = math.min(length, math.floor((frame + duration) * ratio + 0.5))
            last = math.max(first + 1, last)
        end
        if first < 0 or first >= length or duration < 1 or occupied[first]
                or not marker.name or marker.name == "" then
            rejected = rejected + 1
        else
            occupied[first] = true
            planned[#planned + 1] = {frame = first, duration = last - first, marker = marker}
        end
    end
    return planned, rejected
end

-- ============================================================================
-- MARKER OPERATIONS
-- ============================================================================

-- Add one marker. AddMarker rejects by RETURNING false (occupied frame, empty
-- name), not by erroring - check both.
local function addMarker(timeline, frame, data, duration)
    local ok, added = pcall(timeline.AddMarker, timeline, frame, data.color or "Red",
        data.name, data.note or "", duration or data.duration or 1, data.customData or "")
    return ok and added
end

-- True when two marker records describe the same marker
local function sameMarker(a, b)
    return a.name == b.name
        and (a.note or "") == (b.note or "")
        and a.color == b.color
        and (tonumber(a.duration) or 1) == (tonumber(b.duration) or 1)
        and (a.customData or "") == (b.customData or "")
end

-- Make the timeline's markers equal the snapshot `original` again: take off
-- every marker that is not in it or differs from it, put back what is
-- missing, then read the timeline once more. The verdict comes from that
-- last read, never from what the delete and add calls answered: a marker
-- left on an original frame is not the original marker.
-- Returns: true, or false plus the sorted frames that are still not as they
-- were, the number of markers left that are not the snapshot's, and the
-- number of the snapshot's markers that are missing or changed. When the
-- timeline cannot be read at all: false and nothing else.
local function restoreMarkers(timeline, original)
    local current = timeline:GetMarkers()
    if not current then
        return false
    end
    for frame, data in pairs(current) do
        if not original[frame] or not sameMarker(data, original[frame]) then
            pcall(timeline.DeleteMarkerAtFrame, timeline, frame)
        end
    end

    current = timeline:GetMarkers() or {}
    for frame, data in pairs(original) do
        if not current[frame] then
            addMarker(timeline, frame, data)
        end
    end

    current = timeline:GetMarkers()
    if not current then
        return false
    end
    local wrong, left, lost = {}, 0, 0
    for frame, data in pairs(original) do
        if not current[frame] then
            wrong[#wrong + 1] = frame
            lost = lost + 1
        elseif not sameMarker(current[frame], data) then
            wrong[#wrong + 1] = frame
            lost = lost + 1
            left = left + 1
        end
    end
    for frame in pairs(current) do
        if not original[frame] then
            wrong[#wrong + 1] = frame
            left = left + 1
        end
    end
    table.sort(wrong)
    return #wrong == 0, wrong, left, lost
end

-- List marker frames for a message, the first `limit` of them
local function frameList(frames, limit)
    local shown = {}
    for i = 1, math.min(#frames, limit) do
        shown[i] = tostring(frames[i])
    end
    return table.concat(shown, ", ") .. (#frames > limit and ", ..." or "")
end

-- Restore the snapshot after a failed overwrite, say in the console how it
-- went, and make the counters say what is on the timeline now. When the
-- timeline is not as it was, `stats.unrestored` is set: the frames that
-- differ, or an empty list when the timeline could not be read to check.
local function rollBack(timeline, original, stats, what)
    local restored, wrong, left, lost = restoreMarkers(timeline, original)
    if restored then
        utils.printError(what .. "; the existing markers were put back")
        stats.added, stats.deleted = 0, 0
        return
    end
    if not wrong then
        stats.unrestored = {}
        utils.printError(what .. ", and the timeline's markers could not be read to check them")
        return
    end
    stats.unrestored = wrong
    stats.added, stats.deleted = left, lost
    utils.printError(string.format(
        "%s, and the existing markers could NOT all be put back. %d marker frame(s) differ from before: %s",
        what, #wrong, frameList(wrong, 20)))
end

-- Process markers for a single timeline
local function processTimelineMarkers(timeline, source, overwrite, conflictMode, conversion, srcRate)
    local stats = {added = 0, skipped = 0, overwritten = 0, deleted = 0, errors = 0}

    -- Frame-rate ratio for "Preserve Time Position"; 1 keeps the frame numbers
    local ratio = 1
    if conversion == "TIME" then
        local destRate = tonumber(timeline:GetSetting("timelineFrameRate"))
        srcRate = tonumber(srcRate)
        if not destRate or destRate <= 0 or not srcRate or srcRate <= 0 then
            stats.errors = 1
            utils.printError("Could not read marker frame rates")
            return stats
        end
        ratio = destRate / srcRate
    end

    local original = timeline:GetMarkers()
    local start, finish = timeline:GetStartFrame(), timeline:GetEndFrame()
    if not original or not start or not finish then
        stats.errors = 1
        utils.printError("Could not read destination markers or timeline bounds")
        return stats
    end

    -- Work out every destination frame BEFORE touching the timeline, so an
    -- overwrite never clears markers it has nothing to replace them with
    local planned, rejected = planMarkers(source, ratio, finish - start)
    stats.errors = rejected
    if rejected > 0 then
        utils.printWarning(string.format(
            "%s: %d marker(s) not pasted (past the end of the timeline, no name, or same frame after conversion)",
            timeline:GetName() or "Timeline", rejected))
    end
    if overwrite and #planned == 0 then
        utils.printWarning("Overwrite skipped, existing markers kept")
        return stats
    end

    -- Clear existing markers if overwrite mode
    if overwrite and next(original) then
        local ok, cleared = pcall(timeline.DeleteMarkersByColor, timeline, "All")
        if not ok or not cleared then
            stats.errors = stats.errors + 1
            -- A clear that failed may still have removed some
            rollBack(timeline, original, stats, "Could not clear the existing markers")
            return stats
        end
        stats.deleted = utils.countMarkers(original)
    end

    for _, entry in ipairs(planned) do
        local frame = entry.frame
        -- After an overwrite's clear the timeline is empty: nothing can conflict
        local existing = not overwrite and original[frame]

        if existing then
            if conflictMode == "SKIP" then
                stats.skipped = stats.skipped + 1
                goto continue
            end
            -- Replace: the frame has to be free before AddMarker accepts it
            local ok, removed = pcall(timeline.DeleteMarkerAtFrame, timeline, frame)
            if not ok or not removed then
                stats.errors = stats.errors + 1
                goto continue
            end
        end

        if addMarker(timeline, frame, entry.marker, entry.duration) then
            stats.added = stats.added + 1
            if existing then
                stats.overwritten = stats.overwritten + 1
            end
        elseif overwrite then
            -- Resolve refused a marker that passed the checks above: take the
            -- new markers off and put the old ones back, rather than leave
            -- the timeline half replaced
            rollBack(timeline, original, stats, "Overwrite failed while adding markers")
            stats.errors = stats.errors + 1
            return stats
        else
            stats.errors = stats.errors + 1
            -- The marker this one was replacing is already deleted: put it back
            if existing and not addMarker(timeline, frame, existing) then
                utils.printError(string.format("  Lost marker at frame %d: %s", frame, tostring(existing.name)))
            end
        end

        ::continue::
    end

    return stats
end

-- ============================================================================
-- COPY MARKERS FUNCTION
-- ============================================================================

local function copyMarkersFromSelection(project, mediaPool, ui, dispatcher)
    -- Refresh selection
    local selected = utils.requireSelectedTimelines(project, mediaPool, ui, dispatcher,
        "No timeline selected.\nSelect a single timeline to copy markers from.")
    if not selected then
        return nil, 0
    end

    -- Validate single selection
    if #selected > 1 then
        utils.printError("Error: Select only ONE timeline to copy from")
        return nil, #selected
    end

    local timeline = selected[1].timeline
    local timelineName = selected[1].name

    -- Get markers from timeline
    local markers = timeline:GetMarkers()

    -- Check if timeline has markers
    if not markers or next(markers) == nil then
        utils.printError("Error: Timeline has no markers")
        return nil, #selected
    end

    local markerCount = utils.countMarkers(markers)

    -- Store in module variables
    copiedMarkers = markers
    sourceFrameRate = timeline:GetSetting("timelineFrameRate")

    -- Update session stats
    sessionStats.copiesPerformed = sessionStats.copiesPerformed + 1

    -- Console output
    utils.printSuccess(string.format("Copied %d markers from: %s", markerCount, timelineName))

    return selected, #selected
end

-- ============================================================================
-- PASTE/OVERWRITE MARKERS FUNCTION
-- ============================================================================

local function pasteMarkersToSelection(project, mediaPool, ui, dispatcher, overwriteMode,
                                      conflictSetting, frameConversionSetting)
    -- Check if markers have been copied
    if not copiedMarkers then
        utils.printError("Error: No markers copied. Copy markers first.")
        utils.showErrorDialog(ui, dispatcher,
            "No markers copied.\nCopy markers from a timeline first.",
            "No Markers Copied")
        return nil, 0
    end

    -- Refresh selection
    local selected = utils.requireSelectedTimelines(project, mediaPool, ui, dispatcher,
        "No timelines selected.\nSelect one or more timelines to paste markers to.")
    if not selected then
        return nil, 0
    end

    -- Determine conflict mode from setting (compare against first option in array)
    local conflictMode = conflictSetting == CONFIG.CONFLICT_MODES[1] and "SKIP" or "OVERWRITE"
    local frameConversion = frameConversionSetting == CONFIG.FRAME_CONVERSION[1] and "TIME" or "FRAME"

    local totalStats = {
        added = 0,
        skipped = 0,
        overwritten = 0,
        deleted = 0,
        errors = 0
    }

    -- Create progress window for batch operation
    local progress = utils.createProgressWindow(ui, dispatcher, {
        title = overwriteMode and "Overwriting Markers" or "Pasting Markers",
        totalItems = #selected
    })

    -- Timelines a failed overwrite could not put back as they were
    local unrestored = {}

    if progress then progress.show() end
    for i, item in ipairs(selected) do
        local timeline = item.timeline
        local timelineName = item.name

        -- Update progress before processing
        if progress then progress.update(i, timelineName, string.format('[%d/%d] %s', i, #selected, timelineName)) end

        -- No UI switching needed - AddMarker, GetMarkers, and DeleteMarkerAtFrame
        -- all work directly on timeline objects without setCurrentTimeline

        -- Process the timeline
        local stats = processTimelineMarkers(
            timeline, copiedMarkers, overwriteMode, conflictMode, frameConversion,
            sourceFrameRate
        )

        -- Accumulate stats
        totalStats.added = totalStats.added + stats.added
        totalStats.skipped = totalStats.skipped + stats.skipped
        totalStats.overwritten = totalStats.overwritten + stats.overwritten
        totalStats.deleted = totalStats.deleted + stats.deleted
        totalStats.errors = totalStats.errors + stats.errors
        if stats.unrestored then
            unrestored[#unrestored + 1] = { name = timelineName, frames = stats.unrestored }
        end

        -- Update progress with result
        local resultMsg = utils.statusLine(stats.errors > 0 and "WARN" or "OK", string.format('Added: %d | Skipped: %d | Errors: %d',
                                      stats.added, stats.skipped, stats.errors))
        if progress then progress.update(i, timelineName, resultMsg) end
    end

    if progress then
        -- Final update
        local completeMsg = string.format('Complete: Added: %d | Skipped: %d | Errors: %d',
                                        totalStats.added, totalStats.skipped, totalStats.errors)
        progress.update(#selected, 'Complete!', completeMsg, true)
        utils.sleep(2)
        progress.hide()
    end

    -- There is no undo for this, so it is said on screen as well
    if #unrestored > 0 then
        local lines = {}
        for i = 1, math.min(#unrestored, 6) do
            local entry = unrestored[i]
            lines[i] = #entry.frames > 0
                and string.format("%s (frames %s)", entry.name, frameList(entry.frames, 8))
                or entry.name
        end
        if #unrestored > 6 then
            lines[#lines + 1] = string.format("and %d more", #unrestored - 6)
        end
        utils.showErrorDialog(ui, dispatcher,
            "The overwrite failed and the markers that were there could not all be put back:\n\n"
                .. table.concat(lines, "\n")
                .. "\n\nCheck these timelines. The Console has the details.",
            "Markers Not Restored")
    end

    -- Update session stats
    sessionStats.timelinesProcessed = sessionStats.timelinesProcessed + #selected
    sessionStats.markersAdded = sessionStats.markersAdded + totalStats.added
    sessionStats.markersSkipped = sessionStats.markersSkipped + totalStats.skipped
    sessionStats.markersOverwritten = sessionStats.markersOverwritten + totalStats.overwritten
    sessionStats.markersDeleted = sessionStats.markersDeleted + totalStats.deleted

    -- Console output
    local operation = overwriteMode and "Overwrote" or "Pasted"
    local report = totalStats.errors > 0 and utils.printWarning or utils.printSuccess
    report(string.format("%s markers to %d timeline(s), %d error(s)", operation, #selected, totalStats.errors))
    if overwriteMode then
        print(string.format("  Deleted: %d | Added: %d | Errors: %d",
                           totalStats.deleted, totalStats.added, totalStats.errors))
    else
        print(string.format("  Added: %d | Skipped: %d | Overwritten: %d | Errors: %d",
                           totalStats.added, totalStats.skipped, totalStats.overwritten, totalStats.errors))
    end

    return selected, #selected
end

-- ============================================================================
-- BUILD UI DIALOG
-- ============================================================================

local function buildMarkerSyncDialog(ui, dispatcher)
    -- Create dialog window (don't use Geometry for auto-centering)
    local dialog = dispatcher:AddWindow({
        ID = "MarkerSyncDialog",
        WindowTitle = SCRIPT_INFO.NAME,
        WindowFlags = utils.getDialogFlags(),
        StyleSheet = STYLES.WINDOW,
    }, ui:VGroup{
        ID = 'DialogContent',
        MinimumSize = {CONFIG.DIALOG_WIDTH, 0},
        MaximumSize = {CONFIG.DIALOG_WIDTH, 16777215},  -- width pinned, height auto (fitDialogHeight)
        Spacing = 0,

        ui:HGroup{
            ID = 'MainContent',
            Weight = 0,
            Spacing = 0,
            ui:HGap(28),  -- Left padding

            ui:VGroup{
                ID = 'root',

                ui:VGap(28),

                -- On Conflict dropdown
                ui:HGroup{
                    Weight = 0,
                    ui:Label{
                        Text = "On Conflict:",
                        Font = ui:Font{PixelSize = 12},
                        MinimumSize = {110, 20},
                    },
                    ui:ComboBox{
                        ID = "ConflictCombo",
                        MinimumSize = {220, 33},
                    },
                },

                ui:VGap(3),

                -- Frame Rate Conversion dropdown
                ui:HGroup{
                    Weight = 0,
                    ui:Label{
                        Text = "Frame Rate\nConversion:",
                        Font = ui:Font{PixelSize = 12},
                        MinimumSize = {110, 20},
                    },
                    ui:ComboBox{
                        ID = "FrameRateCombo",
                        MinimumSize = {220, 33},
                    },
                },

                ui:VGap(28),

                -- Copy Markers button (full width)
                ui:Button{
                    ID = "CopyButton",
                    Text = "Copy Markers",
                    MinimumSize = {330, 45},
                    Font = ui:Font{ PixelSize = 12 },
                    StyleSheet = STYLES.BUTTON_PRIMARY,
                },

                ui:VGap(3),

                -- Paste and Overwrite buttons (side by side)
                ui:HGroup{
                    Weight = 0,
                    ui:Button{
                        ID = "PasteButton",
                        Text = "Paste Markers",
                        MinimumSize = {160, 45},
                        Font = ui:Font{ PixelSize = 12 },
                        StyleSheet = STYLES.BUTTON_SECONDARY,
                    },
                    ui:HGap(3),
                    ui:Button{
                        ID = "OverwriteButton",
                        Text = "Overwrite Markers",
                        MinimumSize = {160, 45},
                        Font = ui:Font{ PixelSize = 12 },
                        StyleSheet = STYLES.BUTTON_SECONDARY,
                    },
                },

                ui:VGap(28),
            },  -- closes root VGroup

            ui:HGap(28),  -- Right padding
        },  -- closes MainContent HGroup

        ui:VGap(0, 1),  -- stretch absorbs surplus height, pins footer to bottom

        -- Footer
        utils.createFooter(ui, {
            scriptName = SCRIPT_INFO.NAME,
            version = SCRIPT_INFO.VERSION,
        }),
    })  -- closes DialogContent VGroup

    utils.applyDialogPlatformAttributes(dialog)

    -- Auto-size height to content; set before Show so auto-centering still works
    if not utils.fitDialogHeight(dialog, CONFIG.DIALOG_WIDTH) then
        dialog:Resize({CONFIG.DIALOG_WIDTH, CONFIG.DIALOG_FALLBACK_HEIGHT})
    end

    -- Get UI elements
    local conflictCombo = dialog:Find("ConflictCombo")
    local frameRateCombo = dialog:Find("FrameRateCombo")

    -- Populate combo boxes
    conflictCombo:AddItems(CONFIG.CONFLICT_MODES)
    conflictCombo.CurrentIndex = 0  -- Default to first option

    frameRateCombo:AddItems(CONFIG.FRAME_CONVERSION)
    frameRateCombo.CurrentIndex = 0  -- Default to first option

    -- Return dialog and getter functions for current settings
    return {
        dialog = dialog,
        getConflictSetting = function()
            return CONFIG.CONFLICT_MODES[conflictCombo.CurrentIndex + 1]
        end,
        getFrameRateSetting = function()
            return CONFIG.FRAME_CONVERSION[frameRateCombo.CurrentIndex + 1]
        end
    }
end

-- ============================================================================
-- MAIN SCRIPT
-- ============================================================================

print("\n")
utils.printHeader(SCRIPT_INFO.NAME .. " v" .. SCRIPT_INFO.VERSION)

-- Initialize Resolve with UI
local ctx, err = utils.initializeWithUI(SCRIPT_INFO)
if not ctx then
    utils.printError(err)
    utils.printSeparator("=", 70)
    print()
    return
end

local ui = ctx.ui
local dispatcher = ctx.dispatcher

utils.printSuccess("Connected to DaVinci Resolve")
utils.printSuccess("Project: " .. ctx.project:GetName())

-- The window stays open across a project switch: every action works on the
-- project that is open now, never on the one the script was started in.
-- Returns: project, mediaPool, or nil after saying on screen that none is open
local function openProject()
    local project, mediaPool = utils.refreshProject(ctx)
    if not project then
        utils.printError(mediaPool or "No project is open")
        utils.showErrorDialog(ui, dispatcher,
            "No project is open.\nOpen a project and try again.", "No Project Open")
        return nil
    end
    return project, mediaPool
end

-- Create dialog
local dialogResult = buildMarkerSyncDialog(ui, dispatcher)
local dialog = dialogResult.dialog

-- Operation bodies (run via runWithDialogBusy so the dialog greys out and
-- drops clicks while the Resolve API work runs)
local function doCopy()
    print()
    utils.printSeparator("-", 50)
    print("COPY MARKERS")

    local project, mediaPool = openProject()
    if not project then
        return
    end

    -- Check selection directly in handler (dialogs only work from here)
    local selected = utils.requireSelectedTimelines(project, mediaPool, ui, dispatcher,
        "No timeline selected.\nSelect a single timeline to copy markers from.")
    if not selected then
        return
    end

    copyMarkersFromSelection(project, mediaPool, ui, dispatcher)
end

local function doPaste()
    print()
    utils.printSeparator("-", 50)
    print("PASTE MARKERS")

    local project, mediaPool = openProject()
    if not project then
        return
    end

    -- Check if markers have been copied first (dialogs only work from handler)
    if not copiedMarkers then
        utils.printError("Error: No markers copied. Copy markers first.")
        utils.showErrorDialog(ui, dispatcher,
            "No markers copied.\nCopy markers from a timeline first.",
            "No Markers Copied")
        return
    end

    -- Check selection directly in handler
    local selected = utils.requireSelectedTimelines(project, mediaPool, ui, dispatcher,
        "No timelines selected.\nSelect one or more timelines to paste markers to.")
    if not selected then
        return
    end

    local conflictSetting = dialogResult.getConflictSetting()
    local frameRateSetting = dialogResult.getFrameRateSetting()
    pasteMarkersToSelection(project, mediaPool, ui, dispatcher, false,
                           conflictSetting, frameRateSetting)
end

local function doOverwrite()
    print()
    utils.printSeparator("-", 50)
    print("OVERWRITE MARKERS")

    local project, mediaPool = openProject()
    if not project then
        return
    end

    -- Check if markers have been copied first
    if not copiedMarkers then
        utils.printError("Error: No markers copied. Copy markers first.")
        utils.showErrorDialog(ui, dispatcher,
            "No markers copied.\nCopy markers from a timeline first.",
            "No Markers Copied")
        return
    end

    local conflictSetting = dialogResult.getConflictSetting()
    local frameRateSetting = dialogResult.getFrameRateSetting()
    pasteMarkersToSelection(project, mediaPool, ui, dispatcher, true,
                           conflictSetting, frameRateSetting)
end

-- Event handlers
function dialog.On.CopyButton.Clicked()
    utils.runWithDialogBusy(dialog, doCopy)
end

function dialog.On.PasteButton.Clicked()
    utils.runWithDialogBusy(dialog, doPaste)
end

function dialog.On.OverwriteButton.Clicked()
    utils.runWithDialogBusy(dialog, doOverwrite)
end

function dialog.On.MarkerSyncDialog.Close()
    dispatcher:ExitLoop()
end

-- Show dialog and run event loop
dialog:RecalcLayout()
utils.centerDialogOnScreen(dialog, ui, dispatcher)
dialog:Show()
dispatcher:RunLoop()
dialog:Hide()

-- Final Summary
if sessionStats.copiesPerformed > 0 or sessionStats.timelinesProcessed > 0 then
    print("\n")
    utils.printHeader("Session Summary")
    print(string.format("Copy operations:        %d", sessionStats.copiesPerformed))
    print(string.format("Timelines processed:    %d", sessionStats.timelinesProcessed))
    print(string.format("Markers added:          %d", sessionStats.markersAdded))
    print(string.format("Markers skipped:        %d", sessionStats.markersSkipped))
    print(string.format("Markers overwritten:    %d", sessionStats.markersOverwritten))
end

print("\n")
utils.printSeparator("=", 70)
print("Script completed.")
utils.printSeparator("=", 70)
print()