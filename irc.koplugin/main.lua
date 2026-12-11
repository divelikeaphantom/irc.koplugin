--[[--
IRC client plugin for KOReader.

Registers a menu under Tools, owns the IRC session (which keeps running in
the background when the chat window is minimized) and the chat widget.

@module koplugin.irc
--]] --

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

local IrcConfig = require("irc_config")
local IrcClient = require("irc_client")
local IrcUI = require("irc_ui")

local Screen = Device.screen

local IrcPlugin = WidgetContainer:extend {
    name = "irc",
    is_doc_only = false,
}

local function split_channels(s)
    local out = {}
    for w in tostring(s or ""):gmatch("[^%s,]+") do
        local c = w:sub(1, 1)
        if c ~= "#" and c ~= "&" and c ~= "+" and c ~= "!" then
            w = "#" .. w
        end
        table.insert(out, w)
    end
    return out
end

function IrcPlugin:init()
    self.config = IrcConfig:open()
    self.client = IrcClient:new()
    self.chat_widget = nil
    self.client.cb.update = function(buf) self:onBufferUpdate(buf) end
    self.client.cb.state = function(state, info) self:onState(state, info) end
    self.client.cb.notify = function(text) self:onNotify(text) end
    self.client.cb.switch = function(buf) self:onSwitchBuffer(buf) end
    self.client.cb.buffers = function() end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function IrcPlugin:onDispatcherRegisterActions()
    Dispatcher:registerAction("irc_open", {
        category = "none", event = "IrcOpen", title = _("IRC: open chat"), general = true,
    })
    Dispatcher:registerAction("irc_connect", {
        category = "none", event = "IrcConnect", title = _("IRC: connect"), general = true,
    })
    Dispatcher:registerAction("irc_disconnect", {
        category = "none", event = "IrcDisconnect", title = _("IRC: disconnect"), general = true,
    })
    Dispatcher:registerAction("irc_send", {
        category = "none", event = "IrcSend", title = _("IRC: type message"), general = true,
    })
end

function IrcPlugin:addToMainMenu(menu_items)
    menu_items.irc = {
        text = _("IRC"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Open chat"), callback = function() self:openChat() end },
            { text = _("Connect…"), callback = function() self:showProfilesMenu(false) end },
            {
                text = _("Disconnect"),
                enabled_func = function() return self.client.state ~= "offline" end,
                callback = function() self:doDisconnect() end
            },
            { text = _("Server profiles…"), callback = function() self:showProfilesMenu(true) end },
            { text = _("Type message…"), callback = function() self:onIrcSend() end },
        },
    }
end

function IrcPlugin:onIrcOpen()
    self:openChat()
    return true
end

function IrcPlugin:onIrcConnect()
    self:showProfilesMenu(false)
    return true
end

function IrcPlugin:onIrcDisconnect()
    self:doDisconnect()
    return true
end

function IrcPlugin:onIrcSend()
    self:openChat()
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) then
        self.chat_widget:showInput()
    end
    return true
end

--- Open (or focus) the chat window.
function IrcPlugin:openChat()
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) then
        self.chat_widget:refresh()
        return
    end
    if not self.chat_widget then
        self.chat_widget = IrcUI.ChatWidget:new {
            client = self.client,
            plugin = self,
            buffer = self.client.active_buffer or self.client:get_status_buffer(),
        }
    end
    self.chat_widget.buffer = self.client.active_buffer or self.chat_widget.buffer
    self.chat_widget.at_bottom = true
    UIManager:show(self.chat_widget)
    self.chat_widget:refresh()
end

function IrcPlugin:onBufferUpdate(buf)
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) and buf == self.chat_widget.buffer then
        self.chat_widget:refresh()
    end
end

function IrcPlugin:onState(state, info)
    logger.info("irc: state =", state, info)
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) then
        self.chat_widget:refresh()
    end
    if state == "offline" and info then
        Notification:notify(T(_("IRC disconnected: %1"), tostring(info)))
    end
end

function IrcPlugin:onNotify(text)
    -- only toast when the chat window is not on screen
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) then return end
    Notification:notify(text)
end

function IrcPlugin:onSwitchBuffer(buf)
    if buf then self.client.active_buffer = buf end
    if self.chat_widget and UIManager:isWidgetShown(self.chat_widget) then
        self.chat_widget:switch_buffer(buf)
    end
end

function IrcPlugin:doDisconnect()
    UIManager:show(ConfirmBox:new {
        text = _("Disconnect from the IRC server?"),
        ok_text = _("Disconnect"),
        ok_callback = function()
            self.client:disconnect(_("disconnected by user"))
        end,
    })
end

--- Connect to a profile, ensuring Wi-Fi is up first.
function IrcPlugin:connectProfile(profile)
    if not profile.host or profile.host == "" then
        UIManager:show(InfoMessage:new { text = _("Set a server host in this profile first."), timeout = 3 })
        return
    end
    NetworkMgr:runWhenOnline(function()
        self.client:connect(profile)
        self:openChat()
    end)
end

--- Profile list menu. If edit_mode, tapping edits instead of connecting.
function IrcPlugin:showProfilesMenu(edit_mode)
    local menu
    local items = {}
    for i, p in ipairs(self.config.profiles) do
        local label = p.name
        if p.host and p.host ~= "" then
            label = T("%1 (%2:%3)", p.name, p.host, tostring(p.port))
        end
        table.insert(items, {
            text = label,
            mandatory = (i == self.config.active_index) and _("active") or nil,
            callback = function()
                UIManager:close(menu)
                if edit_mode then
                    self:editProfile(i)
                else
                    self.config:set_active(i)
                    self:connectProfile(p)
                end
            end,
            hold_callback = function()
                UIManager:close(menu)
                self:profileActionsMenu(i)
            end,
        })
    end
    table.insert(items, {
        text = _("Add new profile…"),
        callback = function()
            UIManager:close(menu)
            self:editProfile(nil)
        end,
    })
    menu = Menu:new {
        title = edit_mode and _("Server profiles") or _("Connect to…"),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(menu)
end

function IrcPlugin:profileActionsMenu(i)
    local p = self.config.profiles[i]
    if not p then return end
    UIManager:show(ButtonDialog:new {
        title = p.name,
        buttons = {
            { { text = _("Connect"), callback = function()
                self.config:set_active(i)
                self:connectProfile(p)
            end } },
            { { text = _("Edit…"), callback = function() self:editProfile(i) end } },
            { { text = _("Set as active"), callback = function()
                self.config:set_active(i)
                UIManager:show(InfoMessage:new { text = _("Active profile updated."), timeout = 2 })
            end } },
            { { text = _("Delete"), callback = function() self:deleteProfile(i) end } },
        },
    })
end

function IrcPlugin:deleteProfile(i)
    local p = self.config.profiles[i]
    UIManager:show(ConfirmBox:new {
        text = T(_("Delete the profile “%1”?"), p and p.name or ""),
        ok_text = _("Delete"),
        ok_callback = function()
            self.config:delete_profile(i)
            UIManager:show(InfoMessage:new { text = _("Profile deleted."), timeout = 2 })
        end,
    })
end

--- Add/edit a server profile via a multi-field dialog.
function IrcPlugin:editProfile(i)
    local p = i and self.config.profiles[i] or IrcConfig.default_profile()
    local autojoin_str = (type(p.autojoin) == "table") and table.concat(p.autojoin, " ") or tostring(p.autojoin or "")
    local dlg
    dlg = MultiInputDialog:new {
        title = i and _("Edit profile") or _("New profile"),
        fields = {
            { text = p.name or "", hint = _("Name") },
            { text = p.host or "", hint = _("Server host (e.g. irc.libera.chat)") },
            { text = tostring(p.port or 6667), hint = _("Port"), input_type = "number" },
            { text = (p.use_ssl and "1" or "0"), hint = _("TLS/SSL (1 = yes, 0 = no)"), input_type = "number" },
            { text = p.server_password or "", hint = _("Server password (PASS, optional)") },
            { text = p.nick or "", hint = _("Nickname") },
            { text = p.alt_nick or "", hint = _("Alternative nickname") },
            { text = p.username or "", hint = _("Username") },
            { text = p.realname or "", hint = _("Realname") },
            { text = autojoin_str, hint = _("#channel1 #channel2 … (auto-join)") },
            { text = p.nickserv_password or "", hint = _("NickServ IDENTIFY password (optional)") },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
                { text = _("Save"), is_enter_default = true, callback = function()
                    local f = dlg:getFields()
                    local ssl_v = f[4]
                    local np = {
                        name = (f[1] ~= "" and f[1]) or _("Server"),
                        host = f[2] or "",
                        port = tonumber(f[3]) or 6667,
                        use_ssl = (ssl_v == "1" or ssl_v == 1 or ssl_v == "true"),
                        server_password = f[5] or "",
                        nick = (f[6] ~= "" and f[6]) or "koreader",
                        alt_nick = f[7] or "",
                        username = (f[8] ~= "" and f[8]) or "koreader",
                        realname = f[9] or "",
                        autojoin = split_channels(f[10]),
                        nickserv_password = f[11] or "",
                    }
                    if np.use_ssl and np.port == 6667 then np.port = 6697 end
                    if not np.use_ssl and np.port == 6697 then np.port = 6667 end
                    if i then
                        self.config:update_profile(i, np)
                    else
                        self.config:add_profile(np)
                    end
                    UIManager:close(dlg)
                    UIManager:show(InfoMessage:new { text = _("Profile saved."), timeout = 2 })
                end },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- lifecycle hooks -----------------------------------------------------------

function IrcPlugin:onFlushSettings()
    if self.config then self.config:flush() end
end

function IrcPlugin:onSuspend()
    self.client:suspend()
end

function IrcPlugin:onResume()
    self.client:resume()
end

function IrcPlugin:onNetworkDisconnected()
    self.client:network_down()
end

function IrcPlugin:onNetworkConnected()
    self.client:network_up()
end

function IrcPlugin:onCloseWidget()
    self.client:shutdown()
end

function IrcPlugin:onExit()
    self.client:shutdown()
end

return IrcPlugin
