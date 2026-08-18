-- smithy-lua runtime: CBOR codec
-- Schema-aware CBOR serialization and deserialization for LuaJIT.
-- Implements RFC 8949 subset needed for Smithy RPCv2 CBOR.

local bit = require("bit")
local ffi = require("ffi")
local schema_mod = require("smithy.schema")
local numeric = require("smithy.numeric")
local smithy = require("smithy")
local base64 = require("smithy.base64")
local t = require("smithy.traits")
local stype = schema_mod.type

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift
local concat = table.concat
local floor = math.floor
local huge = math.huge
local byte = string.byte
-- string.char expects integer but bit ops return number; use untyped alias
local char = string.char as function(...: number): string

-- Helper to index FFI arrays (Teal can't express CData[int])
local function ffi_get(cdata: any, idx: integer): integer
    return (cdata as {integer:integer})[idx]
end
local function ffi_set(cdata: any, idx: integer, val: number)
    (cdata as {integer:number})[idx] = val
end

local record M
    metamethod __index: M
    decode_item: function(data: string, pos: integer): any, integer
    -- Decode preserving nulls and marking sequences, for body comparison.
    decode_for_compare: function(data: string): any
end

local M_mt: metatable<M> = { __index = M }

function M.new(_settings?: {string:any}): M
    return setmetatable({} as M, M_mt)
end

-- CBOR major types
local MT_UINT   = 0
local MT_NEGINT = 1
local MT_BYTES  = 2
local MT_TEXT   = 3
local MT_ARRAY  = 4
local MT_MAP    = 5
local MT_TAG    = 6
local MT_SIMPLE = 7

-- RFC 8949 tags used by rpcv2Cbor for arbitrary precision numbers
local TAG_BIGNUM_POS = 2
local TAG_BIGNUM_NEG = 3
local TAG_DECIMAL    = 4

local format = string.format

-- Marks a value the peer sent that cannot be represented in the modeled type,
-- as opposed to a malformed document.
local SERDE_ERR = "SerializationException: "

local MAX_EXACT_INT = 9007199254740992 -- 2^53

-- Length of a sequence, tolerating a nil hole; `#` is undefined at a hole.
local function seq_len(seq: {any}): integer
    local n = #seq
    for k in pairs(seq as {any:any}) do
        if type(k) == "number" then
            local i = k as number
            if i % 1 == 0 and i > n then n = i as integer end
        end
    end
    return n
end

-- CBOR null decodes to nil by default, which loses the position of a null in an
-- array or map. The schema-aware path asks for the sentinel instead.
local null_sentinel = false

-- See smithy.mark_array: distinguishes an empty array from an empty map.
local mark_arrays = false

local function encode_uint(mt: integer, n: number, buf: {string}, pos: integer): integer
    local major = lshift(mt, 5)
    if n < 24 then
        pos = pos + 1; buf[pos] = char(bor(major, n as integer))
    elseif n < 256 then
        pos = pos + 1; buf[pos] = char(bor(major, 24), n as integer)
    elseif n < 65536 then
        pos = pos + 1; buf[pos] = char(bor(major, 25),
            rshift(n as integer, 8), band(n as integer, 0xFF))
    elseif n < 4294967296 then
        pos = pos + 1; buf[pos] = char(bor(major, 26),
            band(rshift(n as integer, 24), 0xFF), band(rshift(n as integer, 16), 0xFF),
            band(rshift(n as integer, 8), 0xFF), band(n as integer, 0xFF))
    else
        local hi = floor(n / 4294967296)
        local lo = n - hi * 4294967296
        pos = pos + 1; buf[pos] = char(bor(major, 27),
            band(rshift(hi as integer, 24), 0xFF), band(rshift(hi as integer, 16), 0xFF),
            band(rshift(hi as integer, 8), 0xFF), band(hi as integer, 0xFF),
            band(rshift(lo as integer, 24), 0xFF), band(rshift(lo as integer, 16), 0xFF),
            band(rshift(lo as integer, 8), 0xFF), band(lo as integer, 0xFF))
    end
    return pos
end

local function encode_int(v: number, buf: {string}, pos: integer): integer
    if v >= 0 then
        return encode_uint(MT_UINT, v, buf, pos)
    else
        return encode_uint(MT_NEGINT, -1 - v, buf, pos)
    end
end

local dbl_buf = ffi.new("double[1]")
local u64_buf = ffi.cast("uint8_t*", dbl_buf)

local function encode_double(v: number, buf: {string}, pos: integer): integer
    if v ~= v then
        pos = pos + 1; buf[pos] = char(0xF9, 0x7E, 0x00)
        return pos
    end
    local f32 = ffi.new("float[1]")
    ffi_set(f32, 0, v)
    if ffi_get(f32, 0) == v or (v ~= v) then
        if v == huge then
            pos = pos + 1; buf[pos] = char(0xF9, 0x7C, 0x00)
            return pos
        elseif v == -huge then
            pos = pos + 1; buf[pos] = char(0xF9, 0xFC, 0x00)
            return pos
        end
        local u32 = ffi.cast("uint8_t*", f32)
        pos = pos + 1; buf[pos] = char(0xFA,
            ffi_get(u32, 3), ffi_get(u32, 2), ffi_get(u32, 1), ffi_get(u32, 0))
        return pos
    end
    ffi_set(dbl_buf, 0, v)
    pos = pos + 1; buf[pos] = char(0xFB,
        ffi_get(u64_buf, 7), ffi_get(u64_buf, 6), ffi_get(u64_buf, 5), ffi_get(u64_buf, 4),
        ffi_get(u64_buf, 3), ffi_get(u64_buf, 2), ffi_get(u64_buf, 1), ffi_get(u64_buf, 0))
    return pos
end

local function encode_bytes(s: string, buf: {string}, pos: integer): integer
    pos = encode_uint(MT_BYTES, #s, buf, pos)
    if #s > 0 then
        pos = pos + 1; buf[pos] = s
    end
    return pos
end

local function encode_text(s: string, buf: {string}, pos: integer): integer
    pos = encode_uint(MT_TEXT, #s, buf, pos)
    if #s > 0 then
        pos = pos + 1; buf[pos] = s
    end
    return pos
end

-- The unscaled value as a Lua number, or nil when a double cannot hold it
-- exactly. 15 digits always fit; beyond that the value goes out as a bignum.
local function unscaled_as_double(n: numeric.Numeric): number
    local text = n:unscaled()
    local digits = text:gsub("^%-", "")
    if #digits > 15 then return nil end
    local x = tonumber(text)
    if x and x >= -MAX_EXACT_INT and x <= MAX_EXACT_INT then return x end
    return nil
end

-- Tag 2 (unsigned bignum) or tag 3 (negative bignum, holding -1 - n) wrapping
-- the big-endian magnitude of the unscaled value.
local function encode_bignum(n: numeric.Numeric, buf: {string}, pos: integer): integer
    local bytes, is_neg = n:cbor_unscaled_bytes()
    pos = encode_uint(MT_TAG, is_neg and TAG_BIGNUM_NEG or TAG_BIGNUM_POS, buf, pos)
    return encode_bytes(bytes, buf, pos)
end

local function encode_float32(v: number, buf: {string}, pos: integer): integer
    local f32 = ffi.new("float[1]")
    ffi_set(f32, 0, v)
    local u32 = ffi.cast("uint8_t*", f32)
    pos = pos + 1; buf[pos] = char(0xFA,
        ffi_get(u32, 3), ffi_get(u32, 2), ffi_get(u32, 1), ffi_get(u32, 0))
    return pos
end

local function encode_float64(v: number, buf: {string}, pos: integer): integer
    ffi_set(dbl_buf, 0, v)
    pos = pos + 1; buf[pos] = char(0xFB,
        ffi_get(u64_buf, 7), ffi_get(u64_buf, 6), ffi_get(u64_buf, 5), ffi_get(u64_buf, 4),
        ffi_get(u64_buf, 3), ffi_get(u64_buf, 2), ffi_get(u64_buf, 1), ffi_get(u64_buf, 0))
    return pos
end

local BREAK = char(0xFF)

local function encode_value(v: any, schema: schema_mod.Schema, buf: {string}, pos: integer, apply_defaults?: boolean): integer
    if v == nil or smithy.is_null(v) then
        pos = pos + 1; buf[pos] = char(0xF6)
        return pos
    end

    local st = schema.type

    if st == stype.STRUCTURE then
        local members = schema:members() or {} as {string:schema_mod.Schema}
        local values: {string:any} = {}
        local keys: {string} = {}
        for k, ms in pairs(members) do
            local mv = (v as {string:any})[k]
            if mv == nil and apply_defaults then
                local def = ms:trait(t.DEFAULT) as {string:any}
                if def then
                    mv = def.value
                    if mv ~= nil and ms.type == stype.BLOB then
                        mv = base64.decode(mv as string)
                    end
                end
            end
            if mv ~= nil and not smithy.is_null(mv) then
                keys[#keys + 1] = k
                values[k] = mv
            end
        end
        table.sort(keys)
        pos = pos + 1; buf[pos] = char(0xBF)
        for _, k in ipairs(keys) do
            pos = encode_text(k, buf, pos)
            pos = encode_value(values[k], members[k], buf, pos, true)
        end
        pos = pos + 1; buf[pos] = BREAK
        return pos

    elseif st == stype.MAP then
        local val_schema = schema.map_value
        if not val_schema then
            local fallback = { type = stype.STRING } as schema_mod.Schema
            val_schema = fallback
        end
        local keys: {string} = {}
        local map = v as {string:any}
        for k in pairs(map) do keys[#keys + 1] = k end
        table.sort(keys)
        pos = pos + 1; buf[pos] = char(0xBF)
        for _, k in ipairs(keys) do
            pos = encode_text(k, buf, pos)
            pos = encode_value(map[k], val_schema, buf, pos)
        end
        pos = pos + 1; buf[pos] = BREAK
        return pos

    elseif st == stype.LIST then
        local elem_schema = schema.list_member
        if not elem_schema then
            local fallback = { type = stype.STRING } as schema_mod.Schema
            elem_schema = fallback
        end
        local arr = v as {any}
        pos = pos + 1; buf[pos] = char(0x9F)
        for i = 1, seq_len(arr) do
            pos = encode_value(arr[i], elem_schema, buf, pos, true)
        end
        pos = pos + 1; buf[pos] = BREAK
        return pos

    elseif st == stype.UNION then
        local members = schema:members() as {string:schema_mod.Schema}
        for k, ms in pairs(members) do
            if (v as {string:any})[k] ~= nil then
                pos = pos + 1; buf[pos] = char(0xBF)
                pos = encode_text(k, buf, pos)
                pos = encode_value((v as {string:any})[k], ms, buf, pos)
                pos = pos + 1; buf[pos] = BREAK
                return pos
            end
        end
        pos = pos + 1; buf[pos] = char(0xBF)
        pos = pos + 1; buf[pos] = BREAK
        return pos

    elseif st == stype.STRING or st == stype.ENUM then
        return encode_text(tostring(v), buf, pos)

    elseif st == stype.BOOLEAN then
        pos = pos + 1; buf[pos] = v and char(0xF5) or char(0xF4)
        return pos

    elseif st == stype.BLOB then
        return encode_bytes(v as string, buf, pos)

    elseif st == stype.INTEGER or st == stype.SHORT or st == stype.BYTE
        or st == stype.LONG or st == stype.INT_ENUM then
        return encode_int(v as number, buf, pos)

    elseif st == stype.BIG_INTEGER then
        local bn, err = numeric.coerce(v, stype.BIG_INTEGER)
        if err then error(err) end
        return encode_bignum(bn, buf, pos)

    elseif st == stype.BIG_DECIMAL then
        local bn, err = numeric.coerce(v, stype.BIG_DECIMAL)
        if err then error(err) end
        -- Tag 4 (decimal fraction): [exponent, mantissa]
        pos = encode_uint(MT_TAG, TAG_DECIMAL, buf, pos)
        pos = encode_uint(MT_ARRAY, 2, buf, pos)
        pos = encode_int(-bn.scale, buf, pos)
        local mant = unscaled_as_double(bn)
        if mant then
            return encode_int(mant, buf, pos)
        end
        return encode_bignum(bn, buf, pos)

    elseif st == stype.FLOAT then
        local num = v as number
        if num ~= num then return encode_float32(num, buf, pos) end
        if num == huge or num == -huge then return encode_float32(num, buf, pos) end
        if num == floor(num) and num >= -2^53 and num <= 2^53 then
            return encode_int(num, buf, pos)
        end
        return encode_float32(num, buf, pos)

    elseif st == stype.DOUBLE then
        local num = v as number
        if num ~= num then return encode_float64(num, buf, pos) end
        if num == huge or num == -huge then return encode_float64(num, buf, pos) end
        if num == floor(num) and num >= -2^53 and num <= 2^53 then
            return encode_int(num, buf, pos)
        end
        return encode_float64(num, buf, pos)

    elseif st == stype.TIMESTAMP then
        local num = v as number
        pos = encode_uint(MT_TAG, 1, buf, pos)
        if num == floor(num) then
            return encode_int(num, buf, pos)
        else
            return encode_double(num, buf, pos)
        end

    else
        return encode_text(tostring(v), buf, pos)
    end
end

function M.serialize(_self: M, value: any, schema: schema_mod.Schema): string, {string:string}
    local buf: {string} = {}
    local ok, pos_or_err = pcall(encode_value, value, schema, buf, 0)
    if not ok then
        return nil, { type = "sdk", message = "cbor serialize: " .. tostring(pos_or_err) }
    end
    return concat(buf, "", 1, pos_or_err as integer), nil
end

-- CBOR Decoder

local function read_uint(data: string, pos: integer, info: number): number, integer
    if info < 24 then
        return info, pos
    elseif info == 24 then
        return byte(data, pos + 1), pos + 1
    elseif info == 25 then
        local b1, b2 = byte(data, pos + 1, pos + 2)
        return b1 * 256 + b2, pos + 2
    elseif info == 26 then
        local b1, b2, b3, b4 = byte(data, pos + 1, pos + 4)
        return b1 * 16777216 + b2 * 65536 + b3 * 256 + b4, pos + 4
    elseif info == 27 then
        local b1, b2, b3, b4 = byte(data, pos + 1, pos + 4)
        local b5, b6, b7, b8 = byte(data, pos + 5, pos + 8)
        local hi = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
        local lo = b5 * 16777216 + b6 * 65536 + b7 * 256 + b8
        return hi * 4294967296 + lo, pos + 8
    end
    return error("cbor: invalid additional info " .. info)
end

local function decode_half(b1: number, b2: number): number
    local sign = rshift(b1, 7)
    local exp = band(rshift(b1, 2), 0x1F)
    local mant = bor(lshift(band(b1, 0x03), 8), b2)
    if exp == 0 then
        local val = mant * (2^-24)
        return sign == 1 and -val or val
    elseif exp == 31 then
        if mant == 0 then
            return sign == 1 and -huge or huge
        else
            return 0/0
        end
    end
    local val = (1 + mant / 1024) * (2^(exp - 15))
    return sign == 1 and -val or val
end

local f32_buf = ffi.new("uint8_t[4]")
local f32_ptr = ffi.cast("float*", f32_buf)

local function decode_float32(data: string, pos: integer): number, integer
    ffi_set(f32_buf, 3, byte(data, pos + 1))
    ffi_set(f32_buf, 2, byte(data, pos + 2))
    ffi_set(f32_buf, 1, byte(data, pos + 3))
    ffi_set(f32_buf, 0, byte(data, pos + 4))
    return tonumber(ffi_get(f32_ptr, 0)) as number, pos + 4
end

local d64_buf = ffi.new("uint8_t[8]")
local d64_ptr = ffi.cast("double*", d64_buf)

local function decode_float64(data: string, pos: integer): number, integer
    ffi_set(d64_buf, 7, byte(data, pos + 1))
    ffi_set(d64_buf, 6, byte(data, pos + 2))
    ffi_set(d64_buf, 5, byte(data, pos + 3))
    ffi_set(d64_buf, 4, byte(data, pos + 4))
    ffi_set(d64_buf, 3, byte(data, pos + 5))
    ffi_set(d64_buf, 2, byte(data, pos + 6))
    ffi_set(d64_buf, 1, byte(data, pos + 7))
    ffi_set(d64_buf, 0, byte(data, pos + 8))
    return tonumber(ffi_get(d64_ptr, 0)) as number, pos + 8
end

local function decode_item(data: string, pos: integer): any, integer
    local b = byte(data, pos)
    local mt = rshift(b, 5)
    local info = band(b, 0x1F)

    if mt == MT_UINT then
        return read_uint(data, pos, info)

    elseif mt == MT_NEGINT then
        local n, npos = read_uint(data, pos, info)
        return -1 - n, npos

    elseif mt == MT_BYTES then
        if info == 31 then
            local chunks: {string} = {}
            local npos = pos
            while byte(data, npos + 1) ~= 0xFF do
                local chunk: any
                chunk, npos = decode_item(data, npos + 1)
                chunks[#chunks + 1] = chunk as string
            end
            return concat(chunks), npos + 1
        end
        local len: number
        local npos: integer
        len, npos = read_uint(data, pos, info)
        return data:sub(npos + 1, npos + len as integer), npos + len as integer

    elseif mt == MT_TEXT then
        if info == 31 then
            local chunks: {string} = {}
            local npos = pos
            while byte(data, npos + 1) ~= 0xFF do
                local chunk: any
                chunk, npos = decode_item(data, npos + 1)
                chunks[#chunks + 1] = chunk as string
            end
            return concat(chunks), npos + 1
        end
        local len: number
        local npos: integer
        len, npos = read_uint(data, pos, info)
        return data:sub(npos + 1, npos + len as integer), npos + len as integer

    elseif mt == MT_ARRAY then
        if info == 31 then
            local arr: {any} = {}
            if mark_arrays then smithy.mark_array(arr) end
            local npos = pos
            while byte(data, npos + 1) ~= 0xFF do
                local item: any
                item, npos = decode_item(data, npos + 1)
                arr[#arr + 1] = item
            end
            return arr, npos + 1
        end
        local len: number
        local npos: integer
        len, npos = read_uint(data, pos, info)
        local arr: {any} = {}
        if mark_arrays then smithy.mark_array(arr) end
        for i = 1, len as integer do
            arr[i], npos = decode_item(data, npos + 1)
        end
        return arr, npos

    elseif mt == MT_MAP then
        if info == 31 then
            local map: {any:any} = {}
            local npos = pos
            while byte(data, npos + 1) ~= 0xFF do
                local k: any
                local val: any
                k, npos = decode_item(data, npos + 1)
                val, npos = decode_item(data, npos + 1)
                map[k] = val
            end
            return map, npos + 1
        end
        local len: number
        local npos: integer
        len, npos = read_uint(data, pos, info)
        local map: {any:any} = {}
        for _ = 1, len as integer do
            local k: any
            local val: any
            k, npos = decode_item(data, npos + 1)
            val, npos = decode_item(data, npos + 1)
            map[k] = val
        end
        return map, npos

    elseif mt == MT_TAG then
        local tag: number
        local npos: integer
        tag, npos = read_uint(data, pos, info)
        local val: any
        val, npos = decode_item(data, npos + 1)
        if tag == TAG_BIGNUM_POS or tag == TAG_BIGNUM_NEG then
            if type(val) ~= "string" then
                return error("cbor: bignum tag " .. tag .. " requires a byte string")
            end
            local n, err = numeric.from_unscaled_bytes(val as string,
                tag == TAG_BIGNUM_NEG, numeric.BIG_INTEGER, 0)
            if err then return error("cbor: " .. err) end
            return n, npos
        end
        if tag == TAG_DECIMAL then
            local arr = val as {any}
            if type(val) ~= "table" or #arr ~= 2 then
                return error("cbor: decimal fraction tag requires a 2-element array")
            end
            local exponent = arr[1]
            local mantissa = arr[2]
            if type(exponent) ~= "number" then
                return error("cbor: decimal fraction exponent must be an integer")
            end
            local scale = -(exponent as number)
            local text: string
            if numeric.is(mantissa) then
                text = (mantissa as numeric.Numeric):unscaled()
            elseif type(mantissa) == "number" then
                text = format("%.0f", mantissa as number)
            else
                return error("cbor: decimal fraction mantissa must be an integer or bignum")
            end
            local n, err = numeric.from_unscaled_text(text, numeric.BIG_DECIMAL, scale as integer)
            if err then return error("cbor: " .. err) end
            return n, npos
        end
        return val, npos

    elseif mt == MT_SIMPLE then
        if info == 20 then return false, pos end
        if info == 21 then return true, pos end
        if info == 22 then
            if null_sentinel then return smithy.null, pos end
            return nil, pos
        end
        if info == 23 then
            -- CBOR `undefined` is not supported by rpcv2Cbor; deserialize to null
            if null_sentinel then return smithy.null, pos end
            return nil, pos
        end
        if info == 25 then
            local b1, b2 = byte(data, pos + 1, pos + 2)
            return decode_half(b1, b2), pos + 2
        end
        if info == 26 then return decode_float32(data, pos) end
        if info == 27 then return decode_float64(data, pos) end
        return error("cbor: unsupported simple value " .. info)
    end

    return error("cbor: unsupported major type " .. mt)
end

local function decode_schema_value(raw: any, schema: schema_mod.Schema): any
    if raw == nil then return nil end
    local st = schema.type

    if smithy.is_null(raw) then
        return nil
    end

    if st == stype.STRUCTURE then
        if type(raw) ~= "table" then return raw end
        local members = schema:members() as {string:schema_mod.Schema}
        local result: {string:any} = {}
        for k, v in pairs(raw as {string:any}) do
            local ms = members[k]
            if ms then
                result[k] = decode_schema_value(v, ms)
            end
        end
        -- Fill in defaults the peer omitted, and error-correct a missing
        -- required member with its zero value, as the JSON codec does.
        if members then
            for name, ms in pairs(members) do
                if result[name] == nil then
                    local def = ms:trait(t.DEFAULT) as {string:any}
                    if def then
                        local dv: any = def.value
                        if dv ~= nil and ms.type == stype.BLOB then
                            dv = base64.decode(dv as string)
                        end
                        result[name] = dv
                    elseif ms:trait(t.REQUIRED) then
                        local mt = ms.type
                        if mt == stype.STRING or mt == stype.ENUM then result[name] = ""
                        elseif mt == stype.BOOLEAN then result[name] = false
                        elseif mt == stype.BYTE or mt == stype.SHORT or mt == stype.INTEGER
                            or mt == stype.LONG or mt == stype.FLOAT or mt == stype.DOUBLE
                            or mt == stype.INT_ENUM or mt == stype.TIMESTAMP then result[name] = 0
                        elseif mt == stype.BIG_INTEGER or mt == stype.BIG_DECIMAL then
                            result[name] = numeric.zero(mt)
                        elseif mt == stype.BLOB then result[name] = ""
                        elseif mt == stype.LIST or mt == stype.MAP then result[name] = {}
                        end
                    end
                end
            end
        end
        return result

    elseif st == stype.LIST then
        if type(raw) ~= "table" then return raw end
        local elem_schema = schema.list_member
        if not elem_schema then
            local fallback = { type = stype.STRING } as schema_mod.Schema
            elem_schema = fallback
        end
        local result: {any} = {}
        local arr = raw as {any}
        for i = 1, seq_len(arr) do
            if arr[i] == nil or smithy.is_null(arr[i]) then
                result[i] = smithy.null
            else
                result[i] = decode_schema_value(arr[i], elem_schema)
            end
        end
        return result

    elseif st == stype.MAP then
        if type(raw) ~= "table" then return raw end
        local val_schema = schema.map_value
        if not val_schema then
            local fallback = { type = stype.STRING } as schema_mod.Schema
            val_schema = fallback
        end
        local result: {string:any} = {}
        for k, v in pairs(raw as {string:any}) do
            if smithy.is_null(v) then
                result[tostring(k)] = smithy.null
            else
                result[tostring(k)] = decode_schema_value(v, val_schema)
            end
        end
        return result

    elseif st == stype.UNION then
        if type(raw) ~= "table" then return raw end
        local members = schema:members() as {string:schema_mod.Schema}
        local result: {string:any} = {}
        for k, v in pairs(raw as {string:any}) do
            if k ~= "__type" and not smithy.is_null(v) then
                local ms = members[k]
                if ms then
                    result[k] = decode_schema_value(v, ms)
                    break
                end
            end
        end
        return result

    elseif st == stype.BOOLEAN then
        return raw and true or false

    elseif st == stype.STRING or st == stype.ENUM then
        return tostring(raw)

    elseif st == stype.BLOB then
        return raw

    elseif st == stype.INTEGER or st == stype.SHORT or st == stype.BYTE
        or st == stype.LONG or st == stype.INT_ENUM
        or st == stype.FLOAT or st == stype.DOUBLE then
        if numeric.is(raw) then
            raw = (raw as numeric.Numeric):tonumber()
        end
        local n = tonumber(raw as number)
        local range_err = numeric.check_range(n, st)
        if range_err then
            error(SERDE_ERR .. range_err)
        end
        return n

    elseif st == stype.BIG_INTEGER or st == stype.BIG_DECIMAL then
        -- A peer may send a value small enough to fit a plain CBOR integer,
        -- so accept those as well as tagged bignums and decimal fractions.
        local n, err = numeric.coerce(raw, st)
        if err then error(SERDE_ERR .. err) end
        return n

    elseif st == stype.TIMESTAMP then
        return tonumber(raw as number)

    else
        return raw
    end
end

function M.deserialize(_self: M, bytes: string, schema: schema_mod.Schema): any, {string:string}
    if not bytes or #bytes == 0 then return {}, nil end
    null_sentinel = true
    local ok, raw, _ = pcall(decode_item, bytes, 1)
    null_sentinel = false
    if not ok then
        return nil, { type = "sdk", message = "cbor decode: " .. tostring(raw) }
    end
    if schema then
        local dok, result = pcall(decode_schema_value, raw, schema)
        if not dok then
            local msg = tostring(result)
            local at = msg:find(SERDE_ERR, 1, true)
            if at then
                return nil, {
                    type = "sdk",
                    code = "SerializationException",
                    message = "cbor deserialize: " .. msg:sub(at + #SERDE_ERR),
                }
            end
            return nil, { type = "sdk", message = "cbor deserialize: " .. msg }
        end
        return result, nil
    end
    return raw, nil
end

M.decode_item = decode_item

function M.decode_for_compare(data: string): any
    null_sentinel = true
    mark_arrays = true
    local ok, raw = pcall(decode_item, data, 1)
    null_sentinel = false
    mark_arrays = false
    if not ok then return error(tostring(raw)) end
    return raw
end

return M
