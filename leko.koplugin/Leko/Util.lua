local lfs = require("libs/libkoreader-lfs")
local koreader_util = require("util")
local bit = require("bit")

local Util = {}

-- Presentation values are bounded at the UI/storage boundary so a malformed
-- detail rule cannot turn a shelf row or detail page into a full directory dump.
Util.PRESENTATION_TEXT_LIMIT = 500
Util.COVER_DESCRIPTOR_LIMIT = 16 * 1024

function Util.trim(value)
    if value == nil then return "" end
    value = tostring(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Util.collapseSpaces(value)
    value = Util.trim(value)
    value = value:gsub("[\r\n\t]+", " ")
    value = value:gsub("%s%s+", " ")
    return value
end

function Util.splitPlain(value, separator)
    local result = {}
    if value == nil or value == "" then return result end
    separator = separator or ","
    local start = 1
    while true do
        local first, last = value:find(separator, start, true)
        if not first then
            table.insert(result, value:sub(start))
            break
        end
        table.insert(result, value:sub(start, first - 1))
        start = last + 1
    end
    return result
end

function Util.utf8Chars(value)
    value = value or ""
    return koreader_util.splitToChars(value)
end

function Util.utf8Sub(value, first_index, last_index)
    local chars = Util.utf8Chars(value)
    first_index = math.max(1, first_index or 1)
    last_index = math.min(#chars, last_index or #chars)
    if first_index > last_index then return "" end
    return table.concat(chars, "", first_index, last_index)
end

function Util.truncateUtf8(value, max_chars, suffix)
    value = tostring(value or "")
    max_chars = math.max(0, tonumber(max_chars or Util.PRESENTATION_TEXT_LIMIT) or Util.PRESENTATION_TEXT_LIMIT)
    if Util.utf8Length(value) <= max_chars then return value, false end
    suffix = tostring(suffix or "…")
    local suffix_length = Util.utf8Length(suffix)
    if suffix_length >= max_chars then
        return Util.utf8Sub(suffix, 1, max_chars), true
    end
    return Util.utf8Sub(value, 1, max_chars - suffix_length) .. suffix, true
end

function Util.safeCoverDescriptor(value)
    if value == nil then return nil end
    value = tostring(value)
    if value == "" or #value > Util.COVER_DESCRIPTOR_LIMIT then return nil end
    return value
end

local function utf8ByteLength(byte)
    if not byte then return 0 end
    if byte < 0x80 then return 1 end
    if byte < 0xC0 then return 1 end
    if byte < 0xE0 then return 2 end
    if byte < 0xF0 then return 3 end
    if byte < 0xF8 then return 4 end
    -- Invalid leading bytes are consumed one byte at a time so malformed source
    -- text cannot trap the paginator in a zero-progress loop.
    return 1
end

function Util.utf8Length(value)
    value = value or ""
    local byte_index, count, length = 1, 0, #value
    while byte_index <= length do
        byte_index = byte_index + utf8ByteLength(value:byte(byte_index))
        count = count + 1
    end
    return count
end

-- Return a bounded UTF-8 window without first splitting the entire paragraph
-- into a Lua table. `first_index` is a 1-based character position. The optional
-- hint describes a previously known character/byte boundary and makes forward
-- page turns through a very long single-line chapter linear instead of O(n^2).
function Util.utf8Window(value, first_index, max_chars, hint_char, hint_byte)
    value = value or ""
    first_index = math.max(1, tonumber(first_index or 1) or 1)
    max_chars = math.max(1, tonumber(max_chars or 1) or 1)
    local length = #value
    local char_index = 1
    local byte_index = 1
    hint_char = tonumber(hint_char)
    hint_byte = tonumber(hint_byte)
    if hint_char and hint_byte and hint_char >= 1 and hint_char <= first_index
            and hint_byte >= 1 and hint_byte <= length + 1 then
        char_index = hint_char
        byte_index = hint_byte
    end
    while char_index < first_index and byte_index <= length do
        byte_index = byte_index + utf8ByteLength(value:byte(byte_index))
        char_index = char_index + 1
    end
    if byte_index > length then return "", 0, false, length + 1 end
    local start_byte = byte_index
    local count = 0
    while count < max_chars and byte_index <= length do
        byte_index = byte_index + utf8ByteLength(value:byte(byte_index))
        count = count + 1
    end
    return value:sub(start_byte, byte_index - 1), count, byte_index <= length, byte_index
end

function Util.basename(path)
    if not path then return "" end
    local clean = path:gsub("/+$", "")
    return clean:match("([^/]+)$") or clean
end

function Util.dirname(path)
    if not path then return "." end
    local dir = path:match("^(.*)/[^/]*$")
    if not dir or dir == "" then return "." end
    return dir
end

function Util.splitext(filename)
    local stem, extension = filename:match("^(.*)%.([^%.]+)$")
    if not stem then return filename, "" end
    return stem, extension:lower()
end

function Util.joinPath(...)
    local parts = { ... }
    local path = ""
    for _, part in ipairs(parts) do
        if part and part ~= "" then
            part = tostring(part)
            if path == "" then
                path = part:gsub("/+$", "")
            else
                path = path:gsub("/+$", "") .. "/" .. part:gsub("^/+", ""):gsub("/+$", "")
            end
        end
    end
    return path
end

function Util.mkdirp(path)
    if not path or path == "" then return false, "empty path" end
    if lfs.attributes(path, "mode") == "directory" then return true end

    local prefix = path:sub(1, 1) == "/" and "/" or ""
    for component in path:gmatch("[^/]+") do
        if prefix == "" or prefix == "/" then
            prefix = prefix .. component
        else
            prefix = prefix .. "/" .. component
        end
        local mode = lfs.attributes(prefix, "mode")
        if not mode then
            local ok, err = lfs.mkdir(prefix)
            if not ok and lfs.attributes(prefix, "mode") ~= "directory" then
                return false, err
            end
        elseif mode ~= "directory" then
            return false, prefix .. " is not a directory"
        end
    end
    return true
end

-- Monotonic counter so two calls in the same millisecond cannot collide.
local tmpname_counter = 0

-- os.tmpname() raises "unable to generate a unique filename" on Android
-- (bionic's tmpnam is unusable) and on some devices returns a path under
-- /tmp that cannot actually be opened.  Prefer the platform helper only
-- after proving the returned path is writable; otherwise fall back to a
-- scratch file inside leko's own cache directory, which every reader
-- build (Android app-private storage included) can write.
function Util.tmpname()
    tmpname_counter = tmpname_counter + 1
    local ok, path = pcall(os.tmpname)
    if ok and type(path) == "string" and path ~= "" then
        local file = io.open(path, "wb")
        if file then
            file:close()
            os.remove(path)
            return path
        end
    end
    local datastorage = require("datastorage")
    local dir = Util.joinPath(datastorage:getDataDir(), "leko", "cache")
    Util.mkdirp(dir)
    local name = "leko-tmp-" .. tostring(os.time()) .. "-" .. tostring(tmpname_counter) .. ".tmp"
    local fallback = Util.joinPath(dir, name)
    local file = io.open(fallback, "wb")
    if not file then return nil, "无法创建临时文件：" .. fallback end
    file:close()
    return fallback
end

function Util.readFile(path, binary)
    local file, err = io.open(path, binary and "rb" or "r")
    if not file then return nil, err end
    local content = file:read("*a")
    file:close()
    return content
end

--[[--
把已经写好的临时文件提交到目标路径。

闪存（Kindle 的 /mnt/us 是 FAT）上 `os.rename` **不能覆盖已存在的名字**，所以
旧实现先 `os.remove(target)` 再 rename：进程在两步之间被杀掉，旧文件就没了。
这里改成「先把旧文件改成 .bak（让出目标名）→ 再 rename 临时文件」：

  * 两步 rename 的目标名都不存在，FAT 上也成立；
  * rename 失败时用 .bak 回滚，旧内容不会丢；
  * 非关键文件提交成功后删掉 .bak，避免为一个缓存文件多占一倍空间。

options.keep_backup  保留 .bak（settings / book / progress / sources 这类关键文件）
]]--
function Util.replaceFile(temp_path, target_path, options)
    -- 兼容旧调用：第三参可能仍是 binary 的 true/false，不能直接当表索引。
    if type(options) ~= "table" then options = {} end
    if type(temp_path) ~= "string" or temp_path == "" then return false, "empty temp path" end
    if type(target_path) ~= "string" or target_path == "" then return false, "empty target path" end
    local backup_path = target_path .. ".bak"
    local had_target = lfs.attributes(target_path, "mode") == "file"
    local moved_backup = false
    if had_target then
        -- 上一次提交遗留的 .bak 先清掉，否则 rename(target -> .bak) 在 FAT 上会失败。
        -- 清不掉时直接中止：目标文件仍然原封不动，不能为了继续写入而删掉唯一旧副本。
        if lfs.attributes(backup_path, "mode") == "file" then
            local removed, remove_err = os.remove(backup_path)
            if not removed and lfs.attributes(backup_path, "mode") == "file" then
                return false, "cannot remove stale backup: " .. tostring(remove_err or backup_path)
            end
        end
        local ok, backup_err = os.rename(target_path, backup_path)
        if not ok then
            -- 不再退化为 os.remove(target)。否则后续提交也失败时，旧文件会彻底丢失。
            return false, "cannot back up existing file: " .. tostring(backup_err or target_path)
        end
        moved_backup = true
    end
    local renamed, rename_err = os.rename(temp_path, target_path)
    if not renamed then
        os.remove(temp_path)
        if moved_backup then
            local restored, restore_err = os.rename(backup_path, target_path)
            if not restored then
                return false, tostring(rename_err) .. "; rollback failed: " .. tostring(restore_err)
                    .. "; old content preserved at " .. backup_path
            end
        end
        return false, rename_err
    end
    if options.keep_backup ~= true and moved_backup then os.remove(backup_path) end
    return true
end

--[[--
写一个文件。

写入语义：先写 `<path>.tmp`，再用 Util.replaceFile 提交。目标文件永远处于
「旧的完整内容」或「新的完整内容」之一，不存在中间态。`options.keep_backup`
为真时保留旧内容为 `<path>.bak`。
]]--
function Util.writeFile(path, content, binary, options)
    -- 兼容两种写法：
    --   writeFile(path, content, true)              -- 旧 API，第三参是 binary
    --   writeFile(path, content, true, { keep_backup = true })
    --   writeFile(path, content, { keep_backup = true })  -- 新 API，省略 binary
    if type(binary) == "table" then
        options, binary = binary, nil
    end
    if type(options) ~= "table" then options = nil end
    local ok, err = Util.mkdirp(Util.dirname(path))
    if not ok then return false, err end
    local temp_path = path .. ".tmp"
    local file, open_err = io.open(temp_path, binary and "wb" or "w")
    if not file then return false, open_err end
    local wrote, write_err = file:write(content or "")
    if wrote == nil then
        pcall(function() file:close() end)
        os.remove(temp_path)
        return false, write_err
    end
    -- Buffered writes can fail only at flush/close (notably on full FAT volumes).
    -- Always close the handle, but never commit a temporary file after either error.
    local flushed, flush_err = file:flush()
    local closed, close_err = file:close()
    if flushed == nil or closed == nil then
        os.remove(temp_path)
        return false, tostring(flush_err or close_err or "cannot finish writing file")
    end
    return Util.replaceFile(temp_path, path, options)
end

-- Collect removal statistics instead of stopping at the first failure: flash
-- storage can refuse a delete while the directory as a whole is still usable.
function Util.removeTreeDetailed(path, state)
    state = state or { files = 0, dirs = 0, failures = {} }
    local mode = lfs.attributes(path, "mode")
    if not mode then return state end
    if mode == "file" or mode == "link" then
        if os.remove(path) then
            state.files = state.files + 1
        else
            state.failures[#state.failures + 1] = path
        end
        return state
    end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            Util.removeTreeDetailed(Util.joinPath(path, entry), state)
        end
    end
    if lfs.rmdir(path) then
        state.dirs = state.dirs + 1
    else
        state.failures[#state.failures + 1] = path
    end
    return state
end

function Util.removeTree(path)
    local state = Util.removeTreeDetailed(path)
    return #state.failures == 0, state.files, state.failures
end

function Util.slug(value)
    value = Util.trim(value):lower()
    value = value:gsub("[^%w%-%._]", "-")
    value = value:gsub("%-+", "-")
    value = value:gsub("^%-", ""):gsub("%-$", "")
    if value == "" then value = tostring(os.time()) end
    return value
end

-- Deterministic, non-cryptographic identifier suitable for filenames.
function Util.hashId(value)
    value = tostring(value or "")
    local hash = 2166136261
    for index = 1, #value do
        hash = bit.bxor(hash, value:byte(index))
        hash = bit.tobit(hash * 16777619)
    end
    if hash < 0 then hash = hash + 4294967296 end
    return string.format("%08x", hash)
end

--[[--
64 位（双 32 位）标识，用于「撞键等于数据串台」的场合。

32 位 FNV 只有约 43 亿个值：单本 2000+ 章、或上万条缓存，生日碰撞就落在
「不同章节写进同一个文件、翻到 A 章看到 B 章正文」这类静默错误上。
这里把两条不同初值、不同乘子的 32 位链拼起来，等效 64 位。
输出 16 位十六进制，仍然是可以直接当文件名/键用的 ASCII。
]]--
function Util.hashId64(value)
    value = tostring(value or "")
    -- 链 1：标准 FNV-1a 32。
    local h1 = 2166136261
    -- 链 2：换个初值与乘子，和链 1 不相关。
    local h2 = 1469598103
    for index = 1, #value do
        local byte = value:byte(index)
        h1 = bit.tobit(bit.bxor(h1, byte) * 16777619)
        h2 = bit.tobit(bit.bxor(h2, byte) * 16777199)
        -- 每轮把另一条链的低字节混进来，让两条链互为扰动，而不是并排的两份。
        h1 = bit.bxor(h1, bit.band(h2, 0xff))
        h2 = bit.bxor(h2, bit.band(bit.rshift(h1, 24), 0xff))
    end
    if h1 < 0 then h1 = h1 + 4294967296 end
    if h2 < 0 then h2 = h2 + 4294967296 end
    return string.format("%08x%08x", h1, h2)
end

function Util.copyTable(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do
        result[Util.copyTable(key)] = Util.copyTable(item)
    end
    return result
end

local function encodeUtf8(code)
    if code <= 0x7F then
        return string.char(code)
    elseif code <= 0x7FF then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + (code % 0x40))
    elseif code <= 0xFFFF then
        return string.char(
            0xE0 + math.floor(code / 0x1000),
            0x80 + (math.floor(code / 0x40) % 0x40),
            0x80 + (code % 0x40)
        )
    elseif code <= 0x10FFFF then
        return string.char(
            0xF0 + math.floor(code / 0x40000),
            0x80 + (math.floor(code / 0x1000) % 0x40),
            0x80 + (math.floor(code / 0x40) % 0x40),
            0x80 + (code % 0x40)
        )
    end
    return ""
end

function Util.htmlEntityDecode(value)
    if not value then return "" end
    local entities = {
        amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
        ldquo = "“", rdquo = "”", lsquo = "‘", rsquo = "’", hellip = "…",
        mdash = "—", ndash = "–", middot = "·",
    }
    value = value:gsub("&#x([0-9a-fA-F]+);", function(hex)
        local code = tonumber(hex, 16)
        if not code or code > 0x10FFFF then return "" end
        return encodeUtf8(code)
    end)
    value = value:gsub("&#([0-9]+);", function(number)
        local code = tonumber(number)
        if not code or code > 0x10FFFF then return "" end
        return encodeUtf8(code)
    end)
    value = value:gsub("&([%a]+);", function(name)
        return entities[name:lower()] or "&" .. name .. ";"
    end)
    return value
end

function Util.stripHtml(value)
    if not value then return "" end
    value = value:gsub("<[Bb][Rr]%s*/?>", "\n")
    value = value:gsub("</[Pp]%s*>", "\n")
    value = value:gsub("</[Dd][Ii][Vv]%s*>", "\n")
    value = value:gsub("<[Ll][Ii][^>]*>", "\n")
    value = value:gsub("<script.-</script>", "")
    value = value:gsub("<style.-</style>", "")
    value = value:gsub("<[^>]+>", "")
    value = Util.htmlEntityDecode(value)
    value = value:gsub("\r\n", "\n"):gsub("\r", "\n")
    value = value:gsub("[ \t]+\n", "\n")
    value = value:gsub("\n[ \t]+", "\n")
    value = value:gsub("\n\n\n+", "\n\n")
    return Util.trim(value)
end

function Util.normalizeText(value)
    value = value or ""
    value = value:gsub("^\239\187\191", "") -- UTF-8 BOM
    value = value:gsub("\r\n", "\n"):gsub("\r", "\n")
    value = value:gsub("\194\160", " ") -- UTF-8 NBSP
    value = value:gsub("[ \t]+$", "")
    value = value:gsub("\n[ \t]+", "\n")
    value = value:gsub("\n\n\n+", "\n\n")
    return Util.trim(value)
end

function Util.splitParagraphs(value)
    value = Util.normalizeText(value)
    local paragraphs = {}
    if value == "" then return paragraphs end

    if value:find("\n%s*\n") then
        for block in (value .. "\n\n"):gmatch("(.-)\n%s*\n") do
            local paragraph = Util.collapseSpaces(block)
            if paragraph ~= "" then table.insert(paragraphs, paragraph) end
        end
    else
        for line in (value .. "\n"):gmatch("(.-)\n") do
            local paragraph = Util.collapseSpaces(line)
            if paragraph ~= "" then table.insert(paragraphs, paragraph) end
        end
    end

    if #paragraphs == 0 then table.insert(paragraphs, value) end
    return paragraphs
end

function Util.looksLikeChapterTitle(line)
    line = Util.trim(line)
    if line == "" or #line > 180 then return false end
    local first = line:sub(1, 3)
    if first == "第" then
        local markers = { "章", "节", "卷", "回", "部", "篇", "集" }
        for _, marker in ipairs(markers) do
            local position = line:find(marker, 4, true)
            if position and position <= 72 then return true end
        end
    end
    local lower = line:lower()
    if lower:match("^chapter%s+[%divxlcdm]+[%s%p]") or lower:match("^chapter%s+[%divxlcdm]+$") then
        return true
    end
    if lower:match("^ch%.?%s*%d+") then return true end
    return false
end

function Util.splitTextIntoChapters(content, fallback_title)
    content = Util.normalizeText(content)
    local chapters = {}
    local current_title = fallback_title or "正文"
    local current_lines = {}
    local found_heading = false

    local function flush()
        local body = Util.normalizeText(table.concat(current_lines, "\n"))
        if body ~= "" then
            table.insert(chapters, { title = current_title, content = body })
        end
        current_lines = {}
    end

    for line in (content .. "\n"):gmatch("(.-)\n") do
        local trimmed = Util.trim(line)
        if Util.looksLikeChapterTitle(trimmed) then
            found_heading = true
            flush()
            current_title = trimmed
        else
            table.insert(current_lines, line)
        end
    end
    flush()

    if not found_heading then
        return {{ title = fallback_title or "正文", content = content }}
    end
    return chapters
end

local function naturalPieces(value)
    local pieces = {}
    value = tostring(value or ""):lower()
    local index = 1
    while index <= #value do
        local first, last, number = value:find("(%d+)", index)
        if not first then
            table.insert(pieces, value:sub(index))
            break
        end
        if first > index then table.insert(pieces, value:sub(index, first - 1)) end
        table.insert(pieces, tonumber(number))
        index = last + 1
    end
    return pieces
end

function Util.naturalLess(left, right)
    local a = naturalPieces(left)
    local b = naturalPieces(right)
    local count = math.max(#a, #b)
    for index = 1, count do
        if a[index] == nil then return true end
        if b[index] == nil then return false end
        if a[index] ~= b[index] then
            if type(a[index]) == type(b[index]) then return a[index] < b[index] end
            return tostring(a[index]) < tostring(b[index])
        end
    end
    return tostring(left) < tostring(right)
end

function Util.positionCopy(position)
    return {
        chapter = tonumber(position and position.chapter) or 1,
        chapter_id = position and position.chapter_id or nil,
        paragraph = tonumber(position and position.paragraph) or 1,
        char = tonumber(position and position.char) or 1,
    }
end

function Util.positionEqual(a, b)
    if not a or not b then return false end
    return a.chapter == b.chapter and a.paragraph == b.paragraph and a.char == b.char
end

function Util.positionLess(a, b)
    if a.chapter ~= b.chapter then return a.chapter < b.chapter end
    if a.paragraph ~= b.paragraph then return a.paragraph < b.paragraph end
    return a.char < b.char
end

function Util.safeCall(callback, ...)
    local ok, result_a, result_b, result_c = pcall(callback, ...)
    if not ok then return false, tostring(result_a) end
    return true, result_a, result_b, result_c
end

return Util
