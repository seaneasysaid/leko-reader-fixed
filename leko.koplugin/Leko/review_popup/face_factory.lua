--[[--
段评弹窗字体工厂（Leko 版）。

移植自 weread / 番茄插件的 thought_popup.face_factory。与原版的关键差别：

  * **不依赖 crengine**。原版用 `cre.getFontFaceFilenameAndFaceIndex(字体名)`
    找字体文件，而 leko 根本不是 crengine 文档（自研 Blitbuffer 渲染器），
    没有 cre 引擎可问。leko 的 `style.body_font` 本身就是 KOReader 的字体
    标识（`"cfont"` 这样的别名，或用户选的字体文件路径），所以这里走
    KOReader 自己的解析链：alias -> Font.fontmap -> 文件名 -> FontList 定位
    真实文件。与 `frontend/ui/font.lua` 的 `Font:getFace` 同一套规则。

  * **字号是像素值**。调用方传 `body_face.size`（KOReader 已经按屏幕 DPI
    缩放过的像素字号），因此这里手工搭 FontFaceObj、不再走 `Font:getFace`
    —— 后者会把 size 再缩放一次（原版注释里记的同一个坑）。

  * 回退链、灰阶变体与原版一致；**缓存策略不同**：原版无上限，这里对
    face_cache（MAX_FACE_CACHE）和 fallback_cache（MAX_FALLBACK_CACHE）都设了
    上限，到顶清空。别再按原版那套「只增不删」来理解这里的缓存。
--]]

local FontList = require("fontlist")
local Freetype = require("ffi/freetype")
local Font = require("ui/font")
local logger = require("logger")

local FaceFactory = {
    initialized = false,
    emoji_path = nil,
    font_paths_cache = {},
    face_cache = {},
    face_cache_count = 0,
    -- 缓存条目上限：key 含字号（12~72/0.5）× 字重（0~5.5/0.25）× 6 个变体，
    -- 反复调排版会持续堆 face（每个还带 fallback 链）。弱内存设备上必须封顶。
    MAX_FACE_CACHE = 128,
    -- fallback face 同样要封顶。key 是 path|size|embolden，size 由
    -- floor(base × variant_ratio) 派生，6 个变体 × 字号 × 字重能生出成千上万个
    -- 不同的整数；每一项都握着 FontFaceObj + FreeType ftsize，而且之前只写不删、
    -- 清 face_cache 也不回收（fallback_cache 还强引用着它们）。
    MAX_FALLBACK_CACHE = 96,
    fallback_cache_count = 0,
    fallback_cache = {}, -- path|size -> FontFaceObj (fallback faces shared across variants)
    cache_policy = "bounded", -- 两表都有上限，到顶清空（与原版不同）
}

-- Size variants (relative to the base size)，逐项对齐 fanqie 原版 face_factory.lua。
-- 评论正文/引文 0.93；一级作者行（评论 id）0.86；二级作者行 0.84；
-- 二级正文 0.90；展开开关 0.93（可点控件，跟一级正文同号）。
FaceFactory.VARIANTS = {
    content = 0.93,       -- 一级正文
    quote   = 0.93,       -- 引文
    meta    = 0.86,       -- 一级作者行（评论 id）：fanqie 原版 0.86
    reply   = 0.90,       -- 二级回复正文
    reply_meta = 0.84,    -- 二级回复作者行：比一级 meta 0.86 再小半档
    reply_toggle = 0.93,  -- 「展开/收起 N 条回复」是可点控件，不能太小
}

-- 弹窗只跟正文「字重」，不拿对比度当粗细用（那是栅格 gamma，拿去加粗会糊）。
-- 档位与换算统一走 Leko/FontWeight.lua：范围 0~5.5 / 步长 0.25，
-- 旧四档 0/1/2/3 的视觉效果保持不变。
local FontWeight = require("Leko/FontWeight")

function FaceFactory:init()
    if self.initialized then return end
    self:findEmojiFont()
    self.initialized = true
end

--- Locate the NotoEmoji font shipped with the plugin (it lives outside
--- KOReader's font scan directories).
function FaceFactory:findEmojiFont()
    if self.emoji_path then return self.emoji_path end

    local ffiutil = require("ffi/util")
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")

    local function resolve(path)
        if not path then return nil end
        if ok_lfs and lfs.attributes(path, "mode") ~= "file" then return nil end
        if ffiutil.realpath then
            return ffiutil.realpath(path) or path
        end
        return path
    end

    local candidates = {
        "plugins/leko.koplugin/fonts/NotoEmoji-Regular.ttf",
    }
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds then
        candidates[#candidates + 1] = DataStorage:getDataDir()
            .. "/plugins/leko.koplugin/fonts/NotoEmoji-Regular.ttf"
    end
    for _, path in ipairs(candidates) do
        local abs = resolve(path)
        if abs then
            self.emoji_path = abs
            logger.info("Leko para popup emoji font:", abs)
            return self.emoji_path
        end
    end

    for _, dir in ipairs({ "/mnt/us/fonts/", "/usr/share/fonts/truetype/" }) do
        local fp = dir .. "NotoEmoji-Regular.ttf"
        if ok_lfs and lfs.attributes(fp, "mode") == "file" then
            self.emoji_path = fp
            return self.emoji_path
        end
    end
    return nil
end

--- 把 KOReader 的字体标识解析成真实字体文件。
---
--- 与 `frontend/ui/font.lua` 的 `Font:getFace` 同一套顺序：别名先过
--- `Font.fontmap`，绝对/相对路径直接用，其余当作文件名在字体目录里找。
--- @param font_name string|nil 例如 "cfont" / "NotoSansCJKsc-Regular.otf" / "/path/x.ttf"
--- @return string|nil 真实文件路径
function FaceFactory:getFontPaths(font_name)
    if not font_name then return {} end
    if self.font_paths_cache[font_name] then
        return self.font_paths_cache[font_name]
    end

    -- 别名先映射成文件名；映射不到就当作文件名/路径试。
    local realname = font_name
    if Font.fontmap and Font.fontmap[font_name] then
        realname = Font.fontmap[font_name]
    end

    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local path
    if realname:match("^%./") or realname:match("^/") then
        path = realname
        if ok_lfs and lfs.attributes(path, "mode") ~= "file" then path = nil end
    end
    if not path then
        -- FontList.fontdir 优先（KOReader 自带字体目录），再全量扫一遍。
        local candidate = FontList.fontdir and (FontList.fontdir .. "/" .. realname)
        if candidate and ok_lfs and lfs.attributes(candidate, "mode") == "file" then
            path = candidate
        end
    end
    if not path then
        local fonts = FontList:getFontList()
        if fonts then
            for _, fp in ipairs(fonts) do
                if fp:find(realname, 1, true) then
                    path = fp
                    break
                end
            end
        end
    end

    local paths = {}
    if path then
        -- 只有主字体：leko 的字体选择没有独立的 bold/italic 变体，
        -- 引文的斜体在渲染层降级为普通字形（灰阶区分仍然保留）。
        paths[1] = { path = path, bold = false, italic = false }
    end
    self.font_paths_cache[font_name] = paths
    return paths
end

--- Hand-built FontFaceObj (modeled on Font:getAdjustedFace's clone).
--- xtext enumerates fallback fonts through face.getFallbackFont(num); a
--- prefilled fallbacks table short-circuits font.lua's name lookup.
--- Fonts are resolved through fontdir first, then a full FontList scan.
--- Faces are built by hand (not Font:getFace) because Font:getFace rescales
--- the size by DPI again; passing an already-scaled size would render glyphs
--- twice as large.
local function resolveBundledFont(fontname)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local path = FontList.fontdir and (FontList.fontdir .. "/" .. fontname)
    if path and ok_lfs and lfs.attributes(path, "mode") == "file" then
        return path
    end
    local fonts = FontList:getFontList()
    if fonts then
        for _, fp in ipairs(fonts) do
            if fp:find(fontname, 1, true) then
                return fp
            end
        end
    end
    return nil
end

function FaceFactory:_buildFace(path, size, embolden_factor, face_index)
    if not path or not size or size <= 0 then return nil end
    -- face_index：同一字体文件（TTC/OTC）内的字面选择，与正文
    -- Font:getFace(path, size, index) 的取面保持一致；nil/0 = 默认字面。
    local ok, ftsize = pcall(Freetype.newFaceSize, path, size, tonumber(face_index) or 0)
    if not ok or not ftsize then
        -- 个别构建的 FreeType 不支持 index 参数时退回默认字面。
        ok, ftsize = pcall(Freetype.newFaceSize, path, size)
    end
    if not ok or not ftsize then
        logger.warn("Leko para popup failed to open font:", path, ftsize)
        return nil
    end
    local half
    if embolden_factor and embolden_factor > 0 then
        local ok_emb, strength = pcall(ftsize.getEmboldenHalfStrength, ftsize, embolden_factor)
        if ok_emb and strength then
            half = strength
        else
            logger.warn("Leko para popup embolden failed, fallback to regular:", path)
        end
    end
    local hash = path .. "|" .. tostring(tonumber(face_index) or 0) .. "|" .. size
    if half then
        -- hash 必须带强度：同一字体的常规/仿粗 face 在 xtext 缓存里不能撞键。
        hash = string.format("%s|emb%.3f", hash, embolden_factor)
    end
    local face_obj = {
        orig_font = path,
        realname = path,
        size = size,
        orig_size = size,
        ftsize = ftsize,
        hash = hash,
        is_real_bold = false,
        embolden_half_strength = half,
        hb_features = { "+kern", "+liga" },
    }
    face_obj.fallbacks = {}
    face_obj.getFallbackFont = function(num)
        if not num or num == 0 then return face_obj end
        if face_obj.fallbacks[num] ~= nil then
            return face_obj.fallbacks[num]
        end
        return false -- chain end
    end
    return face_obj
end

--- Fallback faces are shared process-wide: one FT face per (path, size,
--- embolden strength). 强度不同不复用，否则仿粗会泄漏给常规字重的使用者。
function FaceFactory:_getFallbackFace(path, size, embolden_factor)
    if not path or not size or size <= 0 then return nil end
    local key = path .. "|" .. size .. "|" .. tostring(embolden_factor)
    local cached = self.fallback_cache[key]
    if cached then return cached end
    local face = self:_buildFace(path, size, embolden_factor)
    if face then
        -- 到顶清空（与 face_cache 同一策略）：fallback face 可以按需重建，
        -- 最坏只是下一次弹窗重绘稍慢；不封顶则是永久驻留到设备重启。
        if (self.fallback_cache_count or 0) >= (self.MAX_FALLBACK_CACHE or 96) then
            self.fallback_cache = {}
            self.fallback_cache_count = 0
        end
        self.fallback_cache[key] = face
        self.fallback_cache_count = (self.fallback_cache_count or 0) + 1
    end
    return face
end

--- Fallback chain, first hit wins (silently skipped when the font is not
--- installed). Mirrors KOReader's own UI fallback chain
--- (frontend/ui/font.lua Font.fallbacks): freefont/FreeSans.ttf + FreeSerif.ttf
--- cover symbols (▸ U+25B8, ♥, arrows) and rare math alphanumerics.
---
--- NotoEmoji MUST stay at the absolute chain end: xtext's fallback is
--- cluster-granular, so a mid-chain emoji font degrades emoji sharing a
--- cluster with combining marks. At the chain end the emoji is always drawn.
---
--- xtext supports at most 15 fallback fonts (MAX_FONT_NUM = 16); this chain
--- has 9 plus the primary face.
local FALLBACK_FONT_NAMES = {
    "FreeSans.ttf",
    "NotoSansCJKsc-Regular.otf",
    "freefont/FreeSerif.ttf",
    "nerdfonts/symbols.ttf",
    "NotoSansTibetan-Regular.ttf",
    "NotoSansEgyptianHieroglyphs-Regular.ttf",
    "NotoSansBrahmi-Regular.ttf",
    "NotoSansSymbols2-Regular.ttf",
    "NotoEmoji-Regular.ttf", -- special: resolved via self.emoji_path; must stay last
}

function FaceFactory:_addFallbacks(face, size, embolden_factor)
    local fallbacks = {}
    local n = 0
    for _, fontname in ipairs(FALLBACK_FONT_NAMES) do
        local path
        if fontname == "NotoEmoji-Regular.ttf" then
            path = self.emoji_path
        else
            -- Hand-built (not Font:getFace): size is already DPI-scaled.
            path = resolveBundledFont(fontname)
        end
        if path then
            local fb = self:_getFallbackFace(path, size, embolden_factor)
            if fb then
                n = n + 1
                fallbacks[n] = fb
            end
        end
    end
    fallbacks[n + 1] = false -- explicit chain end
    face.fallbacks = fallbacks
end

--- Get a variant face (process-wide cache).
--- @param font_name string|nil KOReader 字体标识（"cfont" 或字体文件路径）
--- @param size number 已按屏幕 DPI 缩放的像素字号（取 body_face.size）
--- @param variant string key of VARIANTS
--- @param doc_weight number|nil 正文字重 0~5.5（0/nil = 常规）
--- @param face_index number|nil 字体文件内字面序号（TTC，style.body_font_index）
function FaceFactory:getFace(font_name, size, variant, doc_weight, face_index)
    variant = variant or "content"
    doc_weight = FontWeight.clamp(doc_weight)
    face_index = tonumber(face_index)
    local key = string.format("%s|%s|%s|w%s|i%s",
        font_name or "", tostring(size or 0), variant,
        FontWeight.key(doc_weight), tostring(face_index))
    local cached = self.face_cache[key]
    if cached then return cached end

    local ratio = self.VARIANTS[variant] or 1.0
    local v_size = math.max(8, math.floor(size * ratio + 0.5))
    local embolden = FontWeight.factor(doc_weight)
    if not embolden or embolden <= 0 then embolden = nil end
    local face

    local paths = self:getFontPaths(font_name)
    local path = paths[1] and paths[1].path
    if path then
        face = self:_buildFace(path, v_size, embolden, face_index)
        if face then
            self:_addFallbacks(face, v_size, embolden)
        end
    end

    -- Fallback when the document font cannot be resolved: use a bundled font
    -- (also hand-built to avoid the double DPI scaling).
    if not face then
        local fallback_path = resolveBundledFont("NotoSans-Regular.ttf")
            or resolveBundledFont("NotoSansCJKsc-Regular.otf")
        if fallback_path then
            face = self:_buildFace(fallback_path, v_size, embolden)
            if face then
                self:_addFallbacks(face, v_size, embolden)
            end
        end
    end

    if face then
        -- 到顶清空而不是维护 LRU：face 会按需重建，最坏只是一次弹窗重绘
        -- 稍慢；Lua 里维护顺序队列反而容易漏删、泄漏。
        if self.face_cache_count >= self.MAX_FACE_CACHE then
            self.face_cache = {}
            self.face_cache_count = 0
            -- 只清 face_cache 会留下「主 face 已经没了、它的 fallback 还挂着」的
            -- 孤儿：fallback_cache 仍强引用这堆 ftsize，内存根本不降。两表一起清。
            self.fallback_cache = {}
            self.fallback_cache_count = 0
        end
        self.face_cache[key] = face
        self.face_cache_count = self.face_cache_count + 1
    end
    return face
end

function FaceFactory:clearCache()
    self.face_cache = {}
    self.face_cache_count = 0
    self.fallback_cache = {}
    self.fallback_cache_count = 0
    self.font_paths_cache = {}
end

return FaceFactory
