--[[
    Parallax Framework
    Copyright (c) 2025-2026 Parallax Framework Contributors

    This file is part of the Parallax Framework and is licensed under the MIT License.
    You may use, copy, modify, merge, publish, distribute, and sublicense this file
    under the terms of the LICENSE file included with this project.

    Attribution is required. If you use or modify this file, you must retain this notice.
]]

--- Module management system for loading and retrieving modules.
-- Supports automatic inclusion of module files and directories.
-- @module ax.module

ax.module = ax.module or {}
ax.module.stored = ax.module.stored or {}

local STANDARD_DIRS = { "libraries", "meta", "core", "hooks", "networking", "interface" }

local function BuildSkipDirs(module)
    local skipDirs = {
        ["libraries"] = true,
        ["meta"] = true,
        ["core"] = true,
        ["hooks"] = true,
        ["networking"] = true,
        ["interface"] = true,
        ["factions"] = true,
        ["classes"] = true,
        ["ranks"] = true,
        ["items"] = true,
        ["entities"] = true,
        ["boot.lua"] = true,
    }

    if ( istable(module.ignorePaths) ) then
        for _, ignorePath in ipairs(module.ignorePaths) do
            skipDirs[ignorePath] = true
        end
    end

    return skipDirs
end

local function IsFileRecent(filePath, timeFilter)
    if ( !isnumber(timeFilter) or timeFilter <= 0 ) then return true end

    local fileTime = file.Time(filePath, "LUA")
    if ( !fileTime ) then return true end

    return os.time() - fileTime <= timeFilter
end

local function HasRecentFiles(dirPath, timeFilter)
    if ( !isnumber(timeFilter) or timeFilter <= 0 ) then return true end

    local files, directories = file.Find(dirPath .. "/*", "LUA")

    for i = 1, #files do
        local fileName = files[i]
        if ( !string.EndsWith(fileName, ".lua") ) then continue end

        if ( IsFileRecent(dirPath .. "/" .. fileName, timeFilter) ) then
            return true
        end
    end

    for i = 1, #directories do
        if ( HasRecentFiles(dirPath .. "/" .. directories[i], timeFilter) ) then
            return true
        end
    end

    return false
end

--- Include and load modules from a directory path.
-- Automatically loads both single-file modules and directory-based modules with boot.lua.
-- When MODULE.autoload is not false, a directory module loads its standard folders, extra
-- folders, registries and entities/ before OnLoaded. When MODULE.autoload == false, Parallax
-- loads only boot.lua and then runs OnLoaded and AttachHooks. The module includes every other
-- file itself through ax.util:Include, ax.util:IncludeDirectory and ax.util:LoadEntities.
-- During a time-filtered reload a module reloads as a whole unit when any of its files changed.
-- @realm shared
-- @param path string The directory path to search for modules
-- @param timeFilter number|nil Only reload directory modules with a file modified within this many seconds.
-- @usage ax.module:Include("parallax/gamemode/modules")
function ax.module:Include(path, timeFilter)
    local files, directories = file.Find(path .. "/*", "LUA")

    for i = 1, #files do
        local fileName = files[i]
        local filePath = path .. "/" .. fileName

        if ( !IsFileRecent(filePath, timeFilter) ) then
            ax.util:PrintDebug("Skipping unchanged module file: " .. fileName)
            continue
        end

        local moduleName = string.StripExtension(fileName)
        if ( string.sub(moduleName, 1, 1) == "_" ) then
            ax.util:PrintDebug("Skipping deprecated module file: " .. fileName)
            continue
        end

        local prefix = string.sub(moduleName, 1, 3)
        if ( prefix == "sh_" or prefix == "cl_" or prefix == "sv_" ) then
            moduleName = string.sub(moduleName, 4)
        end

        local scope = string.StartWith(path, "parallax/") and "framework" or "schema"
        local previousModule = MODULE

        MODULE = { uniqueID = moduleName, scope = scope, folder = moduleName }
        ax.util:Include(filePath)
        local loadedFileModule = MODULE
        self.stored[moduleName] = loadedFileModule

        ax.hook:AttachHooks(loadedFileModule, "module." .. tostring(loadedFileModule.uniqueID))

        ax.util:PrintSuccess("Module \"" .. tostring(loadedFileModule.name or moduleName) .. "\" initialized successfully.")
        MODULE = previousModule
    end

    for i = 1, #directories do
        local dirName = directories[i]
        local dirPath = path .. "/" .. dirName
        local bootFile = dirPath .. "/boot.lua"

        if ( !file.Exists(bootFile, "LUA") ) then continue end

        if ( string.sub(dirName, 1, 1) == "_" ) then
            ax.util:PrintDebug("Skipping deprecated module directory: " .. dirName)
            continue
        end

        if ( self.stored[dirName] != nil and !HasRecentFiles(dirPath, timeFilter) ) then
            ax.util:PrintDebug("Skipping unchanged module (no files modified within " .. timeFilter .. "s): " .. dirName)
            continue
        end

        local scope = string.StartWith(path, "parallax/") and "framework" or "schema"
        local previousModule = MODULE

        MODULE = { uniqueID = dirName, scope = scope, folder = dirName }

        local shouldLoad = ax.util:Include(bootFile, "shared")
        if ( shouldLoad == false ) then
            ax.util:PrintDebug("Module \"" .. dirName .. "\" returned false on boot, skipping load.")
            MODULE = previousModule
            continue
        end

        local loadedModule = MODULE
        self.stored[dirName] = loadedModule

        if ( loadedModule.autoload != false ) then
            for _, subDir in ipairs(STANDARD_DIRS) do
                ax.util:IncludeDirectory(dirPath .. "/" .. subDir, true, nil)
            end

            ax.util:IncludeDirectory(dirPath, true, BuildSkipDirs(loadedModule))

            ax.faction:Include(dirPath .. "/factions")
            ax.class:Include(dirPath .. "/classes")
            ax.rank:Include(dirPath .. "/ranks")
            ax.item:Include(dirPath .. "/items")
            ax.util:LoadEntities(dirPath .. "/entities")
        end

        ax.util:PrintSuccess("Module \"" .. tostring(loadedModule.name) .. "\" initialized successfully.")

        if ( isfunction(loadedModule.OnLoaded) ) then
            loadedModule:OnLoaded()
        end

        ax.hook:AttachHooks(loadedModule, "module." .. tostring(loadedModule.uniqueID))
        hook.Run("OnModuleLoaded", loadedModule)

        MODULE = previousModule
    end

    if ( files[1] == nil and directories[1] == nil ) then
        ax.util:PrintDebug("No modules found in path: " .. path)
    end
end

--- Get a loaded module by its unique identifier.
-- Retrieves a module that has been previously loaded.
-- @realm shared
-- @param name string The module's unique identifier
-- @return table|nil The module table if found, nil otherwise
-- @usage local myModule = ax.module:Get("example_module")
function ax.module:Get(name)
    if ( !name or name == "" ) then return nil end

    local module = self.stored[name]
    if ( !module ) then
        ax.util:PrintError("Module \"" .. tostring(name) .. "\" not found.")
        return nil
    end

    return module
end

--- Get all loaded modules.
-- @realm shared
-- @return table Map of unique id -> module table
-- @usage local modules = ax.module:GetAll()
function ax.module:GetAll()
    return self.stored
end

--- Get modules filtered by scope.
-- @realm shared
-- @param scope string Scope to filter by (`"framework"` or `"schema"`)
-- @return table Map of unique id -> module table
-- @usage local schemaModules = ax.module:GetByScope("schema")
function ax.module:GetByScope(scope)
    local modules = {}

    if ( !isstring(scope) or scope == "" ) then
        return modules
    end

    for key, value in pairs(self.stored) do
        if ( istable(value) and value.scope == scope ) then
            modules[key] = value
        end
    end

    return modules
end

--- Check if a module is loaded.
-- Tests whether a module with the given name has been successfully loaded.
-- @realm shared
-- @param name string The module's unique identifier
-- @return boolean True if the module is loaded, false otherwise
-- @usage if ax.module:IsLoaded("example_module") then print("Module available") end
function ax.module:IsLoaded(name)
    if ( !name or name == "" ) then return false end

    return self.stored[name] != nil
end
