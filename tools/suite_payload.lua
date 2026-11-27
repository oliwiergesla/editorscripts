local SCRIPT_INFO = {
    NAME = "Suite Payload",
    VERSION = "0.1.0",
}
-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (C) 2026 Oliwier Gesla / EditorScripts

--[[
    suite_payload.lua - Store the ending the built scripts share once

    Every built script ends in the same bytes: the bundled ResolveKit library.
    The all-in-one installer would otherwise carry that ending once per script.
    Called by build.sh.

    split   Cuts the finished scripts into one shared ending plus one beginning
            per script. The cut sits on a newline inside the shared ending, and
            that newline goes into neither file: the installer template closes
            each embedded long string with a newline of its own, which puts it
            back. So for every script:
                beginning .. "\n" .. ending  ==  the finished script
            The ending only counts when it holds the library. Otherwise nothing
            is written and the exit status is 3, and build.sh embeds the scripts
            whole instead.

    verify  Loads the payload part of a finished installer (everything above
            its ENVIRONMENT CHECK banner: the tables and the loop that rebuilds
            the scripts) and checks that every script it would write equals the
            standalone build plus the one newline the template adds.

    Usage:
        lua suite_payload.lua split <out_dir> <script1> <script2> [...]
            writes <out_dir>/tail.lua and <out_dir>/prefix_<n>.lua
        lua suite_payload.lua verify <installer> <script1> [<script2> ...]
            scripts in the order the installer embeds them

    Exit status: 0 done, 1 error or mismatch, 3 no shared ending worth storing
]]

-- ============================================================================
-- CONFIGURATION
-- ============================================================================

local EXIT_NOT_SHARED = 3

-- Where the payload part of an installer ends (a section banner of
-- src/installer/installer_template.lua)
local PAYLOAD_END = "\n-- ENVIRONMENT CHECK\n"

-- ============================================================================
-- HELPERS
-- ============================================================================

local function fail(message)
    io.stderr:write("ERROR: " .. message .. "\n")
    os.exit(1)
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then
        fail("Could not open file: " .. path)
    end
    local content = f:read("*a")
    f:close()
    return content
end

local function writeFile(path, content)
    local f = io.open(path, "wb")
    if not f then
        fail("Could not write to: " .. path)
    end
    f:write(content)
    f:close()
end

-- Number of bytes two strings share at the end
local function commonSuffixLength(a, b)
    local low, high = 0, math.min(#a, #b)
    while low < high do
        local middle = math.floor((low + high + 1) / 2)
        if a:sub(-middle) == b:sub(-middle) then
            low = middle
        else
            high = middle - 1
        end
    end
    return low
end

-- Number of bytes two strings share at the start
local function commonPrefixLength(a, b)
    local low, high = 0, math.min(#a, #b)
    while low < high do
        local middle = math.floor((low + high + 1) / 2)
        if a:sub(1, middle) == b:sub(1, middle) then
            low = middle
        else
            high = middle - 1
        end
    end
    return low
end

-- True when the text holds the library: the bundle registers the facade as
-- <register>("ResolveKit", function ...). A script's own require("ResolveKit")
-- closes the bracket right after the name, so it does not match.
local function holdsLibrary(text)
    return text:find('%(%s*"ResolveKit"%s*,') ~= nil
end

local function basename(path)
    return path:match("([^/\\]+)$") or path
end

-- ============================================================================
-- SPLIT
-- ============================================================================

local function split(outDir, paths)
    if #paths < 2 then
        io.write("  Shared ending: not stored (needs at least two scripts)\n")
        os.exit(EXIT_NOT_SHARED)
    end

    local contents = {}
    for i, path in ipairs(paths) do
        contents[i] = readFile(path)
    end

    -- An ending shared by all is what every script shares with the first
    local sharedWithFirst = { #contents[1] }
    local shared = #contents[1]
    for i = 2, #contents do
        sharedWithFirst[i] = commonSuffixLength(contents[1], contents[i])
        shared = math.min(shared, sharedWithFirst[i])
    end

    -- Cut on the first newline of the shared ending
    local ending = contents[1]:sub(#contents[1] - shared + 1)
    local newline = ending:find("\n", 1, true)
    local tail = newline and ending:sub(newline + 1) or ""

    if not holdsLibrary(tail) then
        io.write(string.format(
            "  Shared ending: not stored (%d bytes in common, without the library)\n", shared))
        for i = 2, #paths do
            io.write(string.format("    %s shares %d bytes with %s\n",
                basename(paths[i]), sharedWithFirst[i], basename(paths[1])))
        end
        os.exit(EXIT_NOT_SHARED)
    end

    local prefixes = {}
    for i, content in ipairs(contents) do
        local prefix = content:sub(1, #content - #tail - 1)
        if prefix == "" or prefix .. "\n" .. tail ~= content then
            fail("Could not split " .. paths[i] .. " at the shared ending")
        end
        prefixes[i] = prefix
    end

    writeFile(outDir .. "/tail.lua", tail)
    for i, prefix in ipairs(prefixes) do
        writeFile(outDir .. "/prefix_" .. i .. ".lua", prefix)
    end

    io.write(string.format("  Shared ending: %d bytes stored once (saves %d bytes across %d scripts)\n",
        #tail, #tail * (#contents - 1), #contents))
end

-- ============================================================================
-- VERIFY
-- ============================================================================

-- Runs the payload part of an installer and returns its SCRIPTS table and its
-- shared ending (nil in an installer built before there was one)
local function loadPayload(installerPath)
    local text = readFile(installerPath)
    local banner = text:find(PAYLOAD_END, 1, true)
    if not banner then
        fail("No ENVIRONMENT CHECK banner in: " .. installerPath)
    end

    local source = text:sub(1, banner) .. "return SCRIPTS, COMMON_TAIL\n"
    local chunkName = "=" .. basename(installerPath)
    local env = { ipairs = ipairs }
    local chunk, err
    if setfenv then
        chunk, err = loadstring(source, chunkName)
        if chunk then
            setfenv(chunk, env)
        end
    else
        chunk, err = load(source, chunkName, "t", env)
    end
    if not chunk then
        fail("Could not load the payload of " .. installerPath .. ": " .. tostring(err))
    end

    local ok, scripts, tail = pcall(chunk)
    if not ok then
        fail("Could not run the payload of " .. installerPath .. ": " .. tostring(scripts))
    end
    if type(scripts) ~= "table" then
        fail("No SCRIPTS table in: " .. installerPath)
    end
    return scripts, tail
end

local function verify(installerPath, paths)
    local scripts, tail = loadPayload(installerPath)

    if #scripts ~= #paths then
        fail(string.format("%s embeds %d script(s), %d given to compare",
            installerPath, #scripts, #paths))
    end

    local rebuilt = false
    for i, entry in ipairs(scripts) do
        local expected = readFile(paths[i]) .. "\n"
        local actual = entry.content
        if type(actual) ~= "string" then
            fail("No script content for entry " .. i .. " (" .. tostring(entry.name) .. ") in " .. installerPath)
        end
        if actual ~= expected then
            fail(string.format(
                "%s would install %s differently from %s: %d bytes against %d, first difference at byte %d",
                basename(installerPath), tostring(entry.name), paths[i],
                #actual, #expected, commonPrefixLength(actual, expected) + 1))
        end
        rebuilt = rebuilt or entry.prefix ~= nil
    end

    if rebuilt then
        if type(tail) ~= "string" or not holdsLibrary(tail) then
            fail("The shared ending of " .. installerPath .. " does not hold the library")
        end
        io.write(string.format("  Verified: %d script(s) rebuild to the standalone build (shared ending %d bytes)\n",
            #scripts, #tail))
    else
        io.write(string.format("  Verified: %d script(s) match the standalone build\n", #scripts))
    end
end

-- ============================================================================
-- MAIN
-- ============================================================================

local USAGE = "Usage: lua suite_payload.lua split <out_dir> <script1> <script2> [...]\n"
    .. "       lua suite_payload.lua verify <installer> <script1> [<script2> ...]\n"

local command = arg[1]
local paths = {}
for i = 3, #arg do
    paths[#paths + 1] = arg[i]
end

if command == "split" and arg[2] and #paths >= 1 then
    split(arg[2], paths)
elseif command == "verify" and arg[2] and #paths >= 1 then
    verify(arg[2], paths)
else
    io.stderr:write(USAGE)
    os.exit(1)
end
