--[[
mangashelf.koplugin loader.

KOReader puts the plugin root on package.path only while main.lua runs; this
loader adds the plugin directory while loading mangashelf_plugin and its
submodules so every internal require resolves reliably.
]]

local logger = require("logger")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local function pluginDir()
    local src = debug.getinfo(1, "S").source or ""
    return src:match("^@(.*)[/\\][^/\\]*$") or "."
end

local function inert(reason)
    logger.warn("mangashelf: not loaded:", reason)
    return WidgetContainer:extend{ name = "mangashelf", is_doc_only = false }
end

local dir = pluginDir()
local saved_path = package.path
package.path = dir .. "/?.lua;" .. saved_path
local ok, plugin = pcall(require, "mangashelf_plugin")
package.path = saved_path

if not ok or type(plugin) ~= "table" then
    return inert(tostring(plugin))
end
plugin.BUILD = 1
plugin.BUILD_DIR = dir
return plugin
