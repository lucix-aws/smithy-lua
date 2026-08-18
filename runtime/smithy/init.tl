-- smithy-lua runtime: shared values of the Smithy data model.

local record M
    null: any
    is_null: function(v: any): boolean
    mark_array: function(t: any): any
    is_array: function(v: any): boolean
end

-- Lua cannot store nil in a table, so a null inside a sparse list or map has
-- no natural representation: `{1, nil, 45}` has an unreachable tail and
-- serializes as `[1]`. A distinguished sentinel restores the position, which
-- is the same approach taken by cjson.null, ngx.null and box.NULL.
--
-- Compare with smithy.is_null(v). The sentinel is a table, so it is truthy and
-- `v == nil` is never true for it:
--
--     if smithy.is_null(v) then ... end   -- correct
--     if v == nil then ... end            -- never fires for a null
local null_mt: metatable<{any:any}> = {
    __tostring = function(): string return "null" end,
    __index = function(): any
        error("attempt to index smithy.null", 2)
    end,
    __newindex = function()
        error("attempt to modify smithy.null", 2)
    end,
}

local NULL = setmetatable({} as {any:any}, null_mt)

M.null = NULL as any

function M.is_null(v: any): boolean
    return rawequal(v, NULL)
end

-- An empty list and an empty map are both `{}` in Lua. Decoders can mark the
-- sequences they produce so a comparison can tell `[]` from `{}`. Only the test
-- harness needs the distinction, so marking is opt-in per decode.
local ARRAY_MT: metatable<{any:any}> = { __name = "smithy.array" }

function M.mark_array(t: any): any
    local tbl = t as {any:any}
    setmetatable(tbl, ARRAY_MT)
    return tbl as any
end

function M.is_array(v: any): boolean
    if type(v) ~= "table" then return false end
    return (getmetatable(v as table) as any) == (ARRAY_MT as any)
end

return M
