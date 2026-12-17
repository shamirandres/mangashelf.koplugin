--[[
mangashelf_source.lua -- the Bookshelf side: a list-mode shelf source (Bookshelf
SOURCE_API v1, see bookshelf.koplugin/SOURCE_API.md), three template tokens,
and a one-time "Manga" tab.

Records carry `rakuyomi://<source>/<key>` paths (remote: Bookshelf never looks
for a file, sidecar or statistics), the cached cover path, read progress as
book_pct, and a status: "finished" only for a completed series read to the end,
so a caught-up ongoing series is not faded out like a finished book.
]]

local UIManager = require("ui/uimanager")
local Actions = require("mangashelf_actions")
local Bridge = require("mangashelf_rakuyomi")
local Covers = require("mangashelf_covers")
local DB = require("mangashelf_db")
local Util = require("mangashelf_util")

local Source = {}

local TAB_ID = "manga"
local TAB_LABEL = "Manga"
local COVER_LINE = "[if:manga_unread]%manga_unread · [/if]%title"
local SORT_DEFAULT = { { key = "last_opened", reverse = true }, { key = "title", reverse = false } }
local MAX_TAB_SEED_ATTEMPTS = 3

local SOURCE_NAMES = {
    ["en.weebcentral"] = "Weeb Central", ["multi.mangadex"] = "MangaDex",
    ["en.mangak"] = "MangaK", ["multi.mangafire"] = "MangaFire",
    ["en.asurascans"] = "Asura Scans", ["multi.webtoon"] = "WEBTOON",
    ["multi.nhentai"] = "nhentai",
}

local function sourceName(id)
    if SOURCE_NAMES[id] then return SOURCE_NAMES[id] end
    local name = id:match("^[%w]+%.(.+)$") or id
    return name:sub(1, 1):upper() .. name:sub(2)
end

local _bs = nil            -- the latest Bookshelf instance we registered with
local _by_path = {}        -- filepath -> entry, for hooks and tokens
local _count = 0
local _shots_scheduled = false
Source.BUILD = 0

local function entryFor(book)
    if type(book) ~= "table" then return nil end
    local e = _by_path[book.filepath]
    if e then return e end
    local key = type(book.filepath) == "string" and book.filepath:match("/(%x+)$")
    if not key then return nil end
    local _, by_key = DB.snapshot()
    return by_key[key]
end
Source.entryFor = entryFor

function Source.changed()
    if _bs and _bs.sourceChanged then
        pcall(_bs.sourceChanged, _bs, Util.SOURCE_ID)
    end
end

local function statusOf(e)
    if e.total > 0 then
        if e.unread == 0 and e.status == DB.STATUS_COMPLETED then return "finished" end
        if e.read > 0 then return "reading" end
        return "unread"
    end
    return (e.read or 0) > 0 and "reading" or "unread"
end

local function describe(e)
    local stats = Actions.statsLine(e)
    if e.description and e.description ~= "" then
        return stats .. "\n\n" .. e.description
    end
    return stats
end

local function toRecord(e)
    e.source_name = e.source_name or sourceName(e.source_id)
    local path = Util.PREFIX .. e.source_id .. "/" .. e.key
    local status = statusOf(e)
    local pct = e.total > 0 and (e.read / e.total) or nil
    local authors = {}
    if e.author then authors[#authors + 1] = e.author end
    if e.artist and e.artist ~= e.author then authors[#authors + 1] = e.artist end
    _by_path[path] = e
    return {
        filepath = path,
        title = e.title,
        display_title = e.title,
        author = e.author,
        authors = #authors > 0 and authors or nil,
        description = describe(e),
        genres = e.tags,
        cover_image_path = Covers.pathFor(e),
        book_pct = pct,
        percent_finished = pct,
        status = status,
        read_status = status,
        last_opened = e.last_read,
        last_read_time = e.last_read,
        format = "MANGA",
        mangashelf_key = e.key,
    }
end

-- Proof screenshots for remote verification: twice after the first listing of
-- a new build, only while the shelf (not a book) is on screen. Off with the
-- setting verify_screenshots = false.
local function shelfOnScreen()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if not (ReaderUI and ReaderUI.instance) then return true end
    local Park = package.loaded["lib/bookshelf_reader_park"]
    local ok, parked = pcall(function() return Park and Park.isParked() end)
    return ok and parked == true
end

local function scheduleVerifyShots()
    if _shots_scheduled then return end
    _shots_scheduled = true
    local s = Util.settings()
    if s:readSetting("verify_screenshots") == false then return end
    if s:readSetting("verify_shots_build") == Source.BUILD then return end
    Util.saveSetting("verify_shots_build", Source.BUILD)
    for i, delay in ipairs({ 8, 25 }) do
        UIManager:scheduleIn(delay, function()
            if not shelfOnScreen() then
                Util.log("verify screenshot", i, "skipped: a reader is on screen")
                return
            end
            local path = string.format("%s/mangashelf_b%03d_%d.png", Util.SCREENSHOT_DIR, Source.BUILD, i)
            Util.mkdirp(Util.SCREENSHOT_DIR)
            local ok, err = pcall(function() require("device").screen:shot(path) end)
            Util.log("verify screenshot", path, ok and "OK" or ("FAIL " .. tostring(err)))
        end)
    end
end

function Source.records()
    local t0 = Util.clock()
    local entries = DB.snapshot()
    local out = {}
    for i, e in ipairs(entries) do out[i] = toRecord(e) end
    _count = #out
    if not Source._logged_list then
        Source._logged_list = true
        local nb, nbad, queued = Covers.stats()
        Util.log(string.format("list: %d records in %d ms; covers=%d badged=%d queued=%d",
            #out, Util.clock() - t0, nb, nbad, queued))
    end
    scheduleVerifyShots()
    return out
end

local spec = {
    api = 1,
    label = function() return "Manga (rakuyomi)" end,
    available = function() return DB.exists() end,
    list = function() return Source.records() end,
    remote_prefix = Util.PREFIX,
    sort_default = SORT_DEFAULT,
    new_shelf = function(draft)
        draft.cover_text = "custom"
        draft.cover_text_line = COVER_LINE
    end,
    owns = function(book)
        return type(book) == "table" and type(book.filepath) == "string"
            and book.filepath:sub(1, #Util.PREFIX) == Util.PREFIX
    end,
    open = function(book, ctx)
        local e = entryFor(book)
        if e then
            Bridge.continueReading(e, function() Actions.show(e, Source.ui, _count) end,
                type(ctx) == "table" and ctx.widget or nil)
        end
        return true
    end,
    info = function(book)
        local e = entryFor(book)
        if e then Actions.show(e, Source.ui, _count) end
    end,
    refresh = function(_source, _drill, done)
        Bridge.refreshLibrary(_count)
        if done then done() end
    end,
    -- Bookshelf calls this for every book whose progress changes; only a
    -- whole-library invalidation or one of ours drops the cache (the DB file
    -- signature already catches rakuyomi's own writes).
    invalidate = function(filepath)
        if filepath == nil or (type(filepath) == "string"
                and filepath:sub(1, #Util.PREFIX) == Util.PREFIX) then
            DB.invalidate()
        end
    end,
}

local function tokenDefs()
    return {
        manga_unread = {
            description = "rakuyomi: new chapters (\"12 new\")",
            expand = function(book)
                local e = entryFor(book)
                return (e and e.unread and e.unread > 0) and (e.unread .. " new") or ""
            end,
        },
        manga_chapters = {
            description = "rakuyomi: chapters read (\"45/120\")",
            expand = function(book)
                local e = entryFor(book)
                if not e then return "" end
                if e.total > 0 then return string.format("%d/%d", e.read, e.total) end
                return (e.read or 0) > 0 and (e.read .. " read") or ""
            end,
        },
        manga_source = {
            description = "rakuyomi: source name",
            expand = function(book)
                local e = entryFor(book)
                return e and (e.source_name or sourceName(e.source_id)) or ""
            end,
        },
    }
end

local function hasMangaTab(tabs)
    for _, tab in ipairs(tabs) do
        if type(tab) == "table" and type(tab.source) == "table"
                and tab.source.kind == Util.SOURCE_ID then
            return true
        end
    end
    return false
end

-- Bookshelf's tab list API: TabModel when this Bookshelf has it (it falls back
-- to the default shelves when none were ever saved, and keeps shelf-of-shelves
-- trees whole), else the raw settings store.
local function tabApi()
    local TabModel = package.loaded["lib/bookshelf_tab_model"]
    if TabModel and TabModel.load and TabModel.save and TabModel.insertAfter then
        return {
            load = TabModel.load,
            insert = function(tabs, tab) TabModel.insertAfter(tabs, "series", tab) end,
            save = TabModel.save,
        }
    end
    local Store = package.loaded["lib/bookshelf_settings_store"]
    if not (Store and Store.read and Store.save) then return nil end
    return {
        load = function() return Store.read("tabs") end,
        insert = function(tabs, tab)
            for i, t in ipairs(tabs) do
                if type(t) == "table" and t.id == "series" then return table.insert(tabs, i + 1, tab) end
            end
            tabs[#tabs + 1] = tab
        end,
        save = function(tabs)
            Store.save("tabs", tabs)
            if Store.flush then pcall(Store.flush) end
        end,
    }
end

-- Add the Manga tab once. Seeding stops for good once the tab has been seen,
-- so a reader who later deletes it does not get it back.
-- -> "present" | "inserted" | "unavailable" | "gave_up" | "seeded"
function Source.seedTab()
    local s = Util.settings()
    if s:isTrue("tab_seeded") then return "seeded" end
    local api = tabApi()
    local tabs = api and api.load()
    if type(tabs) ~= "table" or #tabs == 0 then return "unavailable" end
    if hasMangaTab(tabs) then
        Util.saveSetting("tab_seeded", true)
        Util.log("tab: Manga tab present")
        return "present"
    end
    local attempts = s:readSetting("tab_seed_attempts") or 0
    if attempts >= MAX_TAB_SEED_ATTEMPTS then return "gave_up" end
    local new_tabs = {}
    for i, tab in ipairs(tabs) do new_tabs[i] = tab end
    local id = TAB_ID
    for _, tab in ipairs(tabs) do
        if type(tab) == "table" and tab.id == id then id = TAB_ID .. "_rakuyomi" end
    end
    api.insert(new_tabs, {
        id = id,
        label = TAB_LABEL,
        enabled = true,
        filter = {},
        source = { kind = Util.SOURCE_ID },
        sort_priority = SORT_DEFAULT,
        cover_text = "custom",
        cover_text_line = COVER_LINE,
    })
    api.save(new_tabs)
    Util.saveSetting("tab_seed_attempts", attempts + 1)
    Util.log("tab: inserted Manga tab (attempt " .. (attempts + 1) .. ")")
    return "inserted"
end

-- attach(ui) -> true once registered with this UI's Bookshelf.
function Source.attach(ui)
    local bs = ui and ui.bookshelf
    if not (bs and bs.registerSource and (bs.SOURCE_API or 0) >= 1) then return false end
    local ok, why = bs:registerSource(Util.SOURCE_ID, spec)
    if not ok then
        Util.log("bookshelf refused the source:", why)
        return false
    end
    _bs = bs
    Source.ui = ui
    if bs.registerTokens and (bs.TOKENS_API or 0) >= 1 then
        local ok_t, why_t = bs:registerTokens("mangashelf", tokenDefs())
        if not ok_t then Util.log("bookshelf refused tokens:", why_t) end
    end
    local ok_seed, err = pcall(Source.seedTab)
    if not ok_seed then Util.log("tab seed failed:", err) end
    return true
end

Covers.setOnChanged(Source.changed)
Bridge.setOnChanged(function()
    DB.invalidate()
    Source.changed()
end)

return Source
