-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla

--[[
    logger.lua - Time Tracker: the background logger and its controls

    Part of the Time Tracker script (src/scripts/time_tracker.lua), which
    bundles it. Not a library module: nothing else requires it.

    The headless logger (samplers, render tracker, journal, main loop), the
    signals between it and the window (heartbeat, stop and pause), the
    startup hook, and what the window uses to read, start, stop, pause,
    enable and disable it.
--]]

local Core = require("modules.time_tracker.core")
local Report = require("modules.time_tracker.report")
local utils, CONFIG, WIN = Core.utils, Core.CONFIG, Core.WIN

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
    local output = Core.shellCapture(SAMPLER_MAC)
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
    local text = Core.readFile(P.heartbeat)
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
    local text = Core.readFile(P.stop)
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
    local env = "LUA_PATH=" .. utils.shellQuote(Core.MODULES_SUFFIX .. ";" .. home .. Core.MODULES_SUFFIX .. ";;")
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
        utils.shellQuote(Core.FUSCRIPT_MAC), utils.shellQuote(P.scriptPath), utils.shellQuote(P.bootLog))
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
            "-- Generated by " .. Core.SCRIPT_INFO.NAME .. " v" .. Core.SCRIPT_INFO.VERSION .. " - do not edit.",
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
        "-- Generated by " .. Core.SCRIPT_INFO.NAME .. " v" .. Core.SCRIPT_INFO.VERSION .. " - do not edit.",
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
            root = (os.getenv("HOME") or "") .. Core.SCRIPTS_SUFFIX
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
    local owner, otherDataDir = hookOwnerOf(Core.readFile(hookPath), P)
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
    return Core.writeFileAtomic(P.journal, utils.encodeJSON(journal))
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
        for _, row in ipairs(Core.engineClose(engine, previous.lastT, "recovered")) do
            local entry = Core.timeEntry(row, session)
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
                local entry = Core.renderEntry(job, session)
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
    local settings = Core.readSettingsFile(P) or Core.normalizeSettings(nil)
    local pending = {}
    recoverJournal(P, pending, log)
    local ok, err = Core.flushPending(pending, Core.logDir(settings))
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
    local pid, session = (Core.readFile(P.session) or ""):match("^(%d+) (%S+)")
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

    local settings, settingsText = Core.readSettingsFile(P)
    settings = settings or Core.normalizeSettings(nil)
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

    local engine = Core.newEngine()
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
    local folderOk, folderErr = Core.ensureOutputDir(Core.logDir(settings))
    if folderOk then
        folderOk, folderErr = Core.ensureReadme(Core.logDir(settings))
    end
    if not folderOk then
        lastFlushError = folderErr
        log.write("Log folder problem: " .. tostring(folderErr))
    end

    local function queueTime(rows)
        for _, row in ipairs(rows) do
            pending[#pending + 1] = Core.timeEntry(row, session)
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
            local ok, err = Core.flushPending(pending, Core.logDir(settings))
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
        queueTime(Core.engineClose(engine, endT, reason))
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
            queueTime(Core.engineClose(engine, t, "project_closed"))
            log.write(message)
        end
        engine, renders = Core.newEngine(), newRenderTracker()
        conn.resolve = nil
        collectgarbage()
        tracking = false
        if quiet then
            quietUntil = t + CONFIG.QUIET_S
        end
    end

    log.write(string.format("%s v%s logger started, session %s, log folder: %s",
        Core.SCRIPT_INFO.NAME, Core.SCRIPT_INFO.VERSION, session, Core.logDir(settings)))

    while true do
        -- Paused by the window while it changes rows in the daily files:
        -- write the open time out, say so and wait, without exiting. The
        -- engine, the render jobs and the connection to Resolve are kept,
        -- and the next sample opens a new span.
        if stopRequest(P) == "pause" then
            local pausedAt = os.time()
            queueTime(Core.engineClose(engine, pausedAt, "stopped"))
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
        local newSettings, newText = Core.readSettingsFile(P)
        if newSettings and newText ~= settingsText then
            settingsText = newText
            if Core.logDir(newSettings) ~= Core.logDir(settings) then
                -- Finish the open span in the old folder before switching
                queueTime(Core.engineClose(engine, t, "change"))
                commit(t)
                log.write("Log folder changed to: " .. Core.logDir(newSettings))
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
            queueTime(Core.engineStep(engine, sample, cfg))
            if engine.wokeAfter then
                if engine.wokeAfter > 1 then
                    log.write("Logging resumed after sleep; " .. (engine.wokeAfter - 1)
                        .. " wake(s) without input were not logged")
                end
                engine.wokeAfter = nil
            end

            for _, row in ipairs(renderStep(renders, t, api, not everSampledApi)) do
                pending[#pending + 1] = Core.renderEntry(row, session)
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
-- STATUS (shared by the dialog and the "status" argument)
-- ============================================================================

-- "Today: 3h 12m active, 20m render", including the span still open
local function totalsText(totals)
    local parts = {}
    for _, state in ipairs(Core.STATE_ORDER) do
        if (totals[state] or 0) > 0 then
            parts[#parts + 1] = Core.formatDuration(totals[state]) .. " " .. state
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
    local today = Core.dayOf(os.time())
    local report = Report.loadReport(Core.logDir(prefs), today, today, journal)
    local owner, otherDataDir = hookOwner(P, hookPath)
    local beat = readHeartbeat(P)
    return {
        installed = owner == "this",
        otherCopy = owner == "other",                   -- another copy of the script owns the hook
        otherDir = otherDataDir and Core.parentDir(otherDataDir) or nil,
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
            silentSince = silentSince or Core.clockNow()
            return Core.clockNow() - silentSince >= CONFIG.SILENT_WAIT_S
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
                    silentSince = silentSince or Core.clockNow()
                    if Core.clockNow() - silentSince >= CONFIG.SILENT_WAIT_S then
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
        if not Core.execSucceeded(code) then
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
    local _, err = Core.writeFileIfChanged(hookPath, buildHookContent(P, hookPath))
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
-- EXPORTS
-- ============================================================================

return {
    loggerState = loggerState,
    hookFilePath = hookFilePath,
    hookOwner = hookOwner,
    openLog = openLog,
    recoverNow = recoverNow,
    runLogger = runLogger,
    getStatus = getStatus,
    loggerLine = loggerLine,
    installLine = installLine,
    pauseLogger = pauseLogger,
    resumeLogger = resumeLogger,
    startLogger = startLogger,
    installHook = installHook,
    uninstall = uninstall,

    -- For the self-test only
    readHeartbeat = readHeartbeat,
    writeHeartbeat = writeHeartbeat,
    stopRequest = stopRequest,
    sitOutPause = sitOutPause,
    killCommand = killCommand,
    buildHookContent = buildHookContent,
    hookDataDir = hookDataDir,
    hookOwnerOf = hookOwnerOf,
    namedOr = namedOr,
    waitFor = waitFor,
}
