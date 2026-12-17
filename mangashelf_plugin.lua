-- mangashelf_plugin.lua -- the KOReader plugin: registers the rakuyomi shelf
-- source with Bookshelf in every UI (file browser and reader) and adds a small
-- menu under Tools. Loaded by ../main.lua, which sets BUILD.

local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Ahead = require("mangashelf_ahead")
local Bridge = require("mangashelf_rakuyomi")
local Covers = require("mangashelf_covers")
local DB = require("mangashelf_db")
local History = require("mangashelf_history")
local Source = require("mangashelf_source")
local Util = require("mangashelf_util")

local MangaShelf = WidgetContainer:extend{
    name = "mangashelf",
    is_doc_only = false,
}

local _session_started = false

local function startSession(build)
    if _session_started then return end
    _session_started = true
    Util.rotateLog()
    Source.BUILD = build or 0
    Util.log(string.format("=== mangashelf build %s start; db=%s; rakuyomi=%s",
        tostring(build), tostring(DB.exists()), tostring(Bridge.available())))
    local ok, err = pcall(Covers.importBundles)
    if not ok then Util.log("covers: import error:", err) end
    -- A library check that found new chapters: fetch the next ones too.
    Bridge.setOnRefreshed(function()
        UIManager:nextTick(function() pcall(Ahead.run, { manual = false }) end)
    end)
end

function MangaShelf:init()
    startSession(self.BUILD)
    History.prune("init", self.ui and self.ui.document and self.ui.document.file)
    local ui = self.ui
    if not Source.attach(ui) then
        -- Plugins load in name order, but stay safe if Bookshelf comes later.
        UIManager:nextTick(function()
            if not Source.attach(ui) then Util.log("bookshelf not available in", ui and ui.name) end
        end)
    end
    if ui and ui.menu and ui.menu.registerToMainMenu then
        ui.menu:registerToMainMenu(self)
    end
end

-- Wi-Fi is back: covers that could not download may be tried again, and the
-- next chapters of what's being read get downloaded.
function MangaShelf:onNetworkConnected()
    Covers.resetSession()
    Ahead.onNetworkConnected()
end

-- KOReader has just put the opened chapter in its history and `lastfile`.
-- Earlier chapters go now and `lastfile` points back at the last real book
-- (Bookshelf's RECENT shelf and top panel read those two); the open chapter
-- itself goes once the reader closes (see History.pruneList's `keep`).
function MangaShelf:onReaderReady()
    local file = self.ui and self.ui.document and self.ui.document.file
    if History.isMangaPath(file) then
        History.prune("opened", file)
        -- and once more after ReaderUI has finished its own bookkeeping
        UIManager:scheduleIn(1, function() History.prune("opened+1s", file) end)
    end
end

function MangaShelf:onCloseDocument()
    local file = self.ui and self.ui.document and self.ui.document.file
    if History.isMangaPath(file) then
        UIManager:nextTick(function() History.prune("closed") end)
    end
end

local COUNT_CHOICES = { 0, 2, 3, 5, 8, 10 }

local function countMenu()
    local items = {}
    for _, n in ipairs(COUNT_CHOICES) do
        items[#items + 1] = {
            text = n == 0 and "Off" or string.format("%d chapters", n),
            checked_func = function() return Ahead.count() == n end,
            radio = true,
            keep_menu_open = true,
            callback = function() Util.saveSetting("ahead_count", n) end,
        }
    end
    return items
end

function MangaShelf:addToMainMenu(menu_items)
    menu_items.mangashelf = {
        text = "Manga shelf",
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = "Check all manga for new chapters",
                callback = function()
                    local entries = DB.snapshot()
                    Bridge.refreshLibrary(#entries)
                end,
            },
            {
                text = "Download next chapters now",
                callback = function() Ahead.run({ manual = true }) end,
            },
            {
                text_func = function()
                    local n = Ahead.count()
                    return n == 0 and "Keep ahead: off" or string.format("Keep ahead: next %d chapters", n)
                end,
                sub_item_table_func = countMenu,
            },
            {
                text = "Download ahead automatically on Wi-Fi",
                checked_func = function() return Ahead.enabled() end,
                callback = function() Util.saveSetting("ahead_enabled", not Ahead.enabled()) end,
            },
            {
                text = "Keep manga chapters out of history",
                checked_func = function() return History.enabled() end,
                callback = function()
                    Util.saveSetting(History.SETTING, not History.enabled())
                    History.prune("setting")
                end,
                separator = true,
            },
            {
                text = "Add the Manga tab to Bookshelf again",
                callback = function()
                    Util.saveSetting("tab_seeded", false)
                    Util.saveSetting("tab_seed_attempts", 0)
                    local status = Source.seedTab()
                    local messages = {
                        inserted = "Added. Reopen Bookshelf to see the Manga tab.",
                        present = "Bookshelf already has a Manga tab.",
                    }
                    UIManager:show(require("ui/widget/infomessage"):new{
                        text = messages[status] or "Couldn't reach Bookshelf's shelves. Is Bookshelf enabled?",
                        timeout = 4,
                    })
                end,
            },
            {
                text = "Rebuild covers and badges",
                callback = function()
                    Covers.rescan()
                    DB.invalidate()
                    Source.changed()
                end,
            },
        },
    }
end

return MangaShelf
