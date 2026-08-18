-- smithy-lua runtime: HTTP types and helpers

local async = require("smithy.async")

local record M
    type Reader = function(): string, M.Error

    record HttpClient
        roundtrip: function(HttpClient, M.Request): async.Operation<M.Response>
    end

    record Error
        type: string
        code: string
        message: string
        status_code: integer
    end

    record Request
        method: string
        url: string
        headers: {string:string}
        body: Reader
    end

    record Response
        status_code: integer
        headers: {string:string}
        body: Reader
    end
end

function M.string_reader(s: string): M.Reader
    local done = false
    return function(): string, M.Error
        if done then return nil end
        done = true
        return s
    end
end

function M.read_all(reader: M.Reader): string, M.Error
    local chunks: {string} = {}
    while true do
        local chunk, err = reader()
        if err then return nil, err end
        if not chunk then break end
        chunks[#chunks + 1] = chunk
    end
    return table.concat(chunks)
end

function M.new_request(method: string, url: string, headers: {string:string}, body: M.Reader): M.Request
    return {
        method = method or "GET",
        url = url or "",
        headers = headers or {},
        body = body,
    }
end

-- A request with a fully buffered body. Sets Content-Length, which protocols
-- are expected to send for buffered payloads (and which MUST NOT be set for
-- event streams -- those build their requests with new_request directly).
function M.new_buffered_request(method: string, url: string, headers: {string:string}, body: string): M.Request
    headers = headers or {}
    body = body or ""
    if #body > 0 then
        headers["Content-Length"] = tostring(#body)
    end
    return M.new_request(method, url, headers, M.string_reader(body))
end

return M
