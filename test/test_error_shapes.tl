-- Test: modeled error shape resolution and member deserialization.

local assert = require("luassert") as any
local id = require("smithy.shape_id")
local schema = require("smithy.schema")
local traits = require("smithy.traits")
local error_mod = require("smithy.error")
local http = require("smithy.http")
local rpcv2 = require("smithy.protocol.rpcv2")

local NS = "smithy.test"

local function member(parent: string, name: string, stype: string): schema.Schema
    return schema.new({ id = id.from(NS, parent, name), type = stype, name = name })
end

local ComplexError = schema.new({
    id = id.from(NS, "ComplexError"),
    type = "structure",
    traits = { [traits.ERROR] = { value = "client" } },
    members = {
        message = member("ComplexError", "message", "string"),
        TopLevel = member("ComplexError", "TopLevel", "string"),
        Nested = schema.new({
            id = id.from(NS, "ComplexError", "Nested"),
            type = "structure",
            name = "Nested",
            members = { Foo = member("Nested", "Foo", "string") },
        }),
    },
})

-- A shape whose members collide with the SDK's own error fields.
local CollidingError = schema.new({
    id = id.from(NS, "CollidingError"),
    type = "structure",
    traits = { [traits.ERROR] = { value = "client" } },
    members = {
        code = member("CollidingError", "code", "integer"),
        type = member("CollidingError", "type", "string"),
    },
})

local CustomizedError = schema.new({
    id = id.from(NS, "CustomizedError"),
    type = "structure",
    traits = {
        [traits.ERROR] = { value = "client" },
        [traits.AWS_QUERY_ERROR] = { code = "Customized", httpResponseCode = 402 },
    },
    members = { message = member("CustomizedError", "message", "string") },
})

local function operation(errs: {schema.Schema}): schema.OperationSchema
    return schema.operation({
        id = id.from(NS, "Op"),
        input = schema.new({ type = "structure" }),
        output = schema.new({ type = "structure" }),
        errors = errs,
        traits = {},
    })
end

local function error_response(body: string): http.Response
    return {
        status_code = 400,
        headers = { ["Content-Type"] = "application/json", ["smithy-protocol"] = "rpc-v2-json" },
        body = http.string_reader(body),
    }
end

describe("error shapes", function()
    describe("resolve_shape", function()
        it("matches on shape name", function()
            local es, code = error_mod.resolve_shape(operation({ ComplexError }), "ComplexError")
            assert.is_not_nil(es)
            assert.are.equal("ComplexError", code)
        end)

        it("matches a customized awsQueryError code and reports the shape name", function()
            local es, code = error_mod.resolve_shape(operation({ CustomizedError }), "Customized")
            assert.is_not_nil(es)
            assert.are.equal("CustomizedError", code)
        end)

        it("returns nothing for an unmodeled code", function()
            local es, code = error_mod.resolve_shape(operation({ ComplexError }), "SomethingElse")
            assert.is_nil(es)
            assert.are.equal("SomethingElse", code)
        end)

        it("tolerates an operation with no errors", function()
            local es = error_mod.resolve_shape(operation({}), "ComplexError")
            assert.is_nil(es)
        end)
    end)

    describe("merge_members", function()
        it("copies members onto the error", function()
            local err = error_mod.new_api_error("ComplexError", "", 400)
            error_mod.merge_members(err, { TopLevel = "top", Nested = { Foo = "bar" } })
            assert.are.equal("top", (err as {string:any}).TopLevel)
            assert.are.equal("bar", ((err as {string:any}).Nested as {string:any}).Foo)
        end)

        it("takes the message from the member", function()
            local err = error_mod.new_api_error("ComplexError", "", 400)
            error_mod.merge_members(err, { message = "from member" })
            assert.are.equal("from member", err.message)
        end)

        it("never lets a member overwrite the error code or category", function()
            local err = error_mod.new_api_error("CollidingError", "", 400)
            error_mod.merge_members(err, { code = 42, type = "not-an-error-category" })
            assert.are.equal("CollidingError", err.code)
            assert.are.equal("api", err.type)
        end)
    end)

    describe("rpcv2Json deserialization", function()
        local proto = rpcv2.new_json({ service_name = "Test" })

        it("deserializes modeled members onto the error", function()
            local body = '{"__type":"smithy.test#ComplexError","message":"went wrong",'
                .. '"TopLevel":"top","Nested":{"Foo":"bar"}}'
            local out, err = proto:deserialize(error_response(body), operation({ ComplexError }))
            assert.is_nil(out)
            assert.are.equal("api", err.type)
            assert.are.equal("ComplexError", err.code)
            assert.are.equal("went wrong", err.message)
            assert.are.equal("top", (err as {string:any}).TopLevel)
            assert.are.equal("bar", ((err as {string:any}).Nested as {string:any}).Foo)
            assert.are.equal(400, err.status_code)
        end)

        it("still reports code and message for an unmodeled error", function()
            local body = '{"__type":"smithy.test#Mystery","message":"hm"}'
            local out, err = proto:deserialize(error_response(body), operation({ ComplexError }))
            assert.is_nil(out)
            assert.are.equal("Mystery", err.code)
            assert.are.equal("hm", err.message)
        end)

        it("keeps the error code when a member is named code", function()
            local body = '{"__type":"smithy.test#CollidingError","code":42,"type":"nonsense"}'
            local out, err = proto:deserialize(error_response(body), operation({ CollidingError }))
            assert.is_nil(out)
            assert.are.equal("CollidingError", err.code)
            assert.are.equal("api", err.type)
        end)
    end)
end)
