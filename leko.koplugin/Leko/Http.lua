local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socket_url = require("socket.url")
local socketutil = require("socketutil")
local koreader_util = require("util")
local ok_compression, CompressionCompat = pcall(require, "Leko/CompressionCompat")
if not ok_compression or type(CompressionCompat) ~= "table" then CompressionCompat = nil end
local logger = require("logger")
local VERSION = require("Leko/Version").version

local Http = {
    default_timeout = 12,
    default_maxtime = 40,
    default_max_bytes = 8 * 1024 * 1024,
    default_user_agent = "Mozilla/5.0 (Linux; Kindle) AppleWebKit/537.36 Leko/" .. VERSION .. " KOReader",
}

-- Storage sidecars that retain an already accepted response must use exactly
-- the same ceiling as the transport.  Keeping this accessor on the transport
-- module prevents a second, silently smaller HTML limit from changing the
-- semantics of a valid response.
function Http:getMaxResponseBytes()
    return tonumber(self.default_max_bytes) or (8 * 1024 * 1024)
end

local function lowerHeaders(input)
    local output = {}
    for key, value in pairs(input or {}) do
        output[tostring(key):lower()] = value
    end
    return output
end

-- gzip 只对文本接口有意义：全书目录 973 KB，压缩后 78 KB（8%）。
-- 设备 WiFi 上这一项能把一次目录刷新从 6.5s 压到 1.4s。
-- 但封面/图片走同一个传输层，压缩只会白耗 CPU，所以默认仍是 identity，
-- 由调用方（Shushan:fetch）显式打开。
local gzip_available = nil
local function gzipSupported()
    if gzip_available == nil then
        if not CompressionCompat then
            gzip_available = false
        else
            local ok, available = pcall(function() return CompressionCompat:isAvailable() end)
            gzip_available = ok and available == true
        end
    end
    return gzip_available
end

local function decodeContentEncoding(response_headers, content, max_bytes)
    local encoding = tostring(response_headers["content-encoding"] or ""):lower()
    if encoding == "" or encoding == "identity" then return content, nil end
    -- 有些节点用逗号串多个编码；这里只处理末端是 gzip/deflate 的情况。
    local last = encoding:match("([%w%-]+)%s*$") or encoding
    if last ~= "gzip" and last ~= "x-gzip" and last ~= "deflate" then
        return nil, "unsupported content-encoding: " .. encoding
    end
    if not CompressionCompat then return nil, "gzip decode failed: zlib module unavailable" end
    local ok, plain, err = pcall(function()
        return CompressionCompat:gunzip(content, { max_output = max_bytes, max_ratio = 200 })
    end)
    if not ok or not plain then
        return nil, "gzip decode failed: " .. tostring(err or plain)
    end
    return plain, nil
end

local function mergeHeaders(base, extra)
    local result = lowerHeaders(base)
    for key, value in pairs(extra or {}) do result[tostring(key):lower()] = value end
    return result
end

local function uriScheme(value)
    return tostring(value or ""):match("^([%a][%w+%.%-]*):")
end

local function normalizeUrl(value)
    value = tostring(value or "")
    local parsed = socket_url.parse(value)
    if parsed then
        -- A received URL is already structured, often signed by a CDN. Keep
        -- RFC 3986 pchar/sub-delims intact: rewriting ':' in a template path
        -- as '%3A' can invalidate its signature even though the text endpoint
        -- accepts the same extra escaping. Still encode spaces and UTF-8.
        if parsed.path then parsed.path = koreader_util.urlEncode(parsed.path, "/%%:@!$&'()*+,;=") end
        if parsed.query then parsed.query = koreader_util.urlEncode(parsed.query, "=&%%+;,:@/?!$'()*") end
        value = socket_url.build(parsed)
    end
    return value
end

local function copyTable(value)
    local result = {}
    for key, item in pairs(value or {}) do result[key] = item end
    return result
end

local function diagnosticUrl(value)
    local parsed = socket_url.parse(tostring(value or "")) or {}
    local scheme = parsed.scheme or "http"
    local host = parsed.host or tostring(value or ""):match("^https?://([^/%?#]+)") or "unknown-host"
    local port = parsed.port
    if port and not tostring(host):find(":" .. tostring(port), 1, true) then
        host = tostring(host) .. ":" .. tostring(port)
    end
    local path = parsed.path or "/"
    if path == "" then path = "/" end
    return tostring(scheme) .. "://" .. tostring(host) .. tostring(path)
end

local function responseExcerpt(body, full)
    local text = tostring(body or "")
    if full then return text end
    text = text:gsub("%s+", " ")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if #text > 240 then text = text:sub(1, 240) .. "…" end
    return text
end

local function httpError(response, method, target_url, full_error_body, suppress_sensitive)
    local status = response and response.status
    if status == nil or tostring(status) == "" then
        status = "HTTP " .. tostring(response and response.code or "error")
    end
    status = tostring(status)
    local message = status .. " · " .. tostring(method or "GET")
    if not suppress_sensitive then message = message .. " " .. diagnosticUrl(target_url) end
    local excerpt = responseExcerpt(response and response.body, full_error_body == true)
    if excerpt ~= "" then message = message .. " · 响应：" .. excerpt end
    return message
end

function Http:absolute(base_url, value)
    value = value and tostring(value) or ""
    if value == "" then return "" end
    -- Opaque Legado hand-off URLs such as data:bookId;base64,... are already
    -- absolute even though they do not contain //; resolving them against the
    -- source host produces the historical "invalid host nil" failure.
    if uriScheme(value) then return value end
    if value:match("^//") then
        local scheme = tostring(base_url or ""):match("^(https?):") or "https"
        return scheme .. ":" .. value
    end
    if not base_url or base_url == "" then return value end
    return socket_url.absolute(base_url, value)
end

function Http:normalizeUrl(value)
    return normalizeUrl(value)
end

local function responseSink(chunks, max_bytes)
    local total = 0
    return function(chunk, err)
        if chunk then
            total = total + #chunk
            if total > max_bytes then return nil, "response too large" end
            chunks[#chunks + 1] = chunk
        end
        return 1
    end
end

local function shouldRetry(code, status)
    code = tonumber(code)
    if code and (code == 408 or code == 425 or code == 429 or code >= 500) then return true end
    local value = tostring(status or code or ""):lower()
    return value:find("timeout", 1, true) ~= nil
        or value:find("temporarily", 1, true) ~= nil
        or value:find("closed", 1, true) ~= nil
end

function Http:_requestOnce(options)
    local method = tostring(options.method or "GET"):upper()
    local target_url = normalizeUrl(assert(options.url, "request url required"))
    local body = tostring(options.body or "")
    local chunks = {}    local headers = mergeHeaders({
        ["user-agent"] = options.user_agent or self.default_user_agent,
        ["accept"] = options.accept or "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
        ["accept-encoding"] = options.accept_encoding
            or (options.compress == true and gzipSupported() and "gzip" or "identity"),
        ["connection"] = "close",
    }, options.headers)

    if method ~= "GET" and method ~= "HEAD" then
        headers["content-type"] = headers["content-type"] or "application/x-www-form-urlencoded"
        headers["content-length"] = tostring(#body)
    end

    socketutil:set_timeout(options.timeout or self.default_timeout, options.maxtime or self.default_maxtime)
    local request = {
        url = target_url,
        method = method,
        headers = headers,
        sink = options.discard_body and function() return 1 end
            or responseSink(chunks, tonumber(options.max_bytes) or self.default_max_bytes),
    }
    if method ~= "GET" and method ~= "HEAD" then request.source = ltn12.source.string(body) end

    if not options.suppress_sensitive_log then
        logger.dbg("Leko HTTP", method, target_url)
    end
    local ok, code, response_headers, status = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then return nil, tostring(code), nil, target_url end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SSL_HANDSHAKE_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        return nil, tostring(status or code), code, target_url
    end
    response_headers = lowerHeaders(response_headers)
    if not next(response_headers) then return nil, tostring(status or code or "network unavailable"), code, target_url end

    code = tonumber(code) or 0
    local content = table.concat(chunks)
    local expected = tonumber(response_headers["content-length"])
    if expected and expected ~= #content and method ~= "HEAD" and not options.discard_body then
        return nil, "incomplete response", code, target_url
    end

    -- content-length 是压缩后的长度，只能在解压之前校验（上面已做）。
    if not options.discard_body and content ~= "" and options.decompress ~= false then
        local plain, decode_err = decodeContentEncoding(response_headers, content,
            tonumber(options.max_bytes) or self.default_max_bytes)
        if not plain then
            -- 一次 identity 重发：zlib 缺失或压缩体损坏时不能让整次请求失败。
            -- 这里不经过 Http:request 的重试开关（很多调用方 retries=0）。
            if options.compress and not options._gzip_retry then
                local retry = copyTable(options)
                retry.headers = copyTable(options.headers)
                retry.headers["accept-encoding"] = nil
                retry.compress = false
                retry._gzip_retry = true
                local response = self:_requestOnce(retry)
                if response then return response, nil, response.code, response.url end
            end
            return nil, decode_err, code, target_url
        end
        if plain ~= content then
            content = plain
            response_headers["content-length"] = tostring(#content)
            response_headers["content-encoding"] = nil
        end
    end

    return {
        url = target_url,
        code = code,
        headers = response_headers,
        content_type = tostring(response_headers["content-type"] or ""),
        body = content,
        status = status,
    }, nil, code, target_url
end

--[[--
跨 origin 重定向时必须剥掉的请求头。

302/307 只更新 URL、把头原样带过去的话，站点 Cookie、Authorization、
x-novel-token 就跟着跳到了第三方（书源、镜像、中间人都能返回 Location）。
307/308 还会把 POST body（登录表单）重发到新地址，那更没道理。
]]--
local SENSITIVE_REDIRECT_HEADERS = {
    cookie = true,
    ["set-cookie"] = true,
    authorization = true,
    ["proxy-authorization"] = true,
    ["www-authenticate"] = true,
    ["x-novel-token"] = true,
    ["x-novel-public"] = true,
    ["x-novel-deviceid"] = true,
    ["x-novel-timestamap"] = true,
}

local function requestOrigin(url)
    local parsed = socket_url.parse(tostring(url or "")) or {}
    local scheme = tostring(parsed.scheme or ""):lower()
    local host = tostring(parsed.host or ""):lower()
    if host == "" then return nil end
    -- 端口算进 origin：同主机不同端口在浏览器语义里也是另一个 origin。
    local port = tostring(parsed.port or "")
    if port == "" then port = scheme == "https" and "443" or "80" end
    -- 明文降级也算换 origin：https 的凭据不能跟着跳到 http 上。
    return scheme .. "://" .. host .. ":" .. port
end

--[[--
书源规则能请求任意地址，其中包括内网与本机。

导入一条规则就能 `GET http://192.168.1.1/...` 或 `http://127.0.0.1:8080`：
在局域网里这是拿去探测路由器/其他设备的手段，在设备本机上就是打自己的
WebDAV、KOReader 的手机导入服务。正常书源没有一个会指向私网，所以默认阻断，
只给显式的 `allow_private_hosts = true`（手机导入服务自测用）开口子。

这里做两层判断：
  1) 字面量：覆盖 IPv4 的十进制/八进制/十六进制/省略段写法，以及 IPv6 的
     回环、链路本地、ULA、IPv4-mapped / NAT64 等形式；
  2) 解析结果：请求前对域名做一次 DNS 解析，任一结果落在私网就拒绝。
解析失败时放行（离线/受限网络下不能因为解析不了就整体不可用），但字面量
私网地址始终拒绝。
]]--
local function parseNumericPart(part)
    if part == "" then return nil end
    if part:match("^0[xX]%x+$") then return tonumber(part:sub(3), 16) end
    if part:match("^0[0-7]+$") then return tonumber(part, 8) end
    if part:match("^%d+$") then return tonumber(part, 10) end
    return nil
end

-- inet_aton 兼容解析：支持 1~4 段，最后一段覆盖剩余字节（127.1 == 127.0.0.1，
-- 2130706433 / 0x7f000001 也是 127.0.0.1）。这些写法能绕过只看点分十进制的检查。
local function parseIpv4(host)
    if not host or host == "" or not host:match("^[%w%.]+$") then return nil end
    local parts = {}
    for part in host:gmatch("[^%.]+") do parts[#parts + 1] = part end
    if #parts == 0 or #parts > 4 then return nil end
    local values = {}
    for index, part in ipairs(parts) do
        local value = parseNumericPart(part)
        if value == nil then return nil end
        values[index] = value
    end
    if #values == 1 then
        local value = values[1]
        if value < 0 or value >= 4294967296 then return nil end
        return {
            math.floor(value / 16777216) % 256,
            math.floor(value / 65536) % 256,
            math.floor(value / 256) % 256,
            value % 256,
        }
    end
    for index = 1, #values - 1 do
        if values[index] > 255 then return nil end
    end
    local last = values[#values]
    local tail_bytes = 5 - #values
    if last >= (256 ^ tail_bytes) then return nil end
    local octets = {}
    for index = 1, #values - 1 do octets[index] = values[index] end
    for offset = tail_bytes - 1, 0, -1 do
        octets[#octets + 1] = math.floor(last / (256 ^ offset)) % 256
    end
    if #octets ~= 4 then return nil end
    return octets
end

local function ipv4IsPrivate(octets)
    local a, b, c = octets[1], octets[2], octets[3]
    if a == 0 or a == 10 or a == 127 then return true end
    if a == 100 and b >= 64 and b <= 127 then return true end
    if a == 169 and b == 254 then return true end
    if a == 172 and b >= 16 and b <= 31 then return true end
    if a == 192 and b == 168 then return true end
    if a == 192 and b == 0 and (c == 0 or c == 2) then return true end
    if a == 192 and b == 88 and c == 99 then return true end
    if a == 198 and (b == 18 or b == 19) then return true end
    if a == 198 and b == 51 and c == 100 then return true end
    if a == 203 and b == 0 and c == 113 then return true end
    if a >= 224 then return true end
    return false
end

-- "::ffff:7f00:1" / "::ffff:127.0.0.1" / "::7f00:1" 这类嵌入 IPv4 的写法。
local function embeddedIpv4(host)
    local tail = host:match("::ffff:(.+)$") or host:match("^::(.+)$")
    if not tail then return nil end
    if tail:find("%.") then return parseIpv4(tail) end
    local high, low = tail:match("^(%x+):(%x+)$")
    if not high or not low then return nil end
    high, low = tonumber(high, 16), tonumber(low, 16)
    if not high or not low or high > 0xffff or low > 0xffff then return nil end
    return {
        math.floor(high / 256) % 256,
        high % 256,
        math.floor(low / 256) % 256,
        low % 256,
    }
end

local function isPrivateHost(host)
    host = tostring(host or ""):lower()
    host = host:gsub("^%[", ""):gsub("%]$", ""):gsub("%.$", "")
    -- 去掉 IPv6 zone id（fe80::1%eth0）。
    host = host:gsub("%%[%w_%-%.]+$", "")
    if host == "" then return false end
    if host == "localhost" or host == "localhost.localdomain"
            or host == "ip6-localhost" or host == "ip6-loopback"
            or host:match("%.localhost$") then
        return true
    end
    if host:find(":", 1, true) then
        if host == "::1" or host == "::" then return true end
        if host:match("^fe80:") or host:match("^fec0:")
                or host:match("^fc[0-9a-f][0-9a-f]:")
                or host:match("^fd[0-9a-f][0-9a-f]:") then
            return true
        end
        if host:match("^64:ff9b::") or host:match("^64:ff9b:1::") then
            local embedded = embeddedIpv4(host)
            return embedded ~= nil and ipv4IsPrivate(embedded)
        end
        local embedded = embeddedIpv4(host)
        if embedded then return ipv4IsPrivate(embedded) end
        return false
    end
    local octets = parseIpv4(host)
    if octets then return ipv4IsPrivate(octets) end
    -- 非数字主机名一律交给解析结果判断；不要用 "^10%." 这类前缀兜底，
    -- 那会把 10.example.com 这种正常域名误判成内网。
    return false
end

Http.isPrivateHostLiteral = isPrivateHost

local DNS_CACHE_TTL = 60
local DNS_CACHE_LIMIT = 64
local dns_cache = {}

local function resolveHost(host)
    local now = os.time()
    local cached = dns_cache[host]
    if cached and now - cached.at < DNS_CACHE_TTL then return cached.addresses end
    -- 没有 DNS 模块的运行环境（部分子进程/测试桩）直接放行，字面量检查不受影响。
    local dns = socket and socket.dns
    if not dns or type(dns.toip) ~= "function" then return nil end
    local ok, first, all = pcall(dns.toip, host)
    if not ok or not first then return nil end
    local addresses = {}
    if type(all) == "table" then
        for _, value in pairs(all) do
            if type(value) == "string" then addresses[#addresses + 1] = value end
        end
    elseif type(all) == "string" then
        addresses[#addresses + 1] = all
    end
    if #addresses == 0 and type(first) == "string" then addresses[1] = first end
    local count = 0
    for key in pairs(dns_cache) do count = count + 1; if count > DNS_CACHE_LIMIT then break end end
    if count > DNS_CACHE_LIMIT then dns_cache = {} end
    dns_cache[host] = { at = now, addresses = addresses }
    return addresses
end

-- 请求前检查：字面量 + 解析结果的每一个地址。解析失败放行，字面量私网始终拒绝。
local function hostIsBlocked(host)
    if isPrivateHost(host) then return true end
    local literal = tostring(host or ""):find(":", 1, true) or parseIpv4(tostring(host or ""))
    if literal then return false end
    local addresses = resolveHost(tostring(host or ""))
    for _, address in ipairs(addresses or {}) do
        if isPrivateHost(address) then return true end
    end
    return false
end

Http.isPrivateHost = hostIsBlocked

function Http:isPrivateUrl(value)
    local parsed = socket_url.parse(tostring(value or "")) or {}
    local host = parsed.host
    if type(host) ~= "string" or host == "" then return false end
    -- 与 Http:request 使用同一判定：字面量 + DNS 解析结果。解析是同步的，
    -- 只适合后台/子进程调用，不要放进 UI 线程热路径。
    return hostIsBlocked(host)
end

function Http:request(options)
    options = copyTable(options or {})
    options.headers = copyTable(options.headers)
    local retries = tonumber(options.retries)
    if retries == nil then retries = 1 end
    local attempt = 0

    -- 私网阻断放在重试环之外：一次也不该发出去。redirect 的每一跳在环里
    -- 另有一次检查（见下方）。手机导入服务那种确实要打本机的调用方显式传
    -- allow_private_hosts = true。
    if options.allow_private_hosts ~= true and hostIsBlocked(
            ((socket_url.parse(tostring(options.url or "")) or {}).host)) then
        return nil, "refusing private-network request"
    end

    while true do
        local response, err, code, target_url = self:_requestOnce(options)
        if response then
            if response.code >= 300 and response.code < 400 and response.headers.location
                    and options.follow_redirects ~= false then
                local redirects = tonumber(options.redirects) or 0
                if redirects >= (tonumber(options.max_redirects) or 5) then return nil, "too many redirects" end
                local next_url = self:absolute(target_url, response.headers.location)
                -- 重定向也是进来路，私网检查要跟着每一跳走：公网地址 302 到
                -- 127.0.0.1 / 192.168.x.x 同样是 SSRF。
                if options.allow_private_hosts ~= true and hostIsBlocked(
                        ((socket_url.parse(tostring(next_url or "")) or {}).host)) then
                    return nil, "refusing redirect to private-network host"
                end
                local method_upper = tostring(options.method or "GET"):upper()
                local cross_origin = requestOrigin(next_url) ~= requestOrigin(target_url)
                -- 307/308 会保留方法与 body。跨 origin 时把 POST body（登录表单、
                -- 书源查询）重发到别人的服务器，没有任何正当场景，直接失败。
                if cross_origin and (response.code == 307 or response.code == 308)
                        and method_upper ~= "GET" and method_upper ~= "HEAD" then
                    return nil, "refusing cross-origin " .. tostring(response.code)
                        .. " redirect with body"
                end
                if cross_origin then
                    -- 换 origin 就别再带凭据：Cookie / Authorization / 书山令牌
                    -- 跟着 302 发给第三方是实打实的泄露路径。
                    -- 调用方写的头大小写不定（Cookie / cookie / X-Novel-Token），
                    -- 所以先收一遍键名再按小写比对，不能只按表里的写法删。
                    local stripped = {}
                    for name in pairs(options.headers or {}) do
                        stripped[#stripped + 1] = name
                    end
                    for _, name in ipairs(stripped) do
                        if SENSITIVE_REDIRECT_HEADERS[tostring(name):lower()] then
                            options.headers[name] = nil
                        end
                    end
                end
                options.url = next_url
                options.redirects = redirects + 1
                if response.code == 303 or ((response.code == 301 or response.code == 302) and method_upper == "POST") then
                    options.method, options.body = "GET", ""
                    options.headers["content-length"] = nil
                    options.headers["content-type"] = nil
                end
            elseif response.code >= 200 and response.code < 300 then
                return response
            elseif options.allow_http_errors then
                return response
            elseif attempt < retries and shouldRetry(response.code, response.status) then
                attempt = attempt + 1
            else
                return nil, httpError(response, options.method, target_url, options.full_error_body,
                    options.suppress_sensitive_log == true)
            end
        elseif attempt < retries and (shouldRetry(code, err)
                or tostring(err or ""):find("gzip decode failed", 1, true)) then
            -- 服务端声称 gzip 但我们解不开（zlib 缺失/数据损坏）：退回
            -- identity 重发一次，比把整个请求判死强。
            if tostring(err or ""):find("gzip decode failed", 1, true) then
                options.compress = false
                options.headers["accept-encoding"] = nil
            end
            attempt = attempt + 1
        else
            return nil, tostring(err or "request failed")
        end
    end
end

function Http:scheme(value) return uriScheme(value) end

function Http:isHttpUrl(value)
    local scheme = uriScheme(value)
    if scheme ~= "http" and scheme ~= "https" then return false end
    local parsed = socket_url.parse(tostring(value or ""))
    return parsed ~= nil and tostring(parsed.host or "") ~= ""
end

function Http:diagnosticUrl(value) return diagnosticUrl(value) end

function Http:get(url, headers)
    return self:request({ url = url, method = "GET", headers = headers })
end

function Http:post(url, body, headers)
    return self:request({ url = url, method = "POST", body = body, headers = headers })
end

return Http
