-- mangashelf_actions.lua -- the long-press menu for a manga on the shelf.
-- Everything here answers from local data first; only the actions that need
-- the source (chapters, refresh) start rakuyomi's server.

local ButtonDialog = require("ui/widget/buttondialog")
local UIManager = require("ui/uimanager")
local Bridge = require("mangashelf_rakuyomi")
local DB = require("mangashelf_db")

local Actions = {}

function Actions.statsLine(entry)
    local parts = {}
    if entry.unread and entry.unread > 0 then
        parts[#parts + 1] = entry.unread .. " new"
    end
    if entry.total and entry.total > 0 then
        parts[#parts + 1] = string.format("%d/%d read", entry.read or 0, entry.total)
    elseif entry.read and entry.read > 0 then
        parts[#parts + 1] = entry.read .. " read"
    end
    local status = entry.status and DB.STATUS_NAMES[entry.status]
    if status and status ~= "Unknown" then parts[#parts + 1] = status end
    parts[#parts + 1] = entry.source_name
    return table.concat(parts, " · ")
end

local function showAbout(entry)
    local TextViewer = require("ui/widget/textviewer")
    local lines = { Actions.statsLine(entry), "" }
    local by = {}
    if entry.author then by[#by + 1] = entry.author end
    if entry.artist and entry.artist ~= entry.author then by[#by + 1] = entry.artist end
    if #by > 0 then lines[#lines + 1] = table.concat(by, ", ") end
    if entry.tags then lines[#lines + 1] = table.concat(entry.tags, ", ") end
    lines[#lines + 1] = ""
    lines[#lines + 1] = entry.description
        or "No description yet: swipe down on the Manga shelf with Wi-Fi on to fetch details."
    UIManager:show(TextViewer:new{ title = entry.title, text = table.concat(lines, "\n") })
end

function Actions.show(entry, ui, count)
    local dialog
    local function run(fn)
        return function()
            UIManager:close(dialog)
            fn()
        end
    end
    dialog = ButtonDialog:new{
        title = entry.title .. "\n" .. Actions.statsLine(entry),
        title_align = "center",
        buttons = {
            { { text = "Continue reading", callback = run(function() Bridge.continueReading(entry) end) } },
            {
                { text = "Chapters", callback = run(function() Bridge.showChapters(entry) end) },
                { text = "About", callback = run(function() showAbout(entry) end) },
            },
            {
                { text = "Mark read…", callback = run(function() Bridge.markAllRead(entry) end) },
                { text = "Check for new", callback = run(function() Bridge.refreshManga(entry) end) },
            },
            {
                { text = "Check all manga", callback = run(function() Bridge.refreshLibrary(count) end) },
                { text = "Open rakuyomi", callback = run(function() Bridge.openLibrary(ui, entry) end) },
            },
        },
    }
    UIManager:show(dialog)
end

return Actions
