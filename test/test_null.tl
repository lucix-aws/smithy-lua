-- Test: smithy.null sentinel and sparse collection handling.

local assert = require("luassert") as any
local id = require("smithy.shape_id")
local schema = require("smithy.schema")
local smithy = require("smithy")
local json_codec = require("smithy.codec.json")
local cbor_codec = require("smithy.codec.cbor")

local NS = "smithy.test"

local S = schema.new({
    id = id.from(NS, "S"),
    type = "structure",
    members = {
        xs = schema.new({ id = id.from(NS, "S", "xs"), type = "list", name = "xs",
            list_member = schema.new({ type = "integer" }) }),
        m = schema.new({ id = id.from(NS, "S", "m"), type = "map", name = "m",
            map_key = schema.new({ type = "string" }),
            map_value = schema.new({ type = "integer" }) }),
        s = schema.new({ id = id.from(NS, "S", "s"), type = "string", name = "s" }),
    },
})

local U = schema.new({
    id = id.from(NS, "U"),
    type = "union",
    members = {
        a = schema.new({ id = id.from(NS, "U", "a"), type = "string", name = "a" }),
        b = schema.new({ id = id.from(NS, "U", "b"), type = "string", name = "b" }),
    },
})

describe("smithy.null", function()
    it("is a distinct, truthy sentinel", function()
        assert.is_true(smithy.is_null(smithy.null))
        assert.is_false(smithy.is_null(nil))
        assert.is_false(smithy.is_null({}))
        assert.is_false(smithy.is_null(0))
        assert.is_true(smithy.null ~= nil)
        assert.are.equal("null", tostring(smithy.null))
    end)

    it("errors when indexed, to catch mistaken use as a value", function()
        local ok = pcall(function(): any
            local v = smithy.null as {string:any}
            return v.anything
        end)
        assert.is_false(ok)
    end)

    it("restores the length of a sequence with a null in it", function()
        local xs: {any} = { 1, smithy.null, 45 }
        assert.are.equal(3, #xs)
    end)

    describe("json codec", function()
        local codec = json_codec.new({})

        it("serializes a null list element", function()
            local body = codec:serialize({ xs = { 1, smithy.null, 45 } }, S)
            assert.are.equal('{"xs":[1,null,45]}', body)
        end)

        it("serializes a null map value", function()
            local body = codec:serialize({ m = { a = smithy.null } }, S)
            assert.are.equal('{"m":{"a":null}}', body)
        end)

        it("omits a null structure member", function()
            local body = codec:serialize({ s = smithy.null, xs = { 1 } }, S)
            assert.are.equal('{"xs":[1]}', body)
        end)

        it("deserializes nulls into the sentinel, preserving position", function()
            local out = codec:deserialize('{"xs":[1,null,45]}', S)
            local xs = out.xs as {any}
            assert.are.equal(3, #xs)
            assert.are.equal(1, xs[1])
            assert.is_true(smithy.is_null(xs[2]))
            assert.are.equal(45, xs[3])
        end)

        it("round-trips a sparse list", function()
            local body = codec:serialize({ xs = { smithy.null, 1, smithy.null } }, S)
            assert.are.equal('{"xs":[null,1,null]}', body)
            local out = codec:deserialize(body, S)
            assert.are.equal('{"xs":[null,1,null]}', (codec:serialize(out, S)))
        end)

        it("keeps a null map value on the way in", function()
            local out = codec:deserialize('{"m":{"a":null,"b":2}}', S)
            local m = out.m as {string:any}
            assert.is_true(smithy.is_null(m.a))
            assert.are.equal(2, m.b)
        end)

        it("treats a null structure member as absent", function()
            local out = codec:deserialize('{"s":null,"xs":[1]}', S)
            assert.is_nil(out.s)
            assert.are.equal(1, (out.xs as {any})[1])
        end)

        it("picks the first non-null union member", function()
            local out = codec:deserialize('{"a":null,"b":"set"}', U)
            assert.are.equal("set", out.b)
            assert.is_nil(out.a)
        end)

        it("recovers a raw nil hole in a list", function()
            -- A caller who writes {1, nil, 45} loses the length; the codec walks
            -- past the hole rather than silently truncating to [1].
            local xs: {any} = { 1, nil, 45 }
            local body = codec:serialize({ xs = xs }, S)
            assert.are.equal('{"xs":[1,null,45]}', body)
        end)
    end)

    describe("cbor codec", function()
        local codec = cbor_codec.new()

        it("round-trips a sparse list", function()
            local body = codec:serialize({ xs = { 1, smithy.null, 45 } }, S)
            local out = codec:deserialize(body, S)
            local xs = out.xs as {any}
            assert.are.equal(3, #xs)
            assert.are.equal(1, xs[1])
            assert.is_true(smithy.is_null(xs[2]))
            assert.are.equal(45, xs[3])
        end)

        it("encodes a null element as CBOR null", function()
            local body = codec:serialize({ xs = { smithy.null } }, S)
            assert.is_not_nil(body:find("\xf6", 1, true))
        end)

        it("treats a null structure member as absent", function()
            -- {"s": null, "xs": [1]}
            local body = "\xa2\x61s\xf6\x62xs\x81\x01"
            local out = codec:deserialize(body, S)
            assert.is_nil(out.s)
            assert.are.equal(1, (out.xs as {any})[1])
        end)
    end)
end)
