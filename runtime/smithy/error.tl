-- smithy-lua runtime: error types, constructors, retry classification

local t = require("smithy.traits")

local record M
    record Error
        type: string
        code: string
        message: string
        status_code: integer
    end

    API: string
    HTTP: string
    SDK: string

    new_api_error: function(code: string, message: string, status_code: integer, extra: {string:any}): Error
    resolve_shape: function(operation: any, code: string): any, string
    merge_members: function(err: Error, members: {string:any})
end

M.API = "api"
M.HTTP = "http"
M.SDK = "sdk"

local THROTTLE_CODES: {string:boolean} = {
    Throttling = true,
    ThrottlingException = true,
    ThrottledException = true,
    RequestThrottledException = true,
    TooManyRequestsException = true,
    ProvisionedThroughputExceededException = true,
    TransactionInProgressException = true,
    RequestLimitExceeded = true,
    BandwidthLimitExceeded = true,
    LimitExceededException = true,
    RequestThrottled = true,
    SlowDown = true,
    EC2ThrottledException = true,
}

local TRANSIENT_STATUS: {integer:boolean} = { [500] = true, [502] = true, [503] = true, [504] = true }

function M.new_api_error(code: string, message: string, status_code: integer, extra: {string:any}): M.Error
    local err: M.Error = {
        type = M.API,
        code = code,
        message = message,
        status_code = status_code,
    }
    if extra then
        for k, v in pairs(extra) do (err as {string:any})[k] = v end
    end
    return err
end

-- Find the modeled error shape for a wire error code among an operation's
-- errors, returning the shape and the code to report. Matches the shape name,
-- or the code a service declared for it with @awsQueryError.
function M.resolve_shape(operation: any, code: string): any, string
    if not operation or not code then return nil, code end
    local errors = (operation as {string:any}).errors as {any}
    if not errors then return nil, code end
    for i = 1, #errors do
        local es = errors[i] as {string:any}
        local id = es.id as {string:string}
        if id and id.name == code then
            return es, id.name
        end
        local qe = (es.trait as function(any, any): any)(es, t.AWS_QUERY_ERROR) as {string:string}
        if qe and qe.code == code and id then
            return es, id.name
        end
    end
    return nil, code
end

-- Copy deserialized error members onto the error table. The SDK's own fields
-- win: a shape member named `code` or `type` would otherwise overwrite the
-- error code or category that callers dispatch on.
local RESERVED: {string:boolean} = { type = true, code = true, status_code = true }

function M.merge_members(err: M.Error, members: {string:any})
    if not members then return end
    local e = err as {string:any}
    for k, v in pairs(members) do
        if not RESERVED[k] then
            if k == "message" or k == "Message" then
                if v ~= nil and v ~= "" then err.message = v as string end
                e[k] = v
            else
                e[k] = v
            end
        end
    end
end

function M.new_http_error(message: string): M.Error
    return { type = M.HTTP, code = "HttpError", message = message }
end

function M.new_sdk_error(code: string, message: string): M.Error
    return { type = M.SDK, code = code, message = message }
end

function M.is_throttle(err: M.Error): boolean
    if not err then return false end
    if err.status_code == 429 then return true end
    return THROTTLE_CODES[err.code] == true
end

function M.is_transient(err: M.Error): boolean
    if not err then return false end
    if err.type == M.HTTP then return true end
    if err.status_code and TRANSIENT_STATUS[err.status_code] then return true end
    return false
end

function M.is_timeout(err: M.Error): boolean
    if not err then return false end
    return err.code == "RequestTimeout" or err.code == "RequestTimeoutException"
end

function M.is_retryable(err: M.Error): boolean
    return M.is_throttle(err) or M.is_transient(err) or M.is_timeout(err)
end

return M
