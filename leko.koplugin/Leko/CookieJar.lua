-- Small persistent cookie jar stored inside each normalized source record.
local CookieJar = {}

local function lower(value) return tostring(value or ""):lower() end

local function splitUrl(url)
    local text = tostring(url or "")
    local scheme, rest = text:match("^([%a][%w+%.%-]*)://(.*)$")
    if not scheme then return nil end
    scheme = lower(scheme)
    local authority, path = rest:match("^([^/%?#]*)(.*)$")
    if not authority then return nil end
    local host, port = authority:match("^%[([^%]]+)%]$"), nil
    if host then
        local after = authority:match("^%[[^%]]+%]:(%d+)$")
        port = after and tonumber(after) or nil
    else
        -- Strip userinfo; it must never become part of the cookie domain.
        authority = authority:match("@(.+)$") or authority
        host, port = authority:match("^(.-):(%d+)$")
        if not host then host = authority end
        port = port and tonumber(port) or nil
    end
    host = lower(host):gsub("%.$", "")
    if host == "" then return nil end
    path = tostring(path or ""):match("^([^%?#]*)") or "/"
    if path == "" then path = "/" end
    if path:sub(1, 1) ~= "/" then path = "/" .. path end
    local default_port = scheme == "https" and 443 or 80
    return { scheme = scheme, host = host, port = port or default_port, path = path }
end

local function hostOf(url)
    local parsed = splitUrl(url)
    return parsed and parsed.host or ""
end

local function pathOf(url)
    local parsed = splitUrl(url)
    return parsed and parsed.path or "/"
end

-- RFC 6265 default-path: the directory portion of the request path.
local function defaultPath(url)
    local parsed = splitUrl(url)
    if not parsed then return "/" end
    local path = parsed.path
    if path == "" or path:sub(1, 1) ~= "/" then return "/" end
    local parent = path:match("^(.*)/")
    if not parent or parent == "" then return "/" end
    return parent
end

local function domainMatches(host, domain)
    domain = lower(domain):gsub("^%.", "")
    if domain == "" then return false end
    if host == domain then return true end
    -- Only a real label boundary counts; "notexample.com" must not match "example.com".
    return #host > #domain and host:sub(-#domain - 1) == "." .. domain
end

-- Common two-label public suffixes (best-effort, NOT the full PSL). Without
-- this, evil.co.uk could set a cookie for ".co.uk" and every other .co.uk site
-- would receive it. Keep the table small: devices have no room for a real PSL.
local PUBLIC_SUFFIX_2LD = {
    ["co.uk"] = true, ["org.uk"] = true, ["ac.uk"] = true, ["gov.uk"] = true,
    ["com.cn"] = true, ["net.cn"] = true, ["org.cn"] = true, ["gov.cn"] = true,
    ["com.hk"] = true, ["com.tw"] = true, ["com.jp"] = true, ["co.jp"] = true,
    ["co.kr"] = true, ["com.au"] = true, ["co.nz"] = true, ["com.sg"] = true,
    ["com.br"] = true,
}

-- A response may only set a cookie for its own host or a parent domain it
-- actually belongs to. Without this, a hostile feed could inject credentials
-- into an unrelated site visited later by the same content engine.
local function domainAllowed(response_host, domain)
    if response_host == "" or domain == "" then return false end
    -- 公共后缀本身永远不能当 Domain，哪怕响应站就是它。
    if PUBLIC_SUFFIX_2LD[domain] then return false end
    if response_host == domain then return true end
    -- IP literals (v4 or v6) are always host-only.
    if response_host:match("^%d+%.%d+%.%d+%.%d+$") or response_host:find(":", 1, true) then return false end
    if domain:match("^%d+%.%d+%.%d+%.%d+$") then return false end
    -- Reject public suffixes and bare TLDs: at least two labels are required
    -- and the last label must not be a single-character pseudo-TLD.
    if not domain:find(".", 1, true) then return false end
    return domainMatches(response_host, domain)
end

-- Path matching is a boundary match, not a raw prefix: "/foo" must not match
-- "/foobar". "/foo" does match "/foo" and "/foo/bar".
local function pathMatches(request_path, cookie_path)
    if cookie_path == "" then cookie_path = "/" end
    if request_path == cookie_path then return true end
    if request_path:sub(1, #cookie_path) ~= cookie_path then return false end
    if cookie_path:sub(-1) == "/" then return true end
    return request_path:sub(#cookie_path + 1, #cookie_path + 1) == "/"
end

local function rawCookieKey(url)
    return "__leko_raw_cookie:" .. tostring(url or "")
end

-- Raw Cookie headers have no Set-Cookie attributes. Scope them to the origin
-- (scheme + host + port) and the URL's default path instead of host only.
local function rawCookieScope(url)
    local parsed = splitUrl(url)
    if not parsed then return nil end
    return {
        scheme = parsed.scheme,
        host = parsed.host,
        port = parsed.port,
        path = defaultPath(url),
    }
end

local MONTHS = {
    jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
    jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}

local function utcTime(fields)
    local local_time = os.time(fields)
    if not local_time then return nil end
    local utc_fields = os.date("!*t", local_time)
    local utc_as_local = os.time(utc_fields)
    return local_time + (local_time - utc_as_local)
end

local function parseExpires(value)
    value = tostring(value or "")
    local day, month, year, hour, minute, second = value:match(
        "^%s*[^,]*,?%s*(%d%d?)%s+([A-Za-z]+)%s+(%d%d%d?%d?)%s+(%d%d?):(%d%d):(%d%d)")
    if not day then
        day, month, year, hour, minute, second = value:match(
            "^%s*(%d%d?)%-([A-Za-z]+)%-(%d%d)%s+(%d%d?):(%d%d):(%d%d)")
    end
    if not day then return nil end
    month = MONTHS[lower(month):sub(1, 3)]
    year, day = tonumber(year), tonumber(day)
    if not month or not year or not day then return nil end
    if year < 100 then year = year >= 70 and year + 1900 or year + 2000 end
    if year < (tonumber(os.date("!*t").year) or 1971) then return 0 end
    local ok, timestamp = pcall(utcTime, {
        year = year, month = month, day = day,
        hour = tonumber(hour) or 0, min = tonumber(minute) or 0,
        sec = tonumber(second) or 0, isdst = false,
    })
    return ok and timestamp or nil
end

local function parseSetCookie(value, request_url)
    local first, rest = tostring(value or ""):match("^%s*([^;]+)%s*;?(.*)$")
    if not first then return nil end
    local name, cookie_value = first:match("^%s*([^=]+)%s*=%s*(.*)$")
    if not name then return nil end
    local scope = splitUrl(request_url)
    if not scope then return nil end
    local cookie = {
        name = name,
        value = cookie_value or "",
        domain = scope.host,
        path = defaultPath(request_url),
        secure = false,
        host_only = true,
    }
    local domain_rejected = false
    local max_age_seen = false
    for attribute in tostring(rest or ""):gmatch("[^;]+") do
        local key, val = attribute:match("^%s*([^=]+)%s*=?%s*(.-)%s*$")
        key = lower(key)
        if key == "domain" and val ~= "" then
            local candidate = lower(val):gsub("^%.", ""):gsub("%.$", "")
            if domainAllowed(scope.host, candidate) then
                cookie.domain = candidate
                cookie.host_only = false
            else
                domain_rejected = true
            end
        elseif key == "path" and val ~= "" then
            cookie.path = val:sub(1, 1) == "/" and val or "/"
        elseif key == "secure" then
            cookie.secure = true
        elseif key == "max-age" then
            local seconds = tonumber(val)
            if seconds then
                cookie.expires = os.time() + seconds
                max_age_seen = true
            end
        elseif key == "expires" and not max_age_seen then
            cookie.expires = parseExpires(val)
        end
    end
    if domain_rejected then return nil end
    return cookie
end

function CookieJar:add(source, request_url, set_cookie)
    if not source or source.enabled_cookie_jar == false or not set_cookie then return false end
    source.cookies = source.cookies or {}
    local values = type(set_cookie) == "table" and set_cookie or { set_cookie }
    local changed = false
    for _, raw in ipairs(values) do
        local cookie = parseSetCookie(raw, request_url)
        if cookie then
            local key = cookie.domain .. "\t" .. cookie.path .. "\t" .. cookie.name
            if (cookie.value == "" or (cookie.expires and cookie.expires <= os.time())) then
                source.cookies[key] = nil
            else
                source.cookies[key] = cookie
            end
            changed = true
        end
    end
    return changed
end

function CookieJar:addFromHeaders(source, request_url, headers)
    if type(headers) ~= "table" then return false end
    return self:add(source, request_url, headers["set-cookie"] or headers["Set-Cookie"])
end

function CookieJar:setHeader(source, request_url, value)
    if not source or source.enabled_cookie_jar == false then return false end
    source.cookies = source.cookies or {}
    local key = rawCookieKey(request_url)
    value = tostring(value or "")
    if value == "" then
        source.cookies[key] = nil
        return true
    end
    local scope = rawCookieScope(request_url)
    if not scope then return false end
    -- Store a scoped record; keep reading legacy plain-string entries below.
    source.cookies[key] = {
        raw = true,
        value = value,
        scheme = scope.scheme,
        host = scope.host,
        port = scope.port,
        path = scope.path,
    }
    return true
end

local function rawApplies(scope, request)
    if not scope or not request then return false end
    return scope.scheme == request.scheme
        and scope.host == request.host
        and tonumber(scope.port) == tonumber(request.port)
        and pathMatches(request.path, scope.path or "/")
end

function CookieJar:remove(source, request_url)
    if not source or type(source.cookies) ~= "table" then return false end
    local wanted = splitUrl(request_url)
    if not wanted then return false end
    local wanted_key = rawCookieKey(request_url)
    local removed = false
    for key, cookie in pairs(source.cookies) do
        local match = key == wanted_key or key == tostring(request_url or "")
        if not match and type(cookie) == "string" then
            local cookie_url = tostring(key or ""):match("^__leko_raw_cookie:(https?://.*)$")
                or (tostring(key or ""):match("^https?://") and tostring(key) or nil)
            local scope = cookie_url and splitUrl(cookie_url)
            match = scope ~= nil and scope.host == wanted.host
        elseif not match and type(cookie) == "table" and cookie.raw then
            match = rawApplies(cookie, wanted)
        elseif not match and type(cookie) == "table" and cookie.domain then
            local domain = lower(cookie.domain):gsub("^%.", "")
            local domain_ok = cookie.host_only and wanted.host == domain
                or (not cookie.host_only and domainMatches(wanted.host, domain))
            match = domain_ok and pathMatches(wanted.path, cookie.path or "/")
        end
        if match then source.cookies[key] = nil; removed = true end
    end
    return removed
end

function CookieJar:header(source, request_url)
    if not source or source.enabled_cookie_jar == false then return "" end
    local request = splitUrl(request_url)
    if not request then return "" end
    local secure = request.scheme == "https"
    local values = {}
    local expired = {}
    for key, cookie in pairs(source.cookies or {}) do
        if type(cookie) == "string" then
            -- Legacy raw entry: URL key, origin+directory scope.
            local key_text = tostring(key or "")
            local cookie_url = key_text:match("^__leko_raw_cookie:(https?://.*)$")
                or (key_text:match("^https?://") and key_text or nil)
            local scope = cookie_url and splitUrl(cookie_url)
            if rawApplies(scope, request) then values[#values + 1] = cookie end
        elseif type(cookie) == "table" and cookie.raw then
            if rawApplies(cookie, request) then values[#values + 1] = tostring(cookie.value or "") end
        elseif type(cookie) == "table" and cookie.expires and cookie.expires <= os.time() then
            expired[#expired + 1] = key
        elseif type(cookie) == "table" then
            local domain_ok = cookie.host_only and request.host == cookie.domain
                or (not cookie.host_only and domainMatches(request.host, cookie.domain))
            if domain_ok and (not cookie.secure or secure) and pathMatches(request.path, cookie.path or "/") then
                values[#values + 1] = cookie.name .. "=" .. cookie.value
            end
        end
    end
    for _, key in ipairs(expired) do source.cookies[key] = nil end
    table.sort(values)
    return table.concat(values, "; ")
end

return CookieJar
