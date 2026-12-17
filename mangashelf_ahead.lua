--[[
mangashelf_ahead.lua -- keep the next chapters of what you're reading on disk.

rakuyomi's own preload (settings.json `preload_chapters`) only runs while a
chapter is open and online, so away from Wi-Fi the reader runs dry after one
chapter. Here, whenever Wi-Fi comes up (and after a library check, and on
demand), every manga read in the last AHEAD_DAYS gets its next chapter plus
`count` more downloaded, headless, through rakuyomi's own download-chapter job:
the same files, the same place, so rakuyomi opens them offline as if it had
preloaded them itself.

Downloads run one at a time (sources rate-limit), at most MAX_PER_RUN per
run, never below MIN_FREE_MB of free space, and a failing manga is skipped for
the rest of the run.
]]

local UIManager = require("ui/uimanager")
local Bridge = require("mangashelf_rakuyomi")
local DB = require("mangashelf_db")
local Util = require("mangashelf_util")

local Ahead = {}

Ahead.DEFAULT_COUNT = 5
Ahead.AHEAD_DAYS = 30
Ahead.MAX_MANGA = 15
Ahead.MAX_PER_RUN = 60
Ahead.MIN_FREE_MB = 500
Ahead.AUTO_MIN_INTERVAL_S = 3 * 3600
Ahead.AUTO_DELAY_S = 20            -- let Wi-Fi settle before starting the server
Ahead.JOB_TIMEOUT_S = 15 * 60      -- one chapter download; a stuck job ends the run

local _running = false
function Ahead.isRunning() return _running end

function Ahead.enabled()
    return Util.settings():readSetting("ahead_enabled") ~= false
end

function Ahead.count()
    local n = tonumber(Util.settings():readSetting("ahead_count"))
    if n and n >= 0 then return math.floor(n) end
    return Ahead.DEFAULT_COUNT
end

-- Manga worth keeping ahead: in the library, read within `days`, with unread
-- chapters (or an unknown count), most recently read first, capped.
function Ahead.candidates(entries, now, days, max_manga)
    local cutoff = now - days * 86400
    local list = {}
    for _, e in ipairs(entries) do
        local recent = e.last_read ~= nil and e.last_read >= cutoff
        local unread_left = e.unread == nil or e.unread > 0
        if recent and unread_left then list[#list + 1] = e end
    end
    table.sort(list, function(a, b) return a.last_read > b.last_read end)
    local out = {}
    for i = 1, math.min(#list, max_manga) do out[i] = list[i] end
    return out
end

-- The chapters to fetch: the chapter you'd open next (Bridge.pickChapter's
-- rule) and the `count` after it, minus those already downloaded or locked.
function Ahead.plan(chapters, count, isBefore, findNext)
    for i, c in ipairs(chapters) do
        if c.index == nil then c.index = i end
    end
    local front = Bridge.pickChapter(chapters, isBefore, findNext)
    local wanted, seen = {}, {}
    local c, steps = front, 0
    while c and steps <= count and not seen[c.id] do
        seen[c.id] = true
        if not c.downloaded and not c.locked then wanted[#wanted + 1] = c end
        steps = steps + 1
        c = findNext(chapters, c)
    end
    return wanted, front
end

local function freeMB()
    local ok, util = pcall(require, "util")
    if not ok or type(util.diskUsage) ~= "function" then return nil end
    local ok_du, usage = pcall(util.diskUsage, Util.RAKUYOMI_HOME)
    if not ok_du or type(usage) ~= "table" or not usage.available then return nil end
    return usage.available / (1024 * 1024)
end

local function notify(text)
    local Notification = require("ui/widget/notification")
    UIManager:show(Notification:new{ text = text })
end

-- Build the download queue: { {entry, chapter, front}, ... }.
local function buildQueue(Backend, entries, count)
    local isBefore = Bridge.rk("utils/isBeforeChapter")
    local findNext = Bridge.rk("chapters/findNextChapter")
    if not (isBefore and findNext) then return {}, "rakuyomi helpers missing" end
    local queue = {}
    for _, entry in ipairs(entries) do
        local ok, resp = pcall(Backend.listCachedChapters, entry.source_id, entry.manga_id)
        local chapters = ok and type(resp) == "table" and resp.type == "SUCCESS" and resp.body or {}
        if #chapters > 0 then
            chapters = Bridge.filterLanguages(entry, chapters)
            local ok_plan, wanted, front = pcall(Ahead.plan, chapters, count, isBefore, findNext)
            if ok_plan then
                for _, ch in ipairs(wanted) do
                    queue[#queue + 1] = { entry = entry, chapter = ch, front = front }
                end
            else
                Util.log("ahead: plan failed for", entry.title, ":", wanted)
            end
        end
        if #queue >= Ahead.MAX_PER_RUN then break end
    end
    while #queue > Ahead.MAX_PER_RUN do table.remove(queue) end
    return queue
end

local function finish(stats, reason)
    _running = false
    pcall(Util.log, string.format("ahead: done (%s): %d downloaded, %d failed, %d manga skipped",
        reason, stats.ok, stats.failed, stats.skipped_manga))
    pcall(function()
        if stats.ok > 0 then
            DB.invalidate()
            notify(string.format("Downloaded %d chapter%s ahead.", stats.ok, stats.ok == 1 and "" or "s"))
        elseif stats.manual then
            notify(reason == "nothing to do" and "All caught up: next chapters already downloaded."
                or ("Download ahead stopped: " .. reason))
        end
    end)
end

-- Download the queue one chapter at a time through rakuyomi's job API.
local function drain(Backend, queue, stats)
    local failed_manga = {}
    local i = 0
    local step
    -- Errors in a UIManager task are not caught by KOReader: every step after
    -- the first runs from nextTick, so each one is protected here, and an
    -- error ends the run instead of leaving _running stuck.
    local function safeStep()
        local ok, err = pcall(step)
        if not ok then
            pcall(Util.log, "ahead: step error:", err)
            finish(stats, "error")
        end
    end
    step = function()
        i = i + 1
        local job = queue[i]
        if not job then return finish(stats, "queue empty") end
        if not Bridge.isConnected() then return finish(stats, "Wi-Fi went away") end
        local free = freeMB()
        if free and free < Ahead.MIN_FREE_MB then return finish(stats, "low storage") end
        if failed_manga[job.entry.key] then return step() end
        local ch = job.chapter
        local job_id, err = Bridge.startJob(Backend, function()
            return Backend.createDownloadChapterJob(ch.source_id or job.entry.source_id,
                ch.manga_id or job.entry.manga_id, ch.id, ch.chapter_num, job.front and job.front.id or ch.id)
        end)
        if not job_id then
            stats.failed = stats.failed + 1
            failed_manga[job.entry.key] = true
            stats.skipped_manga = stats.skipped_manga + 1
            Util.log("ahead:", job.entry.title, "ch", tostring(ch.chapter_num), "not started:", err)
            return UIManager:nextTick(safeStep)
        end
        Bridge.pollJob(Backend, job_id, "ahead " .. tostring(ch.chapter_num), function(ok, job_err)
            if ok then
                stats.ok = stats.ok + 1
                Util.log("ahead:", job.entry.title, "ch", tostring(ch.chapter_num), "OK")
            else
                stats.failed = stats.failed + 1
                if not failed_manga[job.entry.key] then
                    failed_manga[job.entry.key] = true
                    stats.skipped_manga = stats.skipped_manga + 1
                end
                Util.log("ahead:", job.entry.title, "ch", tostring(ch.chapter_num), "failed:", job_err)
            end
            UIManager:nextTick(safeStep)
        end, Ahead.JOB_TIMEOUT_S)
    end
    safeStep()
end

-- run{ manual = bool } -> starts a background run; returns false if it didn't.
function Ahead.run(opts)
    opts = opts or {}
    if _running then
        if opts.manual then notify("Already downloading ahead…") end
        return false
    end
    if not opts.manual and (not Ahead.enabled() or Ahead.count() == 0) then return false end
    if not Bridge.isConnected() then
        if opts.manual then notify("Turn on Wi-Fi to download ahead.") end
        return false
    end
    local count = Ahead.count()
    local entries = Ahead.candidates(DB.snapshot(), os.time(), Ahead.AHEAD_DAYS, Ahead.MAX_MANGA)
    if #entries == 0 then
        if opts.manual then notify("No manga read in the last " .. Ahead.AHEAD_DAYS .. " days.") end
        return false
    end
    _running = true
    local stats = { ok = 0, failed = 0, skipped_manga = 0, manual = opts.manual }
    local ok, err = pcall(function()
        local Backend = Bridge.ensureBackend(not opts.manual)
        if not Backend then return finish(stats, "rakuyomi server unavailable") end
        local queue, why = buildQueue(Backend, entries, count)
        Util.log(string.format("ahead: %s run, %d manga, %d chapter(s) to fetch (count=%d)%s",
            opts.manual and "manual" or "auto", #entries, #queue, count, why and (" " .. why) or ""))
        Util.saveSetting("ahead_last_run", os.time())
        if #queue == 0 then return finish(stats, "nothing to do") end
        if opts.manual then notify(string.format("Downloading %d chapters ahead…", #queue)) end
        drain(Backend, queue, stats)
    end)
    if not ok then
        Util.log("ahead: run error:", err)
        _running = false
    end
    return ok
end

-- Wi-Fi came up: run once it has settled, at most every AUTO_MIN_INTERVAL_S.
local function dueForAuto()
    local last = tonumber(Util.settings():readSetting("ahead_last_run")) or 0
    return os.time() - last >= Ahead.AUTO_MIN_INTERVAL_S
end

function Ahead.onNetworkConnected()
    if not Ahead.enabled() or Ahead.count() == 0 or not dueForAuto() then return end
    UIManager:scheduleIn(Ahead.AUTO_DELAY_S, function()
        -- The file manager and a parked reader can both get the event.
        if _running or not dueForAuto() then return end
        local ok, err = pcall(Ahead.run, { manual = false })
        if not ok then Util.log("ahead: auto run error:", err) end
    end)
end

return Ahead
