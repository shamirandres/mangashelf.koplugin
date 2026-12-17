--[[
mangashelf_covers.lua -- local covers for rakuyomi manga, with the unread badge.

  HOME/covers/<key>.jpg        the plain cover: shipped in a PC-made bundle
                               (mangashelf_covers_*.tar.gz next to koreader/)
                               or downloaded here for manga added later.
  HOME/badged/<key>_u<N>.jpg   the same cover with an "N" pill composited in
                               the top-right corner, in Bookshelf's badge
                               colours. A new N is a new file, so Bookshelf's
                               path-keyed image cache can never show a stale
                               count; older variants of the key are deleted.

Bookshelf only ever gets a path (cover_image_path), the route its own Kindle
library shelf uses, so the grid and the top panel both draw the badged cover.
Badges and downloads are made in the background, a few per UI tick, and the
shelf is asked to redraw once a batch has landed.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local Util = require("mangashelf_util")

local Screen = Device.screen
local Covers = {}

Covers.DIR = Util.HOME .. "/covers"
Covers.BADGED_DIR = Util.HOME .. "/badged"
Covers.MAX_H = 720
Covers.JPEG_QUALITY = 88
local TICK_S = 0.5               -- one badge or download per tick: the UI stays responsive
local READER_BACKOFF_S = 10      -- no cover work while a book or chapter is on screen
local DOWNLOADS_PER_SESSION = 40
local RETRY_FAILED_AFTER_S = 24 * 3600
local HTTP_TIMEOUT_S, HTTP_MAXTIME_S = 5, 15
local PLAIN_UA = "KOReader-mangashelf/1.0"

-- Mirrors tools/fetch_covers.py.
local SOURCE_REFERERS = {
    ["en.weebcentral"] = "https://weebcentral.com/",
    ["multi.mangadex"] = "https://mangadex.org/",
    ["en.mangak"] = "https://mangak.io/",
    ["multi.mangafire"] = "https://mangafire.to/",
    ["en.asurascans"] = "https://asuracomic.net/",
    ["multi.webtoon"] = "https://www.webtoons.com/",
    ["multi.nhentai"] = "https://nhentai.net/",
}

local _base = nil        -- key -> true, for HOME/covers
local _badged = nil      -- key -> { [n] = filename }
local _queue = {}        -- { kind = "badge"|"download", entry = e, n = N }
local _queued = {}       -- dedupe: kind..key..n -> true
local _pumping = false
local _changed = false
local _downloads = 0
local _net_broken = false -- a timeout / network error ends downloads for this session
local _badge_failed = {}  -- key .. "_" .. n -> true: not retried this session
local _on_changed = nil  -- function() called when a batch of covers landed

function Covers.setOnChanged(fn) _on_changed = fn end

local function scanDirs()
    _base, _badged = {}, {}
    if lfs.attributes(Covers.DIR, "mode") == "directory" then
        for f in lfs.dir(Covers.DIR) do
            local key = f:match("^(%x+)%.jpg$")
            if key then _base[key] = true end
        end
    end
    if lfs.attributes(Covers.BADGED_DIR, "mode") == "directory" then
        for f in lfs.dir(Covers.BADGED_DIR) do
            local key, n = f:match("^(%x+)_u(%d+)%.jpg$")
            if key then
                _badged[key] = _badged[key] or {}
                _badged[key][tonumber(n)] = f
            end
        end
    end
end

function Covers.rescan() scanDirs() end

-- Unpack any PC-made cover bundle not unpacked yet. Native tar can do what
-- MTP cannot (write many files reliably), and the bundle name is the marker.
function Covers.importBundles()
    local done = Util.settings():readSetting("imported_bundles") or {}
    local imported_any = false
    for f in lfs.dir(Util.DATA_DIR) do
        if f:match("^mangashelf_covers_.+%.tar%.gz$") and not done[f] then
            local home_ok = Util.mkdirp(Util.HOME)
            local before = Util.countFiles(Covers.DIR)
            local cmd = "tar xzf " .. Util.shq(Util.absPath(Util.DATA_DIR .. "/" .. f))
                        .. " -C " .. Util.shq(Util.absPath(Util.HOME))
            local rc = os.execute(cmd)
            -- Busybox tar can exit non-zero over chown on FAT (/mnt/us) after
            -- writing every file, so the files landing is what counts.
            local after = Util.countFiles(Covers.DIR)
            local ok = rc == 0 or rc == true or after > before
            Util.log("covers: import", f, ok and "OK" or "FAIL",
                "rc=" .. tostring(rc), "home=" .. tostring(home_ok), "files=" .. before .. "->" .. after)
            if ok then
                done[f] = os.time()
                imported_any = true
            end
        end
    end
    if imported_any then
        Util.saveSetting("imported_bundles", done)
        scanDirs()
    end
    return imported_any
end

local function basePath(key) return Covers.DIR .. "/" .. key .. ".jpg" end
local function badgedName(key, n) return key .. "_u" .. n .. ".jpg" end

local function enqueue(kind, entry, n)
    local id = kind .. entry.key .. tostring(n or "")
    if _queued[id] then return end
    _queued[id] = true
    _queue[#_queue + 1] = { kind = kind, entry = entry, n = n, id = id }
    if not _pumping then
        _pumping = true
        UIManager:scheduleIn(TICK_S, Covers.pump)
    end
end

local function isConnected()
    local NetworkMgr = require("ui/network/manager")
    return NetworkMgr:isConnected()
end

local function failedRecently(key)
    local failed = Util.settings():readSetting("cover_failures") or {}
    return failed[key] ~= nil and os.time() - failed[key] < RETRY_FAILED_AFTER_S
end

local function shouldDownload(entry)
    return entry.cover_url ~= nil and not _net_broken and _downloads < DOWNLOADS_PER_SESSION
        and not failedRecently(entry.key) and isConnected()
end

-- A reader (book or manga chapter) is on screen, i.e. open and not parked
-- under the shelf by Bookshelf's hot parking.
local function readerOnScreen()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if not (ReaderUI and ReaderUI.instance) then return false end
    local Park = package.loaded["lib/bookshelf_reader_park"]
    if Park and Park.isParked then
        local ok, parked = pcall(Park.isParked)
        if ok and parked then return false end
    end
    return true
end

-- pathFor(entry) -> the best cover path available now (or nil), queueing the
-- badge or the download that would make a better one.
function Covers.pathFor(entry)
    if not _base then scanDirs() end
    local key = entry.key
    if not _base[key] then
        if shouldDownload(entry) then enqueue("download", entry) end
        return nil
    end
    local n = entry.unread
    if n and n > 0 then
        local variants = _badged[key]
        if variants and variants[n] then
            return Covers.BADGED_DIR .. "/" .. variants[n]
        end
        if not _badge_failed[key .. "_" .. n] then enqueue("badge", entry, n) end
    end
    return basePath(key)
end

-- ---------------------------------------------------------------- badge ---

local function badgeColors()
    local CP = package.loaded["lib/bookshelf_cover_progress"]
    if CP and CP.resolvedColors then
        local ok, c = pcall(CP.resolvedColors)
        if ok and type(c) == "table" and c.badge_bg and c.badge_fg then
            return c.badge_bg, c.badge_fg, c.border or Blitbuffer.COLOR_BLACK
        end
    end
    return Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_BLACK
end

local function badgeFace(px)
    local Font = require("ui/font")
    -- Font:getFace scales by screen DPI; undo that so `px` is image pixels.
    local dpi_scale = Screen:scaleBySize(1000) / 1000
    local size = math.max(8, math.floor(px / dpi_scale + 0.5))
    local BFont = package.loaded["lib/bookshelf_fonts"]
    if BFont and BFont.getFace then
        local ok, face, bold = pcall(BFont.getFace, BFont, "smallinfofont", size, { bold = true })
        if ok and face then return face, bold ~= false end
    end
    return Font:getFace("smallinfofont", size), true
end

-- The pill, sized against the cover so it reads the same once Bookshelf has
-- scaled the cover into its slot.
local function buildBadge(n, cover_w)
    local FrameContainer = require("ui/widget/container/framecontainer")
    local TextWidget = require("ui/widget/textwidget")
    local bg, fg, border = badgeColors()
    local px = math.max(18, math.floor(cover_w * 0.10 + 0.5))
    local face, bold = badgeFace(px)
    local text = n > 999 and "999+" or tostring(n)
    return FrameContainer:new{
        bordersize = math.max(2, math.floor(cover_w / 140 + 0.5)),
        color = border,
        background = bg,
        radius = math.floor(px * 0.5),
        padding_left = math.floor(px * 0.42),
        padding_right = math.floor(px * 0.42),
        padding_top = math.floor(px * 0.08),
        padding_bottom = math.floor(px * 0.08),
        margin = 0,
        TextWidget:new{ text = text, face = face, bold = bold, fgcolor = fg },
    }
end

local function toDeviceType(bb)
    if Screen:isColorEnabled() then return bb end
    if bb:getType() == Blitbuffer.TYPE_BB8 then return bb end
    local gray = Blitbuffer.new(bb:getWidth(), bb:getHeight(), Blitbuffer.TYPE_BB8)
    gray:blitFrom(bb, 0, 0, 0, 0, bb:getWidth(), bb:getHeight())
    bb:free()
    return gray
end

local function makeBadged(entry, n)
    local RenderImage = require("ui/renderimage")
    local bb = RenderImage:renderImageFile(basePath(entry.key), false)
    if not bb then return false, "decode failed" end
    bb = toDeviceType(bb)
    local w = bb:getWidth()
    local badge = buildBadge(n, w)
    local size = badge:getSize()
    local inset = math.floor(w * 0.045 + 0.5)
    badge:paintTo(bb, w - size.w - inset, inset)
    badge:free()
    Util.mkdirp(Covers.BADGED_DIR)
    local name = badgedName(entry.key, n)
    local ok_w, err = bb:writeToFile(Covers.BADGED_DIR .. "/" .. name, "jpg", Covers.JPEG_QUALITY)
    bb:free()
    if not ok_w then return false, tostring(err) end
    for old_n, old_name in pairs(_badged[entry.key] or {}) do
        if old_n ~= n then os.remove(Covers.BADGED_DIR .. "/" .. old_name) end
    end
    _badged[entry.key] = { [n] = name }
    return true
end

-- ------------------------------------------------------------- download ---

local function sizedUrl(url)
    if url:find("uploads.mangadex.org/covers/", 1, true)
            and not url:match("%.%d+%.jpg$") then
        return url .. ".512.jpg"
    end
    return url
end

local function httpGet(url, headers)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local sink = {}
    socketutil:set_timeout(HTTP_TIMEOUT_S, HTTP_MAXTIME_S)
    local code, resp_headers, status = socket.skip(1, http.request{
        url = url, method = "GET", headers = headers, sink = ltn12.sink.table(sink),
    })
    socketutil:reset_timeout()
    -- A non-numeric code is a timeout / DNS / TLS failure: the network, not
    -- this URL, so the caller stops downloading for the session.
    if type(code) ~= "number" then return nil, tostring(code or status), true end
    if code ~= 200 then return nil, tostring(status or code) end
    local ctype = resp_headers and resp_headers["content-type"] or ""
    if not ctype:find("^image/") then return nil, "not an image (" .. ctype .. ")" end
    return table.concat(sink)
end

local function saveCover(data, key)
    local RenderImage = require("ui/renderimage")
    local bb = RenderImage:renderImageData(data, #data, false)
    if not bb then return false, "decode failed" end
    if bb:getHeight() > Covers.MAX_H then
        local w = math.max(1, math.floor(bb:getWidth() * Covers.MAX_H / bb:getHeight() + 0.5))
        bb = RenderImage:scaleBlitBuffer(bb, w, Covers.MAX_H, true)
    end
    bb = toDeviceType(bb)
    Util.mkdirp(Covers.DIR)
    local ok_w, err = bb:writeToFile(basePath(key), "jpg", Covers.JPEG_QUALITY)
    bb:free()
    if not ok_w then return false, tostring(err) end
    _base[key] = true
    return true
end

local function download(entry)
    local failed = Util.settings():readSetting("cover_failures") or {}
    _downloads = _downloads + 1
    local url = sizedUrl(entry.cover_url)
    local referer = SOURCE_REFERERS[entry.source_id]
    local attempts = { { ["User-Agent"] = PLAIN_UA } }
    if referer then attempts[2] = { ["User-Agent"] = PLAIN_UA, ["Referer"] = referer } end
    local last_err
    for _, headers in ipairs(attempts) do
        local ok_get, data, err, network = pcall(httpGet, url, headers)
        if ok_get and data then
            local ok_save, save_err = saveCover(data, entry.key)
            if ok_save then
                failed[entry.key] = nil
                Util.saveSetting("cover_failures", failed)
                return true
            end
            last_err = save_err
            break
        end
        last_err = ok_get and err or data
        if not ok_get or network then
            _net_broken = true
            Util.log("covers: network trouble (", last_err, "), no more downloads this session")
            break
        end
    end
    failed[entry.key] = os.time()
    Util.saveSetting("cover_failures", failed)
    return false, last_err
end

-- ----------------------------------------------------------------- pump ---

-- Drop every queued download at once (Wi-Fi went away): they are queued
-- again by the next redraw once it is back.
local function deferDownloads()
    local kept, dropped = {}, 0
    for _, job in ipairs(_queue) do
        if job.kind == "download" then
            _queued[job.id] = nil
            dropped = dropped + 1
        else
            kept[#kept + 1] = job
        end
    end
    _queue = kept
    if dropped > 0 then Util.log("covers: offline, deferred", dropped, "downloads") end
end

function Covers.pump()
    if #_queue > 0 and readerOnScreen() then
        UIManager:scheduleIn(READER_BACKOFF_S, Covers.pump)
        return
    end
    if #_queue > 0 and (_net_broken or _downloads >= DOWNLOADS_PER_SESSION or not isConnected()) then
        deferDownloads()
    end
    if #_queue > 0 then
        local job = table.remove(_queue, 1)
        _queued[job.id] = nil
        local ok, landed, err = pcall(function()
            if job.kind == "badge" then return makeBadged(job.entry, job.n) end
            return download(job.entry)
        end)
        if ok and landed then
            _changed = true
        else
            if job.kind == "badge" then _badge_failed[job.entry.key .. "_" .. job.n] = true end
            Util.log("covers:", job.kind, job.entry.title, "failed:", ok and err or landed)
        end
    end
    if #_queue > 0 then
        UIManager:scheduleIn(TICK_S, Covers.pump)
        return
    end
    _pumping = false
    if _changed then
        _changed = false
        if _on_changed then pcall(_on_changed) end
    end
end

-- Wi-Fi came back (or a test wants a clean slate): allow downloads again.
function Covers.resetSession()
    _net_broken = false
    _downloads = 0
end

function Covers.stats()
    if not _base then scanDirs() end
    local nb, nbad = 0, 0
    for _ in pairs(_base) do nb = nb + 1 end
    for _ in pairs(_badged) do nbad = nbad + 1 end
    return nb, nbad, #_queue
end

return Covers
