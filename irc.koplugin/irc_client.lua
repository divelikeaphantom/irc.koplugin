--[[--
IRC session layer.

Owns the socket connection, the message buffers (server status, channels,
private queries), nickname/channel state, keep-alive and slash-command
processing. It talks to the UI only through the `cb` table so it keeps
running in the background while the chat widget is closed.

@module koplugin.irc.irc_client
--]] --

local logger = require("logger")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local _ = require("gettext")

local IrcParser = require("irc_parser")
local IrcConnection = require("irc_connection")

local IrcClient = {}
IrcClient.__index = IrcClient

local MAX_LINES = 400
local RECONNECT_DELAYS = { 5, 15, 30, 60, 120 }
local USER_MODES = { o = true, v = true, h = true, a = true, q = true }
local WHOIS_NUMERICS = {
    ["311"] = true,
    ["312"] = true,
    ["313"] = true,
    ["314"] = true,
    ["317"] = true,
    ["318"] = true,
    ["319"] = true,
    ["330"] = true,
    ["671"] = true,
}

local function buf_key(kind, name)
    if kind == "server" then return "server" end
    if kind == "channel" then return "ch:" .. name:lower() end
    return "pm:" .. name:lower()
end

function IrcClient:new()
    local o = setmetatable({}, IrcClient)
    o.conn = nil
    o.profile = nil
    o.nick = nil
    o.state = "offline" -- offline | connecting | registering | online
    o.buffers = {}
    o.buffer_map = {}
    o.active_buffer = nil
    o.want_connected = false
    o.reconnect_tries = 0
    o.registered = false
    o.cb = {} -- update(buffer), state(state, info), notify(text), switch(buffer), buffers()
    o._reconnect_cb = function() o:do_reconnect() end
    return o
end

--- Notify the UI layer (all callbacks are optional and pcall-protected).
function IrcClient:emit(kind, ...)
    local f = self.cb[kind]
    if f then
        local ok, err = pcall(f, ...)
        if not ok then logger.err("irc client: ui callback '", kind, "' error:", err) end
    end
end

--- Get or create a buffer.
function IrcClient:get_buffer(kind, name)
    local key = buf_key(kind, name)
    local buf = self.buffer_map[key]
    if not buf then
        buf = {
            key = key,
            name = (kind == "server") and _("Server") or name,
            kind = kind,
            lines = {},
            unread = 0,
            users = {}, -- channel only: nick -> mode letters string ("o", "v", "ov", ...)
            topic = nil,
        }
        self.buffer_map[key] = buf
        table.insert(self.buffers, buf)
        self:emit("buffers")
    end
    return buf
end

function IrcClient:get_status_buffer()
    return self:get_buffer("server", "status")
end

function IrcClient:set_active_buffer(buf)
    self.active_buffer = buf
    if buf then buf.unread = 0 end
    self:emit("switch", buf)
    self:emit("update", buf)
end

function IrcClient:add_line(buf, text)
    if not buf then return end
    table.insert(buf.lines, "[" .. os.date("%H:%M") .. "] " .. text)
    while #buf.lines > MAX_LINES do table.remove(buf.lines, 1) end
    if buf ~= self.active_buffer then
        buf.unread = buf.unread + 1
    end
    self:emit("update", buf)
end

function IrcClient:send(line)
    if self.conn then self.conn:send_line(line) end
end

function IrcClient:count_users(buf)
    local n = 0
    for _ in pairs(buf.users) do n = n + 1 end
    return n
end

--- The target a plain message typed in buf would be sent to.
function IrcClient:buffer_target(buf)
    if not buf then return nil end
    if buf.kind == "channel" or buf.kind == "pm" then return buf.name end
    return nil
end

function IrcClient:target_buffer(target, nick)
    if IrcParser.is_channel(target) then
        return self:get_buffer("channel", target)
    end
    return self:get_buffer("pm", nick or target)
end

--- Connect to the server described by profile (async; see on_conn_state).
function IrcClient:connect(profile)
    -- tear down any previous connection without triggering a reconnect
    self.want_connected = false
    if self.conn then self.conn:close(_("reconnecting")) end
    if self._reconnect_cb then UIManager:unschedule(self._reconnect_cb) end
    self.profile = profile
    self.want_connected = true
    self.reconnect_tries = 0
    self.registered = false
    self.nick = profile.nick
    self.state = "connecting"
    self:emit("state", self.state, T(_("Connecting to %1:%2…"), profile.host, tostring(profile.port)))
    self:add_line(self:get_status_buffer(), T(_("Connecting to %1:%2…"), profile.host, tostring(profile.port)))
    local conn = IrcConnection:new {
        host = profile.host,
        port = tonumber(profile.port) or (profile.use_ssl and 6697 or 6667),
        use_ssl = profile.use_ssl,
        on_line = function(line) self:handle_line(line) end,
        on_state = function(state, info) self:on_conn_state(state, info) end,
    }
    self.conn = conn
    conn:start()
end

--- Disconnect and stay offline.
function IrcClient:disconnect(reason)
    self.want_connected = false
    if self._reconnect_cb then UIManager:unschedule(self._reconnect_cb) end
    if self.conn then self.conn:close(reason) end
    self.conn = nil
    self.state = "offline"
    self.registered = false
    self:emit("state", self.state, reason)
end

function IrcClient:shutdown()
    self:disconnect(_("shutting down"))
end

function IrcClient:schedule_reconnect()
    if self._reconnect_cb then UIManager:unschedule(self._reconnect_cb) end
    local delay = RECONNECT_DELAYS[math.min(self.reconnect_tries + 1, #RECONNECT_DELAYS)]
    self.reconnect_tries = self.reconnect_tries + 1
    self.state = "connecting"
    self:emit("state", "reconnecting", T(_("Reconnecting in %1 s…"), delay))
    self:add_line(self:get_status_buffer(), T(_("Reconnecting in %1 s…"), delay))
    UIManager:scheduleIn(delay, self._reconnect_cb)
end

function IrcClient:do_reconnect()
    if not self.want_connected or not self.profile then return end
    NetworkMgr:runWhenOnline(function()
        self:connect(self.profile)
    end)
end

--- Device suspend: stop polling, keep the socket.
function IrcClient:suspend()
    if self.conn then self.conn:stop_poll() end
end

--- Device resume: restart polling, or reconnect if we were left offline.
function IrcClient:resume()
    if not self.want_connected or not self.conn then return end
    if self.state == "online" or self.state == "registering" then
        self.conn:resume_poll()
    else
        self:schedule_reconnect()
    end
end

function IrcClient:network_down()
    if self.conn then self.conn:close(_("network down")) end
end

function IrcClient:network_up()
    if self.want_connected and self.profile and self.state == "offline" then
        self:schedule_reconnect()
    end
end

function IrcClient:on_conn_state(state, info)
    if state == "connected" then
        self.state = "registering"
        self:emit("state", self.state, _("Registering…"))
        local p = self.profile or {}
        if p.server_password and p.server_password ~= "" then
            self:send("PASS " .. p.server_password)
        end
        self:send("NICK " .. (p.nick or "koreader"))
        self:send("USER " .. (p.username or "koreader") .. " 0 * :" .. (p.realname or "KOReader"))
    elseif state == "disconnected" then
        local was_active = self.state == "online" or self.state == "registering"
        self.state = "offline"
        self.registered = false
        if was_active then
            self:add_line(self:get_status_buffer(), T(_("Disconnected: %1"), tostring(info or _("unknown reason"))))
        end
        self:emit("state", self.state, info)
        if self.want_connected then
            self:schedule_reconnect()
        end
    end
end

function IrcClient:maybe_highlight(buf, nick, text)
    if not self.nick then return end
    if buf.kind == "pm" then
        self:emit("notify", T(_("Private message from %1: %2"), nick, text))
    elseif buf.kind == "channel" and text:lower():find(self.nick:lower(), 1, true) then
        self:emit("notify", T(_("Highlight in %1 by %2: %3"), buf.name, nick, text))
    end
end

function IrcClient:handle_privmsg(cmd, msg)
    local target = msg.params[1] or ""
    local text = msg.trailing or ""
    local nick = IrcParser.nick_from_prefix(msg.prefix) or "?"
    local ctcp = IrcParser.parse_ctcp(text)
    if ctcp and cmd == "PRIVMSG" then
        if ctcp.cmd == "ACTION" then
            local buf = self:target_buffer(target, nick)
            self:add_line(buf, "* " .. nick .. " " .. ctcp.arg)
            self:maybe_highlight(buf, nick, ctcp.arg)
        elseif ctcp.cmd == "VERSION" then
            self:send("NOTICE " .. nick .. " :\1VERSION KOReader IRC client\1")
        elseif ctcp.cmd == "PING" then
            self:send("NOTICE " .. nick .. " :\1PING " .. ctcp.arg .. "\1")
        end
        return
    end
    local buf = self:target_buffer(target, nick)
    if cmd == "NOTICE" then
        self:add_line(buf, "-" .. nick .. "- " .. text)
    else
        self:add_line(buf, "<" .. nick .. "> " .. text)
    end
    self:maybe_highlight(buf, nick, text)
end

function IrcClient:handle_mode(msg, setter)
    local target = msg.params[1] or ""
    local modes = msg.params[2] or ""
    local args = {}
    for i = 3, #msg.params do args[#args + 1] = msg.params[i] end
    if not IrcParser.is_channel(target) then
        self:add_line(self:get_status_buffer(), T(_("%1 sets mode %2 on %3"), setter, modes, target))
        return
    end
    local buf = self:get_buffer("channel", target)
    local adding = true
    local argi = 1
    for i = 1, #modes do
        local c = modes:sub(i, i)
        if c == "+" then
            adding = true
        elseif c == "-" then
            adding = false
        elseif USER_MODES[c] then
            local n = args[argi]
            argi = argi + 1
            if n then
                local cur = buf.users[n] or ""
                if adding then
                    if not cur:find(c, 1, true) then cur = c .. cur end
                else
                    cur = cur:gsub(c, "")
                end
                buf.users[n] = cur
            end
        end
    end
    self:add_line(buf, T(_("%1 sets mode %2 %3"), setter, modes, table.concat(args, " ")))
    self:emit("update", buf)
end

function IrcClient:handle_numeric(cmd, msg)
    local params = msg.params
    local trailing = msg.trailing or ""
    local text = cmd .. " " .. table.concat(params, " ")
    if trailing ~= "" then text = text .. " :" .. trailing end
    if WHOIS_NUMERICS[cmd] and params[2] then
        self:add_line(self:get_buffer("pm", params[2]), text)
    else
        self:add_line(self:get_status_buffer(), text)
    end
end

--- Route one raw protocol line.
function IrcClient:handle_line(line)
    local msg = IrcParser.parse_line(line)
    if not msg then return end
    local cmd = msg.command
    local params = msg.params
    local trailing = msg.trailing
    if cmd == "PING" then
        self:send("PONG :" .. (trailing or params[1] or ""))
        return
    end
    if cmd == "ERROR" then
        self:add_line(self:get_status_buffer(), "ERROR: " .. (trailing or ""))
        return
    end
    if cmd == "PRIVMSG" or cmd == "NOTICE" then
        self:handle_privmsg(cmd, msg)
        return
    end
    local nick = IrcParser.nick_from_prefix(msg.prefix) or "?"
    if cmd == "001" then
        self.registered = true
        self.nick = params[1] or self.nick
        if self.conn then self.conn:set_online() end
        self.state = "online"
        self.reconnect_tries = 0
        self:emit("state", "online", T(_("Connected as %1"), self.nick))
        self:add_line(self:get_status_buffer(), T(_("Welcome: %1"), trailing or ""))
        local p = self.profile or {}
        local autojoin = p.autojoin
        if type(autojoin) == "table" and #autojoin > 0 then
            self:send("JOIN " .. table.concat(autojoin, ","))
        elseif type(autojoin) == "string" and autojoin ~= "" then
            self:send("JOIN " .. autojoin)
        end
        if p.nickserv_password and p.nickserv_password ~= "" then
            self:send("PRIVMSG NickServ :IDENTIFY " .. p.nickserv_password)
        end
    elseif cmd == "433" then
        local p = self.profile or {}
        if not self.registered then
            if p.alt_nick and p.alt_nick ~= "" and p.alt_nick ~= self.nick then
                self.nick = p.alt_nick
            else
                self.nick = (self.nick or "koreader") .. "_"
            end
            self:send("NICK " .. self.nick)
        end
        self:add_line(self:get_status_buffer(), T(_("Nickname in use: %1"), trailing or params[#params] or ""))
    elseif cmd == "353" then
        local chan = params[3]
        local names = trailing or params[#params] or ""
        if chan then
            local buf = self:get_buffer("channel", chan)
            for name in names:gmatch("%S+") do
                local modes = ""
                local nick2 = name
                while #nick2 > 0 do
                    local c = nick2:sub(1, 1)
                    local m = IrcParser.PREFIX_TO_MODE[c]
                    if m then
                        modes = modes .. m
                        nick2 = nick2:sub(2)
                    else
                        break
                    end
                end
                if nick2 ~= "" then buf.users[nick2] = modes end
            end
            self:emit("update", buf)
        end
    elseif cmd == "366" then
        local chan = params[2]
        if chan then
            local buf = self:get_buffer("channel", chan)
            self:add_line(buf, T(_("End of names list: %1 users"), self:count_users(buf)))
        end
    elseif cmd == "332" then
        local chan = params[2]
        if chan then
            local buf = self:get_buffer("channel", chan)
            buf.topic = trailing or ""
            self:add_line(buf, T(_("Topic for %1: %2"), chan, buf.topic))
        end
    elseif cmd == "331" then
        local chan = params[2]
        if chan then self:add_line(self:get_buffer("channel", chan), T(_("No topic set for %1"), chan)) end
    elseif cmd == "JOIN" then
        local chan = params[1] or trailing
        if chan then
            local buf = self:get_buffer("channel", chan)
            buf.users[nick] = buf.users[nick] or ""
            if nick == self.nick then
                self:add_line(buf, T(_("You have joined %1"), chan))
            else
                self:add_line(buf, T(_("%1 has joined %2"), nick, chan))
            end
            self:emit("update", buf)
        end
    elseif cmd == "PART" then
        local chan = params[1]
        local reason = trailing or ""
        if chan then
            local buf = self:get_buffer("channel", chan)
            buf.users[nick] = nil
            if nick == self.nick then
                self:add_line(buf, T(_("You have left %1"), chan))
            else
                self:add_line(buf, T(_("%1 has left %2%3"), nick, chan, reason ~= "" and (" (" .. reason .. ")") or ""))
            end
            self:emit("update", buf)
        end
    elseif cmd == "QUIT" then
        local reason = trailing or ""
        for _i, buf in ipairs(self.buffers) do
            if buf.kind == "channel" and buf.users[nick] ~= nil then
                buf.users[nick] = nil
                self:add_line(buf, T(_("%1 has quit%2"), nick, reason ~= "" and (" (" .. reason .. ")") or ""))
            end
        end
    elseif cmd == "KICK" then
        local chan = params[1]
        local kicked = params[2]
        local reason = trailing or ""
        if chan and kicked then
            local buf = self:get_buffer("channel", chan)
            buf.users[kicked] = nil
            self:add_line(buf,
                T(_("%1 was kicked from %2 by %3%4"), kicked, chan, nick, reason ~= "" and (" (" .. reason .. ")") or ""))
        end
    elseif cmd == "NICK" then
        local newnick = trailing or params[1]
        if newnick and newnick ~= "" and nick ~= newnick then
            for _i, buf in ipairs(self.buffers) do
                if buf.kind == "channel" and buf.users[nick] ~= nil then
                    buf.users[newnick] = buf.users[nick]
                    buf.users[nick] = nil
                    self:add_line(buf, T(_("%1 is now known as %2"), nick, newnick))
                end
            end
            local oldkey = buf_key("pm", nick)
            local pmbuf = self.buffer_map[oldkey]
            if pmbuf then
                local newkey = buf_key("pm", newnick)
                self.buffer_map[oldkey] = nil
                pmbuf.key = newkey
                pmbuf.name = newnick
                self.buffer_map[newkey] = pmbuf
                self:add_line(pmbuf, T(_("%1 is now known as %2"), nick, newnick))
            end
            if nick == self.nick then
                self.nick = newnick
                self:emit("state", "online", T(_("You are now known as %1"), newnick))
            end
            self:emit("buffers")
        end
    elseif cmd == "MODE" then
        self:handle_mode(msg, nick)
    elseif cmd == "TOPIC" then
        local chan = params[1]
        if chan then
            local buf = self:get_buffer("channel", chan)
            buf.topic = trailing or ""
            self:add_line(buf, T(_("%1 changed the topic of %2 to: %3"), nick, chan, buf.topic))
        end
    elseif cmd == "376" or cmd == "422" then
        if trailing and trailing ~= "" then
            self:add_line(self:get_status_buffer(), trailing)
        end
    elseif cmd:match("^%d%d%d$") then
        self:handle_numeric(cmd, msg)
    else
        self:add_line(self:get_status_buffer(), line)
    end
end

--- Handle one line of user input (plain message or /command) in buffer buf.
function IrcClient:process_input(text, buf)
    if type(text) ~= "string" or text == "" then return end
    local slash = IrcParser.parse_slash(text)
    if not slash then
        local target = self:buffer_target(buf)
        if not target then
            self:add_line(self:get_status_buffer(), _("Nothing to talk to here — switch to a channel or query buffer."))
            return
        end
        if not self.registered then
            self:add_line(self:get_status_buffer(), _("Not connected yet."))
            return
        end
        self:send("PRIVMSG " .. target .. " :" .. text)
        self:add_line(buf, "<" .. (self.nick or "?") .. "> " .. text)
        return
    end
    local cmd = slash.cmd
    local rest = slash.rest
    local status = self:get_status_buffer()
    if cmd == "join" then
        local chan, key = rest:match("^(%S+)%s*(.*)$")
        if chan then
            self:send("JOIN " .. chan .. (key ~= "" and (" " .. key) or ""))
            self:set_active_buffer(self:get_buffer("channel", chan))
        else
            self:add_line(status, _("Usage: /join #channel [key]"))
        end
    elseif cmd == "part" or cmd == "leave" then
        local chan, reason = rest:match("^(%S*)%s*(.-)%s*$")
        if chan == "" then
            if buf and buf.kind == "channel" then chan = buf.name end
        end
        if chan then
            self:send("PART " .. chan .. (reason ~= "" and (" :" .. reason) or ""))
        else
            self:add_line(status, _("Usage: /part [#channel] [reason]"))
        end
    elseif cmd == "msg" then
        local who, txt = rest:match("^(%S+)%s+(.+)$")
        if who and txt then
            local pmbuf = self:get_buffer("pm", who)
            self:send("PRIVMSG " .. who .. " :" .. txt)
            self:add_line(pmbuf, "<" .. (self.nick or "?") .. "> " .. txt)
            self:set_active_buffer(pmbuf)
        else
            self:add_line(status, _("Usage: /msg <nick> <message>"))
        end
    elseif cmd == "query" then
        local who = rest:match("^(%S+)")
        if who then
            self:set_active_buffer(self:get_buffer("pm", who))
        else
            self:add_line(status, _("Usage: /query <nick>"))
        end
    elseif cmd == "me" then
        local target = self:buffer_target(buf)
        if target and rest ~= "" then
            self:send("PRIVMSG " .. target .. " :" .. IrcParser.make_action(rest))
            self:add_line(buf, "* " .. (self.nick or "?") .. " " .. rest)
        else
            self:add_line(status, _("Usage: /me <action>"))
        end
    elseif cmd == "nick" then
        if rest ~= "" then self:send("NICK " .. rest) else self:add_line(status, _("Usage: /nick <newnick>")) end
    elseif cmd == "topic" then
        local chan, txt = rest:match("^(%S*)%s*(.-)%s*$")
        if chan == "" and buf and buf.kind == "channel" then chan = buf.name end
        if chan == "" then
            self:add_line(status, _("Usage: /topic [#channel] [new topic]"))
        else
            self:send("TOPIC " .. chan .. (txt ~= "" and (" :" .. txt) or ""))
        end
    elseif cmd == "whois" then
        local who = rest:match("^(%S+)")
        if who then self:send("WHOIS " .. who) else self:add_line(status, _("Usage: /whois <nick>")) end
    elseif cmd == "list" then
        self:send("LIST")
    elseif cmd == "kick" then
        local chan, who, reason = rest:match("^(%S+)%s+(%S+)%s*(.-)%s*$")
        if chan and who then
            self:send("KICK " .. chan .. " " .. who .. (reason ~= "" and (" :" .. reason) or ""))
        else
            self:add_line(status, _("Usage: /kick #channel <nick> [reason]"))
        end
    elseif cmd == "mode" then
        local target, modes = rest:match("^(%S+)%s*(.*)$")
        if target then
            self:send("MODE " .. target .. (modes ~= "" and (" " .. modes) or ""))
        else
            self:add_line(status, _("Usage: /mode <target> [modes]"))
        end
    elseif cmd == "names" then
        local chan = (rest ~= "" and rest) or (buf and buf.kind == "channel" and buf.name or nil)
        if chan then self:send("NAMES " .. chan) else self:add_line(status, _("Usage: /names [#channel]")) end
    elseif cmd == "away" then
        self:send("AWAY :" .. rest)
    elseif cmd == "raw" then
        if rest ~= "" then self:send(rest) end
    elseif cmd == "clear" then
        if buf then
            buf.lines = {}
            self:emit("update", buf)
        end
    elseif cmd == "quit" then
        self.want_connected = false
        if self._reconnect_cb then UIManager:unschedule(self._reconnect_cb) end
        self:send("QUIT :" .. rest)
        self:add_line(status, _("Quitting…"))
    elseif cmd == "help" then
        self:add_line(status,
            _("/join /part /msg /me /nick /topic /whois /list /kick /mode /names /away /query /raw /clear /quit"))
    else
        self:add_line(status, T(_("Unknown command: /%1 (try /help)"), cmd))
    end
end

return IrcClient
