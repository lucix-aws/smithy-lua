-- Test: bigInteger / bigDecimal support across codecs and protocols.

local assert = require("luassert") as any
local id = require("smithy.shape_id")
local schema = require("smithy.schema")
local num = require("smithy.numeric")
local json_codec = require("smithy.codec.json")
local cbor_codec = require("smithy.codec.cbor")
local xml_codec = require("smithy.codec.xml")
local rpcv2 = require("smithy.protocol.rpcv2")

local NS = "smithy.test"

local function member(name: string, stype: string): schema.Schema
    return schema.new({
        id = id.from(NS, "Nums", name),
        type = stype,
        name = name,
    })
end

local Nums = schema.new({
    id = id.from(NS, "Nums"),
    type = "structure",
    members = {
        bigInt = member("bigInt", "bigInteger"),
        bigDec = member("bigDec", "bigDecimal"),
        b = member("b", "byte"),
        sh = member("sh", "short"),
    },
})

local BIG = "123456789012345678901234567890"
local PRECISE = "1.2345678901234567890123456789"

local function hex(s: string): string
    return (s:gsub(".", function(c: string): string
        return string.format("%02x", string.byte(c))
    end))
end

describe("bignum", function()
    describe("json codec, arbitrary precision as numbers (awsJson/restJson)", function()
        local codec = json_codec.new({})

        it("serializes full precision into JSON numbers", function()
            local body = codec:serialize({ bigInt = BIG, bigDec = PRECISE }, Nums)
            assert.are.equal('{"bigDec":' .. PRECISE .. ',"bigInt":' .. BIG .. '}', body)
        end)

        it("deserializes JSON numbers without going through a double", function()
            local out = codec:deserialize('{"bigInt":' .. BIG .. ',"bigDec":' .. PRECISE .. '}', Nums)
            assert.is_true(num.is(out.bigInt))
            assert.is_true(num.is(out.bigDec))
            assert.are.equal(BIG, out.bigInt:text())
            assert.are.equal(PRECISE, out.bigDec:text())
        end)

        it("round-trips", function()
            local body = codec:serialize({ bigInt = BIG, bigDec = PRECISE }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.are.equal(BIG, tostring(out.bigInt))
            assert.are.equal(PRECISE, tostring(out.bigDec))
        end)

        it("accepts a Numeric, a string or a Lua number on input", function()
            local body = codec:serialize({
                bigInt = num.parse("42", num.BIG_INTEGER),
                bigDec = 1.5,
            }, Nums)
            assert.are.equal('{"bigDec":1.5,"bigInt":42}', body)
        end)

        it("preserves the scale of a decimal", function()
            local out = codec:deserialize('{"bigDec":1.50}', Nums)
            assert.are.equal("1.50", out.bigDec:text())
            assert.are.equal(2, out.bigDec.scale)
        end)

        it("does not disturb ordinary numbers", function()
            local out = codec:deserialize('{"b":12,"sh":-300}', Nums)
            assert.are.equal(12, out.b)
            assert.are.equal(-300, out.sh)
        end)
    end)

    describe("json codec, arbitrary precision as strings (rpcv2Json)", function()
        local codec = json_codec.new({ use_string_for_arbitrary_precision = true })

        it("serializes into JSON strings", function()
            local body = codec:serialize({ bigInt = BIG, bigDec = PRECISE }, Nums)
            assert.are.equal('{"bigDec":"' .. PRECISE .. '","bigInt":"' .. BIG .. '"}', body)
        end)

        it("deserializes from JSON strings", function()
            local out = codec:deserialize('{"bigInt":"' .. BIG .. '","bigDec":"-1.5E-10"}', Nums)
            assert.are.equal(BIG, out.bigInt:text())
            assert.are.equal("-0.00000000015", out.bigDec:text())
        end)

        it("still reads a JSON number if a peer sends one", function()
            local out = codec:deserialize('{"bigInt":42}', Nums)
            assert.are.equal("42", out.bigInt:text())
        end)

        it("rejects string values that violate the protocol grammar", function()
            for _, bad in ipairs({ '"01"', '" 1"', '"+1"', '"1.5"', '"abc"' }) do
                local out, err = codec:deserialize('{"bigInt":' .. bad .. '}', Nums)
                assert.is_nil(out, "expected " .. bad .. " to be rejected")
                assert.are.equal("SerializationException", err.code)
            end
        end)

        it("is what the rpcv2Json protocol configures", function()
            local proto = rpcv2.new_json({ service_name = "Test" })
            assert.is_true((proto.codec as any).use_string_for_arbitrary_precision)
            local cbor_proto = rpcv2.new_cbor({ service_name = "Test" })
            assert.is_not_nil(cbor_proto.codec)
        end)
    end)

    describe("fixed width range behavior", function()
        local codec = json_codec.new({})

        it("sends an out-of-range byte as provided on the request path", function()
            local body = codec:serialize({ b = 128 }, Nums)
            assert.are.equal('{"b":128}', body)
        end)

        it("fails on an out-of-range byte on the response path", function()
            local out, err = codec:deserialize('{"b":128}', Nums)
            assert.is_nil(out)
            assert.are.equal("SerializationException", err.code)
        end)

        it("fails on an out-of-range short on the response path", function()
            local out, err = codec:deserialize('{"sh":40000}', Nums)
            assert.is_nil(out)
            assert.are.equal("SerializationException", err.code)
        end)

        it("accepts boundary values", function()
            local out = codec:deserialize('{"b":-128,"sh":32767}', Nums)
            assert.are.equal(-128, out.b)
            assert.are.equal(32767, out.sh)
        end)
    end)

    describe("cbor codec", function()
        local codec = cbor_codec.new()

        it("encodes bigInteger as an unsigned bignum (tag 2)", function()
            local body = codec:serialize({ bigInt = BIG }, Nums)
            assert.is_not_nil(body:find("\xc2", 1, true))
            assert.is_not_nil(hex(body):find("c24d018ee90ff6c373e0ee4e3f0ad2", 1, true))
        end)

        it("encodes a negative bigInteger as a negative bignum (tag 3)", function()
            local body = codec:serialize({ bigInt = "-" .. BIG }, Nums)
            assert.is_not_nil(hex(body):find("c34d018ee90ff6c373e0ee4e3f0ad1", 1, true))
        end)

        it("encodes bigDecimal as a decimal fraction (tag 4)", function()
            local body = codec:serialize({ bigDec = "1.50" }, Nums)
            -- tag 4, array of 2, exponent -2, mantissa 150
            assert.is_not_nil(hex(body):find("c48221" .. "1896", 1, true))
        end)

        it("round-trips a bigInteger", function()
            local body = codec:serialize({ bigInt = BIG }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.is_true(num.is(out.bigInt))
            assert.are.equal(BIG, out.bigInt:text())
        end)

        it("round-trips a negative bigInteger", function()
            local body = codec:serialize({ bigInt = "-" .. BIG }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.are.equal("-" .. BIG, out.bigInt:text())
        end)

        it("round-trips a bigDecimal with a large mantissa", function()
            local body = codec:serialize({ bigDec = PRECISE }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.are.equal(PRECISE, out.bigDec:text())
        end)

        it("round-trips a negative bigDecimal", function()
            local body = codec:serialize({ bigDec = "-" .. PRECISE }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.are.equal("-" .. PRECISE, out.bigDec:text())
        end)

        it("round-trips a decimal with a negative scale", function()
            local body = codec:serialize({ bigDec = "12345E10" }, Nums)
            local out = codec:deserialize(body, Nums)
            assert.are.equal("12345E10", out.bigDec:text())
        end)

        it("accepts a plain CBOR integer for a bigInteger member", function()
            -- {"bigInt": 1} with a major type 0 value
            local body = "\xa1\x66bigInt\x01"
            local out = codec:deserialize(body, Nums)
            assert.are.equal("1", out.bigInt:text())
        end)

        it("fails on an out-of-range byte on the response path", function()
            local body = "\xa1\x61b\x18\x80" -- {"b": 128}
            local out, err = codec:deserialize(body, Nums)
            assert.is_nil(out)
            assert.are.equal("SerializationException", err.code)
        end)
    end)

    describe("xml codec", function()
        local codec = xml_codec.new({})

        it("serializes as decimal text", function()
            local body = codec:serialize({ bigInt = BIG, bigDec = PRECISE }, Nums, "Nums")
            assert.is_not_nil(body:find("<bigInt>" .. BIG .. "</bigInt>", 1, true))
            assert.is_not_nil(body:find("<bigDec>" .. PRECISE .. "</bigDec>", 1, true))
        end)

        it("round-trips", function()
            local body = codec:serialize({ bigInt = BIG, bigDec = PRECISE }, Nums, "Nums")
            local out = codec:deserialize(body, Nums)
            assert.are.equal(BIG, out.bigInt:text())
            assert.are.equal(PRECISE, out.bigDec:text())
        end)

        it("fails on an out-of-range short on the response path", function()
            local out, err = codec:deserialize("<Nums><sh>40000</sh></Nums>", Nums)
            assert.is_nil(out)
            assert.are.equal("SerializationException", err.code)
        end)
    end)
end)
