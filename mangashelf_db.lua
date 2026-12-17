--[[
mangashelf_db.lua -- rakuyomi's library, read straight from its sqlite file.

Read-only and server-free: the shelf must draw instantly, and rakuyomi's Rust
server takes seconds to start. WAL mode makes a concurrent read safe while the
server is writing. Results are cached against the size/mtime of the database,
its WAL and rakuyomi's per-manga language file, so a redraw costs a few stat()s.

Unread counts mirror rakuyomi: chapters that match the manga's preferred
scanlator (or have none), narrowed to the manga's chosen languages only when it
has chapters in two or more languages and the reader picked some (the same
rule as rakuyomi's "continue reading"). A manga whose chapter list has never
been fetched has total = 0 and unread = nil ("unknown"), not zero.
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local Util = require("mangashelf_util")

local DB = {}

DB.PATH = Util.RAKUYOMI_HOME .. "/database.db"
local LANG_FILE = DataStorage:getSettingsDir() .. "/rakuyomi_lang.lua"
local BUSY_TIMEOUT_MS = 2000

-- PublishingStatus as rakuyomi stores it (u8).
DB.STATUS_NAMES = {
    [0] = "Unknown", [1] = "Ongoing", [2] = "Completed",
    [3] = "Cancelled", [4] = "Hiatus", [5] = "Not published",
}
DB.STATUS_COMPLETED = 2

local LIBRARY_SQL_FULL = [[
SELECT ml.source_id, ml.manga_id,
       COALESCE(md.title, mi.title), COALESCE(md.author, mi.author),
       COALESCE(md.artist, mi.artist), md.description, md.tags,
       COALESCE(md.cover_url, mi.cover_url), md.status, md.viewer,
       ms.viewer, ms.preferred_scanlator
FROM manga_library ml
LEFT JOIN manga_details md ON md.source_id = ml.source_id AND md.id = ml.manga_id
LEFT JOIN manga_informations mi ON mi.source_id = ml.source_id AND mi.manga_id = ml.manga_id
LEFT JOIN manga_state ms ON ms.source_id = ml.source_id AND ms.manga_id = ml.manga_id
]]

-- Older rakuyomi schemas lack manga_details / manga_state.viewer.
local LIBRARY_SQL_MINIMAL = [[
SELECT ml.source_id, ml.manga_id, mi.title, mi.author, mi.artist, NULL, NULL,
       mi.cover_url, NULL, NULL, NULL, NULL
FROM manga_library ml
LEFT JOIN manga_informations mi ON mi.source_id = ml.source_id AND mi.manga_id = ml.manga_id
]]

local CHAPTER_GROUPS_SQL = [[
SELECT ci.source_id, ci.manga_id, ci.lang, ci.scanlator, COUNT(*),
       SUM(CASE WHEN cs.read = 1 THEN 1 ELSE 0 END), MAX(cs.last_read)
FROM manga_library ml
JOIN chapter_informations ci ON ci.source_id = ml.source_id AND ci.manga_id = ml.manga_id
LEFT JOIN chapter_state cs ON cs.source_id = ci.source_id AND cs.manga_id = ci.manga_id
                          AND cs.chapter_id = ci.chapter_id
GROUP BY ci.source_id, ci.manga_id, ci.lang, ci.scanlator
]]

local READ_STATE_SQL = [[
SELECT source_id, manga_id, SUM(CASE WHEN read = 1 THEN 1 ELSE 0 END), MAX(last_read)
FROM chapter_state GROUP BY source_id, manga_id
]]

local function query(conn, sql)
    local stmt = conn:prepare(sql)
    local rows = {}
    local row = stmt:step()
    while row do
        rows[#rows + 1] = row
        row = stmt:step()
    end
    stmt:close()
    return rows
end

local function statSig(path)
    local attr = lfs.attributes(path)
    if not attr then return "-" end
    return tostring(attr.size) .. "@" .. tostring(attr.modification)
end

function DB.signature()
    return table.concat({ statSig(DB.PATH), statSig(DB.PATH .. "-wal"), statSig(LANG_FILE) }, "|")
end

function DB.exists()
    return lfs.attributes(DB.PATH, "mode") == "file"
end

local function decodeTags(raw)
    if type(raw) ~= "string" or raw == "" then return nil end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return nil end
    local ok_dec, tags = pcall(rapidjson.decode, raw)
    if not ok_dec or type(tags) ~= "table" then return nil end
    local out = {}
    for _, t in ipairs(tags) do
        if type(t) == "string" and t ~= "" then out[#out + 1] = t end
    end
    return #out > 0 and out or nil
end

local function langSelections()
    local ok, s = pcall(LuaSettings.open, LuaSettings, LANG_FILE)
    if not ok or not s then return function() return nil end end
    return function(key)
        local sel = s:readSetting(key .. "_lang")
        if type(sel) == "table" and #sel > 0 then return sel end
        return nil
    end
end

-- Only a schema difference falls back; anything else (a busy database, say)
-- is raised so snapshot() keeps the last good data rather than caching
-- counts computed without the preferred scanlator.
local function readLibrary(conn)
    local ok, rows = pcall(query, conn, LIBRARY_SQL_FULL)
    if ok then return rows end
    if not tostring(rows):find("no such", 1, true) then error(rows, 0) end
    Util.log("db: older rakuyomi schema (", rows, "), using minimal query")
    return query(conn, LIBRARY_SQL_MINIMAL)
end

-- groups[key] = { {lang, scanlator, total, read, last_read}, ... }
local function readChapterGroups(conn)
    local groups = {}
    for _, r in ipairs(query(conn, CHAPTER_GROUPS_SQL)) do
        local key = Util.mangaKey(r[1], r[2])
        local list = groups[key]
        if not list then list = {}; groups[key] = list end
        list[#list + 1] = {
            lang = r[3] or "unknown", scanlator = r[4],
            total = Util.toNumber(r[5]) or 0, read = Util.toNumber(r[6]) or 0,
            last_read = Util.toNumber(r[7]),
        }
    end
    return groups
end

local function readStates(conn)
    local states = {}
    for _, r in ipairs(query(conn, READ_STATE_SQL)) do
        states[Util.mangaKey(r[1], r[2])] = {
            read = Util.toNumber(r[3]) or 0, last_read = Util.toNumber(r[4]),
        }
    end
    return states
end

-- Sum the chapter groups the reader would actually see in rakuyomi.
function DB.countChapters(groups, preferred_scanlator, selected_langs)
    if not groups or #groups == 0 then return 0, 0, nil end
    local langs, nlangs = {}, 0
    for _, g in ipairs(groups) do
        if not langs[g.lang] then langs[g.lang] = true; nlangs = nlangs + 1 end
    end
    local allowed
    if nlangs >= 2 and selected_langs then
        allowed = {}
        for _, l in ipairs(selected_langs) do allowed[l] = true end
    end
    local total, read, last_read = 0, 0, nil
    for _, g in ipairs(groups) do
        local lang_ok = not allowed or allowed[g.lang]
        local scan_ok = preferred_scanlator == nil or g.scanlator == nil
                        or g.scanlator == preferred_scanlator
        if lang_ok and scan_ok then
            total = total + g.total
            read = read + g.read
            if g.last_read and (not last_read or g.last_read > last_read) then
                last_read = g.last_read
            end
        end
    end
    return total, read, last_read
end

local function buildEntry(r, groups, states, langFor)
    local source_id, manga_id = r[1], r[2]
    local key = Util.mangaKey(source_id, manga_id)
    local state = states[key] or { read = 0 }
    local total, read, last_read = DB.countChapters(groups[key], r[12], langFor(key))
    local unread = nil
    if total > 0 then unread = math.max(0, total - read) end
    return {
        key = key,
        source_id = source_id,
        manga_id = manga_id,
        title = r[3] or manga_id,
        author = r[4],
        artist = r[5],
        description = r[6],
        tags = decodeTags(r[7]),
        cover_url = r[8],
        status = Util.toNumber(r[9]),
        source_viewer = Util.toNumber(r[10]),
        user_viewer = Util.toNumber(r[11]),
        preferred_scanlator = r[12],
        total = total,                       -- 0 = chapter list never fetched
        read = total > 0 and read or state.read,
        unread = unread,                     -- nil = unknown
        last_read = last_read or state.last_read,
    }
end

local function readAll()
    local SQ3 = require("lua-ljsqlite3/init")
    local conn = SQ3.open(DB.PATH, "ro")
    local ok, result = pcall(function()
        conn:set_busy_timeout(BUSY_TIMEOUT_MS)
        local library = readLibrary(conn)
        local groups = readChapterGroups(conn)
        local states = readStates(conn)
        local langFor = langSelections()
        local entries = {}
        for _, r in ipairs(library) do
            entries[#entries + 1] = buildEntry(r, groups, states, langFor)
        end
        return entries
    end)
    pcall(conn.close, conn)
    if not ok then error(result, 0) end
    return result
end

local _cache = nil   -- { sig = ..., entries = {...}, by_key = {...} }

-- snapshot() -> entries, by_key. Never throws; a failed read keeps the last good data.
function DB.snapshot()
    if not DB.exists() then return {}, {} end
    local sig = DB.signature()
    if _cache and _cache.sig == sig then return _cache.entries, _cache.by_key end
    local t0 = Util.clock()
    local ok, entries = pcall(readAll)
    if not ok then
        Util.log("db: read failed:", entries)
        if _cache then return _cache.entries, _cache.by_key end
        return {}, {}
    end
    local by_key = {}
    for _, e in ipairs(entries) do by_key[e.key] = e end
    _cache = { sig = sig, entries = entries, by_key = by_key }
    Util.log(string.format("db: %d manga read in %d ms", #entries, Util.clock() - t0))
    return entries, by_key
end

function DB.invalidate()
    _cache = nil
end

return DB
