--[[
mangashelf_history.lua -- keep rakuyomi chapters out of KOReader's history.

KOReader adds every document it opens to ReadHistory and stores it as
`lastfile`. A manga chapter is a <hash>.cbz under koreader/rakuyomi/downloads/,
so each chapter read became a "book": Bookshelf's RECENT shelf is built from
ReadHistory and its top panel from `lastfile`, and both filled up with hashes.
The manga themselves live on the Manga shelf, so here every chapter is taken
out of the history again and `lastfile` goes back to the last real book.
Reading progress is untouched: it lives in the chapter's .sdr and in rakuyomi's
own database.
]]

local Util = require("mangashelf_util")

local History = {}

History.SETTING = "hide_manga_from_history"
local MANGA_PATTERNS = { "/rakuyomi/downloads/", "/rakuyomi/tmpfs/" }

function History.enabled()
    return Util.settings():readSetting(History.SETTING) ~= false
end

function History.isMangaPath(path)
    if type(path) ~= "string" then return false end
    for _, pat in ipairs(MANGA_PATTERNS) do
        if path:find(pat, 1, true) then return true end
    end
    return false
end

-- Remove manga chapters from `hist` (a ReadHistory.hist-like array, newest
-- first) in place. Returns how many were removed. `remove(item, idx)` does the
-- removal when given (ReadHistory's own method), else table.remove.
-- The history is never emptied: KOReader's ReaderUI:onClose calls
-- ReadHistory:updateLastBookTime(), which indexes hist[1] unguarded, so with
-- nothing but manga in it the newest chapter stays until a real book exists.
-- `keep` (optional) is the chapter that is open right now: it stays until the
-- reader closes, because ReaderUI:onClose stamps hist[1] as "just read" and
-- that must land on the chapter, not on the last real book.
function History.pruneList(hist, remove, keep)
    local has_book = false
    for _, item in ipairs(hist) do
        if item and not History.isMangaPath(item.file) then has_book = true break end
    end
    local removed = 0
    for i = #hist, 1, -1 do
        local item = hist[i]
        if item and History.isMangaPath(item.file) and (has_book or i > 1)
                and not (keep and item.file == keep) then
            if remove then remove(item, i) else table.remove(hist, i) end
            removed = removed + 1
        end
    end
    return removed
end

-- The file `lastfile` should point at: the newest non-manga history entry
-- that still exists, or nil.
function History.lastRealBook(hist)
    for _, item in ipairs(hist) do
        if item.file and not History.isMangaPath(item.file) and Util.exists(item.file) then
            return item.file
        end
    end
    return nil
end

local function readHistory()
    local ok, ReadHistory = pcall(require, "readhistory")
    if ok and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table" then
        return ReadHistory
    end
    return nil
end

-- prune(reason, keep) -> removed count. Never throws.
function History.prune(reason, keep)
    if not History.enabled() then return 0 end
    local ok, removed = pcall(function()
        local RH = readHistory()
        if not RH then return 0 end
        local remove = nil
        if type(RH.removeItem) == "function" then
            remove = function(item, idx) RH:removeItem(item, idx, true) end
        end
        local n = History.pruneList(RH.hist, remove, keep)
        if n > 0 and type(RH._flush) == "function" then RH:_flush() end
        local settings = G_reader_settings
        if settings and History.isMangaPath(settings:readSetting("lastfile")) then
            local book = History.lastRealBook(RH.hist)
            if book then settings:saveSetting("lastfile", book) else settings:delSetting("lastfile") end
        end
        return n
    end)
    if not ok then
        Util.log("history: prune failed (", reason, "):", removed)
        return 0
    end
    if removed > 0 then Util.log("history: removed", removed, "manga chapter(s)", "(" .. tostring(reason) .. ")") end
    return removed
end

return History
