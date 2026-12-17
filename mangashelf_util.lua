-- mangashelf_util.lua -- paths, settings, the proof log and small helpers.

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Util = {}

Util.SOURCE_ID = "rakuyomi"
Util.PREFIX = "rakuyomi://"
Util.LOG_MAX_BYTES = 256 * 1024

local DATA_DIR = DataStorage:getDataDir()          -- /mnt/us/koreader on Kindle
Util.DATA_DIR = DATA_DIR
Util.HOME = DATA_DIR .. "/mangashelf"              -- covers/, badged/
Util.LOG_PATH = DATA_DIR .. "/mangashelf.log"      -- pulled over MTP for proof
Util.RAKUYOMI_HOME = DATA_DIR .. "/rakuyomi"
Util.SCREENSHOT_DIR = DATA_DIR .. "/screenshots"

local _settings
function Util.settings()
    if not _settings then
        _settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/mangashelf.lua")
    end
    return _settings
end

function Util.saveSetting(key, value)
    local s = Util.settings()
    s:saveSetting(key, value)
    s:flush()
end

function Util.log(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    local line = table.concat(parts, " ")
    logger.info("mangashelf:", line)
    local f = io.open(Util.LOG_PATH, "a")
    if f then
        f:write(os.date("[%Y-%m-%d %H:%M:%S] "), line, "\n")
        f:close()
    end
end

-- Keep the proof log bounded: start fresh when it has grown too large.
function Util.rotateLog()
    local size = lfs.attributes(Util.LOG_PATH, "size")
    if size and size > Util.LOG_MAX_BYTES then
        os.rename(Util.LOG_PATH, Util.LOG_PATH .. ".old")
    end
end

function Util.exists(path)
    return path ~= nil and lfs.attributes(path, "mode") ~= nil
end

-- Keeps a relative path relative: on Kindle DataStorage:getDataDir() is ".",
-- and build 2 turned "./mangashelf" into "/./mangashelf" (the read-only root
-- filesystem), so HOME was never created and every cover import/save failed.
function Util.mkdirp(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    local acc = nil
    for seg in path:gmatch("[^/]+") do
        if acc == nil then
            acc = (path:sub(1, 1) == "/" and "/" or "") .. seg
        else
            acc = acc .. "/" .. seg
        end
        if lfs.attributes(acc, "mode") ~= "directory" then lfs.mkdir(acc) end
    end
    return lfs.attributes(path, "mode") == "directory"
end

-- An absolute form of `path` for shell commands ("./x" -> "<cwd>/x").
function Util.absPath(path)
    if path:sub(1, 1) == "/" or path:match("^%a:") then return path end
    local ok, cwd = pcall(lfs.currentdir)
    if not ok or type(cwd) ~= "string" or cwd == "" then return path end
    return cwd .. "/" .. path:gsub("^%./", "")
end

-- Count the files in a directory (0 when it doesn't exist).
function Util.countFiles(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local n = 0
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." then n = n + 1 end
    end
    return n
end

-- Shell-quote a path for os.execute (single quotes, escaped).
function Util.shq(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local _md5
function Util.md5(s)
    if not _md5 then _md5 = require("ffi/sha2").md5 end
    return _md5(s)
end

-- The cover/manga key, shared with tools/fetch_covers.py and rakuyomi's own
-- per-manga settings keys: md5("<source_id>/<manga_id>").
function Util.mangaKey(source_id, manga_id)
    return Util.md5(source_id .. "/" .. manga_id)
end

function Util.toNumber(v)
    if v == nil then return nil end
    return tonumber(v)
end

-- Seconds since `t0` with millisecond resolution, for the proof log.
function Util.clock()
    local ok, time = pcall(require, "ui/time")
    if ok and time and time.now then
        return time.to_ms(time.now())
    end
    return os.clock() * 1000
end

return Util
