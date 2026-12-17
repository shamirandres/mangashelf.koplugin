-- koreader_stubs.lua -- minimal KOReader runtime stubs for mangashelf unit tests
-- under LuaJIT (via lupa). Python provides: PY_SQLITE_OPEN, PY_STAT, PY_LISTDIR,
-- PY_MKDIR, PY_MD5, PY_JSON, DATA_DIR, SETTINGS_DIR.

local P = package.preload

P["lua-ljsqlite3/init"] = function()
    return {
        open = function(path, mode)
            return PY_SQLITE_OPEN(path, mode)
        end,
    }
end

P["logger"] = function()
    local function nop() end
    return { info = nop, warn = nop, err = nop, dbg = nop, error = nop }
end
P["gettext"] = function() return function(s) return s end end

P["datastorage"] = function()
    return {
        getDataDir = function() return DATA_DIR end,
        getSettingsDir = function() return SETTINGS_DIR end,
    }
end

P["libs/libkoreader-lfs"] = function()
    local lfs = {}
    function lfs.attributes(path, field)
        local mode, size, mtime = PY_STAT(path)
        if not mode then return nil end
        local t = { mode = mode, size = size, modification = mtime }
        if field then return t[field] end
        return t
    end
    function lfs.dir(path)
        local names = PY_LISTDIR(path)
        local i = 0
        return function()
            i = i + 1
            return names[i]
        end
    end
    function lfs.mkdir(path) return PY_MKDIR(path) end
    return lfs
end

P["ffi/sha2"] = function() return { md5 = function(s) return PY_MD5(s) end } end
P["rapidjson"] = function() return { decode = function(s) return PY_JSON(s) end, null = {} } end

P["luasettings"] = function()
    local LuaSettings = {}
    LuaSettings.__index = LuaSettings
    function LuaSettings:open(path)
        local data = {}
        local f = io.open(path, "r")
        if f then
            f:close()
            local ok, t = pcall(dofile, path)
            if ok and type(t) == "table" then data = t end
        end
        return setmetatable({ file = path, data = data }, LuaSettings)
    end
    function LuaSettings:readSetting(k, default)
        local v = self.data[k]
        if v == nil then return default end
        return v
    end
    function LuaSettings:saveSetting(k, v) self.data[k] = v return self end
    function LuaSettings:isTrue(k) return self.data[k] == true end
    function LuaSettings:flush() return self end
    return LuaSettings
end

-- UIManager: scheduled callbacks are collected and run explicitly in tests.
P["ui/uimanager"] = function()
    local UI = { scheduled = {}, shown = {} }
    function UI:scheduleIn(s, fn) self.scheduled[#self.scheduled + 1] = { s = s, fn = fn } end
    function UI:nextTick(fn) self:scheduleIn(0, fn) end
    function UI:show(w) self.shown[#self.shown + 1] = w end
    function UI:close() end
    function UI:forceRePaint() end
    function UI:runScheduled(max_rounds)
        for _ = 1, max_rounds or 50 do
            local list = self.scheduled
            if #list == 0 then return end
            self.scheduled = {}
            for _, item in ipairs(list) do item.fn() end
        end
    end
    return UI
end

local function widgetClass()
    local W = {}
    W.__index = W
    function W:extend(o) o = o or {}; o.__index = o; return setmetatable(o, self) end
    function W:new(o) o = o or {}; setmetatable(o, self); if o.init then o:init() end; return o end
    return W
end
P["ui/widget/container/widgetcontainer"] = widgetClass
P["ui/widget/infomessage"] = widgetClass
P["ui/widget/notification"] = widgetClass
P["ui/widget/buttondialog"] = widgetClass
P["ui/widget/textviewer"] = widgetClass
P["ui/trapper"] = function() return { wrap = function(_, fn) return fn() end } end
P["ui/network/manager"] = function() return { isConnected = function() return NET_ONLINE == true end } end
P["ffi/blitbuffer"] = function()
    return { COLOR_WHITE = "white", COLOR_BLACK = "black", TYPE_BB8 = 1 }
end
P["device"] = function()
    return { screen = {
        scaleBySize = function(_, x) return x * 2 end,
        isColorEnabled = function() return false end,
        shot = function() end,
    } }
end
P["ui/time"] = function()
    return { now = function() return os.clock() end, to_ms = function(t) return math.floor(t * 1000) end }
end
