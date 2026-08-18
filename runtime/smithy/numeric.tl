-- smithy-lua runtime: arbitrary precision numeric values.
--
-- Smithy models `bigInteger` and `bigDecimal`. A Lua number is an IEEE-754
-- double, so it can hold neither the range of a `bigInteger` nor the precision
-- of a `bigDecimal`. Those two shapes are therefore represented by a boxed
-- Numeric value: it keeps the exact decimal the peer sent (or the caller
-- supplied), and it keeps the *type* distinguishable from `string` and
-- `double`, which is what lets a value survive a round trip through any
-- protocol without loss of type, value, or precision.
--
-- A Numeric is a sign, an unscaled magnitude, and a scale:
--
--     value = (neg and -1 or 1) * magnitude * 10^-scale
--
-- The magnitude is stored little-endian in base 10^7 limbs. That keeps
-- decimal <-> limb conversion trivial and keeps every intermediate product
-- exactly representable in a double (10^7 * 10^7 = 10^14 < 2^53).
--
-- Scale is preserved: "1.50" and "1.5" are equal in value but render back to
-- the wire exactly as they arrived.
--
-- Arithmetic on these values is deliberately out of scope (see the "Full
-- numeric type support" SEP non-goals): the SDK carries the value, the caller
-- brings their own number library if they need to compute with it.

local record M
    record Numeric
        kind: string        -- M.BIG_INTEGER | M.BIG_DECIMAL
        neg: boolean        -- sign of the unscaled value
        limbs: {number}     -- base 10^7 little-endian magnitude, {0} for zero
        scale: integer      -- value = unscaled * 10^-scale, always 0 for bigInteger

        text: function(Numeric): string
        unscaled: function(Numeric): string
        tonumber: function(Numeric): number
        is_zero: function(Numeric): boolean
        is_integral: function(Numeric): boolean
        cbor_unscaled_bytes: function(Numeric): string, boolean
        as_kind: function(Numeric, string): Numeric, string

        metamethod __tostring: function(Numeric): string
        metamethod __eq: function(Numeric, Numeric): boolean
        metamethod __lt: function(Numeric, Numeric): boolean
        metamethod __le: function(Numeric, Numeric): boolean
        metamethod __unm: function(Numeric): Numeric
        metamethod __concat: function(any, any): string
    end

    BIG_INTEGER: string
    BIG_DECIMAL: string

    is: function(v: any): boolean
    new: function(kind: string, neg: boolean, digits: string, scale: integer): M.Numeric, string
    zero: function(kind: string): M.Numeric
    from_unscaled_text: function(text: string, kind: string, scale: integer): M.Numeric, string
    parse: function(s: string, kind: string): M.Numeric, string
    parse_strict: function(s: string, kind: string): M.Numeric, string
    from_number: function(n: number, kind: string): M.Numeric, string
    coerce: function(v: any, kind: string): M.Numeric, string
    from_unscaled_bytes: function(bytes: string, negative: boolean, kind: string, scale: integer): M.Numeric, string
    compare: function(a: M.Numeric, b: M.Numeric): integer
    check_range: function(v: number, shape_type: string): string
end

M.BIG_INTEGER = "bigInteger"
M.BIG_DECIMAL = "bigDecimal"

local floor = math.floor
local format = string.format
local rep = string.rep
local sub = string.sub
local char = string.char
local sbyte = string.byte
local concat = table.concat
local huge = math.huge

local LIMB_DIGITS = 7
local LIMB_BASE = 10000000

-- === limb helpers ===

local function limbs_trim(l: {number}): {number}
    while #l > 1 and l[#l] == 0 do l[#l] = nil end
    return l
end

local function limbs_is_zero(l: {number}): boolean
    for i = 1, #l do
        if l[i] ~= 0 then return false end
    end
    return true
end

local function limbs_from_digits(d: string): {number}
    local l: {number} = {}
    local i = #d
    while i > 0 do
        local j = i - LIMB_DIGITS + 1
        if j < 1 then j = 1 end
        l[#l + 1] = tonumber(sub(d, j, i)) as number
        i = j - 1
    end
    if #l == 0 then l[1] = 0 end
    return limbs_trim(l)
end

local function digits_from_limbs(l: {number}): string
    local n = #l
    local parts: {string} = { format("%.0f", l[n]) }
    for i = n - 1, 1, -1 do
        parts[#parts + 1] = format("%07.0f", l[i])
    end
    return concat(parts)
end

local function limbs_cmp(a: {number}, b: {number}): integer
    local na, nb = #a, #b
    if na ~= nb then return na > nb and 1 or -1 end
    for i = na, 1, -1 do
        if a[i] ~= b[i] then return a[i] > b[i] and 1 or -1 end
    end
    return 0
end

-- Multiply by a small factor and add a small addend. `m` and `a` must be small
-- enough that limb * m + a stays under 2^53 (256 and 10^6 are the callers).
local function limbs_mul_add_small(l: {number}, m: number, a: number): {number}
    local out: {number} = {}
    local carry = a
    for i = 1, #l do
        local cur = l[i] * m + carry
        out[i] = cur % LIMB_BASE
        carry = floor(cur / LIMB_BASE)
    end
    while carry > 0 do
        out[#out + 1] = carry % LIMB_BASE
        carry = floor(carry / LIMB_BASE)
    end
    if #out == 0 then out[1] = 0 end
    return limbs_trim(out)
end

local function limbs_divmod_small(l: {number}, d: number): {number}, number
    local out: {number} = {}
    local rem: number = 0
    for i = #l, 1, -1 do
        local cur = rem * LIMB_BASE + l[i]
        local q = floor(cur / d)
        rem = cur - q * d
        out[i] = q
    end
    if #out == 0 then out[1] = 0 end
    return limbs_trim(out), rem
end

local function limbs_add_small(l: {number}, a: number): {number}
    return limbs_mul_add_small(l, 1, a)
end

-- Subtract a small value. Caller guarantees l >= a.
local function limbs_sub_small(l: {number}, a: number): {number}
    local out: {number} = {}
    local borrow = a
    for i = 1, #l do
        local cur = l[i] - borrow
        if cur < 0 then
            cur = cur + LIMB_BASE
            borrow = 1
        else
            borrow = 0
        end
        out[i] = cur
        if borrow == 0 then
            for j = i + 1, #l do out[j] = l[j] end
            break
        end
    end
    if #out == 0 then out[1] = 0 end
    return limbs_trim(out)
end

local function limbs_mul_pow10(l: {number}, k: integer): {number}
    if k <= 0 or limbs_is_zero(l) then return l end
    local whole = floor(k / LIMB_DIGITS)
    local rest = k - whole * LIMB_DIGITS
    local out = l
    if rest > 0 then
        out = limbs_mul_add_small(out, 10 ^ rest, 0)
    end
    if whole > 0 then
        local shifted: {number} = {}
        for i = 1, whole do shifted[i] = 0 end
        for i = 1, #out do shifted[whole + i] = out[i] end
        out = shifted
    end
    return out
end

local function limbs_to_bytes(l: {number}): string
    if limbs_is_zero(l) then return "\0" end
    local out: {string} = {}
    local cur = l
    while not limbs_is_zero(cur) do
        local q, r = limbs_divmod_small(cur, 256)
        out[#out + 1] = char(r as integer)
        cur = q
    end
    -- reverse into big-endian order
    local n = #out
    for i = 1, floor(n / 2) do
        out[i], out[n + 1 - i] = out[n + 1 - i], out[i]
    end
    return concat(out)
end

local function limbs_from_bytes(s: string): {number}
    local l: {number} = { 0 }
    for i = 1, #s do
        l = limbs_mul_add_small(l, 256, sbyte(s, i) as number)
    end
    return l
end

-- === canonical text ===

local function canonical(neg: boolean, digits: string, scale: integer): string
    local sign = neg and "-" or ""
    if scale == 0 then
        return sign .. digits
    end
    if scale < 0 then
        -- exponent form keeps the scale exact without emitting a long zero run
        return sign .. digits .. "E" .. tostring(-scale)
    end
    local n = #digits
    if n > scale then
        return sign .. sub(digits, 1, n - scale) .. "." .. sub(digits, n - scale + 1)
    end
    return sign .. "0." .. rep("0", scale - n) .. digits
end

-- === Numeric ===

local Numeric_mt: metatable<M.Numeric> = { __index = {} as M.Numeric }
local numeric_index = Numeric_mt.__index as M.Numeric

function M.is(v: any): boolean
    if type(v) ~= "table" then return false end
    return (getmetatable(v as table) as any) == (Numeric_mt as any)
end

local function make(kind: string, neg: boolean, limbs: {number}, scale: integer): M.Numeric
    if limbs_is_zero(limbs) then neg = false end
    return setmetatable({
        kind = kind,
        neg = neg,
        limbs = limbs,
        scale = scale,
    } as M.Numeric, Numeric_mt)
end

-- Drop a bigDecimal's fractional part when it is all zeros; error otherwise.
local function to_integral(neg: boolean, limbs: {number}, scale: integer): boolean, {number}, string
    if scale == 0 then return neg, limbs, nil end
    if scale < 0 then return neg, limbs_mul_pow10(limbs, -scale), nil end
    local q = limbs
    for _ = 1, scale do
        local nq, r = limbs_divmod_small(q, 10)
        if r ~= 0 then
            return false, nil, "value has a fractional part and is not a valid bigInteger"
        end
        q = nq
    end
    return neg, q, nil
end

function M.new(kind: string, neg: boolean, digits: string, scale: integer): M.Numeric, string
    if not digits:match("^%d+$") then
        return nil, "unscaled value must be decimal digits, got " .. tostring(digits)
    end
    local limbs = limbs_from_digits(digits)
    if kind == M.BIG_INTEGER then
        local n, l, err = to_integral(neg, limbs, scale or 0)
        if err then return nil, err end
        return make(kind, n, l, 0)
    end
    return make(kind, neg, limbs, scale or 0)
end

function M.zero(kind: string): M.Numeric
    return make(kind or M.BIG_INTEGER, false, { 0 }, 0)
end

-- Build a value from a signed unscaled integer text and an explicit scale.
-- This is the shape CBOR tag 4 (decimal fraction) hands us: a mantissa plus a
-- base-10 exponent.
function M.from_unscaled_text(text: string, kind: string, scale: integer): M.Numeric, string
    if type(text) ~= "string" then
        return nil, "expected string, got " .. type(text)
    end
    local neg = sub(text, 1, 1) == "-"
    local digits = neg and sub(text, 2) or text
    digits = digits:gsub("^%+", "")
    digits = digits:gsub("^0+", "")
    if digits == "" then
        digits = "0"
        neg = false
    end
    return M.new(kind, neg, digits, scale or 0)
end

function numeric_index:text(): string
    return canonical(self.neg, digits_from_limbs(self.limbs), self.scale)
end

function numeric_index:unscaled(): string
    return (self.neg and "-" or "") .. digits_from_limbs(self.limbs)
end

-- Explicitly lossy: only call when a double is acceptable.
function numeric_index:tonumber(): number
    return tonumber(self:text()) as number
end

function numeric_index:is_zero(): boolean
    return limbs_is_zero(self.limbs)
end

function numeric_index:is_integral(): boolean
    if self.scale <= 0 then return true end
    local _, _, err = to_integral(self.neg, self.limbs, self.scale)
    return err == nil
end

function numeric_index:as_kind(kind: string): M.Numeric, string
    if self.kind == kind then return self end
    if kind == M.BIG_INTEGER then
        local n, l, err = to_integral(self.neg, self.limbs, self.scale)
        if err then return nil, err end
        return make(kind, n, l, 0)
    end
    return make(kind, self.neg, self.limbs, self.scale)
end

-- CBOR bignum payload for the unscaled value: returns the big-endian magnitude
-- bytes and whether tag 3 (negative bignum, encoding -1 - n) applies.
function numeric_index:cbor_unscaled_bytes(): string, boolean
    if self.neg then
        return limbs_to_bytes(limbs_sub_small(self.limbs, 1)), true
    end
    return limbs_to_bytes(self.limbs), false
end

function M.from_unscaled_bytes(bytes: string, negative: boolean, kind: string, scale: integer): M.Numeric, string
    local limbs = limbs_from_bytes(bytes or "")
    if negative then
        -- tag 3 encodes -1 - n, so the magnitude is n + 1
        limbs = limbs_add_small(limbs, 1)
    end
    if kind == M.BIG_INTEGER then
        local n, l, err = to_integral(negative, limbs, scale or 0)
        if err then return nil, err end
        return make(kind, n, l, 0)
    end
    return make(kind, negative, limbs, scale or 0)
end

function M.compare(a: M.Numeric, b: M.Numeric): integer
    if a.neg ~= b.neg then return a.neg and -1 or 1 end
    local la, lb = a.limbs, b.limbs
    if a.scale ~= b.scale then
        local target = a.scale > b.scale and a.scale or b.scale
        la = limbs_mul_pow10(la, target - a.scale)
        lb = limbs_mul_pow10(lb, target - b.scale)
    end
    local c = limbs_cmp(la, lb)
    if a.neg then return -c end
    return c
end

Numeric_mt.__tostring = function(self: M.Numeric): string
    return self:text()
end

-- Value equality: 1.50 == 1.5. The canonical text still preserves scale.
Numeric_mt.__eq = function(a: M.Numeric, b: M.Numeric): boolean
    return M.compare(a, b) == 0
end

Numeric_mt.__lt = function(a: M.Numeric, b: M.Numeric): boolean
    return M.compare(a, b) < 0
end

Numeric_mt.__le = function(a: M.Numeric, b: M.Numeric): boolean
    return M.compare(a, b) <= 0
end

Numeric_mt.__unm = function(a: M.Numeric): M.Numeric
    return make(a.kind, not a.neg, a.limbs, a.scale)
end

Numeric_mt.__concat = function(a: any, b: any): string
    return tostring(a) .. tostring(b)
end

-- === parsing ===

-- Lenient parse: accepts leading/trailing space, a leading "+", a bare ".5",
-- and any exponent form. Used for values coming off the wire in protocols that
-- do not constrain the lexical form, and for caller-supplied strings.
function M.parse(s: string, kind: string): M.Numeric, string
    if type(s) ~= "string" then
        return nil, "expected string, got " .. type(s)
    end
    kind = kind or M.BIG_DECIMAL
    local body = s:match("^%s*(.-)%s*$")
    local neg = false
    local first = sub(body, 1, 1)
    if first == "-" then
        neg = true
        body = sub(body, 2)
    elseif first == "+" then
        body = sub(body, 2)
    end

    local mant, exp_s = body:match("^([0-9.]*)[eE]([%+%-]?%d+)$")
    if not mant then mant = body end
    if mant == "" then
        return nil, "invalid numeric literal: " .. s
    end

    local int_part, frac_part = mant:match("^(%d*)%.(%d*)$")
    if not int_part then
        int_part = mant:match("^(%d+)$")
        frac_part = ""
        if not int_part then
            return nil, "invalid numeric literal: " .. s
        end
    end
    if int_part == "" and frac_part == "" then
        return nil, "invalid numeric literal: " .. s
    end

    local digits = int_part .. frac_part
    local scale = #frac_part
    if exp_s then
        scale = scale - (tonumber(exp_s) as integer)
    end

    digits = digits:gsub("^0+", "")
    if digits == "" then
        digits = "0"
        neg = false
    end

    return M.new(kind, neg, digits, scale)
end

local function strict_integer_text(s: string): boolean
    return s:match("^%-?0$") ~= nil or s:match("^%-?[1-9]%d*$") ~= nil
end

-- Strict parse against the grammars defined by the Smithy RPC v2 JSON
-- protocol:
--
--     big-integer   = ["-"] ("0" / NON-ZERO-DIGIT *DIGIT)
--     big-decimal   = big-integer ["." 1*DIGIT] [("e" / "E") ["+" / "-"] 1*DIGIT]
function M.parse_strict(s: string, kind: string): M.Numeric, string
    if type(s) ~= "string" then
        return nil, "expected string, got " .. type(s)
    end
    kind = kind or M.BIG_DECIMAL

    local body = s
    local exp_s: string
    local head, tail = body:match("^(.-)[eE]([%+%-]?%d*)$")
    if head then
        if kind == M.BIG_INTEGER then
            return nil, "invalid bigInteger literal: " .. s
        end
        if not tail:match("^[%+%-]?%d+$") then
            return nil, "invalid exponent in bigDecimal literal: " .. s
        end
        body = head
        exp_s = tail
    end

    local int_part = body
    local frac_part: string = nil
    local ip, fp = body:match("^(.-)%.(.*)$")
    if ip then
        if kind == M.BIG_INTEGER then
            return nil, "invalid bigInteger literal: " .. s
        end
        if not fp:match("^%d+$") then
            return nil, "invalid fraction in bigDecimal literal: " .. s
        end
        int_part = ip
        frac_part = fp
    end

    if not strict_integer_text(int_part) then
        return nil, "invalid " .. kind .. " literal: " .. s
    end

    local neg = sub(int_part, 1, 1) == "-"
    local digits = neg and sub(int_part, 2) or int_part
    digits = digits .. (frac_part or "")
    local scale = frac_part and #frac_part or 0
    if exp_s then
        scale = scale - (tonumber(exp_s) as integer)
    end

    digits = digits:gsub("^0+", "")
    if digits == "" then
        digits = "0"
        neg = false
    end

    return M.new(kind, neg, digits, scale)
end

local MAX_EXACT = 9007199254740992 -- 2^53

function M.from_number(n: number, kind: string): M.Numeric, string
    if type(n) ~= "number" then
        return nil, "expected number, got " .. type(n)
    end
    if n ~= n or n == huge or n == -huge then
        return nil, "cannot represent " .. tostring(n) .. " as " .. tostring(kind)
    end
    kind = kind or M.BIG_DECIMAL
    if n % 1 == 0 and n >= -MAX_EXACT and n <= MAX_EXACT then
        local neg = n < 0
        local digits = format("%.0f", neg and -n or n)
        return M.new(kind, neg, digits, 0)
    end
    -- Outside the exactly-representable integer range, or fractional: the
    -- double has already lost whatever it lost. %.17g is the shortest form
    -- that round-trips it, so parse that rather than inventing precision.
    return M.parse(format("%.17g", n), kind)
end

-- Accept what callers naturally have on hand: a Numeric, a decimal string, or
-- a Lua number. Strings are preferred; a number can only carry what a double
-- can hold.
function M.coerce(v: any, kind: string): M.Numeric, string
    kind = kind or M.BIG_DECIMAL
    if M.is(v) then
        return (v as M.Numeric):as_kind(kind)
    end
    if type(v) == "string" then
        return M.parse(v as string, kind)
    end
    if type(v) == "number" then
        return M.from_number(v as number, kind)
    end
    return nil, "cannot convert " .. type(v) .. " to " .. kind
end

-- === fixed-width range checks ===

local RANGES: {string:{number}} = {
    byte = { -128, 127 },
    short = { -32768, 32767 },
    integer = { -2147483648, 2147483647 },
}

-- Returns an error message when `v` falls outside the modeled range, nil
-- otherwise. Used on the response path only: the request path sends what the
-- caller provided and lets the service reject it.
function M.check_range(v: number, shape_type: string): string
    local r = RANGES[shape_type]
    if not r then return nil end
    if type(v) ~= "number" then return nil end
    if v ~= v or v < r[1] or v > r[2] then
        return format("%s value %s is outside the range of %s (%.0f to %.0f)",
            shape_type, tostring(v), shape_type, r[1], r[2])
    end
    return nil
end

return M
