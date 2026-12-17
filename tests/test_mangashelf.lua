-- test_mangashelf.lua -- run by tests/run_tests.py under lupa's LuaJIT with
-- koreader_stubs.lua loaded. FIXTURE ("base" | "synthetic") and EXPECT come
-- from Python. Every behaviour test pairs a positive check with a negative /
-- conservation check (what must NOT change or be counted).

local results = { pass = 0, fail = 0, lines = {} }
local function check(name, cond, detail)
    if cond then
        results.pass = results.pass + 1
        results.lines[#results.lines + 1] = "PASS " .. name
    else
        results.fail = results.fail + 1
        results.lines[#results.lines + 1] = "FAIL " .. name .. (detail and (" -- " .. tostring(detail)) or "")
    end
end
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then check(name .. " (raised)", false, err) end
end

local Util = require("mangashelf_util")
local DB = require("mangashelf_db")
local Covers = require("mangashelf_covers")
local Bridge = require("mangashelf_rakuyomi")
local Source = require("mangashelf_source")
local Plugin = require("mangashelf_plugin")
local UIManager = require("ui/uimanager")

-- Self-contained chapter ordering helpers matching rakuyomi's contract.
local function isBefore(a, b)
    return (a.chapter_num or 0) < (b.chapter_num or 0)
end
local function findNext(chapters, cur)
    local best
    for _, c in ipairs(chapters) do
        if isBefore(cur, c) and (not best or isBefore(c, best)) then
            best = c
        end
    end
    return best
end

check("modules load", Util and DB and Covers and Bridge and Source and Plugin)

-- ------------------------------------------------------------ pure logic ---
test("countChapters", function()
    local t, r, lr = DB.countChapters(nil, nil, nil)
    check("countChapters: no groups -> 0,0,nil", t == 0 and r == 0 and lr == nil)

    local g = {
        { lang = "en", scanlator = "A", total = 4, read = 4, last_read = 10 },
        { lang = "en", scanlator = "B", total = 4, read = 1, last_read = 30 },
        { lang = "en", scanlator = nil, total = 1, read = 0, last_read = nil },
    }
    t, r, lr = DB.countChapters(g, nil, nil)
    check("countChapters: no preference counts every scanlator", t == 9 and r == 5 and lr == 30, t .. "/" .. r)
    t, r, lr = DB.countChapters(g, "A", nil)
    check("countChapters: preferred scanlator keeps A + unattributed", t == 5 and r == 4, t .. "/" .. r)
    check("countChapters: preferred scanlator drops B's last_read", lr == 10, lr)

    local ml = {
        { lang = "en", total = 5, read = 2 },
        { lang = "es", total = 5, read = 5 },
    }
    t, r = DB.countChapters(ml, nil, { "en" })
    check("countChapters: 2 langs + selection narrows", t == 5 and r == 2, t .. "/" .. r)
    t, r = DB.countChapters(ml, nil, nil)
    check("countChapters: 2 langs, no selection -> all (conserved)", t == 10 and r == 7, t .. "/" .. r)
    t, r = DB.countChapters({ { lang = "en", total = 3, read = 1 } }, nil, { "es" })
    check("countChapters: 1 lang ignores a selection", t == 3 and r == 1, t .. "/" .. r)
end)

test("pickChapter", function()
    local function chapters(spec) -- newest first, like rakuyomi's list
        local out = {}
        for n = 5, 1, -1 do
            local s = spec[n] or {}
            out[#out + 1] = { id = "c" .. n, source_id = "s", manga_id = "m", chapter_num = n,
                              read = s.read or false, last_read = s.last_read, locked = s.locked }
        end
        return out
    end
    local function pick(spec)
        local c = Bridge.pickChapter(chapters(spec), isBefore, findNext)
        return c and c.chapter_num
    end
    check("pick: nothing read -> chapter 1", pick({}) == 1, pick({}))
    check("pick: 1-3 read -> chapter 4", pick({ { read = true }, { read = true }, { read = true } }) == 4)
    check("pick: started 3 -> resumes 3",
        pick({ { read = true }, { read = true }, { last_read = 99 } }) == 3)
    local all = {}
    for n = 1, 5 do all[n] = { read = true } end
    check("pick: all read -> nil (caught up)", pick(all) == nil)
    check("pick: locked 1, nothing read -> 2", pick({ { locked = true } }) == 2)
    check("pick: read 1 and 3 -> 4, not the gap at 2", pick({ { read = true }, nil, { read = true } }) == 4)
end)

test("statsLine", function()
    local Actions = require("mangashelf_actions")
    local line = Actions.statsLine({ unread = 3, read = 7, total = 10, status = 1, source_name = "Weeb Central" })
    check("statsLine: full", line == "3 new · 7/10 read · Ongoing · Weeb Central", line)
    line = Actions.statsLine({ unread = nil, read = 201, total = 0, source_name = "MangaDex" })
    check("statsLine: unknown total shows read count only", line == "201 read · MangaDex", line)
end)

-- ------------------------------------------------------------ main.lua ---
test("main loader", function()
    local loaded = dofile(PLUGIN_DIR .. "/main.lua")
    check("main.lua returns MangaShelf plugin", type(loaded) == "table" and loaded.name == "mangashelf")
    check("main.lua sets BUILD and BUILD_DIR", loaded.BUILD == 1 and loaded.BUILD_DIR == PLUGIN_DIR)
end)

-- ------------------------------------------------------------ fixture: db ---
if FIXTURE == "base" then
    test("base imported-like db", function()
        local entries, by_key = DB.snapshot()
        check("base: library size", #entries == EXPECT.count, #entries)
        local read_sum, unknown, bad_key = 0, 0, 0
        for _, e in ipairs(entries) do
            read_sum = read_sum + (e.read or 0)
            if e.total == 0 and e.unread == nil then unknown = unknown + 1 end
            if by_key[e.key] ~= e or e.key ~= PY_MD5(e.source_id .. "/" .. e.manga_id) then bad_key = bad_key + 1 end
        end
        check("base: read counts survive (chapter_state)", read_sum == EXPECT.read_sum, read_sum)
        check("base: no chapter lists -> unread unknown, not 0", unknown == #entries, unknown)
        check("base: keys are md5(source/manga)", bad_key == 0, bad_key)
        local again = DB.snapshot()
        check("base: unchanged db is served from cache", again == entries)

        -- Graceful degrade when DB does not exist.
        local saved_path = DB.PATH
        DB.PATH = DATA_DIR .. "/missing/database.db"
        DB.invalidate()
        check("missing db: DB.exists() == false", DB.exists() == false)
        local empty_entries, empty_map = DB.snapshot()
        check("missing db: snapshot returns empty tables cleanly", #empty_entries == 0 and next(empty_map) == nil)
        DB.PATH = saved_path
        DB.invalidate()
    end)

    test("seedTab", function()
        local saved
        local store_tabs = {
            { id = "all", source = { kind = "all" } }, { id = "recent", source = { kind = "recent" } },
            { id = "latest", source = { kind = "latest" } }, { id = "series", source = { kind = "series" } },
            { id = "authors", enabled = false, source = { kind = "authors" } },
        }
        package.loaded["lib/bookshelf_settings_store"] = {
            read = function(k) if k == "tabs" then return saved or store_tabs end end,
            save = function(k, v) if k == "tabs" then saved = v end end,
            flush = function() end,
        }
        Source.seedTab()
        check("seedTab: inserted one tab", saved and #saved == #store_tabs + 1, saved and #saved)
        check("seedTab: lands after Series", saved and saved[5].source.kind == "rakuyomi")
        check("seedTab: carries the cover line", saved and saved[5].cover_text == "custom")
        local order_ok = saved and saved[1].id == "all" and saved[4].id == "series" and saved[6].id == "authors"
        check("seedTab: other tabs keep their order", order_ok)
        check("seedTab: input table not mutated", #store_tabs == 5)
        local before = saved
        Source.seedTab()
        check("seedTab: present tab -> no duplicate", saved == before and #saved == 6)
        check("seedTab: marks seeded once seen", Util.settings():isTrue("tab_seeded"))

        -- A store that never keeps the tab: seeding gives up after 3 attempts.
        Util.saveSetting("tab_seeded", false)
        Util.saveSetting("tab_seed_attempts", 0)
        local saves = 0
        package.loaded["lib/bookshelf_settings_store"] = {
            read = function() return store_tabs end,
            save = function() saves = saves + 1 end,
        }
        for _ = 1, 6 do Source.seedTab() end
        check("seedTab: bounded retries when the tab never sticks", saves == 3, saves)
    end)

    test("seedTab via Bookshelf TabModel seam", function()
        local saved_tabs
        local defaults = {
            { id = "all", source = { kind = "all" } },
            { id = "recent", source = { kind = "recent" } },
            { id = "series", source = { kind = "series" } },
            { id = "authors", source = { kind = "authors" } },
        }
        package.loaded["lib/bookshelf_tab_model"] = {
            load = function() return saved_tabs or defaults end,
            insertAfter = function(tabs, after_id, tab)
                for i, t in ipairs(tabs) do
                    if t.id == after_id then return table.insert(tabs, i + 1, tab) end
                end
                tabs[#tabs + 1] = tab
            end,
            save = function(tabs) saved_tabs = tabs end,
        }
        Util.saveSetting("tab_seeded", false)
        Util.saveSetting("tab_seed_attempts", 0)
        local status = Source.seedTab()
        check("TabModel: never-saved shelves -> inserted", status == "inserted", status)
        check("TabModel: all default shelves kept", saved_tabs and #saved_tabs == #defaults + 1, saved_tabs and #saved_tabs)
        local series_at, manga_at
        for i, t in ipairs(saved_tabs or {}) do
            if t.id == "series" then series_at = i end
            if t.source and t.source.kind == "rakuyomi" then manga_at = i end
        end
        check("TabModel: Manga right after Series", series_at and manga_at == series_at + 1,
            tostring(series_at) .. "/" .. tostring(manga_at))
        check("TabModel: second call sees it present", Source.seedTab() == "present")
        package.loaded["lib/bookshelf_tab_model"] = nil
    end)

    test("bookshelf Source API attach contract", function()
        local registered_spec, tokens_registered
        local fake_bs = {
            SOURCE_API = 1,
            TOKENS_API = 1,
            registerSource = function(_, id, spec)
                if type(spec) ~= "table" or spec.api ~= 1
                        or type(spec.label) ~= "function"
                        or type(spec.available) ~= "function"
                        or type(spec.list) ~= "function" then
                    return false, "invalid spec"
                end
                registered_spec = { id = id, spec = spec }
                return true
            end,
            registerTokens = function(_, id, defs) tokens_registered = { id = id, defs = defs } return true end,
            sourceChanged = function() end,
        }
        local attached = Source.attach({ bookshelf = fake_bs, name = "FileManager" })
        check("attach: accepts the Source API v1 spec", attached and registered_spec ~= nil)
        check("attach: source reports available", registered_spec and registered_spec.spec.available())
        check("attach: remote prefix matches rakuyomi://",
            registered_spec and registered_spec.spec.owns({ filepath = "rakuyomi://x/abc" }))
        check("attach: other paths are not owned",
            registered_spec and not registered_spec.spec.owns({ filepath = "/mnt/us/documents/a.epub" }))
        check("attach: tokens registered", tokens_registered and tokens_registered.defs.manga_unread ~= nil)
        check("attach: refuses no-bookshelf UI quietly", Source.attach({ name = "x" }) == false)
        check("attach: refuses older SOURCE_API quietly", Source.attach({ bookshelf = { SOURCE_API = 0, registerSource = function() return true end } }) == false)
    end)
end

if FIXTURE == "synthetic" then
    test("synthetic db", function()
        local _, by_key = DB.snapshot()
        for _, name in ipairs({ "A", "B", "C", "D", "E" }) do
            local x = EXPECT[name]
            local e = by_key[x.key]
            check("synthetic " .. name .. ": present", e ~= nil)
            if e then
                check(string.format("synthetic %s: total/read/unread = %d/%d/%d", name, x.total, x.read, x.unread),
                    e.total == x.total and e.read == x.read and e.unread == x.unread,
                    string.format("%s/%s/%s", e.total, e.read, tostring(e.unread)))
            end
        end
        local untouched = by_key[EXPECT.untouched_key]
        check("synthetic: other manga stay unknown (no leak)",
            untouched and untouched.total == 0 and untouched.unread == nil)
    end)

    test("records", function()
        local recs = Source.records()
        local by_fp = {}
        for _, r in ipairs(recs) do by_fp[r.filepath] = r end
        local function rec(name) return by_fp["rakuyomi://" .. EXPECT[name].source_id .. "/" .. EXPECT[name].key] end
        local a, d, e = rec("A"), rec("D"), rec("E")
        check("records: one per library manga", #recs == EXPECT.count, #recs)
        check("records: A reading at 70%", a and a.status == "reading" and math.abs(a.book_pct - 0.7) < 1e-9)
        check("records: A status mirrored in read_status", a and a.read_status == a.status)
        check("records: completed + all read -> finished", d and d.status == "finished", d and d.status)
        check("records: ongoing + all read -> NOT finished", e and e.status == "reading", e and e.status)
        check("records: A uses its cached cover", a and a.cover_image_path == DATA_DIR .. "/mangashelf/covers/" .. EXPECT.A.key .. ".jpg",
            a and a.cover_image_path)
        check("records: no cover file -> no cover path", d and d.cover_image_path == nil)
        check("records: description starts with stats", a and a.description:find("^3 new · 7/10 read") ~= nil, a and a.description)
        local _, _, queued = Covers.stats()
        check("records: offline -> only A's badge queued, no downloads", queued == 1, queued)

        local defs
        package.loaded["lib/bookshelf_settings_store"] = nil
        Source.attach({ name = "FileManager", bookshelf = {
            SOURCE_API = 1, TOKENS_API = 1,
            registerSource = function() return true end,
            registerTokens = function(_, _, d) defs = d return true end,
        } })
        check("tokens: unread", defs.manga_unread.expand(a) == "3 new", defs.manga_unread.expand(a))
        check("tokens: no unread -> empty", defs.manga_unread.expand(d) == "")
        check("tokens: chapters", defs.manga_chapters.expand(a) == "7/10")
        check("tokens: source name", defs.manga_source.expand(a) == "Weeb Central")
        check("tokens: unknown book -> empty", defs.manga_unread.expand({ filepath = "/x.epub" }) == "")

        -- Background work fails gracefully without a renderer.
        local ok_pump, pump_err = pcall(function() UIManager:runScheduled(20) end)
        local _, _, left = Covers.stats()
        check("pump: drains the queue without raising", ok_pump and left == 0,
            tostring(left) .. " " .. tostring(pump_err))

        local function failures()
            local n = 0
            for _ in pairs(Util.settings():readSetting("cover_failures") or {}) do n = n + 1 end
            return n
        end

        -- Online, network broken (socket.http missing here): the first failure
        -- stops downloads for the session instead of stalling once per cover.
        NET_ONLINE = true
        Source.records()
        local _, _, q_online = Covers.stats()
        check("online: coverless manga queue downloads", q_online > 1, q_online)
        local ok_dl = pcall(function() UIManager:runScheduled(400) end)
        local _, _, left_dl = Covers.stats()
        check("online: queue drains", ok_dl and left_dl == 0, left_dl)
        check("network error: one attempt, then stop for the session", failures() == 1, failures())
        Source.records()
        local _, _, q_broken = Covers.stats()
        check("network error: nothing re-queued this session", q_broken == 0, q_broken)

        -- Wi-Fi back, server answers 403: each cover fails independently up to all queued entries.
        package.preload["socket.http"] = function()
            return { request = function() return 1, 403, {}, "HTTP/1.1 403 Forbidden" end }
        end
        package.preload["socket"] = function()
            return { skip = function(d, ...) return select(d + 1, ...) end }
        end
        package.preload["ltn12"] = function() return { sink = { table = function() return function() end end } } end
        package.preload["socketutil"] = function()
            return { set_timeout = function() end, reset_timeout = function() end }
        end
        Covers.resetSession()
        Source.records()
        local ok_403 = pcall(function() UIManager:runScheduled(400) end)
        check("403s: queue drains", ok_403)
        -- 1 failure from network error above + 6 remaining coverless manga = 7 total failures.
        check("403s: each remaining coverless entry attempted once", failures() == 7, failures())
        Source.records()
        local _, _, q_again = Covers.stats()
        check("403s: failed downloads are not re-queued", q_again == 0, q_again)
        NET_ONLINE = false
    end)
end

if FIXTURE == "base" then
    test("mkdirp keeps relative paths relative", function()
        local lfs = require("libs/libkoreader-lfs")
        local real_attr, real_mkdir = lfs.attributes, lfs.mkdir
        local made, dirs = {}, {}
        lfs.attributes = function(p, field)
            if dirs[p] or p == "." then return field and "directory" or { mode = "directory" } end
            return nil
        end
        lfs.mkdir = function(p) made[#made + 1] = p; dirs[p] = true; return true end
        local ok_rel = Util.mkdirp("./mangashelf/covers")
        local rel_made = table.concat(made, ",")
        made = {}
        local ok_abs = Util.mkdirp("/mnt/us/koreader/x")
        local abs_made = table.concat(made, ",")
        lfs.attributes, lfs.mkdir = real_attr, real_mkdir
        check("mkdirp: relative path created", ok_rel)
        check("mkdirp: relative never touches the root fs",
            rel_made == "./mangashelf,./mangashelf/covers", rel_made)
        check("mkdirp: absolute paths still absolute (conserved)",
            ok_abs and abs_made == "/mnt,/mnt/us,/mnt/us/koreader,/mnt/us/koreader/x", abs_made)
    end)

    test("history pruning", function()
        local History = require("mangashelf_history")
        check("isMangaPath: rakuyomi download",
            History.isMangaPath("/mnt/us/koreader/rakuyomi/downloads/abc.cbz"))
        check("isMangaPath: a real cbz in documents is not manga",
            not History.isMangaPath("/mnt/us/documents/Comics/abc.cbz"))
        check("isMangaPath: nil-safe", not History.isMangaPath(nil))

        local book = DATA_DIR .. "/rakuyomi/database.db" -- any file that exists
        local hist = {
            { file = "/mnt/us/koreader/rakuyomi/downloads/a.cbz", time = 9 },
            { file = book, time = 8 },
            { file = "/mnt/us/koreader/rakuyomi/downloads/b.cbz", time = 7 },
            { file = "/mnt/us/documents/gone.epub", time = 6 },
        }
        local n = History.pruneList(hist)
        check("pruneList: both chapters removed", n == 2, n)
        check("pruneList: real books kept in order (conserved)",
            #hist == 2 and hist[1].file == book and hist[2].file == "/mnt/us/documents/gone.epub")
        check("pruneList: second pass removes nothing", History.pruneList(hist) == 0)
        check("lastRealBook: newest existing non-manga", History.lastRealBook(hist) == book)
        local with_open = {
            { file = "/k/rakuyomi/downloads/open.cbz" }, { file = book }, { file = "/k/rakuyomi/downloads/old.cbz" },
        }
        local n_open = History.pruneList(with_open, nil, "/k/rakuyomi/downloads/open.cbz")
        check("pruneList: the open chapter stays until close, older ones go",
            n_open == 1 and #with_open == 2 and with_open[1].file:find("open.cbz", 1, true) ~= nil, n_open)
        check("pruneList: after close it goes too", History.pruneList(with_open) == 1 and with_open[1].file == book)
        local only_manga = { { file = "/k/rakuyomi/downloads/x.cbz" }, { file = "/k/rakuyomi/downloads/y.cbz" } }
        local n_only = History.pruneList(only_manga)
        check("pruneList: manga-only history keeps its newest entry (never empty)",
            n_only == 1 and #only_manga == 1 and only_manga[1].file:find("x.cbz", 1, true) ~= nil, n_only)

        -- Full prune against a stub ReadHistory + G_reader_settings.
        local removed_calls, flushed = 0, false
        local RH = { hist = {
            { file = "/x/rakuyomi/downloads/c.cbz" }, { file = book },
        } }
        function RH:removeItem(_item, idx) removed_calls = removed_calls + 1; table.remove(self.hist, idx) end
        function RH:_flush() flushed = true end
        package.loaded["readhistory"] = RH
        local store = { lastfile = "/x/rakuyomi/downloads/c.cbz", other = 1 }
        G_reader_settings = {
            readSetting = function(_, k) return store[k] end,
            saveSetting = function(_, k, v) store[k] = v end,
            delSetting = function(_, k) store[k] = nil end,
        }
        local removed = History.prune("test")
        check("prune: uses ReadHistory:removeItem and flushes", removed == 1 and removed_calls == 1 and flushed)
        check("prune: lastfile moved to the last real book", store.lastfile == book, store.lastfile)
        check("prune: other settings untouched (conserved)", store.other == 1)
        store.lastfile = book
        check("prune: real lastfile left alone", History.prune("again") == 0 and store.lastfile == book)
        Util.saveSetting(History.SETTING, false)
        RH.hist[#RH.hist + 1] = { file = "/x/rakuyomi/downloads/d.cbz" }
        check("prune: disabled setting keeps chapters", History.prune("off") == 0 and #RH.hist == 2)
        Util.saveSetting(History.SETTING, nil)
        package.loaded["readhistory"] = nil
        G_reader_settings = nil
    end)

    test("download ahead planning", function()
        local Ahead = require("mangashelf_ahead")
        local function chapters(n_total, spec) -- newest first
            local out = {}
            for n = n_total, 1, -1 do
                local s = spec[n] or {}
                out[#out + 1] = { id = "c" .. n, source_id = "s", manga_id = "m", chapter_num = n,
                                  read = s.read or false, last_read = s.last_read,
                                  downloaded = s.downloaded, locked = s.locked }
            end
            return out
        end
        local function nums(list)
            local t = {}
            for _, c in ipairs(list) do t[#t + 1] = c.chapter_num end
            return table.concat(t, ",")
        end
        local w, front = Ahead.plan(chapters(20, {}), 5, isBefore, findNext)
        check("plan: start on 1 -> fetch 1..6", nums(w) == "1,2,3,4,5,6" and front.chapter_num == 1, nums(w))
        local spec = {}
        for n = 1, 10 do spec[n] = { read = true } end
        spec[12] = { downloaded = true }
        spec[13] = { locked = true }
        w = Ahead.plan(chapters(20, spec), 5, isBefore, findNext)
        check("plan: after 10 read -> 11..16 minus downloaded 12 and locked 13",
            nums(w) == "11,14,15,16", nums(w))
        local none = false
        for _, c in ipairs(w) do if c.read then none = true end end
        check("plan: never re-fetches read chapters", not none)
        w = Ahead.plan(chapters(12, spec), 5, isBefore, findNext)
        check("plan: stops at the newest chapter", nums(w) == "11", nums(w))
        local all = {}
        for n = 1, 5 do all[n] = { read = true } end
        w = Ahead.plan(chapters(5, all), 5, isBefore, findNext)
        check("plan: caught up -> nothing", #w == 0)
        w = Ahead.plan(chapters(20, {}), 0, isBefore, findNext)
        check("plan: count 0 -> just the next chapter", nums(w) == "1", nums(w))

        local now = 1000000
        local entries = {
            { key = "a", last_read = now - 3600, unread = 4 },
            { key = "b", last_read = now - 40 * 86400, unread = 9 }, -- too old
            { key = "c", last_read = now - 60, unread = 0 },          -- caught up
            { key = "d", last_read = nil, unread = 3 },               -- never read
            { key = "e", last_read = now - 7200, unread = nil },      -- unknown count
        }
        local c = Ahead.candidates(entries, now, 30, 15)
        check("candidates: recent with unread, newest first",
            #c == 2 and c[1].key == "a" and c[2].key == "e", #c)
        check("candidates: input list untouched (conserved)", #entries == 5 and entries[1].key == "a")
        check("candidates: capped", #Ahead.candidates(entries, now, 30, 1) == 1)
    end)
end

for _, l in ipairs(results.lines) do print(l) end
print(string.format("%s: %d passed, %d failed", FIXTURE, results.pass, results.fail))
return results.fail
