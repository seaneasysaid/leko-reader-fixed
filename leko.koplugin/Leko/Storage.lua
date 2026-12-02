local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local Util = require("Leko/Util")
local BuiltinSources = require("Leko/BuiltinSources")
local WelcomeGuide = require("Leko/WelcomeGuide")
local Version = require("Leko/Version")
local Http = require("Leko/Http")

local Storage = {
    root_dir = Util.joinPath(DataStorage:getDataDir(), "leko"),
    -- Leko owns all of its persistent state. Keep it below the plugin data
    -- directory instead of scattering several LuaSettings files in KOReader's
    -- global settings directory.
    settings_path = nil,
    source_settings_path = nil,
    source_health_path = nil,
    source_overrides_path = nil,
    source_catalog_path = nil,
    _settings = nil,
    _source_settings = nil,
    _source_health_settings = nil,
    _source_override_settings = nil,
    _source_health_cache = nil,
    _source_health_dirty = false,
    _source_catalog_cache = nil,
    _source_catalog_map = nil,
    _runtime_source_signatures = {},
}

-- Cover files are referenced from both book.lua and the lightweight bookshelf
-- summary. Older versions could update one side and leave the other stale;
-- source switching or a restart then made a valid cover appear to disappear.
-- Keep a small explicit cover timestamp so a deliberate clear wins over an
-- older summary, while legacy records without that field still retain any
-- existing non-empty cover path.
local COVER_STATE_FIELDS = {
    "cover", "content_cover", "cover_path", "manual_cover", "selected_cover_url",
    "cover_source_id", "cover_source_name", "cover_source_record", "cover_book_url",
    "cover_variables", "cover_updated_at",
}

local BOOK_PRESENTATION_FIELDS = { "cover", "content_cover", "selected_cover_url", "intro" }
local PRESENTATION_TEXT_LIMIT = tonumber(Util.PRESENTATION_TEXT_LIMIT or 500) or 500
local COVER_DESCRIPTOR_LIMIT = tonumber(Util.COVER_DESCRIPTOR_LIMIT or (16 * 1024)) or (16 * 1024)
local READER_LAYOUT_VERSION = 2

-- A detail response can be both the book-info page and the first TOC/content
-- page.  Keep its raw bytes outside book.lua and the shelf summary.  The
-- lifetime is deliberately short: this is a hand-off between production
-- stages, not a second long-term HTTP cache.
local INLINE_RESPONSE_VERSION = 1
local INLINE_RESPONSE_TTL = 24 * 60 * 60
local INLINE_RESPONSE_MAX_BYTES = type(Http.getMaxResponseBytes) == "function"
    and Http:getMaxResponseBytes() or (8 * 1024 * 1024)

local function truncatePresentation(value)
    if type(Util.truncateUtf8) == "function" then
        return Util.truncateUtf8(value, PRESENTATION_TEXT_LIMIT)
    end
    value = tostring(value or "")
    if #value <= PRESENTATION_TEXT_LIMIT then return value end
    return value:sub(1, math.max(0, PRESENTATION_TEXT_LIMIT - 3)) .. "…"
end

local function safeCoverDescriptor(value)
    if type(Util.safeCoverDescriptor) == "function" then return Util.safeCoverDescriptor(value) end
    if value == nil then return nil end
    value = tostring(value)
    if value == "" or #value > COVER_DESCRIPTOR_LIMIT then return nil end
    return value
end

local function sanitizeBookPresentation(book)
    if type(book) ~= "table" then return false end
    local changed = false
    local intro = truncatePresentation(book.intro)
    if book.intro ~= intro then book.intro = intro; changed = true end
    for _, field in ipairs({ "cover", "content_cover", "selected_cover_url" }) do
        local safe = safeCoverDescriptor(book[field])
        if book[field] ~= safe then book[field] = safe; changed = true end
    end
    return changed
end

local function hasCoverPath(value)
    return type(value) == "table" and tostring(value.cover_path or "") ~= ""
end

local function copyCoverState(target, source)
    local changed = false
    for _, field in ipairs(COVER_STATE_FIELDS) do
        if target[field] ~= source[field] then changed = true end
        target[field] = source[field]
    end
    return changed
end

local function sameCoverValue(left, right, seen)
    if left == right then return true end
    if type(left) ~= type(right) then return false end
    if type(left) ~= "table" then return false end
    seen = seen or {}
    seen[left] = seen[left] or {}
    if seen[left][right] then return true end
    seen[left][right] = true
    for key, value in pairs(left) do
        if not sameCoverValue(value, right[key], seen) then return false end
    end
    for key in pairs(right) do
        if left[key] == nil then return false end
    end
    return true
end

local function coverStateDiffers(left, right)
    for _, field in ipairs({
        "cover", "content_cover", "cover_path", "manual_cover", "selected_cover_url",
        "cover_source_id", "cover_source_name", "cover_book_url", "cover_updated_at",
    }) do
        if not sameCoverValue(left[field], right[field]) then return true end
    end
    return false
end

local function writeCoverState(path, book, storage)
    if not path or type(book) ~= "table" then return false end
    local settings = LuaSettings:open(path)
    local data = settings.data or {}
    local changed = false
    for _, field in ipairs(COVER_STATE_FIELDS) do
        if not sameCoverValue(data[field], book[field]) then
            data[field] = book[field]
            changed = true
        end
    end
    if changed then
        settings.data = data
        -- book.lua 是书的元数据本体：写到一半掉电就整本打不开。走带备份的 flush。
        if storage and type(storage._flushWithBackup) == "function" then
            local ok, err = storage:_flushWithBackup(settings, path)
            if not ok then return nil, err end
        else
            local ok, err = pcall(settings.flush, settings)
            if not ok then return nil, err end
        end
    end
    return changed
end

local function shouldUseCoverState(target, secondary, prefer_secondary_on_equal)
    local left_stamp = tonumber(target.cover_updated_at)
    local right_stamp = tonumber(secondary.cover_updated_at)
    if right_stamp then
        if not left_stamp or right_stamp > left_stamp then return true end
        if right_stamp == left_stamp and prefer_secondary_on_equal then return true end
        return false
    end
    if left_stamp then return false end

    -- Legacy records have no explicit cover timestamp. Never let an empty
    -- legacy side erase a non-empty path on the other side.
    if not hasCoverPath(target) and hasCoverPath(secondary) then return true end
    if hasCoverPath(target) and not hasCoverPath(secondary) then return false end
    return prefer_secondary_on_equal and (secondary.cover_path ~= nil
        or secondary.selected_cover_url ~= nil)
end

local function reconcileCoverState(target, secondary, prefer_secondary_on_equal)
    if type(target) ~= "table" or type(secondary) ~= "table" then return false end
    if not shouldUseCoverState(target, secondary, prefer_secondary_on_equal == true) then return false end
    return copyCoverState(target, secondary)
end

local SOURCE_CATALOG_VERSION = tonumber(Version.catalog_version or 5) or 5

local function stableStateSignature(value, seen)
    local kind = type(value)
    if kind ~= "table" then return kind .. ":" .. tostring(value) end
    seen = seen or {}
    if seen[value] then return "table:<cycle>" end
    seen[value] = true
    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = { "table{" }
    for _, key in ipairs(keys) do
        parts[#parts + 1] = stableStateSignature(key, seen)
        parts[#parts + 1] = "="
        parts[#parts + 1] = stableStateSignature(value[key], seen)
        parts[#parts + 1] = ";"
    end
    parts[#parts + 1] = "}"
    seen[value] = nil
    return table.concat(parts)
end

local function sourceRuntimePayload(source)
    return {
        cookies = type(source.cookies) == "table" and source.cookies or {},
        variables = type(source.variables) == "table" and source.variables or {},
        -- loginUi fields are runtime state: a configured aggregate source must
        -- continue to work after its source record is reloaded or KOReader is
        -- restarted, without putting credentials in the source catalogue.
        login_info = type(source.login_info) == "table" and source.login_info or {},
        -- Legado JS may call source.putLoginHeader() during search and consume
        -- it in ruleBookInfo/ruleToc. It is runtime state just like Cookie and
        -- source variables, so subprocess boundaries must preserve it.
        login_header = source.login_header,
        -- Compact, non-sensitive loginUi capability verdicts.  The signature
        -- includes the source definitions and host capability version.
        action_capability_cache = type(source.action_capability_cache) == "table"
            and source.action_capability_cache or nil,
    }
end

Storage.TOC_FORMAT = 4 -- bump to invalidate cached TOCs when chapter descriptor encoding changes
-- v3 strips the runtime-only chapter fields (_raw_url duplicate, _request_base_url)
-- on write; v2 caches still load because the fields are rehydrated from `url`.

--[[--
把即将被覆盖的关键文件留一份 .bak。

闪存上写入不是原子的：`os.rename` 在 FAT 上不能覆盖已存在的名字，旧实现是
「先 os.remove(target) 再 rename」，进程在两步之间被杀掉，旧文件就没了。而
LuaSettings 读不出内容时返回的是空表 —— 没有 .bak 就再也拿不回来。
这里做节流备份：同一文件 5 分钟内只备份一次，避免每次保存都把闪存写一倍。
]]--
local BACKUP_INTERVAL = 5 * 60

function Storage:_backupFile(path, force)
    if type(path) ~= "string" or path == "" then return false end
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local now = os.time()
    self._backup_stamps = self._backup_stamps or {}
    local last = tonumber(self._backup_stamps[path])
    if not force and last and now - last < BACKUP_INTERVAL then return false end
    local source = Util.readFile(path)
    if not source or source == "" then return false end
    local ok = Util.writeFile(path .. ".bak", source)
    if ok then self._backup_stamps[path] = now end
    return ok
end

--[[--
带备份的 flush。

LuaSettings:flush 是「打开目标文件直接重写」，写到一半掉电就只剩半截 Lua，
下次 open 出来的就是空表。所以凡是「丢了就再也回不来」的文件（settings /
sources / book / progress / 书源运行时）落盘前先留一份 .bak。
]]--
function Storage:_flushWithBackup(settings, path)
    if settings == nil then return false, "settings unavailable" end
    if path then pcall(self._backupFile, self, path) end
    local ok, result, flush_err = pcall(settings.flush, settings)
    if not ok then
        logger.warn("Leko storage: flush failed for", tostring(path), tostring(result))
        return false, result
    end
    if result == false then
        logger.warn("Leko storage: flush rejected for", tostring(path), tostring(flush_err))
        return false, flush_err
    end
    return true
end

function Storage:getSettingsPath()
    return self.settings_path or Util.joinPath(self.root_dir, "settings.lua")
end

--[[--
主 settings 损坏时不要用空表覆盖回去。

判定依据只能是「.bak 里还有 library」：全新安装的 settings.lua 既不存在也没有
.bak，那种情况建空表是对的；而「主文件读出来没有 library、.bak 里却有」只可能
是主文件被写坏了。此时把坏文件改名留档，再从 .bak 恢复。
]]--
function Storage:_recoverCorruptSettings()
    local path = self:getSettingsPath()
    local backup = path .. ".bak"
    if lfs.attributes(path, "mode") ~= "file" then return false end
    if self._settings and self._settings:has("library") then return false end
    if lfs.attributes(backup, "mode") ~= "file" then return false end
    local ok, restored = pcall(function()
        local settings = LuaSettings:open(backup)
        return settings:has("library") and settings.data or nil
    end)
    if not ok or type(restored) ~= "table" then return false end
    -- 坏文件不删：原始字节留在 .corrupt-<时间戳> 里，可能还能人工救。
    local stamp = os.date("%Y%m%d-%H%M%S")
    local corrupt_path = string.format("%s.corrupt-%s", path, tostring(stamp))
    if not os.rename(path, corrupt_path) then
        logger.warn("Leko storage: cannot archive corrupt settings, keeping as-is")
        return false
    end
    if not Util.replaceFile(backup, path, { keep_backup = true }) then
        os.rename(corrupt_path, path)
        return false
    end
    self._settings = LuaSettings:open(path)
    self._corrupt_settings_path = corrupt_path
    logger.warn("Leko storage: settings.lua unreadable, restored from .bak; corrupt copy kept at",
        corrupt_path)
    return true
end

--- 把读不出来的文件改名留档，返回归档路径。
function Storage:_archiveCorruptFile(path)
    if type(path) ~= "string" or path == "" then return nil end
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local corrupt_path = string.format("%s.corrupt-%s", path,
        tostring(os.date("%Y%m%d-%H%M%S")))
    if os.rename(path, corrupt_path) then return corrupt_path end
    return nil
end

--[[--
通用 .bak 恢复：主文件读不出来、而 .bak 还能通过 validate 时，归档坏文件再换回。

book.lua / progress.lua / sources.lua 之前只写 .bak 不消费，坏了仍然按空表继续，
等于备份白写。这里把判定交给调用方，避免每种文件各写一套恢复逻辑。
]]--
function Storage:_restoreBackupFile(path, validate)
    if type(path) ~= "string" or path == "" then return false end
    if type(validate) ~= "function" then return false end
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local backup = path .. ".bak"
    if lfs.attributes(backup, "mode") ~= "file" then return false end
    local ok, current = pcall(function() return LuaSettings:open(path).data end)
    if ok and type(current) == "table" and validate(current) then return false end
    local backup_ok, backup_data = pcall(function() return LuaSettings:open(backup).data end)
    if not backup_ok or type(backup_data) ~= "table" or not validate(backup_data) then
        return false
    end
    local corrupt_path = self:_archiveCorruptFile(path)
    if not corrupt_path then return false end
    if not Util.replaceFile(backup, path, { keep_backup = true }) then
        os.rename(corrupt_path, path)
        return false
    end
    logger.warn("Leko storage: restored from .bak", tostring(path),
        "corrupt copy kept at", tostring(corrupt_path))
    return true
end

function Storage:init()
    Util.mkdirp(self.root_dir)
    self.settings_path = self.settings_path or Util.joinPath(self.root_dir, "settings.lua")
    self.source_settings_path = self.source_settings_path or Util.joinPath(self.root_dir, "sources.lua")
    self.source_health_path = self.source_health_path or Util.joinPath(self.root_dir, "source-health.lua")
    self.source_overrides_path = self.source_overrides_path or Util.joinPath(self.root_dir, "source-overrides.lua")
    if not self._settings then self._settings = LuaSettings:open(self.settings_path) end
    -- 主 settings 读不出来、而 .bak 里还有书架时，先把坏文件留档再恢复，
    -- 决不能用空表覆盖回去（那等于把整架书一次性删掉）。
    pcall(self._recoverCorruptSettings, self)
    Util.mkdirp(self:getBooksDir())
    Util.mkdirp(self:getCoversDir())
    Util.mkdirp(self:getImportsDir())
    Util.mkdirp(self:getExportDir())
    Util.mkdirp(self:getSourcesDir())
    Util.mkdirp(self:getImportedSourcesDir())
    Util.mkdirp(self:getBuiltinSourcesDir())
    Util.mkdirp(self:getRuntimeSourcesDir())
    Util.mkdirp(self:getSourceIndexDir())
    self.source_catalog_path = self.source_catalog_path
        or Util.joinPath(self:getSourceIndexDir(), "catalog.lua")
    Util.mkdirp(self:getCacheDir())
    for _, kind in ipairs({ "http", "search", "bookinfo", "toc", "images", "tmp" }) do
        Util.mkdirp(self:getCacheDir(kind))
    end
    Util.mkdirp(self:getLogsDir())
    if not self._source_health_settings then
        self:_restoreBackupFile(self.source_health_path, function(data)
            return type(data) == "table" and type(data.health) == "table"
        end)
        self._source_health_settings = LuaSettings:open(self.source_health_path)
    end
    if not self._source_override_settings then
        self:_restoreBackupFile(self.source_overrides_path, function(data)
            return type(data) == "table" and type(data.overrides) == "table"
        end)
        self._source_override_settings = LuaSettings:open(self.source_overrides_path)
    end

    local main_dirty, override_dirty = false, false
    if not self._settings:has("library") then
        self._settings:saveSetting("library", {})
        main_dirty = true
    end

    if not self._source_health_settings:has("health") then
        self._source_health_settings:saveSetting("health", {})
        self:_flushWithBackup(self._source_health_settings, self.source_health_path)
    end
    if not self._source_override_settings:has("overrides") then
        self._source_override_settings:saveSetting("overrides", {})
        override_dirty = true
    end
    self._source_health_cache = self._source_health_settings:readSetting("health") or {}
    self._source_health_dirty = false
    if not self._settings:has("reader_style") then
        self._settings:saveSetting("reader_style", self:getDefaultReaderStyle())
        main_dirty = true
    end
    if override_dirty then self:_flushWithBackup(self._source_override_settings, self.source_overrides_path) end
    if main_dirty then self:_flushWithBackup(self._settings, self.settings_path) end
    -- 书源 id 迁移必须在父进程启动阶段完成：AsyncSourceCatalog:ensure() 在
    -- catalog 已就绪时直接返回，根本不会进子进程。放这里还能保证后续 UI
    -- 读到的 _settings/_source_settings 已经是迁移后的新 id。
    local call_ok, migrated, migrate_err = pcall(self.migrateSourceIds, self)
    if not call_ok then
        logger.warn("Leko storage: source id migration failed", tostring(migrated))
    elseif migrated == nil then
        logger.warn("Leko storage: source id migration incomplete; will retry", tostring(migrate_err))
    end
    return self
end

function Storage:getSettings()
    if not self._settings then self:init() end
    return self._settings
end

function Storage:getSourceSettings()
    if not self._source_settings then
        local path = self.source_settings_path
        -- sources.lua 坏掉时不能直接写空表覆盖：先尝试 .bak，仍不行才归档坏文件。
        self:_restoreBackupFile(path, function(data)
            return type(data) == "table" and type(data.sources) == "table"
        end)
        self._source_settings = LuaSettings:open(path)
        if not self._source_settings:has("sources") then
            self:_archiveCorruptFile(path)
            self._source_settings = LuaSettings:open(path)
            self._source_settings:saveSetting("sources", {})
            self:_flushWithBackup(self._source_settings, path)
        end
    end
    return self._source_settings
end

function Storage:releaseSourceSettings()
    self._source_settings = nil
end

function Storage:getSourceHealthSettings()
    if not self._source_health_settings then
        self._source_health_settings = LuaSettings:open(self.source_health_path)
        if not self._source_health_settings:has("health") then
            self._source_health_settings:saveSetting("health", {})
            self:_flushWithBackup(self._source_health_settings, self.source_health_path)
        end
    end
    return self._source_health_settings
end

function Storage:_ensureSourceHealthCache()
    if not self._source_health_cache then
        self._source_health_cache = self:getSourceHealthSettings():readSetting("health") or {}
        self._source_health_dirty = false
    end
    return self._source_health_cache
end

function Storage:releaseSourceHealthSettings()
    -- The small health map deliberately remains resident. Releasing the LuaSettings
    -- wrapper must not discard dirty in-memory results or force an unexpected write.
    self._source_health_settings = nil
end

function Storage:listSourceHealth()
    return self:_ensureSourceHealthCache()
end

function Storage:getSourceHealth(source_id)
    if not source_id then return nil end
    return self:_ensureSourceHealthCache()[tostring(source_id)]
end

local function normalizedHealthRecord(source_id, record)
    local copy = {}
    for key, value in pairs(record or {}) do copy[key] = value end
    copy.source_id = tostring(source_id)
    copy.checked_at = tonumber(copy.checked_at or os.time()) or os.time()
    return copy
end

function Storage:setSourceHealth(source_id, record)
    if not source_id or type(record) ~= "table" then return false, "invalid source health" end
    local health = self:_ensureSourceHealthCache()
    health[tostring(source_id)] = normalizedHealthRecord(source_id, record)
    self._source_health_dirty = true
    return true
end

function Storage:setSourceHealthBatch(records)
    if type(records) ~= "table" or #records == 0 then return true end
    local health = self:_ensureSourceHealthCache()
    local changed = false
    for _, record in ipairs(records) do
        local source_id = type(record) == "table" and tostring(record.source_id or "") or ""
        if source_id ~= "" then
            health[source_id] = normalizedHealthRecord(source_id, record)
            changed = true
        end
    end
    if changed then self._source_health_dirty = true end
    return true
end

function Storage:flushSourceHealth(force)
    if not force and not self._source_health_dirty then return true end
    local settings = self:getSourceHealthSettings()
    settings:saveSetting("health", self:_ensureSourceHealthCache())
    local ok, err = self:_flushWithBackup(settings, self.source_health_path)
    if not ok then return false, err end
    self._source_health_dirty = false
    return true
end

function Storage:removeSourceHealth(source_id, flush_now)
    if not source_id then return end
    local health = self:_ensureSourceHealthCache()
    health[tostring(source_id)] = nil
    self._source_health_dirty = true
    if flush_now then self:flushSourceHealth() end
end

function Storage:clearSourceHealth()
    self._source_health_cache = {}
    self._source_health_dirty = true
    return self:flushSourceHealth(true)
end

function Storage:getSourceOverrideSettings()
    if not self._source_override_settings then
        self._source_override_settings = LuaSettings:open(self.source_overrides_path)
        if not self._source_override_settings:has("overrides") then
            self._source_override_settings:saveSetting("overrides", {})
            self:_flushWithBackup(self._source_override_settings, self.source_overrides_path)
        end
    end
    return self._source_override_settings
end

function Storage:releaseSourceOverrideSettings()
    self._source_override_settings = nil
end

function Storage:listSourceOverrides()
    return self:getSourceOverrideSettings():readSetting("overrides") or {}
end

local function shallowCopy(value)
    local out = {}
    for key, item in pairs(value or {}) do out[key] = item end
    return out
end

function Storage:applySourceOverride(source, overrides)
    if type(source) ~= "table" then return nil end
    local copy = shallowCopy(source)
    local override = (overrides or self:listSourceOverrides())[tostring(copy.id or "")]
    if type(override) == "table" then
        if override.deleted == true then return nil end
        if override.enabled ~= nil then copy.enabled = override.enabled == true end
    end
    return copy
end

function Storage:setSourceOverride(source_id, patch)
    source_id = tostring(source_id or "")
    if source_id == "" then return false, "source_id is required" end
    local settings = self:getSourceOverrideSettings()
    local overrides = settings:readSetting("overrides") or {}
    local current = shallowCopy(overrides[source_id])
    for key, value in pairs(patch or {}) do current[key] = value end
    current.updated_at = os.time()
    overrides[source_id] = current
    settings:saveSetting("overrides", overrides)
    return self:_flushWithBackup(settings, self.source_overrides_path)
end

function Storage:getBooksDir()
    return Util.joinPath(self.root_dir, "books")
end

function Storage:getCoversDir()
    return Util.joinPath(self.root_dir, "covers")
end

function Storage:getImportsDir()
    return Util.joinPath(self.root_dir, "imports")
end

function Storage:getExportDirectorySetting()
    local saved = self:getSettings():readSetting("export_directory")
    if type(saved) == "table" and saved.mode then return saved end
    if lfs.attributes("/mnt/us/documents", "mode") == "directory" then
        return { mode = "kindle_documents" }
    end
    return { mode = "leko_data" }
end

function Storage:setExportDirectory(mode, custom_path)
    mode = tostring(mode or "")
    if mode ~= "kindle_documents" and mode ~= "kindle_leko"
            and mode ~= "leko_data" and mode ~= "custom" then
        return false, "不支持的导出目录"
    end
    custom_path = tostring(custom_path or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if mode == "custom" then
        local absolute = custom_path:sub(1, 1) == "/" or custom_path:match("^%a:[/\\]")
        if custom_path == "" or not absolute or custom_path:find("%c") then
            return false, "自定义目录必须是绝对路径"
        end
    else
        custom_path = nil
    end
    local settings = self:getSettings()
    settings:saveSetting("export_directory", { mode = mode, path = custom_path })
    return self:_flushWithBackup(settings, self.settings_path)
end

function Storage:getExportDir()
    local saved = self:getExportDirectorySetting()
    if saved.mode == "kindle_documents" then return "/mnt/us/documents" end
    if saved.mode == "kindle_leko" then return "/mnt/us/documents/Leko" end
    if saved.mode == "custom" and tostring(saved.path or "") ~= "" then return saved.path end
    return Util.joinPath(self.root_dir, "exports")
end

function Storage:getExportDirectoryLabel()
    local saved = self:getExportDirectorySetting()
    if saved.mode == "kindle_documents" then return "Kindle documents 根目录" end
    if saved.mode == "kindle_leko" then return "documents/Leko" end
    if saved.mode == "custom" then return tostring(saved.path or "自定义目录") end
    return "Leko 数据目录"
end


function Storage:getSourcesDir()
    return Util.joinPath(self.root_dir, "sources")
end

function Storage:getImportedSourcesDir()
    return Util.joinPath(self:getSourcesDir(), "imported")
end

function Storage:getBuiltinSourcesDir()
    return Util.joinPath(self:getSourcesDir(), "builtin")
end

function Storage:getRuntimeSourcesDir()
    return Util.joinPath(self:getSourcesDir(), "runtime")
end

function Storage:getSourceIndexDir()
    return Util.joinPath(self:getSourcesDir(), "index")
end

function Storage:getSourceIndexPath(source_id)
    return Util.joinPath(self:getSourceIndexDir(), Util.hashId(tostring(source_id or "")) .. ".lua")
end

function Storage:getSourceCatalogPath()
    self.source_catalog_path = self.source_catalog_path
        or Util.joinPath(self:getSourceIndexDir(), "catalog.lua")
    return self.source_catalog_path
end

function Storage:releaseSourceCatalogCache()
    self._source_catalog_cache = nil
    self._source_catalog_map = nil
end

function Storage:invalidateSourceCatalog()
    self:releaseSourceCatalogCache()
    os.remove(self:getSourceCatalogPath())
end

local MAX_SOURCE_CATALOG_BYTES = 4 * 1024 * 1024
local MAX_SOURCE_RECORD_BYTES = 512 * 1024

local function buildSourceCatalogMap(data)
    local map = {}
    for _, summary in ipairs(type(data) == "table" and data.sources or {}) do
        local id = tostring(summary and summary.id or "")
        if id ~= "" then map[id] = summary end
    end
    return map
end

local function sourceSummary(source, offset, length)
    return {
        id = source.id,
        name = source.name,
        capability_profile = source.compatibility_label or "基础规则",
        capability_score = ({ A = 600, B = 300, C = 0, D = -100 })[source.compatibility_grade] or 0,
        enabled = source.enabled ~= false,
        supported = source.supported ~= false and source.searchable ~= false,
        searchable = source.searchable ~= false,
        has_search_url = source.search_url ~= nil and tostring(source.search_url) ~= "",
        cover_supported = source.cover_supported ~= false,
        weight = tonumber(source.weight or (source.raw and source.raw.weight) or 0) or 0,
        custom_order = tonumber(source.custom_order or (source.raw and source.raw.customOrder) or 999999) or 999999,
        record_offset = offset,
        record_length = length,
    }
end

local function sortSourceSummaries(result)
    table.sort(result, function(a, b)
        local ar = tonumber(a.capability_score or 0) or 0
        local br = tonumber(b.capability_score or 0) or 0
        if ar ~= br then return ar > br end
        local aw, bw = tonumber(a.weight or 0) or 0, tonumber(b.weight or 0) or 0
        if aw ~= bw then return aw > bw end
        local ao, bo = tonumber(a.custom_order or 999999) or 999999,
            tonumber(b.custom_order or 999999) or 999999
        if ao ~= bo then return ao < bo end
        return tostring(a.name or "") < tostring(b.name or "")
    end)
    return result
end

function Storage:isSourceCatalogReady()
    local cached = self._source_catalog_cache
    if type(cached) == "table" and tonumber(cached.version or 0) == SOURCE_CATALOG_VERSION
            and type(cached.sources) == "table" and cached.records_file then
        local cached_records = Util.joinPath(self:getSourceIndexDir(), tostring(cached.records_file))
        if lfs.attributes(cached_records, "mode") == "file" then return true end
        self._source_catalog_cache = nil
        self._source_catalog_map = nil
    end
    local path = self:getSourceCatalogPath()
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" or (tonumber(attr.size or 0) or 0) > MAX_SOURCE_CATALOG_BYTES then
        return false
    end
    local ok, data = pcall(function() return LuaSettings:open(path).data end)
    local records_path = ok and type(data) == "table" and data.records_file
        and Util.joinPath(self:getSourceIndexDir(), tostring(data.records_file)) or nil
    local ready = ok and type(data) == "table" and tonumber(data.version or 0) == SOURCE_CATALOG_VERSION
        and type(data.sources) == "table" and records_path
        and lfs.attributes(records_path, "mode") == "file"
    if ready then
        self._source_catalog_cache = data
        self._source_catalog_map = buildSourceCatalogMap(data)
    end
    return ready and true or false
end

function Storage:rebuildSourceCatalog()
    Util.mkdirp(self:getSourceIndexDir())
    local source_settings = self:getSourceSettings()
    local sources = source_settings:readSetting("sources") or {}
    local compatibility_version = tonumber(source_settings:readSetting("source_compatibility_version") or 0) or 0
    local builtin_sources_version = tonumber(source_settings:readSetting("builtin_sources_version") or 0) or 0
    local overrides = self:listSourceOverrides()
    local summaries = {}
    local generation = Util.hashId(tostring(os.time()) .. ":" .. tostring(sources))
    local records_name = "records-" .. generation .. ".jsonl"
    local records_path = Util.joinPath(self:getSourceIndexDir(), records_name)
    local temp_path = records_path .. ".tmp"
    local records_file, open_err = io.open(temp_path, "wb")
    if not records_file then return nil, "无法创建书源记录文件：" .. tostring(open_err) end
    local written = 0
    -- 超过 MAX_SOURCE_RECORD_BYTES 的源之前是**静默**跳过的：不进 records、不进
    -- summaries、也不报错，表现为「导入成功但列表里根本没有」。现在至少记下来，
    -- 由 UI 侧提示；记录里含整份 js_lib 的大书源并不罕见。
    local oversized = {}
    for source_id, source in pairs(sources) do
        if type(source) == "table" then
            source.id = source.id or source_id
            local resolved = self:applySourceOverride(source, overrides)
            if resolved then
                local encoded_ok, encoded = pcall(rapidjson.encode, source)
                if encoded_ok and type(encoded) == "string" and #encoded <= MAX_SOURCE_RECORD_BYTES then
                    local offset, seek_err = records_file:seek()
                    if offset == nil then
                        pcall(function() records_file:close() end)
                        os.remove(temp_path)
                        return nil, "无法定位书源记录文件：" .. tostring(seek_err)
                    end
                    local wrote, write_err = records_file:write(encoded, "\n")
                    if wrote == nil then
                        pcall(function() records_file:close() end)
                        os.remove(temp_path)
                        return nil, "无法写入书源记录文件：" .. tostring(write_err)
                    end
                    summaries[#summaries + 1] = sourceSummary(resolved, offset, #encoded)
                    written = written + 1
                elseif encoded_ok and type(encoded) == "string" then
                    oversized[#oversized + 1] = {
                        id = tostring(source.id),
                        name = tostring(source.name or source.id),
                        bytes = #encoded,
                    }
                end
            end
        end
    end
    if #oversized > 0 then
        logger.warn("Leko storage: " .. tostring(#oversized)
            .. " source record(s) exceed the per-record limit and are hidden from the list")
    end
    local flushed, flush_err = records_file:flush()
    local closed, close_err = records_file:close()
    if flushed == nil or closed == nil then
        os.remove(temp_path)
        return nil, "无法完成书源记录写入：" .. tostring(flush_err or close_err)
    end
    local renamed, rename_err = os.rename(temp_path, records_path)
    if not renamed then
        os.remove(temp_path)
        return nil, "无法提交书源记录文件：" .. tostring(rename_err)
    end
    sortSourceSummaries(summaries)
    local previous
    if lfs.attributes(self:getSourceCatalogPath(), "mode") == "file" then
        local ok, data = pcall(function() return LuaSettings:open(self:getSourceCatalogPath()).data end)
        if ok and type(data) == "table" then previous = data.records_file end
    end
    local settings = LuaSettings:open(self:getSourceCatalogPath())
    settings.data = {
        version = SOURCE_CATALOG_VERSION,
        generated_at = os.time(),
        records_file = records_name,
        source_compatibility_version = compatibility_version,
        builtin_sources_version = builtin_sources_version,
        sources = summaries,
        -- 超限被隐藏的书源随目录一起持久化，父进程才能读到并提示用户。
        oversized_sources = oversized,
    }
    -- 新 records 和目录元数据都提交成功后，才能切换缓存并删除旧 records。
    local catalog_ok, catalog_err = self:_flushWithBackup(settings, self:getSourceCatalogPath())
    if not catalog_ok then
        os.remove(records_path)
        return nil, "无法保存书源目录：" .. tostring(catalog_err)
    end
    self._oversized_sources = oversized
    self._source_catalog_cache = settings.data
    self._source_catalog_map = buildSourceCatalogMap(settings.data)
    if previous and previous ~= records_name then
        os.remove(Util.joinPath(self:getSourceIndexDir(), tostring(previous)))
    end
    local cleaned = 0
    for name in lfs.dir(self:getSourceIndexDir()) do
        if cleaned >= 6 then break end
        local stale_tmp = name:match("^records%-.*%.jsonl%.tmp$")
        local stale_record = name:match("^records%-.*%.jsonl$") and name ~= records_name
        if stale_tmp or stale_record then
            os.remove(Util.joinPath(self:getSourceIndexDir(), name))
            cleaned = cleaned + 1
        end
    end
    self:releaseSourceSettings()
    self:releaseSourceOverrideSettings()
    return #summaries, written
end

function Storage:listSourceSummaries()
    if not self._source_catalog_cache then
        local path = self:getSourceCatalogPath()
        local attr = lfs.attributes(path)
        if not attr or attr.mode ~= "file" then return nil, "书源列表尚未准备好" end
        if (tonumber(attr.size or 0) or 0) > MAX_SOURCE_CATALOG_BYTES then return nil, "书源列表数据异常过大" end
        local ok, data = pcall(function() return LuaSettings:open(path).data end)
        if not ok or type(data) ~= "table" or tonumber(data.version or 0) ~= SOURCE_CATALOG_VERSION
                or type(data.sources) ~= "table" then
            return nil, "书源列表数据损坏"
        end
        self._source_catalog_cache = data
        self._source_catalog_map = buildSourceCatalogMap(data)
    end
    local overrides = self:listSourceOverrides()
    local result = {}
    for _, summary in ipairs(self._source_catalog_cache.sources or {}) do
        local resolved = self:applySourceOverride(summary, overrides)
        if resolved then result[#result + 1] = resolved end
    end
    return sortSourceSummaries(result)
end

function Storage:getSourceCatalogRevision()
    if not self._source_catalog_cache then
        local summaries = self:listSourceSummaries()
        if not summaries then return nil end
    end
    local catalog = self._source_catalog_cache or {}
    return table.concat({ tostring(catalog.records_file or ""),
        tostring(catalog.source_compatibility_version or ""),
        tostring(catalog.builtin_sources_version or "") }, ":")
end


function Storage:getSourceSummary(source_id)
    source_id = tostring(source_id or "")
    if source_id == "" then return nil end
    if not self._source_catalog_cache or not self._source_catalog_map then
        local summaries, err = self:listSourceSummaries()
        if not summaries then return nil, err end
    end
    local summary = self._source_catalog_map and self._source_catalog_map[source_id]
    if not summary then return nil, "书源列表中找不到这条书源" end
    return self:applySourceOverride(summary, self:listSourceOverrides())
end


function Storage:getSourceCatalogRecordsPath()
    if not self._source_catalog_cache then
        local path = self:getSourceCatalogPath()
        local attr = lfs.attributes(path)
        if not attr or attr.mode ~= "file" then return nil, "书源列表尚未准备好" end
        if (tonumber(attr.size or 0) or 0) > MAX_SOURCE_CATALOG_BYTES then return nil, "书源列表数据异常过大" end
        local ok, data = pcall(function() return LuaSettings:open(path).data end)
        -- 这里原本硬编码 4，而 SOURCE_CATALOG_VERSION 已经是 6：任何新调用先走
        -- 这条路径都会直接报「书源列表数据损坏」。改用同一个常量。
        if not ok or type(data) ~= "table" or tonumber(data.version or 0) ~= SOURCE_CATALOG_VERSION then
            return nil, "书源列表数据损坏"
        end
        self._source_catalog_cache = data
        self._source_catalog_map = buildSourceCatalogMap(data)
    end
    local records_file = self._source_catalog_cache and self._source_catalog_cache.records_file
    if not records_file then return nil, "书源记录文件缺失" end
    local records_path = Util.joinPath(self:getSourceIndexDir(), tostring(records_file))
    if lfs.attributes(records_path, "mode") ~= "file" then return nil, "书源记录文件不存在" end
    return records_path
end

function Storage:readSourceRecord(records_path, offset, length, source_id, hydrate_runtime)
    if not records_path or lfs.attributes(records_path, "mode") ~= "file" then
        return nil, "书源记录文件不存在"
    end
    local record_offset = tonumber(offset or 0) or 0
    local record_length = tonumber(length or 0) or 0
    if record_offset < 0 or record_length <= 0 or record_length > MAX_SOURCE_RECORD_BYTES then
        return nil, "书源记录长度异常"
    end
    local file, open_err = io.open(records_path, "rb")
    if not file then return nil, tostring(open_err or "无法打开书源记录文件") end
    local seek_ok, seek_err = file:seek("set", record_offset)
    if not seek_ok then file:close(); return nil, tostring(seek_err or "无法定位书源记录") end
    local raw = file:read(record_length)
    file:close()
    local ok, source = pcall(rapidjson.decode, raw or "")
    if not ok or type(source) ~= "table" then return nil, "书源记录损坏" end
    source.id = source.id or source_id
    if hydrate_runtime ~= false then self:hydrateSourceRuntime(source) end
    return source
end

--- 被单条记录上限挡住、没进书源列表的源（目录重建时持久化的）。
function Storage:getOversizedSources()
    local catalog = self._source_catalog_cache
    if type(catalog) ~= "table" then
        if not self:isSourceCatalogReady() then return {} end
        catalog = self._source_catalog_cache
    end
    if type(catalog) == "table" and type(catalog.oversized_sources) == "table" then
        return catalog.oversized_sources
    end
    return {}
end

function Storage:saveSourceIndex(source)
    if not source or not source.id then return false end
    Util.mkdirp(self:getSourceIndexDir())
    local settings = LuaSettings:open(self:getSourceIndexPath(source.id))
    settings.data = source
    return self:_flushWithBackup(settings, self:getSourceIndexPath(source.id))
end

function Storage:getSourceRuntimePath(source_id)
    return Util.joinPath(self:getRuntimeSourcesDir(), Util.hashId(tostring(source_id)) .. ".lua")
end

function Storage:getCacheDir(kind)
    local root = Util.joinPath(self.root_dir, "cache")
    if kind and kind ~= "" then return Util.joinPath(root, tostring(kind)) end
    return root
end

function Storage:getLogsDir()
    return Util.joinPath(self.root_dir, "logs")
end

-- 64 位键：32 位 FNV 在上万条缓存时会出现生日碰撞，撞了就「A 书响应返给 B 书」。
-- 缓存本身可再生，换键只意味着旧条目失效，没有迁移成本。
function Storage:getCachePath(kind, key)
    return Util.joinPath(self:getCacheDir(kind), Util.hashId64(tostring(key or "")) .. ".json")
end

function Storage:writeCache(kind, key, value)
    local ok, payload = pcall(rapidjson.encode, {
        created_at = os.time(),
        -- 把 key 自己写进 payload：读的时候能自校验。撞键 / 半个文件被别的键
        -- 覆盖，都能在读侧发现，而不是静默返回错内容。
        key = tostring(key or ""),
        value = value,
    })
    if not ok then return false, payload end
    return Util.writeFile(self:getCachePath(kind, key), payload)
end

function Storage:readCache(kind, key, ttl_seconds)
    local path = self:getCachePath(kind, key)
    local raw = Util.readFile(path)
    if not raw then return nil end
    local ok, payload = pcall(rapidjson.decode, raw)
    if not ok or type(payload) ~= "table" then
        -- A truncated or partially written entry can never decode again, so
        -- drop it instead of re-reading the same broken file on every open.
        pcall(os.remove, path)
        return nil
    end
    -- 自校验：payload 里记的 key 必须和这次请求一致。老条目没有 key 字段，
    -- 按「可能是别的东西」处理 —— 丢掉重取，比返回错内容便宜得多。
    if payload.key == nil or tostring(payload.key) ~= tostring(key or "") then
        pcall(os.remove, path)
        return nil
    end
    local created_at = tonumber(payload.created_at or 0) or 0
    local ttl = tonumber(ttl_seconds or 0) or 0
    if ttl > 0 and os.time() - created_at > ttl then
        pcall(os.remove, path)
        return nil
    end
    return payload.value, created_at
end

function Storage:clearCache(kind)
    local target = self:getCacheDir(kind)
    local state = Util.removeTreeDetailed(target)
    Util.mkdirp(target)
    if not kind then
        for _, name in ipairs({ "http", "search", "bookinfo", "toc", "images", "tmp", "source-js" }) do
            Util.mkdirp(self:getCacheDir(name))
        end
    end
    return #state.failures == 0, state.files, state.failures
end

function Storage:pruneCacheKind(kind, limits)
    limits = limits or {}
    local dir = self:getCacheDir(kind)
    if lfs.attributes(dir, "mode") ~= "directory" then return 0, 0 end
    local now_time = os.time()
    local items, total, removed, freed = {}, 0, 0, 0
    -- Maintenance must yield to foreground interaction. Bound deletions per pass
    -- so a large stale cache cannot create a long flash-I/O burst.
    local max_remove = math.max(1, tonumber(limits.max_remove or 8) or 8)
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local keep = limits.keep and limits.keep(name) or false
            local path = Util.joinPath(dir, name)
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" and not keep then
                local size = tonumber(attr.size or 0) or 0
                local age = math.max(0, now_time - (tonumber(attr.modification or 0) or 0))
                if limits.max_age and age > limits.max_age and removed < max_remove then
                    if os.remove(path) then
                        removed = removed + 1
                        freed = freed + size
                    end
                else
                    total = total + size
                    items[#items + 1] = { path = path, size = size, modified = tonumber(attr.modification or 0) or 0 }
                end
            end
        end
    end
    table.sort(items, function(a, b) return a.modified < b.modified end)
    local max_files = tonumber(limits.max_files or math.huge) or math.huge
    local max_bytes = tonumber(limits.max_bytes or math.huge) or math.huge
    while (#items > max_files or total > max_bytes) and removed < max_remove do
        local item = table.remove(items, 1)
        if not item then break end
        total = math.max(0, total - item.size)
        if os.remove(item.path) then
            removed = removed + 1
            freed = freed + item.size
        end
    end
    return removed, freed
end

-- Per-kind ceilings. They are enforced a few files at a time by the
-- maintenance pass, so a fresh install never stalls the reader with one big
-- delete burst. "images" is deliberately absent: CoverService owns that cache
-- and keeps a much tighter LRU, so a second ceiling here would never trigger.
local PRUNE_LIMITS = {
    http = { max_files = 192, max_bytes = 8 * 1024 * 1024, max_age = 2 * 24 * 60 * 60 },
    search = { max_files = 400, max_bytes = 6 * 1024 * 1024, max_age = 24 * 60 * 60 },
    bookinfo = { max_files = 240, max_bytes = 4 * 1024 * 1024, max_age = 3 * 24 * 60 * 60 },
    toc = { max_files = 80, max_bytes = 20 * 1024 * 1024, max_age = 3 * 24 * 60 * 60 },
    ["source-js"] = { max_files = 80, max_bytes = 2 * 1024 * 1024, max_age = 7 * 24 * 60 * 60 },
    -- Never clear the whole temporary directory while a newly opened page may
    -- already own live worker files. Only reap abandoned files older than an hour.
    tmp = { max_files = 128, max_bytes = 2 * 1024 * 1024, max_age = 60 * 60 },
}

local PRUNE_ORDER = { "http", "search", "bookinfo", "toc", "source-js", "tmp" }

--[[--
段评配图缓存（cache/review_pics/<book_id>/）的裁剪。

每张图一个文件、按书分目录，之前完全没有上限：PRUNE_LIMITS 只覆盖 cache/* 的
6 个 kind，这个目录从来没人管，读得越久图越多。这里按修改时间从旧到新删，
不整目录删 —— 那样会把正在读的那本书的配图一起清掉，弹窗下次又得重下。
]]--
function Storage:pruneReviewPics(options)
    options = options or {}
    local root = self:getCacheDir("review_pics")
    if lfs.attributes(root, "mode") ~= "directory" then return 0, 0 end
    local max_remove = math.max(1, tonumber(options.max_remove or 8) or 8)
    local max_bytes = tonumber(options.max_bytes or (16 * 1024 * 1024)) or (16 * 1024 * 1024)
    local now_time = os.time()
    local max_age = tonumber(options.max_age or (30 * 24 * 60 * 60)) or (30 * 24 * 60 * 60)
    local items, total, removed, freed = {}, 0, 0, 0
    for book_dir in lfs.dir(root) do
        if book_dir ~= "." and book_dir ~= ".." then
            local dir = Util.joinPath(root, book_dir)
            if lfs.attributes(dir, "mode") == "directory" then
                for name in lfs.dir(dir) do
                    if name ~= "." and name ~= ".." then
                        local path = Util.joinPath(dir, name)
                        local attr = lfs.attributes(path)
                        if attr and attr.mode == "file" then
                            local size = tonumber(attr.size or 0) or 0
                            local modified = tonumber(attr.modification or 0) or 0
                            if removed < max_remove and now_time - modified > max_age then
                                if os.remove(path) then
                                    removed = removed + 1
                                    freed = freed + size
                                end
                            else
                                total = total + size
                                items[#items + 1] = { path = path, size = size, modified = modified }
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(items, function(a, b) return a.modified < b.modified end)
    while total > max_bytes and removed < max_remove do
        local item = table.remove(items, 1)
        if not item then break end
        total = math.max(0, total - item.size)
        if os.remove(item.path) then
            removed = removed + 1
            freed = freed + item.size
        end
    end
    return removed, freed
end

--[[--
书源导入备份（sources/imported/）的裁剪。

每次导入都写一份 `<名字>-<时间戳>.json`，之前没有任何上限：长期使用会把存储
吃满，而设备上的可用空间正是 Kindle 最容易出事的地方。策略是「最近 N 份 +
总字节」双上限，按修改时间从旧到新删；只动本模块自己写的 .json。
]]--
local IMPORT_BACKUP_LIMITS = {
    max_files = 12,
    max_bytes = 24 * 1024 * 1024,
    max_remove = 4,
}

function Storage:pruneImportedBackups(options)
    options = options or {}
    local dir = self:getImportedSourcesDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0, 0 end
    local limit_files = tonumber(options.max_files or IMPORT_BACKUP_LIMITS.max_files)
        or IMPORT_BACKUP_LIMITS.max_files
    local limit_bytes = tonumber(options.max_bytes or IMPORT_BACKUP_LIMITS.max_bytes)
        or IMPORT_BACKUP_LIMITS.max_bytes
    local max_remove = math.max(1, tonumber(options.max_remove or IMPORT_BACKUP_LIMITS.max_remove)
        or IMPORT_BACKUP_LIMITS.max_remove)
    local items, total = {}, 0
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." and name:lower():match("%.json$") then
            local path = Util.joinPath(dir, name)
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" then
                local size = tonumber(attr.size or 0) or 0
                total = total + size
                items[#items + 1] = {
                    path = path, size = size,
                    modified = tonumber(attr.modification or 0) or 0,
                }
            end
        end
    end
    table.sort(items, function(left, right) return left.modified < right.modified end)
    local removed, freed = 0, 0
    while (#items > limit_files or total > limit_bytes) and removed < max_remove do
        local item = table.remove(items, 1)
        if not item then break end
        total = math.max(0, total - item.size)
        if os.remove(item.path) then
            removed = removed + 1
            freed = freed + item.size
        end
    end
    return removed, freed
end

function Storage:pruneCaches(options)
    options = options or {}
    local removed, freed = 0, 0
    local max_remove = math.max(1, tonumber(options.max_remove or 64) or 64)
    for _, kind in ipairs(PRUNE_ORDER) do
        if removed >= max_remove then break end
        local limits = {}
        for key, value in pairs(PRUNE_LIMITS[kind]) do limits[key] = value end
        limits.max_remove = math.min(limits.max_remove or max_remove, max_remove - removed)
        limits.keep = options.keep
        local kind_removed, kind_freed = self:pruneCacheKind(kind, limits)
        removed = removed + kind_removed
        freed = freed + kind_freed
    end
    -- imports/ 备份与段评配图同样会无限增长，一起挂在这条维护链里裁剪。
    if removed < max_remove then
        local ok, backup_removed, backup_freed = pcall(self.pruneImportedBackups, self,
            { max_remove = math.min(4, max_remove - removed) })
        if ok then
            removed = removed + (tonumber(backup_removed) or 0)
            freed = freed + (tonumber(backup_freed) or 0)
        end
    end
    if removed < max_remove then
        local ok, pic_removed, pic_freed = pcall(self.pruneReviewPics, self,
            { max_remove = math.min(8, max_remove - removed) })
        if ok then
            removed = removed + (tonumber(pic_removed) or 0)
            freed = freed + (tonumber(pic_freed) or 0)
        end
    end
    return removed, freed
end

local function pathSize(path)
    local attrs = lfs.attributes(path)
    if not attrs then return 0 end
    if attrs.mode == "file" then return tonumber(attrs.size or 0) or 0 end
    if attrs.mode ~= "directory" then return 0 end
    local total = 0
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            total = total + pathSize(Util.joinPath(path, entry))
        end
    end
    return total
end

local function directoryBreakdown(path)
    local result, total = {}, 0
    if lfs.attributes(path, "mode") ~= "directory" then return result, total end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            local size = pathSize(Util.joinPath(path, entry))
            result[entry] = size
            total = total + size
        end
    end
    return result, total
end

-- TOC caches are reported separately because they dwarf the chapter files
-- themselves: a 2928-chapter book measured 2.9 MB of toc.lua against 58 KB of
-- downloaded chapters, so "clear downloaded chapters" used to free almost
-- nothing while the real weight sat in the parsed directory.
local function booksBreakdown(path)
    local chapters, toc, metadata = 0, 0, 0
    if lfs.attributes(path, "mode") ~= "directory" then return chapters, toc, metadata end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            local item = Util.joinPath(path, entry)
            local attr = lfs.attributes(item)
            if attr and attr.mode == "directory" then
                local chapter_size = pathSize(Util.joinPath(item, "chapters"))
                local toc_size = pathSize(Util.joinPath(item, "toc.lua"))
                local profile_size = pathSize(Util.joinPath(item, "source-tocs"))
                chapters = chapters + chapter_size
                toc = toc + toc_size + profile_size
                metadata = metadata + math.max(0, pathSize(item) - chapter_size - toc_size - profile_size)
            elseif attr then
                metadata = metadata + (tonumber(attr.size or 0) or 0)
            end
        end
    end
    return chapters, toc, metadata
end

-- These files are the only way to diagnose a failure after the fact, so the
-- log breakdown reports them separately and clearLogs never touches them.
local LOG_KEEP_NAMES = { ["last-error.log"] = true, ["cover-diagnostics.csv"] = true, ["cover-stats.json"] = true }

local function logsBreakdown(path)
    local breakdown, total = directoryBreakdown(path)
    local keep = 0
    for name in pairs(LOG_KEEP_NAMES) do
        keep = keep + (tonumber(breakdown[name] or 0) or 0)
    end
    return total, keep
end

function Storage:getPathSize(path)
    return pathSize(path)
end

function Storage:formatBytes(bytes)
    bytes = tonumber(bytes or 0) or 0
    if bytes < 1024 then return string.format("%d B", bytes) end
    if bytes < 1024 * 1024 then return string.format("%.1f KB", bytes / 1024) end
    if bytes < 1024 * 1024 * 1024 then return string.format("%.1f MB", bytes / (1024 * 1024)) end
    return string.format("%.2f GB", bytes / (1024 * 1024 * 1024))
end

function Storage:getExportManifestPath()
    return Util.joinPath(self.root_dir, "exports.json")
end

-- Exported books may land in a directory this plugin does not own (Kindle's
-- documents root, or any user picked folder). Remember the exact files we
-- wrote so cache maintenance can never delete an unrelated document and so the
-- storage numbers stay honest.
function Storage:listExports()
    local raw = Util.readFile(self:getExportManifestPath())
    if not raw then return {} end
    local ok, data = pcall(rapidjson.decode, raw)
    if not ok or type(data) ~= "table" then return {} end
    local entries = {}
    for _, item in ipairs(data) do
        if type(item) == "table" and type(item.path) == "string" and item.path ~= "" then
            entries[#entries + 1] = { path = item.path, at = tonumber(item.at or 0) or 0 }
        end
    end
    return entries
end

local function writeExportManifest(entries)
    local ok, body = pcall(rapidjson.encode, entries)
    if not ok then return false end
    return Util.writeFile(Storage:getExportManifestPath(), body)
end

function Storage:recordExport(path)
    path = tostring(path or "")
    if path == "" then return false end
    local entries = self:listExports()
    local found
    for _, item in ipairs(entries) do
        if item.path == path then
            item.at = os.time()
            found = true
            break
        end
    end
    if not found then entries[#entries + 1] = { path = path, at = os.time() } end
    while #entries > 500 do table.remove(entries, 1) end
    return writeExportManifest(entries)
end

function Storage:getExportsInfo()
    local entries, total = {}, 0
    for _, item in ipairs(self:listExports()) do
        local attr = lfs.attributes(item.path)
        if attr and attr.mode == "file" then
            entries[#entries + 1] = item
            total = total + (tonumber(attr.size or 0) or 0)
        end
    end
    return entries, total
end

function Storage:clearExports()
    local entries, total = self:getExportsInfo()
    local removed, freed, kept, failures = 0, 0, {}, 0
    for _, item in ipairs(entries) do
        local attr = lfs.attributes(item.path)
        local size = attr and (tonumber(attr.size or 0) or 0) or 0
        if os.remove(item.path) then
            removed = removed + 1
            freed = freed + size
        else
            failures = failures + 1
            kept[#kept + 1] = item
        end
    end
    writeExportManifest(kept)
    return failures == 0, removed, math.min(freed, total), failures
end

function Storage:clearLogs()
    local dir = self:getLogsDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return true, 0, 0 end
    local removed, freed = 0, 0
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." and not LOG_KEEP_NAMES[entry] then
            local path = Util.joinPath(dir, entry)
            local size = pathSize(path)
            local state = Util.removeTreeDetailed(path)
            if #state.failures == 0 then
                removed = removed + 1
                freed = freed + size
            end
        end
    end
    return true, removed, freed
end

function Storage:getStorageStats()
    local cache_kinds, temp_cache = directoryBreakdown(self:getCacheDir())
    local books = self:getPathSize(self:getBooksDir())
    local books_chapters, books_toc, books_metadata = booksBreakdown(self:getBooksDir())
    local covers = self:getPathSize(self:getCoversDir())
    local sources = self:getPathSize(self:getSourcesDir())
    local logs, logs_keep = logsBreakdown(self:getLogsDir())
    local _, exports = self:getExportsInfo()
    local source_stats = self:getSourceStats()
    return {
        cache = temp_cache,
        cache_search = tonumber(cache_kinds.search or 0) or 0,
        cache_bookinfo = tonumber(cache_kinds.bookinfo or 0) or 0,
        cache_toc = tonumber(cache_kinds.toc or 0) or 0,
        cache_images = tonumber(cache_kinds.images or 0) or 0,
        cache_tmp = tonumber(cache_kinds.tmp or 0) or 0,
        cache_http = tonumber(cache_kinds.http or 0) or 0,
        books = books,
        books_chapters = books_chapters,
        books_toc = books_toc,
        books_metadata = books_metadata,
        covers = covers,
        sources = sources,
        logs = logs,
        logs_keep = logs_keep,
        exports = exports,
        backup_count = #self:listSourceBackups(),
        source_count = source_stats.total or 0,
        source_enabled = source_stats.enabled or 0,
        source_supported = source_stats.supported or 0,
        source_unsupported = source_stats.unsupported or 0,
        total = temp_cache + books + covers + sources + logs + exports,
        updated_at = os.time(),
    }
end

local STORAGE_STATS_FIELDS = {
    "cache", "cache_search", "cache_bookinfo", "cache_toc", "cache_images",
    "cache_tmp", "cache_http", "books", "books_chapters", "books_toc", "books_metadata",
    "covers", "sources", "logs", "logs_keep", "exports", "backup_count",
    "source_count", "source_enabled", "source_supported", "source_unsupported", "total",
}

local function normalizedStorageStats(stats)
    if type(stats) ~= "table" then return nil end
    local result = { updated_at = tonumber(stats.updated_at or os.time()) or os.time() }
    for _, field in ipairs(STORAGE_STATS_FIELDS) do
        local value = tonumber(stats[field] or 0)
        if not value or value < 0 then return nil end
        result[field] = math.floor(value)
    end
    return result
end

function Storage:getCachedStorageStats()
    if self._storage_stats_cache then return self._storage_stats_cache end
    local cached = normalizedStorageStats(self:getSettings():readSetting("storage_stats_cache"))
    self._storage_stats_cache = cached
    return cached
end

function Storage:saveCachedStorageStats(stats)
    local normalized = normalizedStorageStats(stats)
    if not normalized then return false, "invalid storage stats" end
    local previous = self:getCachedStorageStats()
    local changed = not previous
    if not changed then
        for _, field in ipairs(STORAGE_STATS_FIELDS) do
            if previous[field] ~= normalized[field] then changed = true; break end
        end
    end
    if changed then
        local settings = self:getSettings()
        settings:saveSetting("storage_stats_cache", normalized)
        local ok, err = self:_flushWithBackup(settings, self:getSettingsPath())
        if not ok then return false, err end
    end
    self._storage_stats_cache = normalized
    return true
end

function Storage:clearCachedStorageStats()
    local settings = self:getSettings()
    settings:delSetting("storage_stats_cache")
    local ok, err = self:_flushWithBackup(settings, self:getSettingsPath())
    if not ok then return false, err end
    self._storage_stats_cache = nil
    return true
end

function Storage:backupImportedSources(raw, original_name)
    if not raw or raw == "" then return nil, "empty source data" end
    local stem = Util.splitext(Util.basename(original_name or "sources.json"))
    stem = Util.slug(stem)
    local filename = string.format("%s-%s.json", stem, os.date("%Y%m%d-%H%M%S"))
    local path = Util.joinPath(self:getImportedSourcesDir(), filename)
    local ok, err = Util.writeFile(path, raw)
    if not ok then return nil, err end
    return path
end

function Storage:listSourceBackups()
    local directory = self:getImportedSourcesDir()
    local result = {}
    if lfs.attributes(directory, "mode") ~= "directory" then return result end
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".." and name:lower():match("%.json$") then
            local path = Util.joinPath(directory, name)
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" then
                result[#result + 1] = {
                    name = name,
                    path = path,
                    size = tonumber(attr.size or 0) or 0,
                    modified = tonumber(attr.modification or 0) or 0,
                }
            end
        end
    end
    table.sort(result, function(left, right)
        if left.modified ~= right.modified then return left.modified > right.modified end
        return tostring(left.name) > tostring(right.name)
    end)
    return result
end

function Storage:getBookDir(book_id)
    return Util.joinPath(self:getBooksDir(), tostring(book_id))
end

function Storage:getBookSettingsPath(book_id)
    return Util.joinPath(self:getBookDir(book_id), "book.lua")
end

function Storage:getInlineResponseBodyPath(book_id)
    return Util.joinPath(self:getBookDir(book_id), "detail-response.body")
end

function Storage:getInlineResponseMetaPath(book_id)
    return Util.joinPath(self:getBookDir(book_id), "detail-response.lua")
end

local function inlineResponseIdentityMatches(meta, book)
    if type(meta) ~= "table" or type(book) ~= "table" then return false end
    if tonumber(meta.version or 0) ~= INLINE_RESPONSE_VERSION then return false end
    if tostring(meta.source_id or "") ~= tostring(book.source_id or "") then return false end
    if tostring(meta.book_url or "") ~= tostring(book.book_url or "") then return false end
    if tostring(meta.response_url or "") == "" or tostring(meta.request_base_url or "") == "" then return false end
    local stored_at = tonumber(meta.stored_at or 0) or 0
    if stored_at <= 0 or os.time() - stored_at > INLINE_RESPONSE_TTL then return false end
    local body_bytes = tonumber(meta.body_bytes or -1) or -1
    return body_bytes > 0 and body_bytes <= INLINE_RESPONSE_MAX_BYTES
end

-- Store only response metadata in LuaSettings and the exact accepted response
-- bytes in a binary sidecar.  This avoids both LuaSettings escaping/encoding
-- changes and accidental propagation into book.lua or the bookshelf summary.
function Storage:saveInlineBookResponse(book, payload)
    if type(book) ~= "table" or not book.id then return false, "book.id is required" end
    payload = payload or {}
    local body = payload.body
    if type(body) ~= "string" or body == "" then return false, "inline response body is empty" end
    if #body > INLINE_RESPONSE_MAX_BYTES then return false, "inline response exceeds HTTP response limit" end
    local source_id = tostring(payload.source_id or book.source_id or "")
    local book_url = tostring(payload.book_url or book.book_url or "")
    local response_url = tostring(payload.response_url or "")
    local request_base_url = tostring(payload.request_base_url or "")
    if source_id == "" or book_url == "" or response_url == "" or request_base_url == "" then
        return false, "inline response identity is incomplete"
    end
    local body_path = self:getInlineResponseBodyPath(book.id)
    local meta_path = self:getInlineResponseMetaPath(book.id)
    local ok, err = Util.writeFile(body_path, body, true)
    if not ok then return false, err end
    local settings = LuaSettings:open(meta_path)
    settings.data = {
        version = INLINE_RESPONSE_VERSION,
        source_id = source_id,
        book_url = book_url,
        response_url = response_url,
        request_base_url = request_base_url,
        content_type = tostring(payload.content_type or "text/html"),
        code = tonumber(payload.code or 200) or 200,
        status = tonumber(payload.status or payload.code or 200) or 200,
        body_bytes = #body,
        stored_at = os.time(),
    }
    local flushed, flush_err = pcall(settings.flush, settings)
    if not flushed then
        os.remove(body_path)
        return false, tostring(flush_err)
    end
    return true
end

function Storage:loadInlineBookResponse(book)
    if type(book) ~= "table" or not book.id then return nil end
    local meta_path = self:getInlineResponseMetaPath(book.id)
    local body_path = self:getInlineResponseBodyPath(book.id)
    if lfs.attributes(meta_path, "mode") ~= "file" or lfs.attributes(body_path, "mode") ~= "file" then
        return nil
    end
    local ok, meta = pcall(function() return LuaSettings:open(meta_path).data end)
    if not ok or not inlineResponseIdentityMatches(meta, book) then
        os.remove(meta_path)
        os.remove(body_path)
        return nil
    end
    local attr = lfs.attributes(body_path)
    if not attr or attr.mode ~= "file" or (tonumber(attr.size or -1) or -1) ~= tonumber(meta.body_bytes) then
        os.remove(meta_path)
        os.remove(body_path)
        return nil
    end
    local body = Util.readFile(body_path, true)
    if type(body) ~= "string" or #body ~= tonumber(meta.body_bytes) or #body > INLINE_RESPONSE_MAX_BYTES then
        os.remove(meta_path)
        os.remove(body_path)
        return nil
    end
    return {
        body = body,
        response_url = tostring(meta.response_url),
        request_base_url = tostring(meta.request_base_url),
        content_type = tostring(meta.content_type or "text/html"),
        code = tonumber(meta.code or 200) or 200,
        status = tonumber(meta.status or meta.code or 200) or 200,
        body_bytes = #body,
    }
end

function Storage:clearInlineBookResponse(book_id)
    if not book_id then return true end
    os.remove(self:getInlineResponseMetaPath(book_id))
    os.remove(self:getInlineResponseBodyPath(book_id))
    return true
end

function Storage:getBookProgressPath(book_id)
    return Util.joinPath(self:getBookDir(book_id), "progress.lua")
end

function Storage:getBookTocPath(book_id)
    return Util.joinPath(self:getBookDir(book_id), "toc.lua")
end

function Storage:getBookProfileTocDir(book_id)
    return Util.joinPath(self:getBookDir(book_id), "source-tocs")
end

function Storage:getBookProfileTocPath(book_id, profile_key)
    return Util.joinPath(self:getBookProfileTocDir(book_id), Util.hashId(tostring(profile_key or "")) .. ".lua")
end

function Storage:getChapterDir(book_id)
    return Util.joinPath(self:getBookDir(book_id), "chapters")
end

--[[--
章节文件名。

有 chapter_id 时用 64 位哈希：32 位只有约 43 亿个值，2000+ 章的书里撞键概率
已经不能忽略，撞了的后果是「翻到 A 章看到 B 章正文」这种静默错误。
没有 id 时退回序号命名（%06d），那本身就是唯一键。
]]--
function Storage:getChapterPath(book_id, chapter_index, chapter_id)
    local filename
    if chapter_id ~= nil and tostring(chapter_id) ~= "" then
        filename = Util.hashId64(tostring(chapter_id)) .. ".txt"
    else
        filename = string.format("%06d.txt", chapter_index)
    end
    return Util.joinPath(self:getChapterDir(book_id), filename)
end

--- 旧版（32 位哈希）章节文件名。只用于「已有下载不要丢」：换名后如果只认新
--- 名字，用户已下载的几千章会全变成「需要重新下载」，旧文件又没人删。
function Storage:getLegacyChapterPath(book_id, chapter_index, chapter_id)
    if chapter_id == nil or tostring(chapter_id) == "" then
        return self:getChapterPath(book_id, chapter_index, chapter_id)
    end
    return Util.joinPath(self:getChapterDir(book_id), Util.hashId(tostring(chapter_id)) .. ".txt")
end

--- 实际存在的章节文件：优先新 64 位名，再退回旧 32 位名。
--- @return string|nil 存在的路径, string 新命名路径
function Storage:findChapterPath(book_id, chapter_index, chapter_id)
    local current = self:getChapterPath(book_id, chapter_index, chapter_id)
    if lfs.attributes(current, "mode") == "file" then return current, current end
    local legacy = self:getLegacyChapterPath(book_id, chapter_index, chapter_id)
    if legacy ~= current and lfs.attributes(legacy, "mode") == "file" then
        return legacy, current
    end
    return nil, current
end

function Storage:getDefaultReaderStyle()
    return {
        body_font = "cfont",
        body_font_index = nil,
        body_font_display_name = "系统默认（简体中文优先）",
        body_font_size = 27,
        title_font = "cfont",
        title_font_index = nil,
        title_font_display_name = "系统默认（简体中文优先）",
        title_font_size = 34,
        title_bold = true,
        -- These values are legacy-compatible style fields. Paginator derives
        -- the final opening gaps from screen height, while the version marker
        -- lets existing installations leave the old 44/54 opening behind.
        title_margin_top = 66,
        title_margin_bottom = 150,
        layout_version = READER_LAYOUT_VERSION,
        margin_left = 28,
        margin_right = 28,
        -- User-facing vertical margins (上下边距). Paginator insets the
        -- reading area by these values; margin_left/margin_right form the
        -- horizontal reading margins. 12/12 matches the historical chrome
        -- gaps so existing readers keep their geometry by default.
        margin_top = 12,
        margin_bottom = 12,
        line_spacing = 0.28,
        paragraph_spacing = 10,
        -- 段评（番茄 / 七猫 / QQ阅读章节的段落评论气泡）。默认关闭：只在排版菜单里显式打开。
        para_review_enabled = false,
        indent = true,
        text_align = "left",
        -- 旧字段，仅保留兼容。
        body_bold = false,
        -- 字重沿用 0~5.5 刻度 / 0.25；旧 0-3 四档视觉不变
        -- （正常 / 微粗 / 中粗 / 加粗，见 Leko/FontWeight.lua）。
        body_weight = 0,
        -- 夜间模式: dark background with light text.
        night_mode = false,
        show_header = true,
        show_footer = true,
        -- 状态栏细分开关：对应「阅读状态栏」设置里的各项。
        -- 总开关 show_header / show_footer 之上，逐项控制页眉页脚里的元素；
        -- 默认全开，保持既有用户的画面不变。
        show_title = true,      -- 页眉左上章节名
        show_time = true,       -- 页脚左下时钟
        show_battery = true,    -- 页眉右上电量
        show_wifi = true,       -- 页眉右上 Wi-Fi
        show_page = true,       -- 页脚右侧页码与全书进度
        status_minute_refresh = true, -- 时钟每分钟自动刷新
        chapter_new_page = true,
        -- 翻页动画开关已改由 KOReader 全局 swipe_animations 控制（见 ReaderView），
        -- 不再有 leko 自己的档位；旧的 page_transition_enabled / page_animation_speed
        -- 配置键即使残留也不再被读取。
        -- 全刷节奏同样交给 KOReader 的 full_refresh_count（设置里的「全刷页数」）：
        -- leko 翻页只发不带 region 的 partial，不另设全刷开关。
    }
end

function Storage:getReaderStyle()
    local saved = self:getSettings():readSetting("reader_style") or {}
    local style = self:getDefaultReaderStyle()
    for key, value in pairs(saved) do style[key] = value end
    -- 旧字段一律清掉，避免旧粗体存档残留。
    style.body_bold = false
    -- 字重沿用 0~5.5 / 0.25 连续刻度：吸附到刻度但不取整到旧四档，
    -- 否则用户设的 1.75 会在每次打开时被读成 2。
    local ok_weight, FontWeight = pcall(require, "Leko/FontWeight")
    if ok_weight then
        style.body_weight = FontWeight.clamp(style.body_weight or 0)
    else
        style.body_weight = tonumber(style.body_weight) or 0
    end
    -- 0.15.19 persisted the old fixed 44/54 chapter-opening gaps. Migrate
    -- only those title fields; never touch the user's font, horizontal
    -- reading margins, line spacing or indentation preference.
    if (tonumber(saved.layout_version or 0) or 0) < READER_LAYOUT_VERSION then
        style.title_margin_top = self:getDefaultReaderStyle().title_margin_top
        style.title_margin_bottom = self:getDefaultReaderStyle().title_margin_bottom
        style.layout_version = READER_LAYOUT_VERSION
        self:getSettings():saveSetting("reader_style", style)
        self:_flushWithBackup(self:getSettings(), self.settings_path)
    end
    return style
end

function Storage:saveReaderStyle(style)
    self:getSettings():saveSetting("reader_style", style)
    return self:_flushWithBackup(self:getSettings(), self.settings_path)
end

-- 「保存为默认排版」用的独立快照。reader_style 是正在用的排版，每次调滑块
-- 都会被 applyStyleChange 覆盖，不能当默认；这里单独存一份，恢复时读它。
function Storage:saveDefaultReaderStyle(style)
    self:getSettings():saveSetting("default_reader_style", style)
    return self:_flushWithBackup(self:getSettings(), self.settings_path)
end

-- 返回用户保存过的默认排版；没保存过返回 nil，调用方回退出厂默认。
function Storage:getSavedDefaultReaderStyle()
    return self:getSettings():readSetting("default_reader_style")
end

function Storage:saveBookProgress(book)
    if not book or not book.id then return false, "book.id is required" end
    Util.mkdirp(self:getBookDir(book.id))
    local progress_settings = LuaSettings:open(self:getBookProgressPath(book.id))
    local position = Util.positionCopy(book.position)
    progress_settings.data = {
        -- Keep the nested shape used by 0.15.39, while mirroring the cursor
        -- fields at the top level for recovery from early progress files.
        format_version = 2,
        position = position,
        chapter = position.chapter,
        chapter_id = position.chapter_id,
        paragraph = position.paragraph,
        char = position.char,
        last_read_at = tonumber(book.last_read_at or os.time()) or os.time(),
    }
    return self:_flushWithBackup(progress_settings, self:getBookProgressPath(book.id))
end

local function validProgressData(data)
    if type(data) ~= "table" then return false end
    local position = data.position
    if type(position) ~= "table" then position = data end
    return position.chapter ~= nil or position.chapter_index ~= nil
        or position.paragraph ~= nil or position.paragraph_index ~= nil
        or position.char ~= nil or position.char_index ~= nil
end

function Storage:loadBookProgress(book_id)
    local path = self:getBookProgressPath(book_id)
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    self:_restoreBackupFile(path, validProgressData)
    local settings = LuaSettings:open(path)
    local data = settings.data
    if not validProgressData(data) then return nil end
    local raw_position = data.position
    if type(raw_position) ~= "table" then raw_position = data end
    local position = {
        chapter = raw_position.chapter or raw_position.chapter_index,
        chapter_id = raw_position.chapter_id or raw_position.chapterId,
        paragraph = raw_position.paragraph or raw_position.paragraph_index,
        char = raw_position.char or raw_position.char_index,
    }
    return {
        position = Util.positionCopy(position),
        last_read_at = tonumber(data.last_read_at or 0) or 0,
    }
end

-- Chapter descriptors carry runtime-only fields.  _raw_url is a verbatim copy
-- of `url` on every source measured so far (2928/2928 chapters identical), and
-- _request_base_url is rebuilt from the book/source on the next parse.  Keeping
-- them on disk doubled the TOC payload, so they are stripped on write and
-- rehydrated on read.  _toc_reuse_key / _toc_item_key / _deferred_url are NOT
-- stripped: they drive TOC reuse and next-chapter resolution, and losing them
-- would rehash chapter ids and invalidate downloaded chapter files.
local TOC_STRIP_WHEN_DUPLICATE = { _raw_url = true }
local TOC_STRIP_ALWAYS = { _request_base_url = true }

local function stripTocTransients(chapters)
    if type(chapters) ~= "table" then return chapters end
    local copy = {}
    for index, chapter in ipairs(chapters) do
        if type(chapter) ~= "table" then
            copy[index] = chapter
        else
            local item = {}
            for key, value in pairs(chapter) do
                if TOC_STRIP_ALWAYS[key] then
                    -- dropped unconditionally
                elseif TOC_STRIP_WHEN_DUPLICATE[key] and value == chapter.url then
                    -- identical to a field we keep; rehydrated on load
                else
                    item[key] = value
                end
            end
            copy[index] = item
        end
    end
    return copy
end

local function hydrateTocTransients(chapters)
    if type(chapters) ~= "table" then return chapters end
    for _, chapter in ipairs(chapters) do
        if type(chapter) == "table" and chapter._raw_url == nil and chapter.url ~= nil then
            chapter._raw_url = chapter.url
        end
    end
    return chapters
end

function Storage:saveBookToc(book)
    if not book or not book.id then return false, "book.id is required" end
    Util.mkdirp(self:getBookDir(book.id))
    local chapters = book.chapters or {}
    local settings = LuaSettings:open(self:getBookTocPath(book.id))
    settings.data = {
        chapters = stripTocTransients(chapters),
        updated_at = os.time(),
        -- Chapter descriptors embed the source's chapter identity.  When that
        -- encoding changes (v5 -> v6 sing/item_id/content_md5), an old cache
        -- replays identities the backend now rejects, so tag the file and drop
        -- mismatches on load.
        toc_format = self.TOC_FORMAT,
    }
    local ok, err = self:_flushWithBackup(settings, self:getBookTocPath(book.id))
    if not ok then return false, err end
    book.chapter_count = #chapters
    book.toc_ready = #chapters > 0
    book._toc_dirty = false
    return true
end

function Storage:loadBookToc(book_id)
    local path = self:getBookTocPath(book_id)
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local data = LuaSettings:open(path).data or {}
    if type(data.chapters) ~= "table" then return nil end
    if tonumber(data.toc_format) ~= self.TOC_FORMAT then return nil end
    return hydrateTocTransients(data.chapters)
end

function Storage:saveBookProfileToc(book_id, profile_key, chapters)
    if not book_id or not profile_key or type(chapters) ~= "table" then return false end
    Util.mkdirp(self:getBookProfileTocDir(book_id))
    local settings = LuaSettings:open(self:getBookProfileTocPath(book_id, profile_key))
    settings.data = { chapters = stripTocTransients(chapters), updated_at = os.time(), toc_format = self.TOC_FORMAT }
    return self:_flushWithBackup(settings, self:getBookProfileTocPath(book_id, profile_key))
end

function Storage:loadBookProfileToc(book_id, profile_key)
    local path = self:getBookProfileTocPath(book_id, profile_key)
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local data = LuaSettings:open(path).data or {}
    if tonumber(data.toc_format) ~= self.TOC_FORMAT then return nil end
    if type(data.chapters) ~= "table" then return nil end
    return hydrateTocTransients(data.chapters)
end

function Storage:listBooks()
    local settings = self:getSettings()
    local library = settings:readSetting("library") or {}
    local books = {}
    local repaired_summary = false
    for _, summary in pairs(library) do
        local item = {}
        for key, value in pairs(summary) do item[key] = value end
        local metadata_path = item.id and self:getBookSettingsPath(item.id) or nil
        if metadata_path and lfs.attributes(metadata_path, "mode") == "file" then
            local metadata = LuaSettings:open(metadata_path).data or {}
            if reconcileCoverState(item, metadata, true) then
                for _, field in ipairs(COVER_STATE_FIELDS) do summary[field] = item[field] end
                repaired_summary = true
            elseif coverStateDiffers(summary, metadata) then
                -- The shelf summary is newer (most commonly a deliberate
                -- clear). Keep the book metadata from resurrecting that old
                -- cover on the next restart.
                writeCoverState(metadata_path, item, self)
            end
        end
        local progress = item.id and self:loadBookProgress(item.id) or nil
        if progress then
            item.position = progress.position
            item.last_read_at = progress.last_read_at
        end
        if sanitizeBookPresentation(item) then
            for _, field in ipairs(BOOK_PRESENTATION_FIELDS) do summary[field] = item[field] end
            repaired_summary = true
        end
        table.insert(books, item)
    end
    if repaired_summary then
        settings:saveSetting("library", library)
        self:_flushWithBackup(settings, self:getSettingsPath())
    end
    table.sort(books, function(a, b)
        local a_time = tonumber(a.last_read_at or a.updated_at or 0)
        local b_time = tonumber(b.last_read_at or b.updated_at or 0)
        if a_time == b_time then return tostring(a.title) < tostring(b.title) end
        return a_time > b_time
    end)
    return books
end

function Storage:getBookSummary(book_id)
    local library = self:getSettings():readSetting("library") or {}
    local summary = library[book_id]
    if summary then sanitizeBookPresentation(summary) end
    return summary
end

function Storage:makeBookSummary(book)
    local intro = truncatePresentation(book.intro)
    return {
        id = book.id,
        title = book.title or "未命名",
        author = book.author or "",
        source_id = book.source_id,
        source_name = book.source_name,
        cover = safeCoverDescriptor(book.cover),
        content_cover = safeCoverDescriptor(book.content_cover),
        cover_path = book.cover_path,
        manual_cover = book.manual_cover,
        selected_cover_url = safeCoverDescriptor(book.selected_cover_url),
        cover_source_id = book.cover_source_id,
        cover_source_name = book.cover_source_name,
        cover_source_record = book.cover_source_record,
        cover_book_url = book.cover_book_url,
        cover_variables = book.cover_variables,
        cover_updated_at = book.cover_updated_at,
        intro = intro,
        chapter_count = tonumber(book.chapter_count) or #(book.chapters or {}),
        position = Util.positionCopy(book.position),
        updated_at = book.updated_at or os.time(),
        last_read_at = book.last_read_at or 0,
        toc_checked_at = tonumber(book.toc_checked_at or 0) or 0,
        toc_check_attempted_at = tonumber(book.toc_check_attempted_at or 0) or 0,
        toc_update_count = tonumber(book.toc_update_count or 0) or 0,
        toc_update_latest_title = book.toc_update_latest_title,
        toc_check_status = book.toc_check_status,
        toc_check_error = book.toc_check_error,
    }
end

function Storage:saveBookSummary(book)
    local settings = self:getSettings()
    local library = settings:readSetting("library") or {}
    library[book.id] = self:makeBookSummary(book)
    settings:saveSetting("library", library)
    return self:_flushWithBackup(settings, self:getSettingsPath())
end

function Storage:isInLibrary(book_id)
    return self:getBookSummary(book_id) ~= nil
end

function Storage:addBookToLibrary(book)
    if not book or not book.id then return nil, "invalid book" end
    book.in_library = true
    book.not_shelf = false
    book.added_at = book.added_at or os.time()
    book.updated_at = os.time()
    local ok, err = self:saveBook(book, { force_summary = true })
    if not ok then return nil, err end
    return book
end

function Storage:removeBookFromLibrary(book_id, keep_files)
    local settings = self:getSettings()
    local library = settings:readSetting("library") or {}
    library[book_id] = nil
    settings:saveSetting("library", library)
    local flushed, flush_err = self:_flushWithBackup(settings, self:getSettingsPath())
    if not flushed then return false, flush_err end
    if keep_files then
        local book = self:loadBook(book_id)
        if book then
            book.in_library = false
            book.not_shelf = true
            return self:saveBook(book)
        end
        return true
    end
    return self:deleteBook(book_id)
end

function Storage:saveBook(book, options)
    assert(type(book) == "table" and book.id, "book.id is required")
    options = options or {}
    local existing_summary = self:getBookSummary(book.id)
    if existing_summary then
        -- Preserve a cover that only exists in the summary while an older
        -- book.lua is being rewritten by a source/content operation.
        reconcileCoverState(book, existing_summary, false)
    end
    sanitizeBookPresentation(book)
    Util.mkdirp(self:getBookDir(book.id))
    Util.mkdirp(self:getChapterDir(book.id))

    local toc_path = self:getBookTocPath(book.id)
    if options.save_toc ~= false and (options.force_toc or book._toc_dirty == true or lfs.attributes(toc_path, "mode") ~= "file") then
        local ok, err = self:saveBookToc(book)
        if not ok then return false, "cannot save TOC: " .. tostring(err) end
    end

    -- Keep book.lua lightweight. Large chapter arrays live in toc.lua; cached
    -- source profiles keep only a small toc_ref and use source-tocs/ when needed.
    local payload = {}
    for key, value in pairs(book) do
        -- Response bodies are stage hand-off data, never book metadata.  The
        -- dedicated binary sidecar above is the only persistent home for
        -- detail/toc HTML and its response identity.
        if key ~= "chapters" and key ~= "_toc_dirty" and key ~= "_transient_trial"
                and key ~= "toc_html" and key ~= "info_html"
                and key ~= "_detail_response_url" and key ~= "_detail_request_base_url"
                and key ~= "_detail_base_url" and key ~= "_detail_content_type"
                and key ~= "_detail_code" and key ~= "_detail_status"
                and key ~= "_toc_html_response_url" and key ~= "_toc_html_request_base_url"
                and key ~= "_toc_html_content_type" then
            payload[key] = value
        end
    end
    local chapter_count = #(book.chapters or {})
    if chapter_count > 0 then
        payload.chapter_count = chapter_count
        payload.toc_ready = true
    else
        payload.chapter_count = tonumber(payload.chapter_count or 0) or 0
    end
    if type(payload.content_source_profiles) == "table" then
        local profiles = {}
        for profile_key, profile in pairs(payload.content_source_profiles) do
            if type(profile) == "table" then
                local compact = {}
                for key, value in pairs(profile) do
                    if key ~= "chapters" then compact[key] = value end
                end
                compact.toc_ref = compact.toc_ref or tostring(profile_key)
                profiles[profile_key] = compact
                if options.save_toc ~= false and type(profile.chapters) == "table" then
                    local profile_ok, profile_err = self:saveBookProfileToc(book.id, profile_key, profile.chapters)
                    if not profile_ok then
                        return false, "cannot save source TOC " .. tostring(profile_key) .. ": " .. tostring(profile_err)
                    end
                    profile.chapters = nil
                    profile.toc_ref = compact.toc_ref
                end
            end
        end
        payload.content_source_profiles = profiles
    end

    local book_settings = LuaSettings:open(self:getBookSettingsPath(book.id))
    book_settings.data = payload
    local book_ok, book_err = self:_flushWithBackup(book_settings, self:getBookSettingsPath(book.id))
    if not book_ok then return false, book_err end
    if options.save_progress ~= false then
        local progress_ok, progress_err = self:saveBookProgress(book)
        if not progress_ok then return false, progress_err end
    end
    if not options.skip_summary and (options.force_summary or (book.in_library ~= false and book.not_shelf ~= true)) then
        book.in_library = true
        book.not_shelf = false
        local summary_ok, summary_err = self:saveBookSummary(book)
        if not summary_ok then return false, summary_err end
    end
    return true
end

function Storage:loadBook(book_id, options)
    options = options or {}
    local path = self:getBookSettingsPath(book_id)
    if lfs.attributes(path, "mode") ~= "file" then return nil, "book metadata not found" end
    -- book.lua 写坏时先试 .bak；没有可用备份才按损坏处理，绝不把空表当书。
    self:_restoreBackupFile(path, function(data)
        return type(data) == "table" and data.id ~= nil
    end)
    local settings = LuaSettings:open(path)
    local book = settings.data or {}
    if not book.id then return nil, "invalid book metadata" end
    local summary = self:getBookSummary(book_id)
    if summary then
        local metadata_before = {}
        for _, field in ipairs(COVER_STATE_FIELDS) do metadata_before[field] = book[field] end
        reconcileCoverState(book, summary, false)
        local summary_is_authoritative = coverStateDiffers(metadata_before, book)
        if summary_is_authoritative then
            -- The summary was newer. Repair book.lua so future content/source
            -- saves cannot reintroduce the stale cover state.
            writeCoverState(path, book, self)
        elseif coverStateDiffers(summary, book) then
            -- book.lua was newer. Repair the shelf row before any UI rebuild.
            pcall(self.saveBookSummary, self, book)
        end
    end
    if options.load_toc == false then
        -- Detail/list pages need only lightweight metadata. Avoid materialising a
        -- multi-thousand-chapter TOC in the KOReader UI process until the user
        -- explicitly opens the TOC or starts reading.
        book.chapters = {}
        book.chapter_count = tonumber(book.chapter_count or 0) or 0
    else
        book.chapters = self:loadBookToc(book_id) or {}
        book.chapter_count = #book.chapters
        book.toc_ready = #book.chapters > 0
    end
    local progress = self:loadBookProgress(book_id)
    if progress then
        book.position = progress.position
        book.last_read_at = progress.last_read_at
    else
        book.position = Util.positionCopy(book.position)
    end
    sanitizeBookPresentation(book)
    return book
end

--[[--
把 id 当路径段用之前先过一遍。

deleteBook("") 会把整个 books/ 删掉：Util.joinPath 会跳过空段，
joinPath("…/books", "") 直接返回 "…/books" 本身，removeTree 于是搬走了整个书库。
调用方目前都传有效 id，但这种「一行空值抹掉全部数据」的入口不该靠调用方自觉。
]]--
local function isSafeSegment(value)
    if type(value) ~= "string" and type(value) ~= "number" then return false end
    local text = tostring(value)
    if text == "" or text == "." or text == ".." then return false end
    if text:find("[/\\]") then return false end
    if text:find("%c") then return false end
    return true
end

Storage.isSafeSegment = isSafeSegment

function Storage:deleteBook(book_id)
    if not isSafeSegment(book_id) then return false, "invalid book id" end
    local book = self:loadBook(book_id)
    self:clearInlineBookResponse(book_id)
    local settings = self:getSettings()
    local library = settings:readSetting("library") or {}
    library[book_id] = nil
    settings:saveSetting("library", library)
    local flushed, flush_err = self:_flushWithBackup(settings, self:getSettingsPath())
    if not flushed then return false, flush_err end
    if book and book.cover_path then os.remove(book.cover_path) end
    return Util.removeTree(self:getBookDir(book_id))
end

-- All book data directories under books/, including entries that were
-- removed from the shelf with keep_files (their dirs stay on disk).
function Storage:listBookDataIds()
    local ids = {}
    local root = self:getBooksDir()
    if lfs.attributes(root, "mode") ~= "directory" then return ids end
    for entry in lfs.dir(root) do
        if entry ~= "." and entry ~= ".."
                and lfs.attributes(Util.joinPath(root, entry), "mode") == "directory" then
            ids[#ids + 1] = entry
        end
    end
    table.sort(ids)
    return ids
end

-- Delete one book's downloaded chapter files only. Metadata, TOC, reading
-- progress and covers stay; downloads are self-healing because chapter
-- presence is always verified against the file system before a read.
function Storage:clearBookChapters(book_id)
    return Util.removeTree(self:getChapterDir(book_id))
end

function Storage:clearAllBookChapters()
    local ids = self:listBookDataIds()
    for _, id in ipairs(ids) do
        Util.removeTree(self:getChapterDir(id))
    end
    return #ids
end

-- Drop one book's parsed TOC caches.  Reading progress lives in progress.lua
-- and shelf metadata in book.lua; both are untouched.  The cost is that the
-- next open must re-parse the directory online, so an offline reader cannot
-- open a book until it is connected again.
function Storage:clearBookTocs(book_id, state)
    state = state or { files = 0, dirs = 0, failures = {} }
    Util.removeTreeDetailed(self:getBookTocPath(book_id), state)
    Util.removeTreeDetailed(self:getBookProfileTocDir(book_id), state)
    return state
end

function Storage:clearAllBookTocs()
    local ids = self:listBookDataIds()
    local state = { files = 0, dirs = 0, failures = {} }
    for _, id in ipairs(ids) do
        self:clearBookTocs(id, state)
    end
    return #ids, state.files, #state.failures
end

function Storage:getCoverPath(book_id, extension)
    extension = tostring(extension or "jpg"):lower():gsub("[^%w]", "")
    if extension == "jpeg" then extension = "jpg" end
    if extension == "" then extension = "jpg" end
    return Util.joinPath(self:getCoversDir(), tostring(book_id) .. "." .. extension)
end

function Storage:cleanupTrials(max_age)
    max_age = tonumber(max_age) or (7 * 24 * 60 * 60)
    local now = os.time()
    local library = self:getSettings():readSetting("library") or {}
    local root = self:getBooksDir()
    if lfs.attributes(root, "mode") ~= "directory" then return 0 end
    local removed = 0
    for entry in lfs.dir(root) do
        if entry ~= "." and entry ~= ".." and not library[entry] then
            local book = self:loadBook(entry)
            if book and (book.not_shelf == true or book.in_library == false) then
                local created = tonumber(book.trial_created_at or book.updated_at or book.created_at or 0) or 0
                if created > 0 and now - created > max_age then
                    self:deleteBook(entry)
                    removed = removed + 1
                end
            end
        end
    end
    return removed
end

function Storage:saveChapter(book, chapter_index, content, options)
    options = options or {}
    local chapter = book.chapters and book.chapters[chapter_index]
    if not chapter then return false, "chapter not found" end
    local path = self:getChapterPath(book.id, chapter_index, chapter.id)
    local previous_content = Util.readFile(path, true)
    local ok, err = Util.writeFile(path, Util.normalizeText(content))
    if not ok then
        -- Keep a usable old chapter if a replacement write fails midway.
        if previous_content ~= nil then pcall(Util.writeFile, path, previous_content, true) end
        return false, err
    end
    chapter.path = path
    chapter.downloaded = true
    chapter.updated_at = os.time()
    book.updated_at = os.time()
    -- The deterministic chapter file is the source of truth for download state.
    -- Do not rewrite book.lua/toc.lua after every chapter download.
    if options.persist_metadata == true then
        local ok, err = self:saveBook(book, { skip_summary = true, save_progress = false, save_toc = false })
        if not ok then return false, err end
    end
    return true, path
end

function Storage:loadChapter(book, chapter_index)
    local chapter = book.chapters and book.chapters[chapter_index]
    if not chapter then return nil, "chapter not found" end
    local path = chapter.path or self:getChapterPath(book.id, chapter_index, chapter.id)
    local content, err = Util.readFile(path)
    if not content then
        -- 旧版用 32 位哈希命名章节文件，升级后新名字那头是空的。退回旧名找一次：
        -- 找到就读出来，用户已下载的几千章不至于一次性「消失」。
        local legacy = self:getLegacyChapterPath(book.id, chapter_index, chapter.id)
        if legacy ~= path then
            content = Util.readFile(legacy)
            if content then chapter.path = legacy end
        end
    end
    if not content then return nil, err end
    return Util.normalizeText(content)
end

function Storage:listSources()
    local sources = self:getSourceSettings():readSetting("sources") or {}
    local overrides = self:listSourceOverrides()
    local result = {}
    for _, source in pairs(sources) do
        local resolved = self:applySourceOverride(source, overrides)
        if resolved then table.insert(result, resolved) end
    end
    table.sort(result, function(a, b)
        local ar = tonumber(a.capability_score or 0) or 0
        local br = tonumber(b.capability_score or 0) or 0
        if ar ~= br then return ar > br end
        local aw, bw = tonumber(a.weight or (a.raw and a.raw.weight) or 0) or 0, tonumber(b.weight or (b.raw and b.raw.weight) or 0) or 0
        if aw ~= bw then return aw > bw end
        local ao, bo = tonumber(a.custom_order or (a.raw and a.raw.customOrder) or 999999) or 999999, tonumber(b.custom_order or (b.raw and b.raw.customOrder) or 999999) or 999999
        if ao ~= bo then return ao < bo end
        return tostring(a.name) < tostring(b.name)
    end)
    return result
end

function Storage:getSourceCount()
    if not self:isSourceCatalogReady() then return 0 end
    local overrides = self:listSourceOverrides()
    local count = 0
    for _, source in ipairs(self._source_catalog_cache.sources or {}) do
        local override = overrides[tostring(source.id or "")]
        if type(override) ~= "table" or override.deleted ~= true then count = count + 1 end
    end
    return count
end

function Storage:getSourceStats()
    local stats = { total = 0, enabled = 0, supported = 0, unsupported = 0, capabilities = {} }
    if not self:isSourceCatalogReady() then return stats end
    local overrides = self:listSourceOverrides()
    for _, source in ipairs(self._source_catalog_cache.sources or {}) do
        local override = overrides[tostring(source.id or "")]
        if type(override) ~= "table" or override.deleted ~= true then
            stats.total = stats.total + 1
            local enabled = type(override) == "table" and override.enabled or nil
            if enabled == nil then enabled = source.enabled ~= false end
            if enabled == true then stats.enabled = stats.enabled + 1 end
            if source.searchable ~= false and source.supported ~= false then
                stats.supported = stats.supported + 1
            else
                stats.unsupported = stats.unsupported + 1
            end
            local capability = source.capability_profile or "基础规则"
            stats.capabilities[capability] = (stats.capabilities[capability] or 0) + 1
        end
    end
    return stats
end

local function restoreRuntimeRulesFromBackups(storage, sources, LegadoSource)
    local directory = storage:getImportedSourcesDir()
    if lfs.attributes(directory, "mode") ~= "directory" then return 0 end
    local files = {}
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".." and name:lower():match("%.json$") then
            local path = Util.joinPath(directory, name)
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" then files[#files + 1] = { path = path, modified = tonumber(attr.modification or 0) or 0, size = tonumber(attr.size or 0) or 0 } end
        end
    end
    table.sort(files, function(a, b) return a.modified > b.modified end)
    local restored, inspected_bytes = 0, 0
    for index = 1, math.min(#files, 6) do
        local file = files[index]
        if file.size <= 12 * 1024 * 1024 and inspected_bytes + file.size <= 24 * 1024 * 1024 then
            inspected_bytes = inspected_bytes + file.size
            local raw = Util.readFile(file.path)
            local ok, decoded = pcall(rapidjson.decode, tostring(raw or ""):gsub("^\239\187\191", ""))
            if ok and type(decoded) == "table" then
                if decoded.bookSourceName or decoded.searchUrl then decoded = { decoded } end
                for _, item in ipairs(decoded) do
                    if type(item) == "table" then
                        local normalized = LegadoSource:normalize(item)
                        local previous = normalized and sources[normalized.id]
                        if type(previous) == "table" then
                            normalized.enabled = previous.enabled ~= false
                            normalized.cookies = previous.cookies or normalized.cookies
                            normalized.variables = previous.variables or normalized.variables
                            normalized.login_header = previous.login_header
                            normalized.login_info = previous.login_info
                            sources[normalized.id] = normalized
                            restored = restored + 1
                        end
                    end
                end
            end
        end
    end
    return restored
end

function Storage:refreshSourceCompatibility(force)
    local LegadoSource = require("Leko/LegadoSource")
    if not force and self:isSourceCatalogReady() then
        local catalog = self._source_catalog_cache
        if not catalog then
            local ok, data = pcall(function() return LuaSettings:open(self:getSourceCatalogPath()).data end)
            if ok and type(data) == "table" then catalog = data end
        end
        if tonumber(catalog and catalog.source_compatibility_version or 0) >= (Version.compatibility_version or 6) then return 0 end
    end
    local settings = self:getSourceSettings()
    local version = tonumber(settings:readSetting("source_compatibility_version") or 0) or 0
    if not force and version >= (Version.compatibility_version or 6) then return 0 end
    local sources = settings:readSetting("sources") or {}
    local changed = restoreRuntimeRulesFromBackups(self, sources, LegadoSource)
    for source_id, source in pairs(sources) do
        if type(source) == "table" then
            source.id = source.id or source_id
            source.enabled = source.enabled ~= false
            sources[source_id] = LegadoSource:refreshCompatibility(source)
            changed = changed + 1
        end
    end
    settings:saveSetting("sources", sources)
    settings:saveSetting("source_compatibility_version", Version.compatibility_version or 6)
    local flushed, flush_err = self:_flushWithBackup(settings, self.source_settings_path)
    if not flushed then return nil, flush_err end
    self:invalidateSourceCatalog()
    return changed
end

function Storage:hydrateSourceRuntime(source)
    if not source or not source.id then return source end
    local path = self:getSourceRuntimePath(source.id)
    if lfs.attributes(path, "mode") ~= "file" then return source end
    local runtime = LuaSettings:open(path).data or {}
    if type(runtime.cookies) == "table" then source.cookies = runtime.cookies end
    if type(runtime.variables) == "table" then source.variables = runtime.variables end
    if type(runtime.login_info) == "table" then source.login_info = runtime.login_info end
    if runtime.login_header ~= nil then source.login_header = runtime.login_header end
    if type(runtime.action_capability_cache) == "table" then
        source.action_capability_cache = runtime.action_capability_cache
    end
    local payload = sourceRuntimePayload(source)
    self._runtime_source_signatures[tostring(source.id)] = stableStateSignature(payload)
    return source
end

function Storage:saveSourceRuntime(source)
    if not source or not source.id then return false, "source.id is required" end
    local source_id = tostring(source.id)
    local payload = sourceRuntimePayload(source)
    local signature = stableStateSignature(payload)
    if self._runtime_source_signatures[source_id] == signature then return true end
    Util.mkdirp(self:getRuntimeSourcesDir())
    local settings = LuaSettings:open(self:getSourceRuntimePath(source.id))
    payload.updated_at = os.time()
    settings.data = payload
    -- 运行时文件存 Cookie / 变量 / 书山令牌：写坏了等于掉登录态。
    local ok, err = self:_flushWithBackup(settings, self:getSourceRuntimePath(source.id))
    if not ok then
        -- 不记录已提交签名；下一次即使状态没有变化也必须重试。
        return false, err
    end
    self._runtime_source_signatures[source_id] = signature
    return true
end

function Storage:getSource(source_id)
    source_id = tostring(source_id or "")
    if source_id == "" then return nil end
    local source
    if self:isSourceCatalogReady() then
        if not self._source_catalog_cache then
            local ok, data = pcall(function() return LuaSettings:open(self:getSourceCatalogPath()).data end)
            if ok and type(data) == "table" then
                self._source_catalog_cache = data
                self._source_catalog_map = buildSourceCatalogMap(data)
            end
        end
        local summary = self._source_catalog_map and self._source_catalog_map[source_id]
        if summary then
            local records_path = self:getSourceCatalogRecordsPath()
            if records_path then
                source = self:readSourceRecord(records_path, summary.record_offset,
                    summary.record_length, source_id, false)
            end
        end
    end
    if type(source) ~= "table" or not source.id then
        local sources = self:getSourceSettings():readSetting("sources") or {}
        source = sources[source_id]
    end
    source = self:applySourceOverride(source)
    return self:hydrateSourceRuntime(source)
end

--[[--
书源 id 去名称化的一次性迁移。

LegadoSource:normalize 的 id 从 hashId(key .. "\n" .. name) 改成了 hashId(key)。
已装过旧版的设备上，settings 里的源、书架 book.source_id、书源覆盖/健康记录、
运行时文件全挂在旧 id 下；不迁移就会出现「重新导入后同一 URL 两条源，旧书打开
报书源不存在」。

只在启动时跑一次（有版本号守着），逐个源判断：id 只由 source_key 决定，所以
「旧 id ≠ hashId(key)」就是需要迁移的源。任何必要步骤失败都不标记完成 ——
下次启动继续重试，不能让书架或登录态在一次部分写入后永久停留在旧 id。
]]--
local SOURCE_ID_MIGRATION_KEY = "source_id_migration_version"
local SOURCE_ID_MIGRATION_VERSION = 1

function Storage:migrateSourceIds()
    local settings = self:getSourceSettings()
    local now_version = tonumber(settings:readSetting(SOURCE_ID_MIGRATION_KEY) or 0) or 0
    if now_version >= SOURCE_ID_MIGRATION_VERSION then return 0, 0 end

    local sources = settings:readSetting("sources") or {}
    -- 迁移结果写在副本里：失败时内存中的 settings 不能被改成半新半旧，
    -- 否则之后任意一次无关保存都会把未完成的 id 落盘。
    local migrated = shallowCopy(sources)
    local remapped = {}
    local moved = 0

    -- 先收集再改：直接 pairs(sources) 里边遍历边增删，Lua 的 next 行为未定义。
    local tasks = {}
    for old_id, source in pairs(sources) do
        if type(source) == "table" then
            local key = tostring(source.source_key or source.base_url or "")
            local name = tostring(source.name or "")
            local new_id
            if key ~= "" then
                new_id = Util.hashId(key)
            elseif name ~= "" then
                -- 与 LegadoSource:normalize 的空 key 回退保持一致。
                new_id = Util.hashId("name:" .. name)
            end
            if new_id and tostring(old_id) ~= new_id then
                tasks[#tasks + 1] = {
                    old_id = tostring(old_id), new_id = new_id, source = source,
                }
            end
        end
    end

    for _, task in ipairs(tasks) do
        local old_id, new_id, source = task.old_id, task.new_id, task.source
        local existing = migrated[new_id]
        if existing == nil then
            -- 克隆后再改 id：settings 里原有的记录必须保持原样，
            -- 否则迁移失败时内存里已经是一条 id 与 key 不一致的源。
            local record = shallowCopy(source)
            record.id = new_id
            migrated[new_id] = record
            migrated[old_id] = nil
            remapped[old_id] = new_id
            moved = moved + 1
        elseif existing ~= source then
            -- 新 id 已经存在（欢迎书重播 / 用户先导入了新版）：不能直接放弃，
            -- 否则旧书仍指向 old_id。保留新条目为主，把旧条目的用户偏好并过去。
            local merged = shallowCopy(existing)
            if source.enabled == false then merged.enabled = false end
            for _, field in ipairs({ "cookies", "variables", "login_header", "login_info" }) do
                if merged[field] == nil and source[field] ~= nil then
                    merged[field] = source[field]
                end
            end
            merged.id = new_id
            migrated[new_id] = merged
            migrated[old_id] = nil
            remapped[old_id] = new_id
            moved = moved + 1
        end
    end

    if moved == 0 then
        settings:saveSetting(SOURCE_ID_MIGRATION_KEY, SOURCE_ID_MIGRATION_VERSION)
        local ok, err = self:_flushWithBackup(settings, self.source_settings_path)
        if not ok then
            -- 标记不能留在内存里：之后任何一次保存都会把它带落盘。
            pcall(settings.delSetting, settings, SOURCE_ID_MIGRATION_KEY)
            return nil, err
        end
        return 0, 0
    end

    local errors = {}
    local function recordError(stage, id, err)
        local message = tostring(stage) .. "[" .. tostring(id or "-") .. "]: " .. tostring(err or "unknown error")
        errors[#errors + 1] = message
        logger.warn("Leko storage: source id migration step failed", message)
    end
    local function flushOrRecord(target_settings, path, stage)
        local ok, err = self:_flushWithBackup(target_settings, path)
        if not ok then recordError(stage, path, err) end
        return ok
    end

    -- 1) 书架：summary 与 book.lua 两处都要改，否则某侧还是旧 id 就打不开。
    -- 只有 book.lua 真的写成功，才把 summary 放进待提交副本；中途失败时
    -- 磁盘上的 summary 仍是旧 id，下次启动能按同一条 remapped 重试。
    local main_settings = self:getSettings()
    local library = main_settings:readSetting("library")
    if type(library) ~= "table" then library = {} end
    local new_library = shallowCopy(library)
    local rewritten = 0
    for book_id, summary in pairs(library) do
        local target = remapped[tostring(summary.source_id or "")]
        if target then
            local book, load_err = self:loadBook(book_id)
            if type(book) ~= "table" then
                if load_err == "book metadata not found" then
                    -- 只有 summary 的孤儿书：没有 book.lua 可改，跳过即可。
                    -- 记成错误会让整次迁移永远停在未完成状态（每次启动重试）。
                    logger.warn("Leko storage: source id migration skipped orphan book",
                        tostring(book_id))
                    local staged = shallowCopy(summary)
                    staged.source_id = target
                    new_library[book_id] = staged
                else
                    recordError("load book", book_id, load_err or "book metadata unavailable")
                end
            else
                -- summary 有旧 id、book.lua 可能已经是新的；两边都按 remapped 收敛。
                local book_target = remapped[tostring(book.source_id or "")]
                local need_write = false
                if book_target then
                    book.source_id = book_target
                    need_write = true
                elseif tostring(book.source_id or "") == "" then
                    book.source_id = target
                    need_write = true
                end
                local saved_ok = true
                if need_write then
                    local call_ok, saved, save_err = pcall(function()
                        return self:saveBook(book, { skip_summary = true, save_toc = false,
                            save_progress = false })
                    end)
                    if not call_ok then
                        recordError("save book", book_id, saved)
                        saved_ok = false
                    elseif not saved then
                        recordError("save book", book_id, save_err)
                        saved_ok = false
                    else
                        rewritten = rewritten + 1
                    end
                end
                if saved_ok then
                    local staged = shallowCopy(summary)
                    staged.source_id = target
                    new_library[book_id] = staged
                end
            end
        end
    end
    if #errors == 0 then
        main_settings:saveSetting("library", new_library)
        flushOrRecord(main_settings, self.settings_path, "save library")
    end

    -- 2) 书源覆盖（启用/禁用/删除标记）。两边都有时合并，旧值只补空缺。
    local overrides = self:listSourceOverrides()
    local override_changed = false
    for old_id, new_id in pairs(remapped) do
        local old_override = overrides[old_id]
        if type(old_override) == "table" then
            local new_override = overrides[new_id]
            if type(new_override) ~= "table" then
                overrides[new_id] = old_override
            else
                for key, value in pairs(old_override) do
                    if new_override[key] == nil then new_override[key] = value end
                end
            end
            overrides[old_id] = nil
            override_changed = true
        end
    end
    if override_changed then
        local override_settings = self:getSourceOverrideSettings()
        override_settings:saveSetting("overrides", overrides)
        flushOrRecord(override_settings, self.source_overrides_path, "save source overrides")
    end

    -- 3) 健康记录。
    local health = self:_ensureSourceHealthCache()
    local health_changed = false
    for old_id, new_id in pairs(remapped) do
        local old_health = health[old_id]
        if type(old_health) == "table" then
            local new_health = health[new_id]
            if type(new_health) ~= "table" then
                health[new_id] = old_health
            else
                for key, value in pairs(old_health) do
                    if new_health[key] == nil then new_health[key] = value end
                end
            end
            health[old_id] = nil
            health_changed = true
        end
    end
    if health_changed then
        self._source_health_dirty = true
        local health_ok, health_err = self:flushSourceHealth()
        if not health_ok then recordError("save source health", "health", health_err) end
    end

    -- 4) 运行时文件（Cookie / 变量 / 登录态）：文件名是 hashId(source_id)。
    -- 只有新文件确实写成功才删旧的；新文件已存在时保留旧的，宁可多一个孤儿，
    -- 也不能把登录态删掉。
    for old_id, new_id in pairs(remapped) do
        local old_path = self:getSourceRuntimePath(old_id)
        local new_path = self:getSourceRuntimePath(new_id)
        if lfs.attributes(old_path, "mode") == "file" then
            if lfs.attributes(new_path, "mode") == "file" then
                -- 新文件已存在：保留它，旧文件留给后续人工/维护清理。
            else
                local raw, read_err = Util.readFile(old_path)
                if not raw then
                    recordError("read runtime", old_id, read_err or old_path)
                else
                    local ok, write_err = Util.writeFile(new_path, raw)
                    if ok then
                        os.remove(old_path)
                    else
                        recordError("write runtime", new_id, write_err or new_path)
                    end
                end
            end
        end
    end

    -- 5) 最后才提交书源表与完成标记。书源一旦换成新 id，重试就再也找不到
    -- old_id → new_id 的映射，所以它必须是最后一步；失败则回滚内存。
    if #errors == 0 then
        settings:saveSetting("sources", migrated)
        settings:saveSetting(SOURCE_ID_MIGRATION_KEY, SOURCE_ID_MIGRATION_VERSION)
        local committed, commit_err = self:_flushWithBackup(settings, self.source_settings_path)
        if not committed then
            recordError("save sources", self.source_settings_path, commit_err)
            settings:saveSetting("sources", sources)
            pcall(settings.delSetting, settings, SOURCE_ID_MIGRATION_KEY)
        end
    end
    self:invalidateSourceCatalog()
    if #errors > 0 then
        return nil, table.concat(errors, "; ")
    end
    logger.info("Leko storage: migrated source ids", tostring(moved),
        "books rewritten", tostring(rewritten))
    return moved, rewritten
end

function Storage:saveSources(source_list)
    local settings = self:getSourceSettings()
    local sources = settings:readSetting("sources") or {}
    for _, source in ipairs(source_list or {}) do
        if source and source.id then
            local existing = sources[source.id]
            if existing and existing.enabled == false then source.enabled = false end
            sources[source.id] = source
        end
    end
    settings:saveSetting("sources", sources)
    settings:saveSetting("source_compatibility_version", Version.compatibility_version or 6)
    local flushed, flush_err = self:_flushWithBackup(settings, self.source_settings_path)
    if not flushed then return nil, flush_err end
    self:invalidateSourceCatalog()
    local overrides = self:listSourceOverrides()
    local changed = false
    for _, source in ipairs(source_list or {}) do
        local id = source and tostring(source.id or "") or ""
        if id ~= "" and type(overrides[id]) == "table" and overrides[id].deleted == true then
            overrides[id].deleted = nil
            changed = true
        end
    end
    if changed then
        local override_settings = self:getSourceOverrideSettings()
        override_settings:saveSetting("overrides", overrides)
        local override_ok, override_err = self:_flushWithBackup(override_settings, self.source_overrides_path)
        if not override_ok then return nil, override_err end
    end
    return #(source_list or {})
end

function Storage:saveSource(source)
    return self:saveSources({ source })
end

function Storage:deleteSource(source_id)
    source_id = tostring(source_id or "")
    if source_id == "" then return false end
    local source = self:getSource(source_id)
    local saved, save_err = self:setSourceOverride(source_id, { deleted = true })
    if not saved then return false, save_err end
    os.remove(self:getSourceRuntimePath(source_id))
    self:removeSourceHealth(source_id, false)
    -- User ordering is keyed by both the current id and the stable source URL.
    -- Clear both forms when a source is explicitly deleted; an import/update
    -- with the same URL otherwise leaves a stale judgement behind forever.
    local ok, SourcePreference = pcall(require, "Leko/SourcePreference")
    if ok and SourcePreference then
        if source then pcall(SourcePreference.remove, SourcePreference, source) end
        pcall(SourcePreference.remove, SourcePreference, { id = source_id })
    end
    return true
end

function Storage:toggleSource(source_id)
    source_id = tostring(source_id or "")
    local source = self:getSource(source_id)
    if not source then return nil end
    local enabled = source.enabled == false and true or false
    local saved, save_err = self:setSourceOverride(source_id, { enabled = enabled, deleted = false })
    if not saved then return nil, save_err end
    return enabled
end

function Storage:seedBuiltinSources(force)
    local LegadoSource = require("Leko/LegadoSource")
    if not force and self:isSourceCatalogReady() then
        local catalog = self._source_catalog_cache
        if not catalog then
            local ok, data = pcall(function() return LuaSettings:open(self:getSourceCatalogPath()).data end)
            if ok and type(data) == "table" then catalog = data end
        end
        if tonumber(catalog and catalog.builtin_sources_version or 0) >= tonumber(BuiltinSources.version or 0) then
            return 0, #(BuiltinSources.sources or {})
        end
    end
    local settings = self:getSourceSettings()
    local current_version = tonumber(settings:readSetting("builtin_sources_version") or 0) or 0
    if not force and current_version >= tonumber(BuiltinSources.version or 0) then
        return 0, #(BuiltinSources.sources or {})
    end
    local sources = settings:readSetting("sources") or {}
    local refresh_builtins = force or current_version < tonumber(BuiltinSources.version or 0)
    local added = 0
    for _, raw_source in ipairs(BuiltinSources.sources or {}) do
        raw_source.builtin = true
        local normalized = LegadoSource:normalize(raw_source)
        local existing = sources[normalized.id]
        if refresh_builtins or not existing then
            if existing and existing.enabled ~= nil then normalized.enabled = existing.enabled end
            sources[normalized.id] = normalized
            added = added + 1
        end
    end
    if added > 0 or current_version ~= tonumber(BuiltinSources.version or 0) then
        settings:saveSetting("sources", sources)
        settings:saveSetting("builtin_sources_version", BuiltinSources.version)
        local flushed, flush_err = self:_flushWithBackup(settings, self.source_settings_path)
        if not flushed then return nil, flush_err end
        self:invalidateSourceCatalog()
    end
    return added, #(BuiltinSources.sources or {})
end

function Storage:getLastImportPath()
    return self:getSettings():readSetting("last_import_path") or DataStorage:getDataDir()
end

function Storage:setLastImportPath(path)
    self:getSettings():saveSetting("last_import_path", path)
    return self:_flushWithBackup(self:getSettings(), self.settings_path)
end

function Storage:seedDemoBook(force)
    local settings = self:getSettings()
    if not force and tonumber(settings:readSetting("welcome_guide_version") or 0) >= WelcomeGuide.version then
        return false
    end
    local book_id = WelcomeGuide.id
    local existing = self:loadBook(book_id)
    local now = os.time()
    local book = {
        id = book_id,
        title = WelcomeGuide.title,
        author = WelcomeGuide.author,
        intro = WelcomeGuide.intro,
        created_at = existing and existing.created_at or now,
        updated_at = now,
        last_read_at = existing and existing.last_read_at or 0,
        in_library = true,
        not_shelf = false,
        position = existing and existing.position or { chapter = 1, paragraph = 1, char = 1 },
        chapters = {},
    }
    for index, chapter in ipairs(WelcomeGuide.chapters) do
        book.chapters[index] = { id = "guide-" .. index, title = chapter.title, downloaded = true }
    end
    local saved, save_err = self:saveBook(book)
    if not saved then return nil, save_err end
    for index, chapter in ipairs(WelcomeGuide.chapters) do
        local chapter_ok, chapter_err = self:saveChapter(book, index, chapter.text)
        if not chapter_ok then return nil, chapter_err end
    end
    settings:makeTrue("demo_seeded")
    settings:saveSetting("welcome_guide_version", WelcomeGuide.version)
    return self:_flushWithBackup(settings, self.settings_path)
end

return Storage
