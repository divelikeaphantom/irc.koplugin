--[[--
Persistent IRC configuration: server profiles and general settings, stored
with LuaSettings under KOReader's settings directory.

@module koplugin.irc.irc_config
--]] --

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local IrcConfig = {}
IrcConfig.__index = IrcConfig

local PROFILE_DEFAULTS = {
    name = "Server",
    host = "",
    port = 6667,
    use_ssl = false,
    server_password = "",
    nick = "koreader",
    alt_nick = "koreader_",
    username = "koreader",
    realname = "KOReader IRC client",
    autojoin = {}, -- array of channel names, e.g. { "#koreader" }
    nickserv_password = "",
}
IrcConfig.PROFILE_DEFAULTS = PROFILE_DEFAULTS

--- A fresh profile table with all default fields set.
function IrcConfig.default_profile()
    local p = {}
    for k, v in pairs(PROFILE_DEFAULTS) do
        if type(v) == "table" then p[k] = {} else p[k] = v end
    end
    return p
end

--- Open the settings file and return a config object.
function IrcConfig:open()
    local o = setmetatable({}, IrcConfig)
    o.file = DataStorage:getSettingsDir() .. "/irc.lua"
    o.settings = LuaSettings:open(o.file)
    o.profiles = o.settings:readSetting("profiles") or {}
    o.active_index = o.settings:readSetting("active_profile") or 1
    o.general = o.settings:readSetting("general") or {}
    -- normalize older/partial profiles
    for _, p in ipairs(o.profiles) do
        for k, v in pairs(PROFILE_DEFAULTS) do
            if p[k] == nil then
                if type(v) == "table" then p[k] = {} else p[k] = v end
            end
        end
    end
    return o
end

--- Persist everything to disk.
function IrcConfig:flush()
    if not self.settings then return end
    self.settings:saveSetting("profiles", self.profiles)
    self.settings:saveSetting("active_profile", self.active_index)
    self.settings:saveSetting("general", self.general)
    self.settings:flush()
end

function IrcConfig:add_profile(p)
    table.insert(self.profiles, p)
    self.active_index = #self.profiles
    self:flush()
end

function IrcConfig:update_profile(i, p)
    self.profiles[i] = p
    self:flush()
end

function IrcConfig:delete_profile(i)
    table.remove(self.profiles, i)
    if #self.profiles == 0 then
        self.active_index = 1
    elseif self.active_index > #self.profiles then
        self.active_index = #self.profiles
    end
    self:flush()
end

function IrcConfig:get_active()
    return self.profiles[self.active_index]
end

function IrcConfig:set_active(i)
    if self.profiles[i] then
        self.active_index = i
        self:flush()
    end
end

function IrcConfig:get_general(key, default)
    if self.general[key] ~= nil then return self.general[key] end
    return default
end

function IrcConfig:set_general(key, value)
    self.general[key] = value
    self:flush()
end

return IrcConfig
