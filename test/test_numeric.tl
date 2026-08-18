-- Test: runtime/smithy/numeric.tl

local assert = require("luassert")
local num = require("smithy.numeric")

local function hex(s: string): string
    return (s:gsub(".", function(c: string): string
        return string.format("%02x", string.byte(c))
    end))
end

local function must(v: any, err: string): any
    if v == nil then
        error("unexpected error: " .. tostring(err), 2)
    end
    return v
end

describe("numeric", function()
    describe("parse", function()
        it("keeps arbitrary integer precision", function()
            local v = must(num.parse("123456789012345678901234567890", num.BIG_INTEGER))
            assert.are.equal("123456789012345678901234567890", v:text())
            assert.are.equal(0, v.scale)
            assert.is_false(v.neg)
        end)

        it("keeps sign", function()
            local v = must(num.parse("-123456789012345678901234567890", num.BIG_INTEGER))
            assert.are.equal("-123456789012345678901234567890", v:text())
            assert.is_true(v.neg)
        end)

        it("normalizes negative zero", function()
            local v = must(num.parse("-0", num.BIG_INTEGER))
            assert.are.equal("0", v:text())
            assert.is_false(v.neg)
            assert.is_true(v:is_zero())
        end)

        it("preserves trailing zeros of a bigDecimal", function()
            local v = must(num.parse("1.50", num.BIG_DECIMAL))
            assert.are.equal("1.50", v:text())
            assert.are.equal(2, v.scale)
            assert.are.equal("150", v:unscaled())
        end)

        it("preserves precision a double cannot hold", function()
            local s = "3.141592653589793238462643383279502884197"
            local v = must(num.parse(s, num.BIG_DECIMAL))
            assert.are.equal(s, v:text())
        end)

        it("handles tiny values", function()
            local v = must(num.parse("0.000000000000000000000000001", num.BIG_DECIMAL))
            assert.are.equal("0.000000000000000000000000001", v:text())
            assert.are.equal(27, v.scale)
        end)

        it("folds a negative exponent into the scale", function()
            local v = must(num.parse("1.2345E-30", num.BIG_DECIMAL))
            assert.are.equal(34, v.scale)
            assert.are.equal("12345", v:unscaled())
        end)

        it("folds a positive exponent into the scale", function()
            local v = must(num.parse("12345E10", num.BIG_DECIMAL))
            assert.are.equal(-10, v.scale)
            assert.are.equal("12345E10", v:text())
        end)

        it("accepts an integral bigDecimal literal as a bigInteger", function()
            local v = must(num.parse("1.00", num.BIG_INTEGER))
            assert.are.equal("1", v:text())
        end)

        it("rejects a fractional literal for bigInteger", function()
            local v, err = num.parse("1.01", num.BIG_INTEGER)
            assert.is_nil(v)
            assert.is_not_nil(err)
        end)

        it("rejects garbage", function()
            for _, s in ipairs({ "", "abc", "1.2.3", "--1", "1e", "0x10" }) do
                local v, err = num.parse(s, num.BIG_DECIMAL)
                assert.is_nil(v, "expected " .. s .. " to be rejected")
                assert.is_not_nil(err)
            end
        end)
    end)

    describe("parse_strict", function()
        it("accepts the rpcv2Json grammars", function()
            for _, s in ipairs({ "0", "-0", "1", "-1", "12345678901234567890" }) do
                must(num.parse_strict(s, num.BIG_INTEGER), s)
            end
            for _, s in ipairs({ "0", "1.5", "-1.5", "1.5e10", "-1.5E-10", "123", "0.000001" }) do
                must(num.parse_strict(s, num.BIG_DECIMAL), s)
            end
        end)

        it("rejects leading zeros", function()
            assert.is_nil(num.parse_strict("01", num.BIG_INTEGER))
            assert.is_nil(num.parse_strict("00.5", num.BIG_DECIMAL))
        end)

        it("rejects a decimal point or exponent for bigInteger", function()
            assert.is_nil(num.parse_strict("1.5", num.BIG_INTEGER))
            assert.is_nil(num.parse_strict("1e5", num.BIG_INTEGER))
        end)

        it("rejects whitespace, plus signs and bare fractions", function()
            for _, s in ipairs({ " 1", "1 ", "+1", ".5", "1.", "1e", "1e+" }) do
                assert.is_nil(num.parse_strict(s, num.BIG_DECIMAL), s)
            end
        end)
    end)

    describe("from_number", function()
        it("converts exact integers", function()
            local v = must(num.from_number(42, num.BIG_INTEGER))
            assert.are.equal("42", v:text())
            local n = must(num.from_number(-42, num.BIG_INTEGER))
            assert.are.equal("-42", n:text())
        end)

        it("rejects NaN and infinities", function()
            assert.is_nil(num.from_number(0 / 0, num.BIG_DECIMAL))
            assert.is_nil(num.from_number(math.huge, num.BIG_DECIMAL))
            assert.is_nil(num.from_number(-math.huge, num.BIG_DECIMAL))
        end)
    end)

    describe("cbor bignum bytes", function()
        it("round-trips an unsigned bignum", function()
            local v = must(num.parse("123456789012345678901234567890", num.BIG_INTEGER))
            local bytes, is_neg = v:cbor_unscaled_bytes()
            assert.is_false(is_neg)
            assert.are.equal("018ee90ff6c373e0ee4e3f0ad2", hex(bytes))
            local back = must(num.from_unscaled_bytes(bytes, false, num.BIG_INTEGER, 0))
            assert.are.equal(v:text(), back:text())
        end)

        it("round-trips a negative bignum as -1-n", function()
            local v = must(num.parse("-123456789012345678901234567890", num.BIG_INTEGER))
            local bytes, is_neg = v:cbor_unscaled_bytes()
            assert.is_true(is_neg)
            assert.are.equal("018ee90ff6c373e0ee4e3f0ad1", hex(bytes))
            local back = must(num.from_unscaled_bytes(bytes, true, num.BIG_INTEGER, 0))
            assert.are.equal(v:text(), back:text())
        end)

        it("round-trips zero", function()
            local v = num.zero(num.BIG_INTEGER)
            local bytes, is_neg = v:cbor_unscaled_bytes()
            assert.is_false(is_neg)
            local back = must(num.from_unscaled_bytes(bytes, false, num.BIG_INTEGER, 0))
            assert.are.equal("0", back:text())
        end)

        it("round-trips a scaled decimal", function()
            local v = must(num.parse("-1.2345678901234567890123", num.BIG_DECIMAL))
            local bytes, is_neg = v:cbor_unscaled_bytes()
            local back = must(num.from_unscaled_bytes(bytes, is_neg, num.BIG_DECIMAL, v.scale))
            assert.are.equal(v:text(), back:text())
        end)
    end)

    describe("compare", function()
        it("treats differing scales as equal in value", function()
            assert.is_true(num.parse("1.50", num.BIG_DECIMAL) == num.parse("1.5", num.BIG_DECIMAL))
        end)

        it("orders across scales", function()
            assert.is_true(num.parse("1.5", num.BIG_DECIMAL) < num.parse("1.51", num.BIG_DECIMAL))
            assert.is_true(num.parse("-2", num.BIG_DECIMAL) < num.parse("1", num.BIG_DECIMAL))
            assert.is_true(num.parse("1E10", num.BIG_DECIMAL) > num.parse("999999999", num.BIG_DECIMAL))
        end)
    end)

    describe("check_range", function()
        it("accepts in-range values", function()
            assert.is_nil(num.check_range(127, "byte"))
            assert.is_nil(num.check_range(-128, "byte"))
            assert.is_nil(num.check_range(32767, "short"))
            assert.is_nil(num.check_range(-32768, "short"))
        end)

        it("rejects out-of-range values", function()
            assert.is_not_nil(num.check_range(128, "byte"))
            assert.is_not_nil(num.check_range(-129, "byte"))
            assert.is_not_nil(num.check_range(32768, "short"))
            assert.is_not_nil(num.check_range(-32769, "short"))
        end)

        it("ignores unbounded types", function()
            assert.is_nil(num.check_range(1e300, "double"))
        end)
    end)

    it("stringifies and concatenates", function()
        local v = must(num.parse("1.50", num.BIG_DECIMAL))
        assert.are.equal("1.50", tostring(v))
        assert.are.equal("v=1.50", "v=" .. v)
    end)

    it("negates", function()
        local v = must(num.parse("1.50", num.BIG_DECIMAL))
        local n = -v
        assert.are.equal("-1.50", n:text())
        assert.are.equal("1.50", (-n):text())
    end)

    it("coerces strings, numbers and Numerics", function()
        assert.are.equal("1.5", must(num.coerce("1.5", num.BIG_DECIMAL)):text())
        assert.are.equal("15", must(num.coerce(15, num.BIG_INTEGER)):text())
        local v = must(num.parse("7", num.BIG_INTEGER))
        assert.are.equal("7", must(num.coerce(v, num.BIG_DECIMAL)):text())
        assert.is_nil(num.coerce(true, num.BIG_DECIMAL))
    end)
end)
