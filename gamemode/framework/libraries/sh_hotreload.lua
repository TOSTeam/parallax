--[[
    Parallax Framework
    Copyright (c) 2025-2026 Parallax Framework Contributors

    This file is part of the Parallax Framework and is licensed under the MIT License.
    You may use, copy, modify, merge, publish, distribute, and sublicense this file
    under the terms of the LICENSE file included with this project.

    Attribution is required. If you use or modify this file, you must retain this notice.
]]

--- Development hot reload code push. When ax_hotreload_push is enabled on the server, each
-- reload pass sends the changed shared and client Lua files that the server just included.
-- Chunks go out over several server ticks to avoid reliable channel bursts. The client runs
-- only the changed files and fires PostLuaRefresh once. Off by default. Never enable on a public server.
-- @module ax.hotreload

ax.hotreload = ax.hotreload or {}
ax.hotreload.lastSentCRC = ax.hotreload.lastSentCRC or {}
ax.hotreload.sendQueue = ax.hotreload.sendQueue or {}
ax.hotreload.queueHead = ax.hotreload.queueHead or 1

local NET_NAME = "ax.hotreload.push"
local CHUNK_SIZE = 16384
local MAX_MESSAGES_PER_TICK = 2

local cvarEnabled = CreateConVar("ax_hotreload_push", "0", FCVAR_ARCHIVE + FCVAR_REPLICATED, "Push changed shared/client Lua files to clients on hot reload. Development servers only.")
local cvarWatch = CreateConVar("ax_hotreload_watch", "0", FCVAR_ARCHIVE, "Watch schema and module Lua files by mtime and trigger one debounced reload pass on changes. Development servers only.")

-- 4-byte little-endian lengths avoid net.WriteString limits and JSON parser limits.
local function PackLength(n)
    return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function UnpackLength(s, pos)
    local b1, b2, b3, b4 = string.byte(s, pos, pos + 3)
    if ( !b4 ) then return nil end

    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216, pos + 4
end

local function SerializeEntries(entries)
    local parts = { PackLength(#entries) }

    for _, entry in ipairs(entries) do
        parts[#parts + 1] = PackLength(#entry.path)
        parts[#parts + 1] = entry.path
        parts[#parts + 1] = PackLength(#entry.code)
        parts[#parts + 1] = entry.code
    end

    return table.concat(parts)
end

local function DeserializeEntries(data)
    if ( !isstring(data) ) then return nil end

    local count, pos = UnpackLength(data, 1)
    if ( !count or count > 10000 ) then return nil end

    local entries = {}

    for i = 1, count do
        local pathLen
        pathLen, pos = UnpackLength(data, pos)
        if ( !pathLen or pos + pathLen - 1 > #data ) then return nil end

        local path = string.sub(data, pos, pos + pathLen - 1)
        pos = pos + pathLen

        local codeLen
        codeLen, pos = UnpackLength(data, pos)
        if ( !codeLen or pos + codeLen - 1 > #data ) then return nil end

        entries[i] = { path = path, code = string.sub(data, pos, pos + codeLen - 1) }
        pos = pos + codeLen
    end

    if ( pos != #data + 1 ) then return nil end

    return entries
end

if ( SERVER ) then
    util.AddNetworkString(NET_NAME)

    -- With HolyLib autorefresh active, GMod would otherwise reload individual files out of
    -- module order. Block that for our schema and module trees and run one atomic pass instead.
    hook.Add("HolyLib:PreLuaAutoRefresh", "ax.hotreload.blockNative", function(relPath, fileName)
        if ( !ax.hotReloadSchedule ) then return end

        local rel = tostring(relPath or ""):gsub("\\", "/")
        local name = tostring(fileName or "")

        local path = rel .. name
        if ( !string.EndsWith(path, ".lua") ) then path = path .. ".lua" end

        if ( string.StartWith(path, "gamemodes/tgrp/gamemode/") or string.StartWith(path, "gamemodes/parallax/gamemode/modules/") ) then
            ax.hotReloadSchedule()
            return true
        end
    end)

    -- GMod's own Auto Refresh cycle is unreliable on Linux dedicated servers. This small
    -- poller watches our module and schema trees by mtime and feeds the same debounce timer.
    local WATCH_ROOTS = { "tgrp/gamemode/modules/", "tgrp/gamemode/schema/", "parallax/gamemode/modules/" }
    local watchTimes = nil
    local trackedPaths = {}
    local lastScan = 0

    local function CollectLuaFiles(dirPath, out)
        local files, dirs = file.Find(dirPath .. "*", "LUA")

        for i = 1, #files do
            local name = files[i]
            if ( string.EndsWith(name, ".lua") and !string.StartWith(name, "_") ) then
                out[#out + 1] = dirPath .. name
            end
        end

        for i = 1, #dirs do
            CollectLuaFiles(dirPath .. dirs[i] .. "/", out)
        end
    end

    local function RefreshTrackedPaths()
        local paths = {}
        for i = 1, #WATCH_ROOTS do
            CollectLuaFiles(WATCH_ROOTS[i], paths)
        end
        trackedPaths = paths
    end

    timer.Create("ax.hotreload.watch", 0.5, 0, function()
        if ( !cvarWatch:GetBool() or !ax.hotReloadSchedule ) then return end

        local now = CurTime()
        if ( now - lastScan >= 3 or !watchTimes ) then
            lastScan = now
            RefreshTrackedPaths()
        end

        local bFirst = watchTimes == nil
        local nextTimes = {}
        local bChanged = false

        for i = 1, #trackedPaths do
            local path = trackedPaths[i]
            local mtime = file.Time(path, "LUA") or 0
            nextTimes[path] = mtime

            if ( !bFirst and watchTimes[path] != mtime ) then
                bChanged = true
            end
        end

        if ( !bFirst and #trackedPaths != table.Count(watchTimes) ) then
            bChanged = true
        end

        watchTimes = nextTimes

        if ( bChanged ) then
            ax.hotReloadSchedule()
        end
    end)

    hook.Add("Tick", "ax.hotreload.queue", function()
        local queue = ax.hotreload.sendQueue
        local head = ax.hotreload.queueHead

        if ( head > #queue ) then
            if ( #queue > 0 ) then
                table.Empty(queue)
                ax.hotreload.queueHead = 1
            end

            return
        end

        for _ = 1, MAX_MESSAGES_PER_TICK do
            local packet = queue[head]
            if ( !packet ) then break end

            queue[head] = nil
            head = head + 1

            if ( packet.kind == 1 ) then
                net.Start(NET_NAME)
                    net.WriteUInt(1, 4)
                    net.WriteUInt(packet.chunkCount, 16)
                    net.WriteUInt(packet.total, 32)
                net.Broadcast()
            else
                net.Start(NET_NAME)
                    net.WriteUInt(2, 4)
                    net.WriteUInt(packet.index, 16)
                    net.WriteUInt(#packet.data, 16)
                    net.WriteData(packet.data, #packet.data)
                net.Broadcast()
            end
        end

        ax.hotreload.queueHead = head

        if ( head > #queue ) then
            table.Empty(queue)
            ax.hotreload.queueHead = 1
        end
    end)

    --- Queues the changed shared and client files of a reload pass for clients.
    -- Files are compared by content CRC against what was last queued. Packets leave through
    -- a per-tick queue so reliable buffers never overflow in one tick.
    -- @realm server
    -- @param includedFiles string[] Ordered list of normalized file paths the server included.
    function ax.hotreload:SendDelta(includedFiles)
        if ( !cvarEnabled:GetBool() or !istable(includedFiles) ) then return end

        local entries = {}
        local newCRC = {}
        local seen = {}

        for _, path in ipairs(includedFiles) do
            if ( seen[path] ) then continue end
            seen[path] = true

            if ( ax.util:DetectFileRealm(path) == "server" ) then continue end
            if ( path == "boot.lua" or string.EndsWith(path, "/boot.lua") ) then continue end

            local code = file.Read(path, "LUA")
            if ( !isstring(code) ) then continue end

            local crc = util.CRC(code)
            if ( self.lastSentCRC[path] == crc ) then continue end

            entries[#entries + 1] = { path = path, code = code }
            newCRC[path] = crc
        end

        if ( #entries == 0 ) then return end

        local compressed = util.Compress(SerializeEntries(entries))
        if ( !isstring(compressed) or #compressed == 0 ) then
            ax.util:PrintWarning("Hotreload push: failed to compress Lua delta.")
            return
        end

        local total = #compressed
        local chunkCount = math.ceil(total / CHUNK_SIZE)
        local queue = self.sendQueue

        queue[#queue + 1] = { kind = 1, chunkCount = chunkCount, total = total }

        for i = 1, chunkCount do
            local from = ( i - 1 ) * CHUNK_SIZE + 1
            local chunk = string.sub(compressed, from, from + CHUNK_SIZE - 1)
            queue[#queue + 1] = { kind = 2, index = i, data = chunk }
        end

        for path, crc in pairs(newCRC) do
            self.lastSentCRC[path] = crc
        end

        ax.util:PrintSuccess(string.format("Hotreload push: queued %d changed Lua file(s) for clients (%d compressed bytes, %d chunks).", #entries, total, chunkCount))
    end
end

if ( CLIENT ) then
    local incoming = nil

    local function ApplyDelta(compressed, expectedBytes)
        if ( !isstring(compressed) or #compressed != expectedBytes ) then
            ax.util:PrintWarning("Hotreload push: byte count mismatch, delta skipped.")
            return
        end

        local entries = DeserializeEntries(util.Decompress(compressed))
        if ( !istable(entries) ) then
            ax.util:PrintWarning("Hotreload push: received an invalid Lua delta, skipped.")
            return
        end

        ax.util.reloadFiles = ax.util.reloadFiles or {}
        for _, entry in ipairs(entries) do
            ax.util.reloadFiles[entry.path] = entry.code
        end

        local touchedModules = {}
        local applied = 0
        local failed = 0

        for _, entry in ipairs(entries) do
            local chunk, err = CompileString(entry.code, "gamemodes/" .. entry.path, false)
            if ( !isfunction(chunk) ) then
                ax.util:PrintError("Hotreload push compile failed in " .. entry.path .. ": " .. tostring(err))
                failed = failed + 1
            else
                local moduleFolder = string.match(entry.path, "^.-/modules/([^/]+)/")
                local mod = moduleFolder and ax.module and ax.module.stored[moduleFolder] or nil
                local prevModule = MODULE

                MODULE = mod
                local ok, runErr = pcall(chunk)
                MODULE = prevModule

                if ( !ok ) then
                    ax.util:PrintError("Hotreload push runtime error in " .. entry.path .. ": " .. tostring(runErr))
                    failed = failed + 1
                else
                    applied = applied + 1
                    if ( mod and moduleFolder ) then
                        touchedModules[moduleFolder] = mod
                    end
                end
            end
        end

        for _, mod in pairs(touchedModules) do
            if ( ax.hook and isstring(mod.uniqueID) ) then
                ax.hook:AttachHooks(mod, "module." .. mod.uniqueID)
            end
        end

        ax.util:PrintSuccess(string.format("Hotreload push: applied %d file(s) on client (%d failed).", applied, failed))

        timer.Simple(0, function()
            hook.Run("PostLuaRefresh")
        end)
    end

    net.Receive(NET_NAME, function()
        if ( !cvarEnabled:GetBool() ) then return end

        local kind = net.ReadUInt(4)

        if ( kind == 1 ) then
            local chunkCount = net.ReadUInt(16)
            local totalBytes = net.ReadUInt(32)

            if ( chunkCount == 0 or totalBytes == 0 ) then
                incoming = nil
                return
            end

            incoming = { chunks = {}, count = 0, expected = chunkCount, total = totalBytes }
            return
        end

        if ( kind != 2 or !incoming ) then return end

        local index = net.ReadUInt(16)
        local size = net.ReadUInt(16)
        local data = net.ReadData(size)

        if ( index < 1 or index > incoming.expected or #data != size ) then return end

        if ( incoming.chunks[index] == nil ) then
            incoming.chunks[index] = data
            incoming.count = incoming.count + 1
        end

        if ( incoming.count >= incoming.expected ) then
            local ordered = {}
            for i = 1, incoming.expected do
                if ( incoming.chunks[i] == nil ) then
                    ax.util:PrintWarning("Hotreload push: missing chunk, delta dropped.")
                    incoming = nil
                    return
                end

                ordered[i] = incoming.chunks[i]
            end

            local totalBytes = incoming.total
            incoming = nil

            ApplyDelta(table.concat(ordered, ""), totalBytes)
        end
    end)
end
