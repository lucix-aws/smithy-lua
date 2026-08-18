-- smithy-lua runtime: pure Lua JSON decoder
-- Decodes JSON strings to Lua values. No schema awareness — that's the codec's job.

local record M
    record RawNumber
        raw: string

        metamethod __tostring: function(RawNumber): string
    end

    decode: function(s: string, opts?: {string:any}): any, string
    is_null: function(v: any): boolean
    is_array: function(v: any): boolean
    is_raw_number: function(v: any): boolean
    raw_number_text: function(v: any): string
    unwrap_raw_numbers: function(v: any): any
    _decode_value: function(s: string, pos: integer): any, integer, string
end

local smithy = require("smithy")

M.is_null = smithy.is_null

-- JSON null decodes to nil by default, which loses the position of a null
-- inside an array or object. Callers that care (the schema codec) ask for the
-- sentinel instead.
local null_sentinel = false

-- An empty JSON array and an empty JSON object both decode to `{}`, so a
-- comparison cannot tell `[]` from `{}` unless arrays are marked. Only the test
-- harness needs this.
local mark_arrays = false

M.is_array = smithy.is_array

local RawNumber_mt: metatable<M.RawNumber> = {
    __tostring = function(self: M.RawNumber): string return self.raw end,
}

-- A JSON number is only as precise as whatever parses it. `bigInteger` and
-- `bigDecimal` need the digits exactly as they appeared on the wire, so the
-- codec can ask for numbers to be handed back as their source text and decide
-- per-schema how to interpret them.
local raw_numbers = false

function M.is_raw_number(v: any): boolean
    if type(v) ~= "table" then return false end
    return (getmetatable(v as table) as any) == (RawNumber_mt as any)
end

function M.raw_number_text(v: any): string
    return (v as M.RawNumber).raw
end

-- Replace every raw number in a decoded tree with a Lua number. Used for
-- shapes with no schema to guide interpretation (documents).
function M.unwrap_raw_numbers(v: any): any
    if M.is_raw_number(v) then
        return tonumber((v as M.RawNumber).raw)
    end
    if smithy.is_null(v) then return v end
    if type(v) == "table" then
        local t = v as {any:any}
        for k, val in pairs(t) do
            t[k] = M.unwrap_raw_numbers(val)
        end
    end
    return v
end

local byte = string.byte
local sub = string.sub
local find = string.find
local tonumber = tonumber

local CHAR_SPACE = 32
local CHAR_TAB   = 9
local CHAR_LF    = 10
local CHAR_CR    = 13
local CHAR_QUOTE = 34
local CHAR_COMMA = 44
local CHAR_COLON = 58
local CHAR_LBRACKET = 91
local CHAR_RBRACKET = 93
local CHAR_LBRACE = 123
local CHAR_RBRACE = 125
local CHAR_BACKSLASH = 92

-- Unescape map
local unescape_map: {integer:string} = {
    [CHAR_QUOTE]     = '"',
    [CHAR_BACKSLASH] = '\\',
    [byte('/')]      = '/',
    [byte('b')]      = '\b',
    [byte('f')]      = '\f',
    [byte('n')]      = '\n',
    [byte('r')]      = '\r',
    [byte('t')]      = '\t',
}

local decode_value: function(s: string, pos: integer): any, integer, string

local function skip_ws(s: string, pos: integer): integer
    local c = byte(s, pos)
    while c == CHAR_SPACE or c == CHAR_TAB or c == CHAR_LF or c == CHAR_CR do
        pos = pos + 1
        c = byte(s, pos)
    end
    return pos
end

local function decode_string(s: string, pos: integer): string, integer, string
    -- pos points to opening quote
    pos = pos + 1
    local start = pos
    local chunks: {string}
    while true do
        local c = byte(s, pos)
        if not c then
            return nil, pos, "unterminated string"
        end
        if c == CHAR_QUOTE then
            if chunks then
                chunks[#chunks + 1] = sub(s, start, pos - 1)
                return table.concat(chunks), pos + 1, nil
            end
            return sub(s, start, pos - 1), pos + 1, nil
        end
        if c == CHAR_BACKSLASH then
            if not chunks then chunks = {} end
            chunks[#chunks + 1] = sub(s, start, pos - 1)
            pos = pos + 1
            c = byte(s, pos)
            local esc = unescape_map[c]
            if esc then
                chunks[#chunks + 1] = esc
                pos = pos + 1
            elseif c == byte('u') then
                local hex = sub(s, pos + 1, pos + 4)
                local cp = tonumber(hex, 16)
                if not cp then
                    return nil, pos, "invalid unicode escape"
                end
                -- Handle surrogate pairs
                if cp >= 0xD800 and cp <= 0xDBFF then
                    if sub(s, pos + 5, pos + 6) == "\\u" then
                        local hex2 = sub(s, pos + 7, pos + 10)
                        local cp2 = tonumber(hex2, 16)
                        if cp2 and cp2 >= 0xDC00 and cp2 <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (cp2 - 0xDC00)
                            pos = pos + 11
                        else
                            return nil, pos, "invalid surrogate pair"
                        end
                    else
                        return nil, pos, "missing low surrogate"
                    end
                else
                    pos = pos + 5
                end
                -- UTF-8 encode
                if cp < 0x80 then
                    chunks[#chunks + 1] = string.char(cp)
                elseif cp < 0x800 then
                    chunks[#chunks + 1] = string.char(
                        0xC0 + math.floor(cp / 64),
                        0x80 + cp % 64)
                elseif cp < 0x10000 then
                    chunks[#chunks + 1] = string.char(
                        0xE0 + math.floor(cp / 4096),
                        0x80 + math.floor(cp / 64) % 64,
                        0x80 + cp % 64)
                else
                    chunks[#chunks + 1] = string.char(
                        0xF0 + math.floor(cp / 262144),
                        0x80 + math.floor(cp / 4096) % 64,
                        0x80 + math.floor(cp / 64) % 64,
                        0x80 + cp % 64)
                end
            else
                return nil, pos, "invalid escape"
            end
            start = pos
        else
            pos = pos + 1
        end
    end
end

local function decode_number(s: string, pos: integer): any, integer, string
    local start = pos
    local p = find(s, "[^%d%.eE%+%-]", pos)
    if not p then p = #s + 1 end
    local str = sub(s, start, p - 1)
    local n = tonumber(str)
    if not n then
        return nil, pos, "invalid number: " .. str
    end
    if raw_numbers then
        local box: M.RawNumber = setmetatable({ raw = str } as M.RawNumber, RawNumber_mt)
        return box, p, nil
    end
    return n, p, nil
end

local function decode_array(s: string, pos: integer): {any}, integer, string
    pos = pos + 1 -- skip '['
    pos = skip_ws(s, pos)
    local arr: {any} = {}
    if mark_arrays then
        smithy.mark_array(arr)
    end
    if byte(s, pos) == CHAR_RBRACKET then
        return arr, pos + 1, nil
    end
    local n = 0
    while true do
        local val: any
        local err: string
        val, pos, err = decode_value(s, pos)
        if err then return nil, pos, err end
        n = n + 1
        arr[n] = val
        pos = skip_ws(s, pos)
        local c = byte(s, pos)
        if c == CHAR_RBRACKET then
            return arr, pos + 1, nil
        elseif c == CHAR_COMMA then
            pos = skip_ws(s, pos + 1)
        else
            return nil, pos, "expected ',' or ']'"
        end
    end
end

local function decode_object(s: string, pos: integer): {string:any}, integer, string
    pos = pos + 1 -- skip '{'
    pos = skip_ws(s, pos)
    local obj: {string:any} = {}
    if byte(s, pos) == CHAR_RBRACE then
        return obj, pos + 1, nil
    end
    while true do
        if byte(s, pos) ~= CHAR_QUOTE then
            return nil, pos, "expected string key"
        end
        local key: string
        local err: string
        key, pos, err = decode_string(s, pos)
        if err then return nil, pos, err end
        pos = skip_ws(s, pos)
        if byte(s, pos) ~= CHAR_COLON then
            return nil, pos, "expected ':'"
        end
        pos = skip_ws(s, pos + 1)
        local val: any
        val, pos, err = decode_value(s, pos)
        if err then return nil, pos, err end
        obj[key] = val
        pos = skip_ws(s, pos)
        local c = byte(s, pos)
        if c == CHAR_RBRACE then
            return obj, pos + 1, nil
        elseif c == CHAR_COMMA then
            pos = skip_ws(s, pos + 1)
        else
            return nil, pos, "expected ',' or '}'"
        end
    end
end

decode_value = function(s: string, pos: integer): any, integer, string
    pos = skip_ws(s, pos)
    local c = byte(s, pos)
    if not c then
        return nil, pos, "unexpected end of input"
    end
    if c == CHAR_QUOTE then
        return decode_string(s, pos)
    elseif c == CHAR_LBRACE then
        return decode_object(s, pos)
    elseif c == CHAR_LBRACKET then
        return decode_array(s, pos)
    elseif c == byte('t') then
        if sub(s, pos, pos + 3) == "true" then
            return true, pos + 4, nil
        end
        return nil, pos, "invalid literal"
    elseif c == byte('f') then
        if sub(s, pos, pos + 4) == "false" then
            return false, pos + 5, nil
        end
        return nil, pos, "invalid literal"
    elseif c == byte('n') then
        if sub(s, pos, pos + 3) == "null" then
            if null_sentinel then
                return smithy.null, pos + 4, nil
            end
            return nil, pos + 4, nil
        end
        return nil, pos, "invalid literal"
    elseif c == byte('-') or (c >= byte('0') and c <= byte('9')) then
        return decode_number(s, pos)
    else
        return nil, pos, "unexpected character: " .. string.char(c)
    end
end

function M.decode(s: string, opts?: {string:any}): any, string
    if type(s) ~= "string" then
        return nil, "expected string, got " .. type(s)
    end
    raw_numbers = opts ~= nil and opts.raw_numbers == true
    null_sentinel = opts ~= nil and opts.null_sentinel == true
    mark_arrays = opts ~= nil and opts.mark_arrays == true
    local ok, val, pos, err = pcall(decode_value, s, 1)
    raw_numbers = false
    null_sentinel = false
    mark_arrays = false
    if not ok then
        return nil, tostring(val)
    end
    if err then
        return nil, (err as string) .. " at position " .. tostring(pos)
    end
    return val, nil
end

M._decode_value = decode_value

return M
