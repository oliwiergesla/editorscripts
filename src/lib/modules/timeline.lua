-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla / EditorScripts

--[[
    timeline.lua - Timeline operations for DaVinci Resolve

    Part of ResolveKit - A comprehensive toolkit for DaVinci Resolve scripting

    This module provides:
    - Timeline selection and management
    - Timeline naming utilities
    - Track operations
    - Clip operations
--]]

local Timeline = {}

-- Module dependency - injected by the ResolveKit facade.
Timeline._resolveAtLeast = nil  -- (resolve|nil, "major.minor") -> boolean

function Timeline._injectDependencies(resolveAtLeast)
    Timeline._resolveAtLeast = resolveAtLeast
end

-- ============================================================================
-- TIMELINE FUNCTIONS
-- ============================================================================

-- Session-memoized probe for MediaPoolItem:GetTimeline(). Caches a property of
-- the RUNNING RESOLVE BUILD, not any timeline lookup (those never outlive one
-- operation - see Timeline.getTimelineLookup).
local getTimelineSupported = nil

-- Resolve a Media Pool item to its Timeline object.
-- Returns a closure: lookup(clipItem) -> timeline or nil (nil = not a timeline).
--
-- Resolve 21.0.4+ uses MediaPoolItem:GetTimeline() (O(1), ~0.08 ms); older
-- builds scan project timelines matching MediaPoolItem UniqueIds (~0.29 ms per
-- timeline in the project). Probed, not pinned: GetTimeline() shipped in a PATCH
-- release, so a "21.0.4" MIN_RESOLVE would hard-block every Resolve 20 user for
-- a speedup.
--
-- LIFETIME: valid for ONE operation (one getSelectedTimelines call, one preview
-- refresh), then discard. The legacy path memoizes what it scans, so a lookup
-- held across UI events hands back timelines since renamed or deleted.
--
-- sampleItem (optional): any MediaPoolItem to probe with; passing one saves a
-- Media Pool walk. forceLegacy (optional): test-only, exercises the legacy
-- branch on a 21.0.4+ machine.
--
-- PHASE-OUT: Possibly once Resolve 22 comes out, maybe sooner.
function Timeline.getTimelineLookup(project, forceLegacy, sampleItem)
    if not project then
        return nil, "Project not available"
    end

    if not forceLegacy then
        if getTimelineSupported == nil then
            -- Resolve's binding returns nil for methods a build lacks, so
            -- type() settles it without calling anything.
            local sample = sampleItem
            if not sample then
                -- No sample given: find any clip, subfolders included - the
                -- root folder is often empty in bin-organised projects.
                local mediaPool = project:GetMediaPool()
                local rootFolder = mediaPool and mediaPool:GetRootFolder()
                if rootFolder then
                    local function firstClip(folder, depth)
                        if not folder or depth > 4 then return nil end
                        local clips = folder:GetClipList()
                        if clips and clips[1] then return clips[1] end
                        for _, sub in ipairs(folder:GetSubFolderList() or {}) do
                            local found = firstClip(sub, depth + 1)
                            if found then return found end
                        end
                        return nil
                    end
                    sample = firstClip(rootFolder, 1)
                end
            end

            if sample then
                getTimelineSupported = (type(sample.GetTimeline) == "function")
            end
        end

        if getTimelineSupported then
            -- Resolve 21.0.4+ fast path
            return function(clipItem)
                if not clipItem then return nil end
                return clipItem:GetTimeline()
            end, nil
        end
    end

    -- LEGACY (Resolve 20.0 - 21.0.3): scan project timelines, matching by
    -- MediaPoolItem UniqueId rather than name - duplicating a bin in Resolve's
    -- GUI produces duplicate timeline names. The scan resumes where the last
    -- lookup stopped and caches what it passes, so M lookups scan at most N
    -- timelines total (restarting from index 1 each time would be O(N*M)).
    local cache = {}
    local nextIndex = 1
    local timelineCount = project:GetTimelineCount()

    return function(clipItem)
        if not clipItem then return nil end

        local clipUniqueId = clipItem:GetUniqueId()
        if not clipUniqueId then return nil end

        local cached = cache[clipUniqueId]
        if cached then
            return cached
        end

        while nextIndex <= timelineCount do
            local tl = project:GetTimelineByIndex(nextIndex)
            nextIndex = nextIndex + 1

            if tl then
                local mpItem = tl:GetMediaPoolItem()
                if mpItem then
                    local uniqueId = mpItem:GetUniqueId()
                    if uniqueId then
                        cache[uniqueId] = tl
                        if uniqueId == clipUniqueId then
                            return tl
                        end
                    end
                end
            end
        end

        return nil
    end, nil
end

-- Get all selected timeline items from the Media Pool
-- Returns: array of {name = string, timeline = timeline object, clipItem = clip object}, error message
function Timeline.getSelectedTimelines(project, mediaPool, forceLegacy)

    local selectedClips = mediaPool:GetSelectedClips()

    if not selectedClips or #selectedClips == 0 then
        return nil, "No items selected in Media Pool"
    end

    local lookupTimeline, lookupErr =
        Timeline.getTimelineLookup(project, forceLegacy, selectedClips[1])
    if not lookupTimeline then
        return nil, lookupErr
    end

    -- The fast-path lookup answers "is this a timeline?" itself; only the legacy
    -- path needs the extra GetClipProperty("Type") read.
    local usingFastPath = (getTimelineSupported == true) and not forceLegacy

    -- Filter for timeline items only
    local timelines = {}
    local skippedCount = 0

    for _, clip in ipairs(selectedClips) do
        local timelineObject, isTimelineItem

        if usingFastPath then
            -- nil is authoritative here: the item is not a timeline.
            timelineObject = lookupTimeline(clip)
            isTimelineItem = (timelineObject ~= nil)
        else
            -- LEGACY: nil is ambiguous (not a timeline, or one the scan missed),
            -- so classify first to keep the warning below meaningful.
            isTimelineItem = (clip:GetClipProperty("Type") == "Timeline")
            if isTimelineItem then
                timelineObject = lookupTimeline(clip)
            end
        end

        if isTimelineItem then
            local timelineName = clip:GetName()

            if timelineObject then
                table.insert(timelines, {
                    name = timelineName,
                    timeline = timelineObject,
                    clipItem = clip
                })
            else
                -- Skip rather than return a nil timeline that callers would crash on
                skippedCount = skippedCount + 1
                print("[WARN] Skipping '" .. timelineName .. "': no matching timeline object found in project")
            end
        end
    end

    if #timelines == 0 then
        if skippedCount > 0 then
            return nil, "Selected timelines could not be matched to any timeline in the project"
        end
        return nil, "No timelines selected (only non-timeline items found)"
    end

    return timelines, nil
end

-- Get timeline duration in seconds
function Timeline.getTimelineDuration(timeline)
    local startFrame = timeline:GetStartFrame()
    local endFrame = timeline:GetEndFrame()
    local frameRate = tonumber(timeline:GetSetting("timelineFrameRate"))

    if not startFrame or not endFrame or not frameRate or frameRate <= 0 then
        return nil, "Could not read timeline duration settings"
    end

    -- GetEndFrame() is exclusive (the frame after the last one)
    local durationFrames = endFrame - startFrame
    return durationFrames / frameRate, nil
end

-- Set timeline as current (required for many operations)
function Timeline.setCurrentTimeline(project, timeline)
    if not project or not timeline then
        return false, "Invalid project or timeline"
    end

    local success = project:SetCurrentTimeline(timeline)
    if not success then
        return false, "Could not set timeline as current"
    end

    return true, nil
end

-- Set In/Out marks (video and audio) on a timeline. Works without switching
-- the current timeline; the switch is only a last-resort fallback.
-- Parameters:
--   project: Project object (used only by the fallback switch)
--   timeline: Timeline object
--   inFrame, outFrame: absolute timeline frames (outFrame is the last frame included)
--   timelineStart: timeline:GetStartFrame() when the caller already has it (optional)
-- Returns: success, error
function Timeline.setTimelineInOut(project, timeline, inFrame, outFrame, timelineStart)
    if not project or not timeline then
        return false, "Invalid project or timeline"
    end

    -- Use cached timeline start if provided, otherwise fetch it
    timelineStart = timelineStart or timeline:GetStartFrame()

    -- Convert to timeline-relative frames
    local relativeIn = inFrame - timelineStart
    local relativeOut = outFrame - timelineStart

    -- Try relative frames first
    local success = timeline:SetMarkInOut(relativeIn, relativeOut, "all")

    if not success then
        -- Fallback: Try absolute frames
        success = timeline:SetMarkInOut(inFrame, outFrame, "all")
    end

    if not success then
        -- Final fallback: Set as current timeline and try again
        local setSuccess = Timeline.setCurrentTimeline(project, timeline)
        if setSuccess then
            success = timeline:SetMarkInOut(relativeIn, relativeOut, "all") or
                     timeline:SetMarkInOut(inFrame, outFrame, "all")
        end
    end

    if not success then
        return false, "Could not set timeline In/Out marks"
    end

    return true, nil
end

-- Get actual timeline resolution (reads from timeline settings, not name)
-- Returns: {width, height, string} or nil, error
function Timeline.getTimelineResolution(timeline)
    if not timeline then
        return nil, "Timeline not available"
    end

    local width = timeline:GetSetting("timelineResolutionWidth")
    local height = timeline:GetSetting("timelineResolutionHeight")

    if not width or not height then
        return nil, "Could not read timeline resolution settings"
    end

    return {
        width = tonumber(width),
        height = tonumber(height),
        string = width .. "x" .. height
    }, nil
end

-- Set flag color on timeline clip in Media Pool
-- flagColor: "Blue", "Cyan", "Green", "Yellow", "Red", "Pink", "Purple", "Fuchsia", "Rose", "Lavender", "Sky", "Mint", "Lemon", "Sand", "Cocoa", "Cream"
-- Returns: success, error
function Timeline.setTimelineFlag(clipItem, flagColor)
    if not clipItem then
        return false, "Clip item not available"
    end

    local success = clipItem:AddFlag(flagColor)
    if not success then
        return false, "Could not set flag color: " .. flagColor
    end

    return true, nil
end

-- Get all timelines in project
-- Returns: array of {timeline, name, index} or nil, error
function Timeline.getAllTimelines(project)
    local timelineCount = project:GetTimelineCount()
    local timelines = {}

    for i = 1, timelineCount do
        local timeline = project:GetTimelineByIndex(i)
        if timeline then
            table.insert(timelines, {
                timeline = timeline,
                name = timeline:GetName(),
                index = i
            })
        end
    end

    return timelines, nil
end

-- Get the set of all timeline names in the project: { [name] = true }
-- Returns: set, nil (or nil, error)
function Timeline.getTimelineNameSet(project)
    local all, err = Timeline.getAllTimelines(project)
    if not all then
        return nil, err
    end

    local names = {}
    for _, item in ipairs(all) do
        names[item.name] = true
    end

    return names, nil
end

-- ============================================================================
-- MARKER OPERATIONS
-- ============================================================================

-- Count markers in a timeline's marker table
-- Parameters:
--   markers: The markers table from timeline:GetMarkers()
-- Returns: Number of markers (integer)
function Timeline.countMarkers(markers)
    if not markers then return 0 end
    local count = 0
    for _ in pairs(markers) do
        count = count + 1
    end
    return count
end

-- ============================================================================
-- TIMELINE NAME MANIPULATION
-- ============================================================================

-- Extract resolution from timeline name (e.g., "1080x1920", "3840x2160")
function Timeline.extractResolutionFromTimelineName(timelineName)
    return timelineName:match("(%d+x%d+)")
end

-- Parse trailing "_V<n>" / "_<W>x<H>" tokens off the END of a name, in any
-- order, at most one of each (stops at a repeat). Identical-looking tokens
-- mid-name belong to the base and stay. Version keeps its case and zero
-- padding ("v03" stays "v03").
-- Returns: {base = string, version = string|nil, resolution = string|nil}
function Timeline.parseTimelineName(name)
    local base, version, resolution = name, nil, nil
    while true do
        local v = base:match("_([Vv]%d+)$")
        if v and not version then
            version = v
            base = base:sub(1, #base - #v - 1)
        else
            local r = base:match("_(%d+x%d+)$")
            if r and not resolution then
                resolution = r
                base = base:sub(1, #base - #r - 1)
            else
                break
            end
        end
    end
    return {base = base, version = version, resolution = resolution}
end

-- Modify timeline name: strip the trailing version/resolution cluster
-- (parseTimelineName), then append the new resolution and version
function Timeline.modifyTimelineName(originalName, newResolution, newVersion)
    local newName = Timeline.parseTimelineName(originalName).base

    if newResolution then
        newName = newName .. "_" .. newResolution
    end

    if newVersion then
        newName = newName .. "_" .. newVersion
    end

    return newName
end

-- Check if timeline name contains a specific pattern
function Timeline.timelineNameContains(timelineName, pattern)
    return timelineName:find(pattern) ~= nil
end

-- ============================================================================
-- TRACK OPERATIONS
-- ============================================================================

-- Get all tracks in timeline
function Timeline.getTrackCount(timeline, trackType)
    if not timeline then
        return 0
    end

    trackType = trackType or "video"
    return timeline:GetTrackCount(trackType) or 0
end

-- Check if a track is empty
function Timeline.isTrackEmpty(timeline, trackType, trackIndex)
    if not timeline then
        return true
    end

    trackType = trackType or "video"
    local items = timeline:GetItemListInTrack(trackType, trackIndex)

    return not items or #items == 0
end

-- Delete empty video tracks from a timeline
-- Parameters:
--   project: Project object
--   timeline: Timeline object
--   trackType: Track type to process (default: "video")
-- Returns: Number of tracks deleted, error message
function Timeline.deleteEmptyVideoTracks(project, timeline, trackType)
    if not timeline then
        return 0, "Timeline not available"
    end

    trackType = trackType or "video"
    local isTimelineCurrent = false
    local trackCount = Timeline.getTrackCount(timeline, trackType)
    local tracksDeleted = 0

    -- Check tracks from bottom to top (reverse order to avoid index shifting issues)
    for trackIndex = trackCount, 1, -1 do
        if Timeline.isTrackEmpty(timeline, trackType, trackIndex) then
            -- Try to delete track directly first
            local deleteSuccess = timeline:DeleteTrack(trackType, trackIndex)

            -- If direct deletion fails and we haven't set current yet, try with current timeline
            if not deleteSuccess and not isTimelineCurrent and project then
                local success, setErr = Timeline.setCurrentTimeline(project, timeline)
                if success then
                    isTimelineCurrent = true
                    -- Retry deletion with timeline as current
                    deleteSuccess = timeline:DeleteTrack(trackType, trackIndex)
                else
                    return tracksDeleted, setErr or "Could not set timeline as current"
                end
            end

            if deleteSuccess then
                tracksDeleted = tracksDeleted + 1
            end
        end
    end

    return tracksDeleted, nil
end

-- Delete all tracks except specified track index
-- Parameters:
--   project: Project object
--   timeline: Timeline object
--   trackType: Track type to process (default: "video")
--   keepTrackIndex: Track index to keep (default: 1)
-- Returns: Number of tracks deleted, error message
function Timeline.deleteAllTracksExcept(project, timeline, trackType, keepTrackIndex)
    if not timeline then
        return 0, "Timeline not available"
    end

    trackType = trackType or "video"
    keepTrackIndex = keepTrackIndex or 1
    local isTimelineCurrent = false
    local trackCount = Timeline.getTrackCount(timeline, trackType)
    local tracksDeleted = 0

    if trackCount <= 1 then
        return 0, nil  -- Nothing to delete
    end

    -- Delete from highest to lowest to avoid index shifting issues
    for trackIndex = trackCount, 1, -1 do
        -- Skip the track we want to keep
        if trackIndex ~= keepTrackIndex then
            -- Try to delete track directly first
            local deleteSuccess = timeline:DeleteTrack(trackType, trackIndex)

            -- If direct deletion fails and we haven't set current yet, try with current timeline
            if not deleteSuccess and not isTimelineCurrent and project then
                local success, setErr = Timeline.setCurrentTimeline(project, timeline)
                if success then
                    isTimelineCurrent = true
                    -- Retry deletion with timeline as current
                    deleteSuccess = timeline:DeleteTrack(trackType, trackIndex)
                else
                    return tracksDeleted, setErr or "Could not set timeline as current"
                end
            end

            if deleteSuccess then
                tracksDeleted = tracksDeleted + 1
            end
        end
    end

    return tracksDeleted, nil
end

-- ============================================================================
-- CLIP OPERATIONS
-- ============================================================================

-- Helper function to find disabled clips without deleting (no UI switch required)
-- Every track that holds a disabled clip adds one entry to `tracks`:
-- {kind, index, before = items on the track, first, last = where its clips
-- sit in the returned list}. deleteDisabledClips uses these to skip a locked
-- track and to count what a deletion really removed.
local function collectDisabledClipsInTrack(timeline, trackType, tracks)
    local trackCount = timeline:GetTrackCount(trackType)
    if not trackCount or trackCount == 0 then
        return {}
    end

    -- Collect all disabled clips across all tracks of this type
    local disabledClips = {}

    for trackIndex = 1, trackCount do
        local items = timeline:GetItemListInTrack(trackType, trackIndex)

        if items then
            local first = #disabledClips + 1
            for _, item in ipairs(items) do
                -- Only an explicit false: a failed read (nil) must not put
                -- an enabled clip on the list to delete
                if item:GetClipEnabled() == false then
                    disabledClips[#disabledClips + 1] = item
                end
            end
            if #disabledClips >= first then
                tracks[#tracks + 1] = {kind = trackType, index = trackIndex, before = #items,
                    first = first, last = #disabledClips}
            end
        end
    end

    return disabledClips
end

-- Find all disabled clips in a timeline (without deleting)
-- Parameters:
--   timeline: Timeline object to process
--   includeVideo: (optional) Find disabled video clips (default: true)
--   includeAudio: (optional) Find disabled audio clips (default: true)
-- Returns: table with {videoClips = {...}, audioClips = {...}, totalCount = N,
--   tracks = {...}}. tracks is bookkeeping for deleteDisabledClips (see
--   collectDisabledClipsInTrack) and indexes into the two clip lists, so pass
--   the table on as it is, never a filtered copy.
function Timeline.findDisabledClips(timeline, includeVideo, includeAudio)
    if not timeline then
        return nil, "Timeline not available"
    end

    -- Default to processing both video and audio
    if includeVideo == nil then includeVideo = true end
    if includeAudio == nil then includeAudio = true end

    local result = {
        videoClips = {},
        audioClips = {},
        tracks = {},
        totalCount = 0
    }

    -- Find disabled video clips
    if includeVideo then
        result.videoClips = collectDisabledClipsInTrack(timeline, "video", result.tracks)
    end

    -- Find disabled audio clips
    if includeAudio then
        result.audioClips = collectDisabledClipsInTrack(timeline, "audio", result.tracks)
    end

    -- Calculate total
    result.totalCount = #result.videoClips + #result.audioClips

    return result, nil
end

-- Delete all disabled clips from a timeline
-- Parameters:
--   timeline: Timeline object to process
--   includeVideo: (optional) Delete disabled video clips (default: true)
--   includeAudio: (optional) Delete disabled audio clips (default: true)
--   collected: (optional) the unmodified result of findDisabledClips for this
--     timeline, when the caller has just scanned it. Saves a second scan.
-- Returns: table with statistics {videoDeleted, audioDeleted, totalDeleted, errors}, error message
--   Unlike most of ResolveKit, the statistics come back TOGETHER with a
--   message when only some of the clips went (a locked track, a refused
--   deletion): the caller needs both the count and the warning. nil, error
--   only when there is no timeline.
-- The timeline must be current: DeleteClips does nothing on any other.
function Timeline.deleteDisabledClips(timeline, includeVideo, includeAudio, collected)
    if not timeline then
        return nil, "Timeline not available"
    end
    collected = collected or Timeline.findDisabledClips(timeline, includeVideo, includeAudio)

    local stats = {
        videoDeleted = 0,
        audioDeleted = 0,
        totalDeleted = 0,
        errors = 0
    }

    -- One list for video and audio together. A locked track is left out:
    -- its clips cannot be deleted, and they are counted as errors.
    local items, attempted = {}, {}
    for _, track in ipairs(collected.tracks) do
        local wanted = (track.kind == "video" and includeVideo ~= false)
                    or (track.kind == "audio" and includeAudio ~= false)
        local clipCount = track.last - track.first + 1
        if wanted and timeline:GetIsTrackLocked(track.kind, track.index) == false then
            local clips = track.kind == "video" and collected.videoClips or collected.audioClips
            for i = track.first, track.last do
                items[#items + 1] = clips[i]
            end
            attempted[#attempted + 1] = track
        elseif wanted then
            stats.errors = stats.errors + clipCount
        end
    end

    if #items > 0 then
        -- DeleteClips answers with one boolean for the whole batch, which
        -- cannot say how many items went. Count per track instead, by how
        -- many items each affected track lost (one list read per track, no
        -- second pass over every clip's enabled state).
        timeline:DeleteClips(items)
        for _, track in ipairs(attempted) do
            local remaining = timeline:GetItemListInTrack(track.kind, track.index)
            local requested = track.last - track.first + 1
            local removed = 0
            if remaining then
                removed = math.min(requested, math.max(0, track.before - #remaining))
            end
            local key = track.kind .. "Deleted"
            stats[key] = stats[key] + removed
            stats.totalDeleted = stats.totalDeleted + removed
            stats.errors = stats.errors + requested - removed
        end
    end

    if stats.errors > 0 then
        return stats, string.format("%d disabled clip(s) locked or deletion unconfirmed", stats.errors)
    end
    return stats, nil
end

-- Get the last frame of the last ENABLED clip on tracks of the given type
-- Parameters:
--   timeline: Timeline object
--   trackType: "video" or "audio" (default: "video")
-- Returns: lastFrame (number or nil), enabledClipCount (number)
function Timeline.getLastEnabledFrame(timeline, trackType)
    if not timeline then
        return nil, 0
    end

    trackType = trackType or "video"
    local trackCount = timeline:GetTrackCount(trackType)

    if not trackCount or trackCount == 0 then
        return nil, 0
    end

    local maxEndFrame = nil
    local enabledClipCount = 0

    -- Scan all tracks of the requested type
    for trackIndex = 1, trackCount do
        local items = timeline:GetItemListInTrack(trackType, trackIndex)

        if items and #items > 0 then
            for _, item in ipairs(items) do
                -- Check if the item is enabled
                local isEnabled = item:GetClipEnabled()

                if isEnabled then
                    enabledClipCount = enabledClipCount + 1

                    -- Get the end frame of this clip
                    -- GetEnd() returns the frame AFTER the last frame of the clip
                    -- So we subtract 1 to get the actual last visible frame
                    local endFrame = item:GetEnd() - 1

                    -- Track the maximum end frame
                    if not maxEndFrame or endFrame > maxEndFrame then
                        maxEndFrame = endFrame
                    end
                end
            end
        end
    end

    return maxEndFrame, enabledClipCount
end

-- Find all clips with specific names on a timeline
-- Parameters:
--   timeline: Timeline object to search
--   targetNames: Array of clip names to find (e.g., {"Clip A", "Clip B"})
--   trackType: Track type to search (default: "video")
-- Returns: Array of clip info tables with {item, track, startFrame, endFrame, duration, sourceName}
function Timeline.findClipsByNames(timeline, targetNames, trackType)
    if not timeline or not targetNames then
        return {}
    end

    trackType = trackType or "video"
    local foundClips = {}
    local trackCount = timeline:GetTrackCount(trackType)

    if not trackCount or trackCount == 0 then
        return foundClips
    end

    -- Build O(1) lookup set from targetNames (avoids O(n) inner loop per clip)
    local nameSet = {}
    for _, name in ipairs(targetNames) do
        nameSet[name] = true
    end

    for trackIndex = 1, trackCount do
        local items = timeline:GetItemListInTrack(trackType, trackIndex)
        if items then
            for _, item in ipairs(items) do
                local clipName = item:GetName()
                if nameSet[clipName] then
                    table.insert(foundClips, {
                        item = item,
                        track = trackIndex,
                        startFrame = item:GetStart(),
                        endFrame = item:GetEnd(),
                        duration = item:GetDuration(),
                        sourceName = clipName
                    })
                end
            end
        end
    end

    return foundClips
end

-- Replace a clip on the timeline with another media pool item
-- Parameters:
--   project: Project object
--   timeline: Timeline object
--   mediaPool: MediaPool object
--   oldClipInfo: Clip info table from findClipsByNames (must have: item, track, startFrame, duration)
--   newMediaPoolItem: The new media pool item to insert
--   mediaType: Optional AppendToTimeline mediaType (1 = video only, 2 = audio only);
--              nil appends every stream the item carries. Pass 1 when replacing a
--              video-only slot with a timeline or a clip that has audio, otherwise
--              its audio is dropped onto the audio tracks as well.
-- Returns: success (boolean), error message
function Timeline.replaceClip(project, timeline, mediaPool, oldClipInfo, newMediaPoolItem, mediaType)
    if not project or not timeline or not mediaPool or not oldClipInfo or not newMediaPoolItem then
        return false, "Missing required parameters"
    end

    -- Set the timeline as current for DeleteClips to work
    local wasCurrentTimeline = project:GetCurrentTimeline() == timeline
    if not wasCurrentTimeline then
        local success, err = Timeline.setCurrentTimeline(project, timeline)
        if not success then
            return false, err or "Could not set timeline as current"
        end
    end

    -- Delete the old clip
    local success = timeline:DeleteClips({oldClipInfo.item})
    if not success then
        return false, "Failed to delete original clip"
    end

    -- Calculate the source duration we need
    local clipDuration = oldClipInfo.duration

    -- Prepare clip info for insertion
    local clipInfo = {
        mediaPoolItem = newMediaPoolItem,
        trackIndex = oldClipInfo.track,
        recordFrame = oldClipInfo.startFrame,
        startFrame = 0,
        endFrame = clipDuration,
        mediaType = mediaType
    }

    -- Add the new clip at the same position
    local addedClips = mediaPool:AppendToTimeline({clipInfo})

    if not addedClips or #addedClips == 0 then
        return false, "Failed to add replacement clip"
    end

    return true, nil
end

-- ============================================================================
-- TIMELINE SETTINGS OPERATIONS
-- ============================================================================

-- Output color keys the API refuses to write while "separate color space and
-- gamma" is active (same limitation settings_sync works around)
local OUTPUT_COLOR_KEYS = {
    colorSpaceOutput = true,
    colorSpaceOutputGamma = true,
}

-- Keys left alone when the caller passes no keysToApply: such callers write
-- the resolution themselves right after the flip; useCustomSettings is the
-- flip itself
local RESTORE_SKIP_KEYS = {
    useCustomSettings = true,
    timelineResolutionWidth = true,
    timelineResolutionHeight = true,
}

-- Frame rate keys cannot be written via the scripting API
local function isFrameRateKey(key)
    return string.find(key, "FrameRate") ~= nil
end

-- First Resolve version whose useCustomSettings flip keeps the inherited
-- project settings by itself
local FLIP_KEEPS_SETTINGS_FROM = "21.2"

-- Enable custom settings on a timeline, preserving inherited project settings.
-- Does not require the timeline to be current.
--
-- Resolve 21.2+: the useCustomSettings flip keeps the inherited settings, so
-- the flip is the whole job.
--
-- Below 21.2 a raw flip resets color preferences (color science, color
-- spaces, ...) on timelines that had "Use Project Settings" ticked. While that
-- flag is "0" the timeline's effective settings ARE the project's, so this
-- snapshots project:GetSetting() before the flip and re-applies the values
-- afterwards. The timeline's own settings dict defines WHICH keys to restore
-- (the project dict has project-only keys a timeline won't accept); the
-- project dict supplies the values, falling back to the timeline dict for
-- timeline-only keys.
-- Parameters:
--   project: Project object (source of inherited values)
--   timeline: Timeline object to enable custom settings on
--   keysToApply: (optional) table keyed by the settings the caller writes
--     itself right after this call. Below 21.2 those keys are not restored,
--     everything else is. Default: the two resolution keys.
-- Returns: stats {wasInherited, preservedCount, skippedCount, failedKeys}, error
--   wasInherited false means the timeline already used custom settings and
--   nothing was written; preservedCount counts settings this function wrote
--   back, so it is 0 on 21.2+; skippedCount counts API-limitation skips only
function Timeline.enableCustomTimelineSettings(project, timeline, keysToApply)
    if not project or not timeline then
        return nil, "Invalid project or timeline"
    end

    local stats = {wasInherited = false, preservedCount = 0,
                   skippedCount = 0, failedKeys = {}}

    -- useCustomSettings is not in the no-arg settings dict; read it by key
    if timeline:GetSetting("useCustomSettings") == "1" then
        return stats, nil
    end
    stats.wasInherited = true

    if Timeline._resolveAtLeast and Timeline._resolveAtLeast(nil, FLIP_KEEPS_SETTINGS_FROM) then
        if not timeline:SetSetting("useCustomSettings", "1") then
            return nil, "Could not enable custom settings"
        end
        return stats, nil
    end

    -- PHASE-OUT: once MIN_RESOLVE reaches 21.2, delete everything from here to
    -- the end of the function (the flip above is then the whole job), together
    -- with OUTPUT_COLOR_KEYS, RESTORE_SKIP_KEYS, isFrameRateKey and the
    -- keysToApply parameter (settings_sync.lua is the one caller passing it).
    keysToApply = keysToApply or RESTORE_SKIP_KEYS

    -- Snapshot BEFORE the flip, while values are still project-inherited
    local timelineDict = timeline:GetSetting()
    local projectDict = project:GetSetting()
    if not timelineDict or not projectDict then
        return nil, "Could not read inherited settings"
    end

    -- Every other SetSetting call fails while useCustomSettings is "0"
    if not timeline:SetSetting("useCustomSettings", "1") then
        return nil, "Could not enable custom settings"
    end

    -- Timeline-key namespace, project-dict values
    local restore = {}
    for key, tlValue in pairs(timelineDict) do
        if key ~= "useCustomSettings" and keysToApply[key] == nil and not isFrameRateKey(key) then
            local value = projectDict[key]
            if value == nil then value = tlValue end
            restore[key] = value
        end
    end

    -- separateColorSpaceAndGamma must land first so dependent color keys are
    -- written in the right mode; its value gates the output-key skip below
    local separateValue = restore["separateColorSpaceAndGamma"]
    local separateOn = tostring(separateValue or "") == "1"
    if separateValue ~= nil then
        restore["separateColorSpaceAndGamma"] = nil
        if timeline:SetSetting("separateColorSpaceAndGamma", separateValue) then
            stats.preservedCount = stats.preservedCount + 1
        else
            table.insert(stats.failedKeys, "separateColorSpaceAndGamma")
        end
    end

    -- Blind re-writes are cheap (SetSetting same-value fast path); individual
    -- failures are collected, never fatal (some keys are context-gated)
    for key, value in pairs(restore) do
        if separateOn and OUTPUT_COLOR_KEYS[key] then
            stats.skippedCount = stats.skippedCount + 1
        elseif timeline:SetSetting(key, value) then
            stats.preservedCount = stats.preservedCount + 1
        else
            table.insert(stats.failedKeys, key)
        end
    end

    return stats, nil
end

-- ============================================================================
-- RETURN MODULE
-- ============================================================================

return Timeline