--[[--
IRC protocol message parsing (RFC 1459 / RFC 2812).

Pure Lua with no KOReader dependencies, so it can be unit-tested with plain
LuaJIT.

@module koplugin.irc.irc_parser
--]] --

local IrcParser = {}

-- Mapping between channel-user prefix symbols and mode letters.
IrcParser.PREFIX_TO_MODE = { ["@"] = "o", ["+"] = "v", ["%"] = "h", ["&"] = "a", ["~"] = "q" }
IrcParser.MODE_TO_PREFIX = { o = "@", v = "+", h = "%", a = "&", q = "~" }
IrcParser.MODE_ORDER = { "q", "a", "o", "h", "v" }

--- Strip IRCv3 message tags ("@time=... ") from a raw line.
local function strip_tags(line)
    if line:sub(1, 1) == "@" then
        local sp = line:find(" ")
        if sp then return line:sub(sp + 1) end
        return ""
    end
    return line
end

--- Parse one raw IRC line into a message table.
-- @string line raw line, with or without trailing CR/LF
-- @return table|nil message with fields prefix, command, params (array), trailing
function IrcParser.parse_line(line)
    if type(line) ~= "string" then return nil end
    line = line:gsub("[\r\n]+$", "")
    line = strip_tags(line)
    if line == "" then return nil end
    local prefix = nil
    if line:sub(1, 1) == ":" then
        local sp = line:find(" ")
        if not sp then return nil end
        prefix = line:sub(2, sp - 1)
        line = line:sub(sp + 1)
    end
    local command, rest
    local sp = line:find(" ")
    if sp then
        command = line:sub(1, sp - 1)
        rest = line:sub(sp + 1)
    else
        command = line
        rest = ""
    end
    if command == "" then return nil end
    command = command:upper()
    local params = {}
    local trailing = nil
    while rest ~= "" do
        rest = rest:gsub("^ +", "")
        if rest == "" then break end
        if rest:sub(1, 1) == ":" then
            trailing = rest:sub(2)
            break
        end
        local psp = rest:find(" ")
        if psp then
            table.insert(params, rest:sub(1, psp - 1))
            rest = rest:sub(psp + 1)
        else
            table.insert(params, rest)
            rest = ""
        end
    end
    return { prefix = prefix, command = command, params = params, trailing = trailing }
end

--- Parse a message prefix into its components.
-- @string prefix raw prefix (without the leading colon)
-- @return table with any of nick, user, host, server set, plus raw
function IrcParser.parse_prefix(prefix)
    local p = { raw = prefix or "" }
    if not prefix or prefix == "" then return p end
    local nick, user, host = prefix:match("^([^!@]+)!([^@]+)@(.+)$")
    if nick then
        p.nick, p.user, p.host = nick, user, host
        return p
    end
    local user, host = prefix:match("^([^@]+)@(.+)$")
    if user then
        p.user, p.host = user, host
        return p
    end
    if prefix:find("[.:]") or prefix:find("%s") then
        p.server = prefix
    else
        p.nick = prefix
    end
    return p
end

--- Best-effort nick (or server name) extracted from a prefix.
function IrcParser.nick_from_prefix(prefix)
    local p = IrcParser.parse_prefix(prefix)
    return p.nick or p.server or prefix
end

--- Whether a target string is a channel name.
function IrcParser.is_channel(target)
    if type(target) ~= "string" or target == "" then return false end
    return target:find("^[#&+!]") ~= nil
end

--- Decode a CTCP message body.
-- @return table|nil { cmd = string (upper-case), arg = string } or nil if not CTCP
function IrcParser.parse_ctcp(text)
    if type(text) ~= "string" then return nil end
    local cmd, arg = text:match("^\1([^%s\1]+)%s*(.-)\1$")
    if cmd then return { cmd = cmd:upper(), arg = arg } end
    return nil
end

--- Build a CTCP ACTION message body (used by /me).
function IrcParser.make_action(text)
    return "\1ACTION " .. tostring(text) .. "\1"
end

--- Parse a client-side "/command" input line.
-- @return table|nil { cmd = string (lower-case), rest = string } or nil if not a command
function IrcParser.parse_slash(text)
    if type(text) ~= "string" or text:sub(1, 1) ~= "/" then return nil end
    local cmd, rest = text:match("^/(%S+)%s*(.-)%s*$")
    if not cmd then return nil end
    return { cmd = cmd:lower(), rest = rest or "" }
end

--- Compute the display prefix for a set of user mode letters.
function IrcParser.prefix_for(modes)
    modes = modes or ""
    for _, m in ipairs(IrcParser.MODE_ORDER) do
        if modes:find(m, 1, true) then return IrcParser.MODE_TO_PREFIX[m] end
    end
    return ""
end

return IrcParser
