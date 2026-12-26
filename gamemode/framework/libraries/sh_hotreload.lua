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
-- The client stores them in ax.util.reloadFiles, so its own reload pass reads the new code
-- instead of the stale file pack from connect time. Off by default. Never enable on a public server.
-- @module ax.hotreload

ax.hotreload = ax.hotreload or {}
ax.hotreload.lastSentCRC = ax.hotreload.lastSentCRC or {}

local NET_NAME = "ax.hotreload.push"
local CHUNK_SIZE = 16384

local cvarEnabled = CreateConVar("ax_hotreload_push", "0", FCVAR_ARCHIVE + FCVAR_REPLICATED, "Push changed shared/client Lua files to clients on hot reload. Development servers only.")

if ( SERVER ) then
    util.AddNetworkString(NET_NAME)

    --- Sends the changed shared and client files of a finished reload pass to all clients.
    -- Files are compared by content CRC against what was last sent. When nothing shared or
    -- client changed, no packets are sent and clients keep their current code.
    -- @realm server
    -- @param includedFiles table<string, boolean> Set of normalized file paths the server included.
    function ax.hotreload:SendDelta(includedFiles)
        if ( !cvarEnabled:GetBool() or !istable(includedFiles) ) then return end

        local delta = {}
        local fileCount = 0

        for path in pairs(includedFiles) do
            if ( ax.util:DetectFileRealm(path) == "server" ) then continue end

            local code = file.Read(path, "LUA")
            if ( !isstring(code) ) then continue end

            local crc = util.CRC(code)
            if ( self.lastSentCRC[path] == crc ) then continue end

            delta[path] = code
            self.lastSentCRC[path] = crc
            fileCount = fileCount + 1
        end

        if ( fileCount == 0 ) then return end

        local compressed = util.Compress(util.TableToJSON(delta))
        if ( !isstring(compressed) or #compressed == 0 ) then
            ax.util:PrintWarning("Hotreload push: failed to compress Lua delta.")
            return
        end

        local total = #compressed
        local chunkCount = math.ceil(total / CHUNK_SIZE)

        net.Start(NET_NAME)
            net.WriteUInt(1, 4)
            net.WriteUInt(chunkCount, 16)
            net.WriteUInt(total, 32)
        net.Send(nil)

        for i = 1, chunkCount do
            local from = ( i - 1 ) * CHUNK_SIZE + 1
            local chunk = string.sub(compressed, from, from + CHUNK_SIZE - 1)

            net.Start(NET_NAME)
                net.WriteUInt(2, 4)
                net.WriteUInt(i, 16)
                net.WriteData(chunk, #chunk)
            net.Send(nil)
        end

        ax.util:PrintSuccess(string.format("Hotreload push: sent %d changed Lua file(s) to clients (%d compressed bytes).", fileCount, total))
    end
end

if ( CLIENT ) then
    local incoming = nil

    local function ApplyDelta(compressed)
        local json = compressed and util.Decompress(compressed) or nil
        local files = isstring(json) and util.JSONToTable(json) or nil
        if ( !istable(files) ) then
            ax.util:PrintWarning("Hotreload push: received an invalid Lua delta, reload pass skipped.")
            return
        end

        ax.util.reloadFiles = ax.util.reloadFiles or {}
        local count = 0

        for path, code in pairs(files) do
            if ( isstring(path) and isstring(code) ) then
                ax.util.reloadFiles[path] = code
                count = count + 1
            end
        end

        if ( count == 0 ) then return end

        ax.util:PrintSuccess(string.format("Hotreload push: applying %d updated Lua file(s).", count))

        -- Run outside net.Receive so hooks and panels are not replaced mid-receive.
        timer.Simple(0, function()
            if ( cvarEnabled:GetBool() ) then
                ax.hotReloadNow()
            end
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

            incoming = { chunks = {}, count = 0, expected = chunkCount }
            return
        end

        if ( kind != 2 or !incoming ) then return end

        local index = net.ReadUInt(16)
        local size = net.ReadUInt(16)
        local data = net.ReadData(size)

        if ( index < 1 or index > incoming.expected ) then return end

        if ( incoming.chunks[index] == nil ) then
            incoming.chunks[index] = data
            incoming.count = incoming.count + 1
        end

        if ( incoming.count >= incoming.expected ) then
            local chunks = incoming.chunks
            incoming = nil

            ApplyDelta(table.concat(chunks, ""))
        end
    end)
end
