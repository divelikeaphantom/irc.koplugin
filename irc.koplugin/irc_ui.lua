--[[--
E-ink friendly IRC chat UI: a full-screen widget with a scrollable message
history, a bottom button row, a buffer switcher, a channel user list and an
input dialog with command history.

@module koplugin.irc.irc_ui
--]] --

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local T = require("ffi/util").template
local _ = require("gettext")

local IrcParser = require("irc_parser")

local Screen = Device.screen

local ChatWidget = InputContainer:extend {
    client = nil,
    plugin = nil,
    buffer = nil,
    history = nil,
    at_bottom = true,
    face = nil,
    width = nil,
    height = nil,
}

function ChatWidget:init()
    self.width = self.width or Screen:getWidth()
    self.height = self.height or Screen:getHeight()
    self.covers_fullscreen = true
    self.history = self.history or {}
    self.face = self.face or Font:getFace("scfont", Screen:scaleBySize(18))
    self.titlebar = TitleBar:new {
        width = self.width,
        title = self:getTitle(),
        subtitle = self:getSubtitle(),
        left_icon = "menu",
        left_icon_tap_callback = function() self:showMoreMenu() end,
        close_callback = function() self:onClose() end,
    }
    self.button_table = ButtonTable:new {
        width = self.width - 2 * Size.padding.default,
        zero_sep = true,
        show_parent = self,
        buttons = {
            {
                { text = _("Type"),    callback = function() self:showInput() end },
                { text = _("Buffers"), callback = function() self:showBuffersMenu() end },
                { text = _("Users"),   callback = function() self:showUsersMenu() end },
                { text = _("More"),    callback = function() self:showMoreMenu() end },
            },
        },
    }
    local textw_height = self.height - self.titlebar:getHeight() - self.button_table:getSize().h
    self.scroll = ScrollTextWidget:new {
        text = "",
        face = self.face,
        fgcolor = Blitbuffer.COLOR_BLACK,
        width = self.width - 2 * Size.padding.default,
        height = math.max(textw_height - 2 * Size.padding.default, Screen:scaleBySize(40)),
        dialog = self,
        alignment = "left",
        justified = false,
        scroll_callback = function(low, high) self.at_bottom = high >= 0.99 end,
    }
    self.textw = FrameContainer:new {
        padding = Size.padding.default,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        self.scroll,
    }
    self[1] = VerticalGroup:new {
        self.titlebar,
        CenterContainer:new { dimen = Geom:new { w = self.width, h = self.textw:getSize().h }, self.textw },
        CenterContainer:new { dimen = Geom:new { w = self.width, h = self.button_table:getSize().h }, self.button_table },
    }
    self.dimen = Geom:new { x = 0, y = 0, w = self.width, h = self.height }
    if Device:hasKeys() then
        self.key_events = self.key_events or {}
        self.key_events.Close = { { Device.input.group.Back } }
    end
end

function ChatWidget:getTitle()
    return (self.buffer and self.buffer.name) or _("IRC")
end

function ChatWidget:getSubtitle()
    local c = self.client
    if not c then return "" end
    local state_text = ({
        offline = _("offline"),
        connecting = _("connecting…"),
        registering = _("registering…"),
        online = c.nick and T(_("online as %1"), c.nick) or _("online"),
    })[c.state] or c.state
    local host = c.profile and c.profile.host or ""
    if host ~= "" then
        return T("%1 — %2", host, state_text)
    end
    return state_text
end

--- Re-render the message area from the active buffer (cheap no-op if unchanged).
function ChatWidget:refresh()
    if not self.scroll then return end
    local buf = self.buffer
    local text = (buf and #buf.lines > 0) and table.concat(buf.lines, "\n") or ""
    if text ~= self._last_text then
        self._last_text = text
        self.scroll.text_widget:setText(text)
    end
    if self.at_bottom then
        self.scroll:scrollToBottom()
    else
        self.scroll:updateScrollBar(true)
    end
    if self.titlebar.setTitle then self.titlebar:setTitle(self:getTitle(), true) end
    if self.titlebar.setSubTitle then self.titlebar:setSubTitle(self:getSubtitle(), true) end
    UIManager:setDirty(self, "partial")
end

function ChatWidget:switch_buffer(buf)
    self.buffer = buf
    if buf then buf.unread = 0 end
    self.at_bottom = true
    self._last_text = nil
    self:refresh()
end

--- Close the window = minimize; the client keeps running in the background.
function ChatWidget:onClose()
    UIManager:close(self)
end

function ChatWidget:onCloseWidget()
    UIManager:setDirty(nil, function() return "partial", self.dimen end)
end

--- Open the on-screen keyboard to type a message or /command (with history).
function ChatWidget:showInput()
    local dlg
    local hist = self.history
    local hindex = #hist + 1
    local function apply_hist(i)
        hindex = i
        if hist[i] then
            dlg:setInputText(hist[i], nil, false)
        end
    end
    dlg = InputDialog:new {
        title = self.buffer and self.buffer.name or _("IRC"),
        input = self._last_input or "",
        input_hint = _("Message or /command…"),
        width = Screen:getWidth() - Screen:scaleBySize(40),
        buttons = {
            {
                { text = _("Prev"), callback = function() if hindex > 1 then apply_hist(hindex - 1) end end },
                { text = _("Next"), callback = function()
                    if hindex < #hist then apply_hist(hindex + 1) else hindex = #hist + 1 end
                end },
            },
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
                { text = _("Send"), is_enter_default = true, callback = function()
                    local text = dlg:getInputText()
                    UIManager:close(dlg)
                    if text and text ~= "" then
                        table.insert(hist, text)
                        while #hist > 50 do table.remove(hist, 1) end
                        self._last_input = text
                        self.client:process_input(text, self.buffer)
                    end
                end },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

--- Full-screen buffer switcher (server status / channels / queries).
function ChatWidget:showBuffersMenu()
    local menu
    local items = {}
    for _, buf in ipairs(self.client.buffers) do
        table.insert(items, {
            text = (buf == self.buffer and "» " or "") .. buf.name,
            mandatory = buf.unread > 0 and tostring(buf.unread) or nil,
            callback = function()
                UIManager:close(menu)
                self:switch_buffer(buf)
            end,
        })
    end
    if #items == 0 then
        table.insert(items, { text = _("No buffers yet"), callback = function() UIManager:close(menu) end })
    end
    menu = Menu:new {
        title = _("Buffers"),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(menu)
end

--- Channel user list; tap = open query, hold = PM / Whois actions.
function ChatWidget:showUsersMenu()
    local buf = self.buffer
    if not buf or buf.kind ~= "channel" then
        UIManager:show(InfoMessage:new { text = _("The user list is only available in a channel."), timeout = 2 })
        return
    end
    local menu
    local users = {}
    for nick, modes in pairs(buf.users) do
        table.insert(users, { nick = nick, modes = modes })
    end
    table.sort(users, function(a, b) return a.nick:lower() < b.nick:lower() end)
    local items = {}
    for _, u in ipairs(users) do
        table.insert(items, {
            text = IrcParser.prefix_for(u.modes) .. u.nick,
            mandatory = u.modes ~= "" and u.modes or nil,
            callback = function()
                UIManager:close(menu)
                self.client:set_active_buffer(self.client:get_buffer("pm", u.nick))
            end,
            hold_callback = function()
                UIManager:show(ButtonDialog:new {
                    title = IrcParser.prefix_for(u.modes) .. u.nick,
                    buttons = {
                        { { text = _("Private message"), callback = function()
                            self.client:set_active_buffer(self.client:get_buffer("pm", u.nick))
                        end } },
                        { { text = _("Whois"), callback = function()
                            self.client:send("WHOIS " .. u.nick)
                        end } },
                    },
                })
            end,
        })
    end
    if #items == 0 then
        table.insert(items, { text = _("No users known yet"), callback = function() UIManager:close(menu) end })
    end
    menu = Menu:new {
        title = T(_("Users in %1"), buf.name),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(menu)
end

--- "More" menu: minimize, reconnect, disconnect, clear, profiles.
function ChatWidget:showMoreMenu()
    local menu
    local items = {
        {
            text = _("Minimize (keep connected)"),
            callback = function()
                UIManager:close(menu)
                UIManager:close(self)
            end
        },
        {
            text = _("Reconnect"),
            callback = function()
                UIManager:close(menu)
                if self.client.profile then self.plugin:connectProfile(self.client.profile) end
            end
        },
        {
            text = _("Disconnect"),
            callback = function()
                UIManager:close(menu)
                UIManager:show(ConfirmBox:new {
                    text = _("Disconnect from the IRC server?"),
                    ok_text = _("Disconnect"),
                    ok_callback = function() self.client:disconnect(_("disconnected by user")) end,
                })
            end
        },
        {
            text = _("Clear buffer"),
            callback = function()
                UIManager:close(menu)
                if self.buffer then self.buffer.lines = {} end
                self._last_text = nil
                self:refresh()
            end
        },
        {
            text = _("Server profiles…"),
            callback = function()
                UIManager:close(menu)
                if self.plugin then self.plugin:showProfilesMenu(true) end
            end
        },
    }
    menu = Menu:new {
        title = _("IRC menu"),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(menu)
end

return { ChatWidget = ChatWidget }
