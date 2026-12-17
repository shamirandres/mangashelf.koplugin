--[[
mangashelf_rakuyomi.lua -- drive rakuyomi from Bookshelf without its screens.

rakuyomi's modules (Backend, ChapterListing, ...) are shared through
package.loaded once rakuyomi has loaded, so the server it starts here is the
same one rakuyomi itself uses. Reading goes through rakuyomi's own reader
plumbing (ChapterListing:openChapterOnReader), exactly as its "continue
reading" does, so progress, next-chapter and end-of-chapter behave the same.
]]

local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Util = require("mangashelf_util")

local Bridge = {}

local JOB_POLL_S = 2
local _on_changed = nil
function Bridge.setOnChanged(fn) _on_changed = fn end
local function changed() if _on_changed then pcall(_on_changed) end end

local function rakuyomiDir()
    for _, dir in ipairs({ DataStorage:getDataDir() .. "/plugins/rakuyomi.koplugin",
                           "plugins/rakuyomi.koplugin" }) do
        if Util.exists(dir .. "/Backend.lua") then return dir end
    end
    return nil
end

-- rk(name) -> one of rakuyomi's modules: the loaded instance when rakuyomi is
-- running (shared state), else loaded from its plugin directory.
local function rk(name)
    local mod = package.loaded[name]
    if mod ~= nil then return mod end
    if not package.loaded["Backend"] then return nil end   -- rakuyomi not loaded
    local dir = rakuyomiDir()
    if not dir then return nil end
    local saved = package.path
    package.path = dir .. "/?.lua;" .. saved
    local ok, loaded = pcall(require, name)
    package.path = saved
    return ok and loaded or nil
end
Bridge.rk = rk

function Bridge.available()
    return package.loaded["Backend"] ~= nil and package.loaded["ChapterListing"] ~= nil
end

local function toast(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

local function showError(text)
    local ErrorDialog = rk("ErrorDialog")
    if ErrorDialog then ErrorDialog:show(text) else toast(text, 6) end
end

-- ensureBackend(quiet) -> Backend or nil. Starting rakuyomi's server blocks
-- for up to a few seconds, so say so on screen first (unless quiet: the
-- background download-ahead only logs).
local function ensureBackend(quiet)
    local Backend = rk("Backend")
    if not Backend then
        if quiet then Util.log("rakuyomi not loaded") else
            toast("rakuyomi isn't enabled, so manga can't be opened from the shelf.", 5)
        end
        return nil
    end
    if Backend.getInitialized() and Backend.running() then return Backend end
    local notice
    if not quiet then
        notice = InfoMessage:new{ text = "Starting rakuyomi…" }
        UIManager:show(notice)
        UIManager:forceRePaint()
    end
    local ok, err = pcall(Backend.getBackend)
    if notice then UIManager:close(notice) end
    if not ok or not Backend.getInitialized() then
        local msg = "rakuyomi's server didn't start.\n\n" .. tostring(ok and Backend.getLogs() or err)
        if quiet then Util.log(msg) else showError(msg) end
        return nil
    end
    return Backend
end
Bridge.ensureBackend = ensureBackend

function Bridge.serverRunning()
    local Backend = package.loaded["Backend"]
    return Backend ~= nil and Backend.getInitialized() and Backend.running() or false
end

-- The Manga object rakuyomi's screens expect, built from the shelf entry.
local function mangaFor(entry)
    local Backend = rk("Backend")
    local names = Backend and Backend.MangaViewerName or {}
    local viewer = entry.user_viewer or entry.source_viewer or 0
    return {
        id = entry.manga_id,
        source = { id = entry.source_id, name = entry.source_name or entry.source_id },
        title = entry.title,
        in_library = true,
        unread_chapters_count = entry.unread,
        last_read = entry.last_read,
        viewer = names[viewer] or "DefaultViewer",
        state_viewer = entry.user_viewer ~= nil,
    }
end
Bridge.mangaFor = mangaFor

local function isConnected()
    local NetworkMgr = require("ui/network/manager")
    return NetworkMgr:isConnected()
end

-- Chapters as rakuyomi lists them, fetching the list from the source first
-- when none is cached yet (a library imported from Mihon starts that way).
local function loadChapters(Backend, entry)
    local resp = Backend.listCachedChapters(entry.source_id, entry.manga_id)
    local chapters = resp.type == "SUCCESS" and resp.body or {}
    if #chapters > 0 or not isConnected() then return chapters end
    local LoadingDialog = rk("LoadingDialog")
    local cancel_id = Backend.createCancelId()
    local refreshed, cancelled = LoadingDialog:showAndRun("Fetching chapters…", function()
        return Backend.refreshChapters(cancel_id, entry.source_id, entry.manga_id)
    end, function() Backend.cancel(cancel_id) end)
    if cancelled then return nil end
    if refreshed and refreshed.type == "ERROR" then
        showError("Couldn't fetch chapters for " .. entry.title .. ".\n\n" .. tostring(refreshed.message))
        return nil
    end
    resp = Backend.listCachedChapters(entry.source_id, entry.manga_id)
    return resp.type == "SUCCESS" and resp.body or {}
end

-- Same language rule as rakuyomi's continue reading.
local function filterLanguages(entry, chapters)
    local seen, langs = {}, {}
    for _, c in ipairs(chapters) do
        local lang = c.lang or "unknown"
        if not seen[lang] then seen[lang] = true; langs[#langs + 1] = lang end
    end
    if #langs < 2 then return chapters end
    local LuaSettings = require("luasettings")
    local s = LuaSettings:open(DataStorage:getSettingsDir() .. "/rakuyomi_lang.lua")
    local selected = s:readSetting(entry.key .. "_lang")
    if type(selected) ~= "table" or #selected == 0 then return chapters end
    local filter = rk("utils/filterChaptersByLang")
    return filter and filter(chapters, selected) or chapters
end
Bridge.filterLanguages = filterLanguages
Bridge.isConnected = isConnected

-- The chapter to read: the started-but-unfinished one at the reading front,
-- else the one after the last finished chapter, else the first chapter.
-- (rakuyomi's findLastRead re-opens the last FINISHED chapter, which for a
-- library imported with read flags is a chapter already read.)
function Bridge.pickChapter(chapters, isBefore, findNext)
    local front
    for _, c in ipairs(chapters) do
        if (c.read or c.last_read ~= nil) and (not front or isBefore(front, c)) then
            front = c
        end
    end
    if not front then
        local first
        for _, c in ipairs(chapters) do
            if not c.locked and (not first or isBefore(c, first)) then first = c end
        end
        return first
    end
    if not front.read then return front end
    return findNext(chapters, front)
end

-- Bookshelf's own pre-read bookkeeping (bookshelf_widget.lua _launchReader),
-- for a reader rakuyomi opens on our behalf:
--  * a reader Bookshelf hot-parked under the shelf still counts as "showing"
--    for rakuyomi, which would then swap the document inside that hidden
--    reader; clearing the flag makes rakuyomi open a fresh reader, and the
--    parked one tears itself down exactly as for Bookshelf's book switches;
--  * that teardown runs DocCache:serialize, which Bookshelf guards by
--    refreshing the snapshot first (its issue 396).
local function beforeReaderSwitch()
    local Park = package.loaded["lib/bookshelf_reader_park"]
    local ok, parked = pcall(function() return Park and Park.isParked() end)
    if ok and parked then
        local MangaReader = rk("MangaReader")
        if MangaReader then MangaReader.is_showing = false end
    end
    local ok_dc, DocCache = pcall(require, "document/doccache")
    if ok_dc and DocCache and DocCache.refreshSnapshot then
        pcall(function() DocCache:refreshSnapshot() end)
    end
end

-- Once the reader is up: closing it returns to the shelf (Bookshelf re-shows
-- only for books it launched, via _opened_book), and rakuyomi's own "go back"
-- also lands on the shelf instead of its chapter list.
local function afterReaderShown(widget)
    if widget then
        pcall(function()
            widget._opened_book = true
            widget._hero_current_memo = nil
        end)
    end
    local MangaReader = rk("MangaReader")
    if MangaReader then
        MangaReader.on_return_callback = function() changed() end
    end
end

local function openChapter(Backend, manga, chapters, chapter, widget)
    local settings_resp = Backend.getSettings()
    if settings_resp.type == "ERROR" then showError(settings_resp.message) return end
    local settings = settings_resp.body
    local ChapterListing = rk("ChapterListing")
    local on_return = function() changed() end
    local listing = ChapterListing:new{
        manga = manga,
        chapter_sorting_mode = settings.chapter_sorting_mode,
        on_return_callback = on_return,
        covers_fullscreen = true,
        preload_count = settings.preload_chapters,
    }
    listing.on_return_callback = on_return
    listing.chapters = chapters
    -- rakuyomi re-enters openChapterOnReader for every next/previous chapter;
    -- an instance-level wrapper (rakuyomi itself is untouched) keeps "go back"
    -- pointing at the shelf for all of them.
    local open_on_reader = listing.openChapterOnReader
    listing.openChapterOnReader = function(self, next_chapter, job, on_opened)
        return open_on_reader(self, next_chapter, job, function(...)
            afterReaderShown(widget)
            if on_opened then return on_opened(...) end
        end)
    end
    beforeReaderSwitch()
    listing:openChapterOnReader(chapter, nil, nil)
end

-- Tap on a manga: straight into the chapter to read. `widget` is the
-- Bookshelf shelf (ctx.widget of the source's open hook), or nil.
function Bridge.continueReading(entry, on_caught_up, widget)
    Trapper:wrap(function()
        local Backend = ensureBackend()
        if not Backend then return end
        local chapters = loadChapters(Backend, entry)
        if chapters == nil then return end
        if #chapters == 0 then
            toast("No chapters for " .. entry.title .. " yet.\nTurn on Wi-Fi and try again.", 5)
            return
        end
        chapters = filterLanguages(entry, chapters)
        local isBefore = rk("utils/isBeforeChapter")
        local findNext = rk("chapters/findNextChapter")
        local chapter = Bridge.pickChapter(chapters, isBefore, findNext)
        if not chapter then
            if on_caught_up then on_caught_up() else toast("You're caught up on " .. entry.title .. ".") end
            return
        end
        Util.log("open:", entry.title, "chapter", tostring(chapter.chapter_num), chapter.id)
        openChapter(Backend, mangaFor(entry), chapters, chapter, widget)
    end)
end

function Bridge.showChapters(entry)
    Trapper:wrap(function()
        local Backend = ensureBackend()
        if not Backend then return end
        local ChapterListing = rk("ChapterListing")
        ChapterListing:fetchAndShow(mangaFor(entry), function() changed() end, true)
    end)
end

function Bridge.markAllRead(entry)
    Trapper:wrap(function()
        local Backend = ensureBackend()
        if not Backend then return end
        local ChapterListing = rk("ChapterListing")
        ChapterListing:openMarkDialog(mangaFor(entry), true, function() changed() end)
    end)
end

function Bridge.refreshManga(entry)
    Trapper:wrap(function()
        if not isConnected() then toast("Turn on Wi-Fi to check for new chapters.") return end
        local Backend = ensureBackend()
        if not Backend then return end
        local LoadingDialog = rk("LoadingDialog")
        local cancel_id = Backend.createCancelId()
        local resp, cancelled = LoadingDialog:showAndRun("Checking " .. entry.title .. "…", function()
            return Backend.refreshChapters(cancel_id, entry.source_id, entry.manga_id)
        end, function() Backend.cancel(cancel_id) end)
        if cancelled then return end
        if resp and resp.type == "ERROR" then showError(tostring(resp.message)) return end
        changed()
    end)
end

function Bridge.openLibrary(ui, entry)
    if ui and ui.rakuyomi and ui.rakuyomi.openLibraryView then
        ui.rakuyomi:openLibraryView({
            focus_manga_id = entry and entry.manga_id,
            focus_manga_source_id = entry and entry.source_id,
        })
    else
        toast("rakuyomi isn't enabled.")
    end
end

-- ------------------------------------------------- whole-library refresh ---

local _refreshing = false

-- Poll a rakuyomi job from UIManager tasks. Errors raised in a scheduled task
-- are not caught by KOReader, so every step here is protected, and on_done is
-- called exactly once.
local JOB_TIMEOUT_S = 60 * 60   -- whole-library checks can be slow; callers may pass less

local function pollJob(Backend, job_id, label, on_done, timeout_s)
    local deadline = os.time() + (timeout_s or JOB_TIMEOUT_S)
    local function finish(ok, err)
        local ok_cb, cb_err = pcall(on_done, ok, err)
        if not ok_cb then Util.log("refresh:", label, "callback failed:", cb_err) end
    end
    local function poll()
        if not Bridge.serverRunning() then return finish(false, "rakuyomi's server stopped") end
        if os.time() > deadline then return finish(false, "timed out") end
        local ok, resp = pcall(Backend.getJobDetails, job_id)
        if not ok or type(resp) ~= "table" or resp.type == "ERROR" then
            return finish(false, ok and type(resp) == "table" and resp.message or resp)
        end
        local details = resp.body or {}
        if details.type == "PENDING" then
            UIManager:scheduleIn(JOB_POLL_S, poll)
            return
        end
        local success = details.type == "COMPLETED"
        finish(success, not success and type(details.data) == "table" and details.data.message or nil)
    end
    Util.log("refresh:", label, "job", tostring(job_id))
    UIManager:scheduleIn(JOB_POLL_S, poll)
end

local function startJob(Backend, starter)
    if not Bridge.serverRunning() then return nil, "rakuyomi's server stopped" end
    local ok, resp = pcall(starter)
    if not ok then return nil, resp end
    if type(resp) ~= "table" or resp.type ~= "SUCCESS" then
        return nil, type(resp) == "table" and resp.message or "no response"
    end
    return resp.body
end

Bridge.pollJob = pollJob
Bridge.startJob = startJob

local _on_refreshed = nil   -- called after a whole-library check finishes
function Bridge.setOnRefreshed(fn) _on_refreshed = fn end

local function endRefresh(text)
    _refreshing = false
    changed()
    UIManager:show(Notification:new{ text = text })
    if _on_refreshed then pcall(_on_refreshed) end
end

-- Check every library manga for new chapters (then refresh details, which
-- brings descriptions), in the background. `count` is for the message only.
function Bridge.refreshLibrary(count)
    if _refreshing then
        UIManager:show(Notification:new{ text = "Already checking for new chapters…" })
        return
    end
    if not isConnected() then
        toast("Turn on Wi-Fi to check for new chapters.")
        return
    end
    Trapper:wrap(function()
        local Backend = ensureBackend()
        if not Backend then return end
        local job_id, err = startJob(Backend, Backend.refreshLibraryChaptersJob)
        if not job_id then showError("Couldn't start the chapter check.\n\n" .. tostring(err)) return end
        _refreshing = true
        UIManager:show(Notification:new{
            text = string.format("Checking %d manga for new chapters…", count or 0),
        })
        pollJob(Backend, job_id, "chapters", function(ok, chapters_err)
            Util.log("refresh: chapters", ok and "done" or ("failed: " .. tostring(chapters_err)))
            local done_text = ok and "Manga up to date." or "Chapter check failed."
            local details_id = startJob(Backend, Backend.refreshLibraryDetailsJob)
            if not details_id then return endRefresh(done_text) end
            changed()
            pollJob(Backend, details_id, "details", function(ok2, details_err)
                Util.log("refresh: details", ok2 and "done" or ("failed: " .. tostring(details_err)))
                endRefresh(done_text)
            end)
        end)
    end)
end

function Bridge.isRefreshing() return _refreshing end

return Bridge
