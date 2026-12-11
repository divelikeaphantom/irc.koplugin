--[[--
Non-blocking IRC socket transport on top of LuaSocket / LuaSec.

Every socket operation runs with timeout 0 and is driven by a
UIManager-scheduled poll loop, so the KOReader UI thread never blocks.

@module koplugin.irc.irc_connection
--]] --

local logger = require("logger")
local socket = require("socket")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local _ = require("gettext")

local has_ssl, ssl = pcall(require, "ssl")

local IrcConnection = {}
IrcConnection.__index = IrcConnection

local POLL_INTERVAL = 0.2       -- seconds between non-blocking polls
local MAX_TX_BUFFER = 64 * 1024 -- cap on unsent outgoing bytes
local IDLE_PING_AFTER = 120     -- send our own PING after this much outgoing silence
local DEAD_AFTER = 300          -- consider the connection dead after this much incoming silence

--- Create a connection. opts: host, port, use_ssl, on_line(line), on_state(state, info)
function IrcConnection:new(opts)
    local o = setmetatable({}, IrcConnection)
    o.host = opts.host
    o.port = tonumber(opts.port) or 6667
    o.use_ssl = opts.use_ssl and has_ssl
    o.on_line = opts.on_line
    o.on_state = opts.on_state
    o.state = "idle" -- idle | connecting | handshake | connected | online | disconnected
    o.sock = nil
    o.tx = ""        -- unsent outgoing bytes
    o.rx = ""        -- received bytes not yet split into lines
    o.last_rx = 0
    o.last_tx = 0
    o.last_ping = 0
    o._polling = false
    o._poll_cb = nil
    return o
end

function IrcConnection:emit_state(state, info)
    self.state = state
    if self.on_state then
        local ok, err = pcall(self.on_state, state, info)
        if not ok then logger.err("irc connection: on_state callback error:", err) end
    end
end

--- Start the asynchronous connect; driven by poll().
function IrcConnection:start()
    self:stop_poll()
    if not self._poll_cb then
        self._poll_cb = function() self:poll() end
    end
    self._polling = true
    local sock = socket.tcp()
    sock:settimeout(0)
    self.sock = sock
    local now = socket.gettime()
    self.last_rx = now
    self.last_tx = now
    self.last_ping = now
    self:emit_state("connecting", self.host .. ":" .. tostring(self.port))
    UIManager:scheduleIn(POLL_INTERVAL, self._poll_cb)
end

--- Stop the poll loop (e.g. on suspend) without closing the socket.
function IrcConnection:stop_poll()
    self._polling = false
    if self._poll_cb then
        UIManager:unschedule(self._poll_cb)
    end
end

--- Resume the poll loop after stop_poll().
function IrcConnection:resume_poll()
    if self.sock and not self._polling then
        if not self._poll_cb then
            self._poll_cb = function() self:poll() end
        end
        self._polling = true
        UIManager:scheduleIn(POLL_INTERVAL, self._poll_cb)
    end
end

--- Close the socket and stop polling.
function IrcConnection:close(reason)
    local was = self.state
    self:stop_poll()
    if self.sock then
        pcall(function() self.sock:close() end)
        self.sock = nil
    end
    self.tx = ""
    self.rx = ""
    self.state = "disconnected"
    if was ~= "disconnected" and was ~= "idle" and self.on_state then
        local ok, err = pcall(self.on_state, "disconnected", reason)
        if not ok then logger.err("irc connection: on_state callback error:", err) end
    end
end

function IrcConnection:is_online()
    return self.state == "online"
end

--- Mark the connection as fully registered (called by the client on 001).
function IrcConnection:set_online()
    if self.state == "connected" then
        self.state = "online"
    end
end

--- Queue one IRC line (CR/LF added, embedded newlines stripped).
function IrcConnection:send_line(line)
    if type(line) ~= "string" or line == "" then return end
    line = line:gsub("[\r\n]", " ")
    self.tx = self.tx .. line .. "\r\n"
    if #self.tx > MAX_TX_BUFFER then
        logger.warn("irc connection: outgoing buffer full, dropping oldest data")
        self.tx = self.tx:sub(-MAX_TX_BUFFER)
    end
end

--- One non-blocking poll step: advance connect/handshake, flush TX, read RX.
function IrcConnection:poll()
    if not self._polling then return end
    if self._poll_cb then
        UIManager:unschedule(self._poll_cb)
        UIManager:scheduleIn(POLL_INTERVAL, self._poll_cb)
    end
    local sock = self.sock
    if not sock then return end
    local now = socket.gettime()
    if self.state == "connecting" then
        local res, err = sock:connect(self.host, self.port)
        if res or err == "already connected" then
            if self.use_ssl then
                local wrapped, werr = ssl.wrap(sock, {
                    mode = "client",
                    protocol = "any",
                    verify = "none",
                    options = { "all", "no_sslv2", "no_sslv3" },
                })
                if not wrapped then
                    self:close("TLS wrap failed: " .. tostring(werr))
                    return
                end
                sock = wrapped
                self.sock = sock
                sock:settimeout(0)
                if sock.sni then
                    pcall(function() sock:sni(self.host) end)
                end
                self:emit_state("handshake", _("TLS handshake…"))
            else
                self:emit_state("connected", nil)
            end
        elseif err == "timeout" or err == "Operation already in progress" then
            -- still connecting, check again next poll
        else
            self:close(T(_("Connect to %1:%2 failed: %3"), self.host, self.port, tostring(err)))
            return
        end
    elseif self.state == "handshake" then
        local res, err = sock:dohandshake()
        if res then
            self:emit_state("connected", nil)
        elseif err == "wantread" or err == "wantwrite" or err == "timeout" then
            -- keep waiting
        else
            self:close("TLS handshake failed: " .. tostring(err))
            return
        end
    end
    if self.state == "connected" or self.state == "online" then
        self:flush_tx()
        if self.sock then
            self:read_rx()
        end
        if self.sock then
            if now - self.last_rx > DEAD_AFTER then
                self:close(_("Connection timed out"))
                return
            end
            if now - self.last_tx > IDLE_PING_AFTER and now - self.last_ping > IDLE_PING_AFTER then
                self.last_ping = now
                self:send_line("PING :koreader")
            end
        end
    end
end

--- Try to flush the outgoing queue (non-blocking, a few attempts per poll).
function IrcConnection:flush_tx()
    local sock = self.sock
    if not sock or self.tx == "" then return end
    for i = 1, 8 do
        if self.tx == "" or not self.sock then return end
        local res, err, last = self.sock:send(self.tx)
        local upto = res or last or 0
        if upto > 0 then
            self.tx = self.tx:sub(upto + 1)
            self.last_tx = socket.gettime()
        end
        if not res then
            if err == "timeout" or err == "wantwrite" or err == "wantread" then
                return -- try again on the next poll
            end
            self:close("send failed: " .. tostring(err))
            return
        end
        if upto == 0 then return end
    end
end

--- Drain whatever is currently readable and dispatch complete lines.
function IrcConnection:read_rx()
    local sock = self.sock
    if not sock then return end
    local closed = false
    for i = 1, 64 do
        local data, err, partial = sock:receive(4096)
        if data and data ~= "" then
            self.rx = self.rx .. data
            self.last_rx = socket.gettime()
        elseif partial and partial ~= "" then
            self.rx = self.rx .. partial
            self.last_rx = socket.gettime()
        end
        if not data or data == "" then
            if err == "closed" then closed = true end
            break
        end
    end
    -- dispatch complete lines first, even if the peer just closed: they are valid
    while true do
        local nl = self.rx:find("\n", 1, true)
        if not nl then break end
        local line = self.rx:sub(1, nl - 1)
        self.rx = self.rx:sub(nl + 1)
        line = line:gsub("\r$", "")
        if line ~= "" and self.on_line then
            local ok, err = pcall(self.on_line, line)
            if not ok then logger.err("irc connection: on_line callback error:", err) end
        end
    end
    if closed then
        self:close(_("Connection closed by server"))
    end
end

return IrcConnection
