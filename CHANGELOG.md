# 更新日志

> **版本号自 0.16.0-fixed.3 起改用「上游基线 + 定制序号」**（上游基线 = 0.16.0）。
> 已发布的三个 Release 依次为 `0.17.21 → 0.16.0-fixed.1`、`0.17.22 → 0.16.0-fixed.2`、
> `0.17.24 → 0.16.0-fixed.3`。下方其余 0.17.x 条目是本次编号变更之前的内部迭代记录，
> 保留原号以便与提交历史对照。

## [0.16.0-fixed.7.0] - 2026-12-09 至 12-12

> 只在段评弹窗里加了一个「首字伪头像框」，效果对齐番茄阅读插件的段评作者行；其余功能一律没动。

### 🖼️ 段评作者行「首字伪头像框」

- 一级评论的作者行原来是纯文本 `· 张三 · ♥ 2`，改后名字前面多一个方框，框里放作者名的首个字符，效果对齐番茄阅读插件的段评弹窗。
- 框的参数照番茄实测档位：框线 2px、外圆角 5px、首字字号 = 框高 × 0.62；框高 = 作者行字号的 1.6 倍，框宽等于框高（正方形），文字起点右移「框宽 + 间隙」，正文宽度同步收窄，长名字不会被挤出换行。
- 框小于 15px 时框线退回 1px：2px 会让白芯（框高减两倍框线）比首字位图还矮，正文 8~11 号这一档正好被压到临界。排版和绘制共用同一个 `badgeBorderFor`，两边不会算得不一样。
- 框的画法是「深色实心块挖白色内芯」，逐行画水平段、相邻行段首尾重叠，圆角绝对闭合；不用描边法，因为描边在 11px 小框上会出现斜对角断口，墨水屏上看着就是断的。
- `getFace` 内部会按 variant 再缩一次（作者行 0.86），所以首字字号先除回去再交给 `getFace`，否则 0.62 会被二次缩成 0.53。
- 首字位图塞不进白芯时逐级试小一号（最多 6 档），判据是**位图实高** `line_h + extra`：`extra = face_height - line_h` 是字体 ascent+descent 超出 1.2 行高的部分，CJK 字体（思源黑 / 宋体）常有 2~8px，字号越大越多，只按行高判会漏掉这一段。
- 位图比白芯高时只从**顶部**切（`src_y = bb_h - gh`）：位图顶部是 ascent 留白，切掉的正是空白那一截。在白芯里的落位用 `floor((inner_h - gh) / 2)`，不溢出时居中，溢出时 `gh` 等于 `inner_h`、分子为 0 自动贴底。
- 框和框里的首字都用纯黑，不走作者行的浅灰：浅灰框在小尺寸墨水屏上像水印，中文字形细，浅了直接糊掉。名字后的 `· ♥ N`、二级回复的 `↳`、展开入口的 `▸` 都不动。
- 空名字 / 纯空白名统一回落到「匿名」，框里给占位字「匿」：书山偶尔给空 `user_name`，不兜底会出现「作者行空白 + 框里一个字」的怪样子。
- 单行作者行的行高被撑到框高 + 2px，文字和框在这个高度里一起垂直居中，两者同心；名字换行成多行时不撑高，框贴第一行顶部。
- 整框不在本页内时不画，留白比半截框好。
- 排版缓存淘汰时 `Paginator.freeTextPieces` 会一并释放挂在 piece 上的徽章 XText（独立于文字那一份），不递归释放会漏。

### 验证

- 徽章几何（12 档字号 8~36，模拟真实 `paintFilledRoundRect`）：外环全部闭合、白芯单块连通。
- 首字与白芯的贴合（按源汉/思源黑真实度量 ascender 1.160em + descender 0.288em = 1.448em 代入，8~40 号共 33 档）：除正文 8~9 号一档外全部严丝合缝；那一档溢出 1px，因为此时首字 `face` 已被压到最小值 8，再缩就没了。切掉的是位图顶部 0.28em 的 ascent 空白，字形墨迹（基线以上 0.88em 到基线以下 0.12em）一个像素都没碰。
- 落位语义 33 档逐档核对：不溢出的档 `gy` 等于居中值，溢出的档 `gy` 为 0（贴底）。
- 段评弹窗冒烟（fengari 桩跑真实 `pages.lua`）：无徽章正文 / 单行作者行 / 超长作者名换行 / 含二级回复 四种布局均 `paginate` + `renderPage` 通过；单行作者行框与文字中心偏差 0.0px。
- 徽章 XText 释放：`freeTextPieces` 后 `badge_piece.xtext` 与 `.lines` 均被清空；页窗只给 10px 时徽章正确跳过（0 次 paint），整页时正常绘制。
- 三个改动文件（`pages.lua` / `paginator.lua` / `content_builder.lua`）fengari 语法校验通过。
- **Kindle 实机（段评伪头像框）**：第 110 章段评弹窗，5 条一级评论的作者行首字方框全部正常——中文首字（书 / 逍 / 页 / 朝）与英文首字母大写（K）都清晰、无裁字，框线闭合、首字在框内居中，作者名与点赞数排版未受影响。
- Kobo 未实测。

### 🔄 2026-12-25 原地更新（仍为 7.0，不升版本号）

> **本次 2 项：段评表情表扩到 339 条、安装说明首行对齐 7.0，不升版本号、不新增功能。** 书源、书架、阅读进度和已下载章节不受影响。

- `Leko/Emoticon.lua`：12-14 起补表，并入 `fanqie/emoticon.lua`（247 条）中 leko 缺的 150 条与七猫/微信小黄豆写法 18 条，`MAP` 从 171 条扩到 **339 条**；7 条同码不同图（舔屏/伤心/亲亲/吐舌/困惑/失望/骷髅）保留 leko 原值，不覆盖。`decode()` 的 QQ→七猫→汉字顺序与 `KEEP_TEXT` 不变，全部码点已核 `fonts/NotoEmoji-Regular.ttf` cmap（基础字形 0 缺失）。表情码不显示在界面上，装新表后原本显示为 `[码住]` 这类方括号文字的段评会显示对应 emoji。
- `INSTALL.txt`：首行版本号从遗留的 `0.16.0-fixed.6.8` 对齐到 `0.16.0-fixed.7.0`（7.0 提交 `b8eb364` 漏改），仅文案，不影响功能。
- 验证：Lua 语法 116/116；fengari 真跑 `decode()` 339 码与 `[小七_xxx]` 全量 0 错；表情冒烟 22/22；settings 全过、段评结构 35/35；插件包 114 个 .lua 与工作区 0 差异，`NotoEmoji-Regular.ttf` 与 `GcStep.lua` 齐全，分享包内层 zip 与插件包逐字节一致。
- 本次为 `v0.16.0-fixed.7.0` 原地更新：tag 对齐提交 `17de1b0`，两个 Release 附件已就地替换。已装 7.0 的只需更新 `Emoticon.lua`（或重装插件包），装后**完全退出并重开 KOReader** 生效（emoji face 有进程级缓存）。

## [0.16.0-fixed.6.8] - 2026-12-08

> 相较 6.7 的主要变化都在「结果不再被截断」这条线上：搜书和换源都会把同一本书的**全部**同名站列出来（首屏 30 条，底部「继续加载」直到列全）；命中口径改成「书名包含你输入的字或与之完全相等，书名里凑不出来时作者完全一致兜底」，并补了全角转半角与繁转简；书山这类聚合源改为全量扫描候选行（上限 2000）；两个已退役的裸 IP 不再被当成首选节点。

### 🔍 搜书返回全部结果 + 继续加载

- 此前每个书源只取「结果上限」（搜索设置，默认 10）行：书山一次返回 700+ 行，22 个同名镜像被砍到 10 个以内，界面上只看到寥寥几条；列表也没有翻页入口，多出来的结果无处可看。
- 现在全局搜索与书籍换源都不再按取源上限截断，`LegadoSource` 扫全部候选行（上限 2000），`rankedSearchResults` 原样保留全部命中行；`SearchResults` 一次画 30 条，超出部分底部挂「继续加载（还剩 N 条）」，点一次再展开 30 条，直到列全。搜索过程中新结果到达仍是 1 秒合并刷新，不逐条重绘。
- 搜索设置里的「每条书源最多 N 个结果」改成「封面候选每条书源最多 N 个」：这个上限现在只作用于封面换源，不再影响搜书和换源。
- 实测书山接口：搜「我与未来有扇门」返回 722 行，命中 22 个镜像全部列出（顶点 / 101看书 / 爱下电子书 / 百度 / 思兔 / 台湾 / 速度谷 / 星星 / 有度 / 八零 / 穿越小说 / 小说狂人×2 / 错层 / AU文学 / 笔趣阁78 / 看书网 / 奇书网 / 小说屋）；搜「韩城」返回 448 行，命中 162 条（含作者兜底）。

### 🔄 换源列出全部同名镜像 + 继续加载

- 换源（content 模式）此前同样先截到取源上限（默认 10），书山 22 个镜像只显示 10 个，「全部同名源站」名不副实。
- 现在换源返回全部同名行，真书 + 作者匹配的镜像已由 `sameTitleResults` 排在前；`BookSourceView` 一次只画 30 条，超出部分底部同样挂「继续加载」，点一次再展开 30 条。用 `UI.defer` 防连点、避免 menu 回调内重建 widget 树在老 Kindle 上崩。
- 封面换源仍保留取源上限（封面候选要挂 sidecar，代价高，且只要一个能用的封面）。
- 实测：22 个镜像一屏全出（无按钮）；95 条时先画 30，点两次依次到 60/90。

### 🎯 命中口径与书名规范化

- 结果书名规范化后必须**包含**你输入的那串字，或与之完全相等；书名更长（系列名、副标题、卷名、版本后缀）算命中，书名里凑不出这串字的不算；书名不命中时作者名完全一致也保留。作者、简介、标签里出现这个词不算，只看书名。
- 规范化补了全角转半角与繁转简（`BookIdentity.foldForMatch` + `ChineseConvert.t2s`），全角字母和繁体书名现在都能对上简体 / 半角查询。
- 规范化结果加了有界缓存（上限 2048，每次搜索入口清空），聚合源里同一书名被反复折叠几十次时不用重跑，批量排序明显变快。

### 🛡️ 聚合源全量扫描加成本上限

- 全量扫描后，聚合源接口响应上限 2MB（极端可到 8000+ 行），每行要做两次规则提取 + 变量深拷贝，全在同步路径上，低配 Kindle 有卡顿风险。
- 改为 `math.min(#nodes, 2000)`：足够覆盖实测场景（书山搜「我与未来有扇门」707 行 / 22 个同名站点全部落在前 2000 行），又给最坏情况兜住解析开销。

### 🧭 退役裸 IP 不再当首选节点

- 6.6 及更早的 `_rememberHost` 不拦明文节点，升级上来的老用户 `login_info` 里可能还存着 `http://113.44.163.166:7001` / `http://1.94.248.5:7001`；`hostOrder` 会把它排在首位，"检测节点"先探测死 IP 白等一次超时。
- 两个裸 IP 补进 `RETIRED_HOSTS`；同时 `hostOrder` 的 `preferred` 改为只认当前 `HOSTS` 成员才插队，泛化挡住一切已删节点，以后节点退役不必逐个补条目。凭据类请求仍只走 `secureHostOrder`（https），不受影响。

### 验证

- 5 个改动文件语法通过；9 条命中规则用例全 PASS；22 条同名全保留、首屏 30 条 + 继续加载；sidecar 行为 10 项检查全 PASS。
- **Kindle Voyage 实机（6.8 首次运行）**：18:22:27 插件初始化成功，段落评论表情字体与 `liblekoqjs.so` 均正常加载；书山节点 `v2.vossc.com` 选中 3 次；18:25 三个书源探测全部 `online`（爱推书君 696ms / 书山 14786ms / uu小说 2838ms）；选中书山后成功换源到《韩城：我与未来有扇门》，`toc.lua` 由 631KB 重写为 633KB、`source-tocs/767dd821.lua` 新写一份、章节 484ec…txt 拉取完成、`book.lua` 落盘 11712B、进度写入成功。段内无 Leko 相关 WARN/ERROR（仅 Crengine 注册两个 `.ttf` 失败与 `pinyinime` 的 `_meta.lua` 过时提示，均为环境既有噪声）。
- **Kobo（6.8 首次运行）**：18:27:35 初始化成功，未出现异常；段内仅 `komarket` / `pinyinime` 的 `_meta.lua` 过时提示与两个加密字体注册失败，均为环境既有噪声。
- **部署一致性**：本地源与两台设备各 127 个共有文件逐字节 SHA256 比对，不一致 0 个（设备侧另有 2 个历史 `.bak`，未改动）。
- 版本号仍为 `0.16.0-fixed.6.8`。

## [0.16.0-fixed.6.7] - 2026-12-02至12-07（小迭代合集：Kobo 段评配图崩溃 / 同名源站 / 节点更新）

> 6.7 在 Kobo（KOReader v2026.07.2 / FW 4.38.23697 / 1264×1680）上点开带配图的段评直接崩掉 KOReader。
> 与 6.7 的改动无关 —— 出错代码自 11-30 起一个字没动过（与备份逐字节相同），是 **Kobo 这条路径第一次被执行到**才暴露。
> 不升版本号：先修段评配图的黑边检测与表情表；同轮按全量审查补了一批健壮性修复，均不动任何数据格式。

### 🔍 全局搜索返回全部同名源站（12-07 小迭代）

- 全局搜索此前只扫描书山接口返回的前 `max(60, 每条上限×6)` 行（上限 50 时即前 300 行），聚合源把同一本书的几十个镜像站排在很后面，导致搜索结果只剩前几行里的少数站点。
- 实测搜「我与未来有扇门」：接口返回 707 行、22 个同名站点，只有 4 个落在前 300 行，其余 18 个全被截断，界面只显示 5 条。
- 改为全局搜索也扫描全部候选行，由下游 `rankedSearchResults` 按标题/作者投票排序、`max_results` 截断，真书镜像排在最前，既列全站点又不让无关书顶上来。
- 版本号仍为 `0.16.0-fixed.6.7`，未升。

### 🔄 书籍换源返回全部同名源站（12-06 小迭代）

- 书籍换源此前只扫描搜索结果前 10 行、且只保留一条最佳同名结果，导致聚合源（书山）里排在后面的镜像站（如穿越小说、有度书屋）永远不出现在换源列表。
- 改为与全局搜索一致：换源扫描全部候选行，并列出所有同名源站（按标题精确 + 作者匹配排序）。同一本书的多个镜像站各占一行，可自行挑选。
- 版本号仍为 `0.16.0-fixed.6.7`，未升。

### 🌐 书山节点更新（12-02 晚间，同属 6.7 小迭代）

- `Leko/Shushan.lua` 的 `HOSTS` 节点池移除两个明文 HTTP 裸 IP（`1.94.248.5:7001`、`113.44.163.166:7001`），新增 `https://v6.vossc.com`；现节点为 v1–v6 全 https。
- 配套更新三处注释（不再提明文 IP 镜像；`isSecureHost` / `secureHostOrder` 保留作通用防线，将来误配 http 节点时凭据仍只走 https）。
- 设备书源数据 `leko/sources.lua` 的书山源（js_lib `hosts`）同步删两 IP、加 v6。
- Kindle / Kobo / 工作副本三端统一；版本号仍为 `0.16.0-fixed.6.7`，未升。

### 💥 崩溃

```
./luajit: plugins/leko.koplugin/Leko/review_popup/pages.lua:478: 'struct Color8' has no member named 'r'
stack traceback:
	pages.lua:478: in function 'is_black_color'
	pages.lua:495: in function 'column_is_black'
	pages.lua:503: in function 'run'
	pages.lua:508: in function 'detect_bars_from_bb'
	pages.lua:534: in function '_measureOne'
	pages.lua:551: in function 'measurePics'
	widget.lua:341: in function '_refreshImageArea'
```

**根因**：`bb:getPixel()` 返回的是 **FFI cdata**，七种颜色类型的字段互不相同：

| 类型 | 字段 |
|---|---|
| Color4L / Color4U / Color8 | 只有 `a` |
| Color8A | `a` + `alpha` |
| ColorRGB16 | 只有 `v` |
| ColorRGB24 | `r` / `g` / `b` |
| ColorRGB32 | `r` / `g` / `b` / `alpha` |

旧代码用 `if c.r ~= nil then` 探测类型。在 cdata 上读一个**不存在的成员**，LuaJIT 会**直接抛错**，
不会返回 nil —— 所以 `c.r ~= nil` 这行判断本身就是崩溃点。灰度位图（Kobo 段评配图解码给出
`Color8`）时必崩，Kindle 上用到的路径恰好都是 RGB，一直没触发。

### 🐞 修复

- **`Leko/review_popup/pages.lua`**：删掉按字段探测类型的写法，改为**按位图类型一次性选好灰度读取器**：
  - `gray_reader(bb)`：`bb:isRGB()` 为真 → `c:getColor8().a`（七种颜色类型都实现了 `getColor8()`）；
    否则直接读 `c.a`（非 RGB 只有 BB4/BB8/BB8A，像素类型都带 `a`）。
  - `column_is_black` 改为接收已转好的灰度数值，并守卫 `nil`。
  - 类型判断从「每像素一次」降到「每张图一次」，逐像素循环里只做一次数值比较，比原来更快、零分配。
- 复核 `isRGB()` 可用性：它定义在 `BB_mt`，而 `ffi/blitbuffer.lua:2558-2565` 会把 `BB_mt.__index`
  的方法复制进全部 6 种 BlitBuffer metatable，所以每种位图都能调用。

### 🐞 表情码补表

- **`Leko/Emoticon.lua`**：Kobo 日志 `02:55:29` 实录 `未收录的段评表情码: [极道]`，
  补进 MAP（`[极道]`→😎，表规模 170 → 171）。

### ✅ 验证

- 新增 `verify_color8.js`（11 项）：源码形状 10 项 + 运行时行为 1 项（用带 `__index` 陷阱的伪 cdata
  复刻 `Color8` 读 `r` 抛错，验证新逻辑 4 条分支全通，并确认旧写法确实会抛错 —— 保证测试本身有效）。
- 表情测试扩到 15 项（新增 `[极道]`），`MAP=171 QQ_EMOT=105`。
- Lua 语法 116/116、存储单测 6/6、结构与编码审计 48+17，全绿。
- Kobo 实机复核：换文件后 `02:55:09` 起完整一轮 30 次带图段评分页（40 条评论、`content_h` 20516–26697、
  36.8–88.8ms）无 traceback、无 Leko 相关 ERROR/WARN。
- 说明：Kobo 日志里的 `crengine font` 注册失败（`arshuyuansongg30_bd.ttf` / `ub_arming.ttf`）是设备自带
  加密字体，KOReader 自己每次都报，与插件无关。

### 🛡 同轮：全量 Debug 健壮性修复（不升版本号）

> 一轮全量缺陷审查后顺手补的健壮性修复，不改数据格式、不动 UI 布局。
> 重点是「失败要能被发现」：多处落盘/导出失败以前仍返回成功，现在如实报错并保留重试状态。

**落盘与导出**

- `Util.replaceFile`：备份 rename 失败时不再删目标文件；`writeFile` 检查 `flush/close` 返回值，失败不提交。
- `BookExporter` / `AsyncImageFetch`：先写临时文件再原子提交，失败不会留下半截文件。
- `Storage`：进度/目录/摘要/书籍/书库/书源等保存入口返回真实结果；失败保留 dirty 标记，下一轮重试。
- `Storage.migrateSourceIds`：改为最后提交 —— `sources`、书架 summary、完成标记全部成功后一次落盘；任一步失败回滚内存，避免「源新 id、book.lua 旧 id」的半迁移状态被下一次启动误判为完成。
- 孤儿书（只有 summary、没有 `book.lua`）降级为 warn 跳过，不再让整次迁移永远停在未完成。

**Cookie 与网络**

- `CookieJar` 重写作用域：只允许响应站为自己或父域设置 Domain，拒绝裸 TLD 与 `co.uk`/`com.cn` 等常见二段公共后缀；路径按边界匹配；原始 `Cookie` 头锁定 scheme/host/port/默认路径；保留 Secure。
- `Http` 私网判定：支持十进制/十六进制/省略段 IPv4、IPv4-mapped/NAT64、IPv6 特殊段；新增 DNS 解析检查（60s 缓存），请求与每跳重定向同一判定；`isPrivateUrl` 与请求判定统一。

**段评与清理**

- 段评弹窗 `contrast` 此前算了没用，`adjustedGray` 现已接入所有前景色。
- 删除零调用代码（`BookIdentity`/`ParaComments`/`QuickJS`/`AsyncImageFetch` 若干死函数），`ReaderView` 去掉未用导入，`BookInfoView`/`BookService` 复用 `Util`；`FileManagerTab:teardown()` 接入 `onExit`。

**验证**

- Lua 语法 116/116；`harness.js` 6/6（含孤儿书、迁移失败注入）。
- 新增 `verify_cookiejar.js`（12 项）、`verify_writefile.js` 扩到 7 项（含 flush/close 失败）。
- `audit.js` 48+17、`verify_color8.js` 11、`verify_emoticon.js` 15 全绿。

## [0.16.0-fixed.6.7] - 2026-12-01（Kindle 实机日志回归）

> 6.6 部署到 Kindle Voyage（KOReader v2026.07.2）跑了一轮，按 `crash.log` 的实际记录收口。
> **无崩溃、无 traceback**；本版只动日志与段评表情表，不改任何数据格式，书源/书架/进度/已下载章节全部不受影响。

### 🔍 实机日志核对（6.6 的验收证据）

- **源 id 迁移确实在父进程跑了**：`Leko storage: migrated source ids 108 books rewritten 12` —— 迁移 108 个书源、改写 12 本书的 `source_id`。「迁移只在子进程跑、老用户永远不执行」这个担心不成立。
- **11/28 的崩溃已消失**：旧版 6.5 每次打开「设备」页都抛 `DeviceControlView.lua:133: module 'G_reader_settings' not found`（3 次完整 traceback）。6.6 该处已改为直接用 KOReader 注入的全局单例，12/01 18:54 打开设备页无任何报错。
- **书山请求仍全走 https**：日志只有 `node selected: v5.vossc.com`，没有明文节点被选中；新增的私网阻断、跨域重定向剥头、跨域 307/308 拒绝分支一次都没触发（`refusing private-network` / `refusing cross-origin` 计数均为 0），说明正常书源没有被误拦。
- **段评弹窗分页**：2–34 条评论的弹窗耗时 4.5–27.7ms，`content_h` 最大 8557。
- 12/01 全天只有 2 条 ERROR，都是既有的 `failed to register crengine font: FZSKBXKK.ttf`（设备字体文件问题，与插件无关，从 11/28 起每次启动都有）。

### 🐞 修复

- **段评表情码补表**（`Leko/Emoticon.lua`）：日志实录 4 个七猫「小黄豆」码落到未收录分支，读者看到的是方括号原文而不是表情 —— `[沉默]`→😶、`[好吃]`→😋、`[星星眼]`→🤩、`[哭泣]`→😭，已补进 MAP（表规模 166 → 170）。
- **`[神评]` 归为勋章、不记日志**（`Leko/Emoticon.lua`）：新增 `KEEP_TEXT` 白名单。`[神评]` 是七猫段评勋章不是表情，应当原样保留；但它之前每开一次段评就打一条「未收录的段评表情码」，把真正缺的码淹掉。现在原样保留且不记日志（`[小七_神评]` 剥前缀后同样走这条）。

### 🔧 日志降噪

- **「quote 字段是对象，按字段解包」降到 `dbg`**（`Leko/ParaComments.lua`）：这是一次性诊断（每进程一次），写在 `info` 里在 `crash.log` 中长得像报错，翻日志时要去查它。
- **`refreshed sing for 书名 ()` 的空括号**（`Leko/Shushan.lua`）：部分聚合源结果行只给 `sing`、`bookid` 为空，日志因此打成 `书名 ()`，看不出换到了哪个标识。现在空 `bookid` 改打 `sing:` + 前 8 位，两者都空打 `no-id`。
- **越界段评 pid 的 warn 补上成因**（`Leko/ReaderView.lua`）：`dropped out-of-range pids N of M paragraphs` 的成因是「服务端分段比本地多」（同一章两边断段不同），不是本地算错。顺手复核了边界：`para_counts` 是 0 基（`Paginator.lua` 用 `paragraph_index - 1` 查表），`pid >= paragraph_count` 的裁剪正确，`pid == M-1` 的最后一段不会被误丢。

## [0.16.0-fixed.6.6] - 2026-12-01（体检修复轮）

> **本次按《Leko Reader 全插件体检报告 2026-12-01》逐条修复 P0/P1/P2，不升版本号、不新增功能。**
> 书源、书架、阅读进度和已下载章节不受影响（章节文件换名有旧名回退，见 P2-2）。

### 🐞 修复（P0）

- **存储不再「先删后改名」**（`Leko/Util.lua`）：新增 `Util.replaceFile`，提交方式是「旧文件先改名成 .bak → 再 rename 临时文件」，失败时用 .bak 回滚。FAT 上 `os.rename` 不能覆盖已存在的名字，旧实现先 `os.remove(target)`，进程在两步之间被杀掉旧文件就没了。`Util.writeFile` 改为走它并支持 `options.keep_backup`（同时兼容第三参仍传 `true` 的旧调用）。
- **关键文件都留 .bak**（`Leko/Storage.lua`）：新增 `_backupFile` / `_flushWithBackup`，settings / sources / source-health / source-overrides / book / progress / toc / 书源运行时全部改走带备份的 flush（同文件 5 分钟节流，避免每次保存写一倍闪存）。
- **settings 损坏不再被空表覆盖**（`Leko/Storage.lua`）：`init` 先调 `_recoverCorruptSettings`。判定依据是「.bak 里还有 library」——全新安装既无主文件也无 .bak，建空表照旧；主文件读不出 library 而 .bak 有时，把坏文件改名成 `.corrupt-<时间戳>` 留档再从 .bak 恢复。这一条修的是「一次写坏就把整架书抹掉」。
- **书山登录/鉴权只走 HTTPS**（`Leko/Shushan.lua`、`Leko/ShushanAuth.lua`）：新增 `isSecureHost` / `secureHostOrder`；`/api/login`、`/api/auth/login` 和所有带 `x-novel-token` 的请求只发往 https 节点。两个明文 IP 镜像保留，但只参与 `/api/site/public` 探测，且 `_rememberHost` 拒绝把它们记成首选节点；`checkNodes` 也不再选明文镜像当「已选用」。
- **关阅读器收摊补全**（`AsyncParaReview`、`ReviewPopup`、`review_popup/widget.lua`、`ReaderView.lua`）：`AsyncParaReview:release()` 补 `cancel("replies")`（二级回复是 12s 的前台道子进程，之前漏掉）；`closeReaderNow` / `onCloseWidget` 调 `ReviewPopup.cleanup()`；`ReviewPopup.cleanup()` 与 widget 关窗时松掉 `on_more`/`on_replies`/`para_nav`/`fetch_pic`/`items`；二级回复回调与配图回调用 `_life_gen`/`_closed` 做代际校验，不再对已出栈的控件树重建布局并 setDirty。
- **fallback face 缓存封顶**（`review_popup/face_factory.lua`）：新增 `MAX_FALLBACK_CACHE = 96` 与计数；`face_cache` 到顶清空时同步清 `fallback_cache`（之前只清前者，后者仍强引用一堆 ftsize）；`clearCache()` 一并重置计数。

### 🐞 修复（P1）

- **`onCloseWidget` 置 `_closing`**（`ReaderView.lua`）：宿主 `closeAll` / 插件热重载 / 别处直接 `UIManager:close(reader)` 不走 `closeReaderNow`，之前不置 `_closing`，`UIManager:nextTick` 链会继续为已销毁的视图调 `Paginator:makePage`。现在首行置位，并清分页构建状态、`BookService:cancelPrefetch`/`unobservePrefetch`/`clearBookCache`/`releaseRuntimeSource`。
- **`ensureParaCounts` 的等待上限真正生效**（`ReaderView.lua`）：`attempts` 改为随递归传递（之前存在 `_para_counts_wait` 上、递归前又清空，`> 24` 永远不成立，4Hz 定时器无限自我重排、按钮像死键）。到上限时 interactive 提示 + `on_ready(nil)`。
- **主线程整堆 GC 改分帧**（新增 `Leko/GcStep.lua`，改 `AsyncBookOperation.lua`、`CoverLoadController.lua`）：`collectgarbage("collect")` 换成 3–4 帧 `step`，收完再跑真正的活。Kindle 上整堆 GC 200–800ms 正好压在「读者刚点完等结果」那一刻。
- **预取窗口变化不再杀正在跑的 worker**（`BookService.lua`）：只有当 worker 正在下的那一章已经移出新窗口、或 book 换了对象时才 cancel；否则摘掉回调留在 `state.inflight` 里让它下完（`_finish` 先原子提交文件再回调，所以文件一定落盘，下次出队 `isChapterDownloaded` 直接跳过），新一轮队列也不再重复派发同一章。
- **段评气泡连点去重**（`ReaderView.lua`）：`showParaComments` 用 `chapter:pid:cursor` 做在飞标记，同一段已有请求时直接忽略。之前手抖双击会让第二次 `start` 把第一个子进程 terminate 掉（"superseded"），服务端白跑一次 4–5s。

### 🔒 硬化（P2）

- **书源 id 去名称化 + 一次性迁移**（`LegadoSource.lua`、`Storage.lua`、`AsyncSourceCatalog.lua`）：id 由 `hashId(key .. "\n" .. name)` 改为 `hashId(key)`，社区书源包改个 `bookSourceName` 不再算出新 id。新增 `Storage:migrateSourceIds()`（启动时在 `seedBuiltinSources` 之前跑，有版本号守着、幂等）：把旧 id 的源改挂到新 id，并同步改写书架 summary、book.lua、书源覆盖、健康记录和运行时文件（Cookie/令牌）。
- **缓存键自校验 + 章节文件名 64 位**（`Util.lua`、`Storage.lua`、`BookService.lua`）：新增 `Util.hashId64`；`writeCache` 把 key 写进 payload，`readCache` 比对不上就丢弃重取（老条目没有 key 字段，按「可能是别的」处理）；章节文件名从 8 位换成 16 位哈希，并新增 `getLegacyChapterPath` + 读/判存两侧的旧名回退，已下载章节不会因为换名而作废。
- **重定向剥敏感头**（`Http.lua`）：跨 origin 时按小写比对剥离 `cookie`/`authorization`/`proxy-authorization`/`x-novel-*` 等；307/308 携带 body 的跨 origin 重定向直接失败（登录表单不能重发到别人的服务器）。
- **altcha cost 钳制 + 挂钟预算**（`ShushanAuth.lua`）：`cost` 钳到 `MAX_COST = 32`（实测是 1）；求解循环每 64 轮查一次 `SOLVE_BUDGET = 3` 秒预算，超时按失败返回。之前 cost 完全由服务端给，配合明文镜像可以让单次点击跑数亿次 SHA-256。
- **PCRE 回溯上限**（`Regex.lua`）：`pcre_extra` 补全字段声明并设 `PCRE_EXTRA_MATCH_LIMIT`（0x0002）/ `MATCH_LIMIT_RECURSION`（0x0010），`pcre_exec` 不再传 `nil`；`sizeof(pcre_extra)` 与指针宽度不符时不传 extra（宁可没上限也不写坏内存）。一条 `(a+)+$` 现在只是不匹配，不再把 UI 线程卡死。
- **私网阻断**（`Http.lua`）：`request` 与每一跳 redirect 都检查目标 host，`127./10./192.168./172.16-31./169.254./::1/localhost` 一律拒绝并返回 `refusing private-network request`；`allow_private_hosts = true` 可显式放行（手机导入自测用）。只做字面量判断，挡的是「导入一条规则就能打内网/本机」这种常见写法。
- **`deleteBook` 空值防护**（`Storage.lua`）：新增 `isSafeSegment`，空串 / `.` / `..` / 含斜杠 / 含控制字符的 id 直接拒绝。之前 `deleteBook("")` 会把整个 `books/` 删掉（`joinPath` 跳过空段）。
- **书源目录版本号不再硬编码**（`Storage.lua`）：`getSourceCatalogRecordsPath` 里写死的 `~= 4` 改为 `SOURCE_CATALOG_VERSION`（已是 6）。
- **>512KB 书源记录不再静默消失**（`Storage.lua`）：超限的源记进 `_oversized_sources` 并 warn，不再「导入成功但列表里没有」。
- **`imports/` 与 `review_pics/` 加裁剪**（`Storage.lua`）：新增 `pruneImportedBackups`（最近 12 份 / 24MB）与 `pruneReviewPics`（30 天 / 16MB），挂进 `pruneCaches` 的维护链，每次只删几份。

### 🔧 清理

- `face_factory.lua` 顶部「缓存策略与原版一致」的注释改成现状（原版没有上限，这里有 `MAX_FACE_CACHE` / `MAX_FALLBACK_CACHE`）。
- `layout` 变化（`applyStyleChange`）时调 `FaceFactory:clearCache()`：字号/字重变了，旧组合的 face 再也不会被用到。之前 `clearCache()` 全仓库无调用点。
- 删掉两个无调用方的死代码：`AsyncImageFetch:cancelAll()`（单任务取消走 worker 自己的 cancel 句柄）、`AsyncMaintenance:cancel()`（语义与 `_preempt` 不一致，且无人调用）。`ReaderView:isNightMode()` 保留并标注仅为兼容外部（恒返回 false）。
- 超大文件拆分（LegadoSource/ReaderView/Storage/QuickJS/BookService）与 `Async*.lua` 公共 transport 抽取属于独立工程，本轮未做。

### 验证

- 116 个 Lua 文件语法全过（+1 个新模块 `GcStep.lua`）。
- 桌面 fengari 真跑单测 6/6 过：`hashId64`（16 位、确定性、5000 条无碰撞）、`replaceFile`（首次/覆盖/保留 .bak/失败不动目标/回滚，按 FAT「rename 不覆盖」语义模拟）、`isSafeSegment`、`getChapterPath`+旧名回退+`getCachePath`、私网判定 12 例 + 私网请求被拒 + 显式放行、`migrateSourceIds`（迁移 + 书架改写 + 幂等）。
- 结构自查 48 项 + 编码自查 17 文件全过（无 GBK 乱码、无错行）。
- 未在 Kindle / Kobo 真机验证；未改版本号、未提交、未推送。

## [0.16.0-fixed.6.6] - 2026-11-30（小迭代）

> **本次九项：设备控制与排版设置的交互修复、段评回复去重、字重刻度去死区，不升版本号、不新增功能。** 书源、书架、阅读进度和已下载章节不受影响。

### 🎨 排版
- **字重刻度砍掉负区间死区**（`Leko/FontWeight.lua`、`Leko/LayoutSettingsView.lua`）：`FontWeight.MIN` 由 `-3` 改为 `0`，滑块收敛为 `0 ~ 5.5 / 0.25`（22 档）。原 `-3 ~ 0` 的 13 个吸附点在 `factor()` 里全部返回 0（没有更细的字体可退），占了半个滑块却毫无效果；旧存档里的负数由 `clamp()` 收到 0，`factor()` 仍为 0，视觉不变。

### 🐛 修复
- **开关状态与真实状态脱节**（`Leko/DeviceControlView.lua`）：`Switch:onTapSwitch()` 会先自行翻转再回调，原先 `toggleRow` 把传入值当结果回写，`set` 失败时开关停在翻转后的样子。现改为 `pcall(set, on)` 后 `pcall(get)` 读真实状态回写，失败即弹回原位；夜间模式、翻页动画、段评三个开关统一走这条路径。
- **滑块提交失败后显示值与设备不符**（`Leko/DeviceControlView.lua`）：`levelRow.apply()` 原先先 `render(v)` 再 `pcall(set, v)`，设备没接受时界面已经显示新亮度。现改为 set 成功才 `render(v)`，失败 `render(get())` 回滚并提示「调整未完成」。
- **拖动途中关面板丢失本次调整**（`Leko/InkStyle.lua`、两个设置页）：`pan_release` 在面板关闭后不会送达，拖动值只停在预览。新增 `Slider:flush()` 与 `BottomSheet:flushSliders()`，`onCloseSheet`（点面板外 / 返回键）与两个 View 的 `close()`（关闭按钮）都调用，三条关闭路径都会补提交。
- **恢复默认排版写回已卸载的字体**（`Leko/LayoutSettingsView.lua`）：恢复前先用 `FontSelectionView.validateSelection()` 校验快照字体能否加载，失败回退 `cfont` 并置 `style._font_fallback_pending`，由 `ReaderView:consumeFontFallbackNotice()` 统一提示，不再静默 fallback。
- **二级回复去重误杀同内容回复**（`Leko/ParaComments.lua`、`Leko/review_popup/widget.lua`）：`normalizeReplies()` 保留服务端 `id`（只收 string/number，防 table 被 `tostring` 成 `table: 0x…`）；`widget.lua` 去重改为 `seen_ids` / `seen_legacy_text` 双表——有 id 按 id 判重，旧缓存无 id 才用 `user_name\0text` 兜底，两条 id 不同但内容相同不误杀。无需升 `COMMENTS_CACHE_VERSION`。

### ♻️ 清理
- **`isNightMode()` 恒 false 的 7 处死分支**（`Leko/ReaderView.lua`）：夜间模式改走 KOReader 全局 framebuffer 反转后，页眉、页脚、标题、正文、气泡、页面背景的 `isNightMode() and COLOR_*` 三元永远走日间分支。现统一收敛为固定日间色，删掉 `chrome_color` 及 `fgcolor`/`bgcolor` 冗余传参；函数本身保留，仅为兼容可能的外部调用。
- **段评 face 缓存无上限**（`Leko/review_popup/face_factory.lua`）：缓存键含字号（12~72/0.5）× 字重（0~5.5/0.25）× 6 个变体，反复调排版会持续堆 face（每个还带 fallback 链）。新增 `MAX_FACE_CACHE = 128` 与 `face_cache_count`，到顶清空，`clearCache()` 同步重置。
- 过时注释：`doc_weight 0-3`、`字重 -3~5.5` 等 5 处统一为 `0~5.5`。

### 验证
- 115 个 Lua 文件语法全过；设置 UI 全过（新增 flush 提交、开关回弹、`FontWeight.MIN == 0` 断言）；段评结构 34/34；样式 15/15 + 14/14；页表签名专测 4/4；页脚端到端 `11/12 → 12/12`。
- Kindle / Kobo 双机部署，`Leko/` 下 113 个 `.lua` 与仓库全树 0 差异。

## [0.16.0-fixed.6.6] - 2026-11-29（小迭代）

> **本次两项：段评气泡不再挤占正文、章末页「本章页数」修正，不升版本号、不新增功能。** 书源、书架、阅读进度和已下载章节不受影响。

### 🎨 排版
- **段评气泡不再为正文让位**（`Leko/Paginator.lua`、`Leko/ReaderView.lua`）：删掉 `fitBodyLines()` 的 `tail_reserve` 参数及末行重排分支，正文恒按 `geometry.content_width` 整宽排版；`marker_width` 去掉 `content_width / 6` 截断，改用实测宽度判断。末行装不下 `[N]` 时新增 `marker_only` 独占行，行高取 `smallTextHeight(para_marker_face, bold)` 而非正文行高；页底剩余高度不足时回退贴末行并置 `marker_clamp`，渲染层据此左收气泡避免出屏。气泡命中区仍按真实落点计算，翻页边界不变。

### 🐛 修复
- **章末页「本章页数」差一页**（`Leko/ReaderView.lua`）：页表在段评计数异步到手前按「无气泡」建好，计数到达后 `reflowForParaReview()` 只重排当前页、`_chapter_page_cache` 未重建，章末页起点落在旧表末页之前被退化命中前一页（`11/12`、`12/13`）。现在 `_chapterPagesSignature()` 纳入 `para_counts`（有评论段号 + `math.min(n, 100)` 归一）及全部影响分页的样式字段，`_footerChapterPages()` 比对签名失配即丢弃旧表并重启构建；`_stepChapterPageTable()` 每批开头复核签名，避免分批途中计数到手产生「半旧半新」混合页表。

### 验证
- 115 个 Lua 文件语法全过；段评结构检查 26/26；页表签名专测 4/4；端到端复现旧表 `11/12` → 签名失配重建 → 新表 `12/12`。
- 真分页器四种场景：末行放得下 `T40:[7]`、放不下 `T45:-|M0:[7]`、无气泡 `T45:-`、页底只剩一行 `T45:[7]:C`。
- Kindle / Kobo 双机部署，`Leko/` 下 105 个 `.lua` 与仓库全树 0 差异。

## [0.16.0-fixed.6.6] - 2026-11-28

> **本次重点：阅读界面与设置页整体重做。** 排版、设备控制改成不遮正文的底部弹窗，排版刻度细化到连续档；顶/底菜单统一风格；翻页动画与全刷交回 KOReader 全局设置；新增横屏阅读与退出自动回竖屏。书源、书架、阅读进度和已下载章节不受影响。

### ✨ 新增
- **排版设置底部弹窗**（`Leko/LayoutSettingsView.lua`）：`covers_fullscreen = false` + `BottomContainer`，正文留在屏幕上方；六行滑块 `sliderRow()` 支持 tap 定位 / hold 拖动 / ± 微调（`StepBtn`），拖动中只走 `preview_callback` 刷新右侧数值（`value_w = W.px(56)`），松手 / 点按才 `callback` 提交，避免墨水屏每拖一格就整页重排。可存为默认排版，或一键复位 `body_font_size` / `body_weight` / `line_spacing` / `paragraph_spacing` / `paragraph_spacing_em`。
- **设备控制底部弹窗**（`Leko/DeviceControlView.lua`）：新增屏幕方向三 `Pill`（竖屏 / 逆时针 90° / 顺时针 90°），点击用 `UIManager:broadcastEvent(Event:new("SetRotationMode", opt.mode))` 让宿主一起转；亮度、色温直接读写设备电源管理并取原生刻度（`fl_warmness_min` / `fl_warmness_max`，Kobo 上是 1–10），不再显示百分比；夜间模式、翻页动画、段评气泡各占一个 `Switch` 行。
- **阅读状态栏细分开关**：`Storage` 默认样式新增 `show_title` / `show_time` / `show_battery` / `show_wifi` / `show_page` / `status_minute_refresh`，`showStatusMenu()` 里 `_statusToggle(key, label)` 逐项落回 `style`，页眉页脚总开关保留；`_ensureClockTimer()` 跟着 `status_minute_refresh` 启停。
- **横屏只用于阅读**：`onSetRotationMode(mode)` 转屏后重设 `dimen`、按 `start_position` 重新 `Paginator:makePage`，再 `UIManager:setDirty(nil, "full")` + `rebuild("full")`，不必先翻一页才恢复；`closeReaderNow()` 与 `BookshelfView:onClose()` 退出前先 `UI.resetPortrait()`，`BookshelfView:rebuild()` 按 `Screen:getWidth()/getHeight()` 重排，退出到书架或 KOReader 一律回竖屏。

### 🎨 排版与界面
- 六项刻度：字号 12~72 / 0.5；字重 `FontWeight.MIN/MAX/STEP` = -3~5.5 / 0.25（`FontWeight.factor()` 映射 FreeType 仿粗强度：≤0 不变粗，0~3 沿用 `0 / 1/8 / 1/4 / 3/8` 四档并线性插值，3~5.5 升到 `1/2`，旧 0/1/2/3 存档视觉不变）；行距 80%~200% / 10%，存 `line_spacing = (pct - 100) / 100`；段距 0~2em / 0.25em，存 `paragraph_spacing_em`，`applyStyleChange()` 按 `body_font_size` 换算成 px，老存档缺这个字段时按 `paragraph_spacing / old_size` 反推；左右边距 `ReaderMargins.values` 8~48 / 2；上下边距 2~40 / 2。
- **`ReaderMargins:columns()` 倒挂**：旧实现混用「每档至少少一列」和「直接取整」，会出现 28→30 边距变大而正文反而变宽；现从 8 逐档取实际列数并封顶，保证 8..48 单调不增；旧五档 `presets` / `legacyColumns()` 算法不动，老存档版面不变。
- 阅读页 `UI.footer` 四项统一 `font_size = 20`：「目录 / 排版设置 / 设备控制 / 刷新本章」。
- `UI.topBar()` / `UI.bottomBar()` 统一书架、书籍详情、封面浏览、手机导入书源页的顶/底菜单高度与字号；`CellButton` 设 `bordersize = 0` 去掉方框，`RULE_T = DIV_T = 2`、`LINE_COLOR = Blitbuffer.COLOR_GRAY` 画横线与竖分隔线；`getMenuMetrics()` 底部高度改 `max(56, h * 0.075)` 与顶部对称。

### 🔁 翻页与刷新
- 翻页动画读写 KOReader 全局单例 `G_reader_settings:isTrue("swipe_animations")` / `saveSetting("swipe_animations", v)`；翻页时 `Screen:setSwipeAnimations(true)` + `Screen:setSwipeDirection(direction == PageDirection.FORWARD)`，同章、跨章走同一条原生链路，不再用自研条带动画。此前 `require("G_reader_settings")` 必然失败、点了开关只空转，已改为直接用启动注入的全局单例。
- 全刷交给全局 `full_refresh_count` 自动升级，`setPage()` 里翻页一律 partial；删掉跨章单独插屏的净屏逻辑，不再和全局全刷重复闪屏。
- 夜间模式改为调 `devicelistener:onToggleNightMode()` 并 `G_reader_settings:saveSetting("night_mode", v)`，`Screen.night_mode` 是唯一真源；`ReaderView:isNightMode()` 恒 `false`，避免和全局 framebuffer 反转叠加成「看着没反」。

### ♻️ 清理
- 删掉整套已无入口的旧 ButtonDialog 排版菜单：`_layout_dialog` / `_refreshLayoutToggle` / `refreshLayoutMenu()` / `makeLayoutMenuButtons()` 约 350 行，以及 `InputDialog` / `SpinWidget` / `FontWeight` / `ReaderMargins` 的旧 import。
- 归档三个无引用模块：`SettingSlider.lua`（从未被 require）、`SwipeRefresh.lua` / `SwipeAnimation.lua`（改用 KOReader 原生动画后失效）；方向常量 `SwipeRefresh` 改名 `PageDirection`，避免与新命名混淆。
- 删无调用的 `UI.CellButton:setText()`、`InkStyle.S.panel()`、`DeviceControlView.onSwipeAnimationChanged` 回调；样式模块与测试脚本改为中性命名（`InkStyle.lua` / `check_reader_style.js`），产品代码与测试中已无外部插件字样。

### 验证
- 115 个 Lua 文件语法全过；`tools/lua_settings_test.js`、`check_reader_style.js`（10 项）、`check_sheet_style.js`（13 项）全过；`lua_para_test.js` 结构 10/10 过（沙箱里 `luasettings` 的报错是旧测试桩问题，与本次改动无关）。
- `diff -rq --exclude=.sdr` 全树比对 repo == Kindle == Kobo，0 diff；Kobo SSH `sync` OK。

## [0.16.0-fixed.6.5] - 2026-11-25（小迭代·续）

> **本次补两处：书山节点恢复、极扁表情图黑边，不升版本号、不新增功能。** 书源节点调整与段评配图裁边的收尾，书源、书架、阅读进度和已下载章节不受影响。

### 🐛 修复
- **书山节点 `http://1.94.248.5:7001` 恢复使用**：该节点 2026-11-20 因实测恒 502 被移出 `Shushan.HOSTS` 并列入 `Shushan.RETIRED_HOSTS`。现加回 `HOSTS` 末尾参与轮换，`RETIRED_HOSTS` 清空为 `{}`（字段本身保留——`hostOrder()` 直接索引它，删字段会 nil 索引报错）。慢节点由 `HOST_STATS` 动态排序自动沉底，静态末尾只作同档兜底；`hostOrder()` 逻辑未改。
- **极扁表情图（800×80、内容仅 80px）黑边仍裁不掉**：此前两处中间判据叠加把它判死——扫描上限 `math.floor(w * 0.45) = 360` 恰等于真实补边宽（`for k = 0, max_cols - 1` 只扫到 359），内容下限 `cw < w * 0.2`（80 < 160）先把内容判为不足。现上限改 `math.floor((w - 16) / 2)`（800 宽图为 392，永不越过内容中线），内容下限只留绝对值 `cw < 16`；防「整张图本身是黑底」误裁由内容区 5 列 `column_is_black()` 采样承担（`l + math.floor(cw * i / 6)`，i=1..5，避开两端边缘），5 列全黑返回 `0, 0`。此前「内容 ≥20% 宽」及 `cw < w * 0.2` 的中间判据由本条取代。

## [0.16.0-fixed.6.5] - 2026-11-25（小迭代）

> **本次修复段评配图两侧的黑边，不升版本号、不新增功能。** 图床的转码模板会把窄图扩成 800 宽，原图不足 800 时左右补纯黑，段评里看着像两条黑竖条；现在显示前会自动裁掉。书源、书架、阅读进度和已下载章节不受影响。

### 🐛 修复
- **段评配图左右纯黑竖边**：图床 `~tplv-1yzifmftcy-expand:800:0:0.webp` 的 `expand` 语义是原图不足 800 宽即补纯黑画布（`shrink` 在 `tos-cn-i-*` 上返回 403 不可用）。`pages.lua` 新增 `detect_side_bars_impl()` 按列扫描左右整列纯黑边，`is_black_color()` 兼容 8bpp 灰度与 RGB32 两种位图；安全阀要求左右对称、各 ≥4px、差 ≤2px、内容 ≥20% 宽（`cw < w * 0.2` 即放弃）且内容区采样有非黑像素（黑底图不裁）。命中后 `_renderTrimmed()` 用 `blitFrom()` 带源偏移只拷 `[l, 0, cw, sh]`，再 `scaleBlitBuffer()` 按内容比例放大居中。
- **宽幅图（800×166、左右各 280px）漏裁**：旧扫描上限 `max_cols = 0.35w = 280` 与保护阈值 `l + r >= 0.7w`（280+280=560）边界重合，被判为内容不足 30% 而永不裁；现上限放宽到 `0.45w`，判据改为 `cw < w * 0.2`，800×166 正常裁出 240×166。
- **裁后仍被排成扁矮框**：`singleImageBox()` 原仅按接口 `pic.w/pic.h` 定占位，裁完又被压回原比例；现优先取裁后尺寸 `pic._cw or pic.w`、`pic._ch or pic.h`。`measurePics()` 在分页前解码已落盘的图并写回 `_cw/_ch`，比例偏差 >2% 时 `invalidateLayout()` 清布局缓存重排；图落盘后 `invalidateImage()` 重判文件、恢复滚动位置，不跳屏。

### ♻️ 清理
- 图片校验统一走 `ReviewPics.is_image_bytes()` / `looks_like_image()`，移除重复的魔数判断与中间数组；行为不变。

## [0.16.0-fixed.6.5] - 2026-11-24

> **本次是 6.4 段评功能的稳定性修复，不新增功能。** 修掉续拉失败后按钮失效、错误响应被当成图片缓存、计数显示不一致这几处会直接影响阅读的问题；同时清理了不再使用的代码。

### 🐛 修复
- 段评「继续加载」失败或被取消后，按钮一直点不动：现在失败即复位，可以直接重试。
- 段评配图偶发一直显示灰框：服务端返回错误页或下载中断时，内容不再被当成图片写入缓存；已经存在的坏图会自动删除并重新下载。
- 「本页段评」列表把 `99+` 显示成「100 条」：现在与正文气泡一致，显示 `99+`。
- 服务端不返回下一页游标时，续拉可能把上一批评论重复返回：改为按本页实际返回的条数推进。

### ♻️ 清理
- 移除未使用的模块引用，以及段评图缓存中从未被调用的统计/清理代码；现有行为不变。

## [0.16.0-fixed.6.4] - 2026-11-24

> **本次重点：段评弹窗展示全面升级。** 二级回复、评论图片、字号符号与排版全部重新调整；同时修掉「99+ 变 99」「二级回复点开没内容」「评论里出现 [图片] 文字却看不到图」等问题。段评图片可以点开全屏查看。书源、书架、阅读进度和已下载章节不受影响。

### ✨ 新增
- 段评支持显示图片：评论里的图片直接出现在弹窗里，点一下全屏查看；图片按需后台下载并缓存，同一张图不会重复下载。
- 二级段评（回复）完整显示：回复列表、回复人、回复对象都能看到，回复里的图片同样支持点击全屏。
- 段评弹窗内左右滑动，可在有段评的段落之间切换（没有段评的段落自动跳过）。
- 「继续加载」按钮加宽并加大上下留白，不再挤在屏幕底边。

### 🎨 排版调整
- 弹窗内各级文字按正文字号的比例取值：评论正文和引文 93%，一级作者行 86%，二级回复正文 90%，二级作者行 84%，「展开/收起」按钮 93%。
- 评论 id 前加 `·` 分隔符，点赞数显示为 `· ♥ 数字`；二级回复用 `↳` 引导，回复谁写明「回复 @某人」。
- 「展开/收起 N 条回复」用 `▸`（收起）/ `▾`（展开）箭头提示可点击。
- 二级回复整体向右缩进一档，评论之间保留淡灰分隔线；多页滚动时按页拼接绘制，翻页不再出现显示不全或空白页。

### 🐛 修复
- 段评气泡数字 `99+` 被显示成 `[99]`：现在正确显示 `[99+]`。`[99+]` 只表示「100 条以上」，不是只加载 99 条，列表可以继续往下加载。
- 部分书（如《十日终焉》）段评气泡消失：修正 `99+` 计数解析并清理错误的空缓存，气泡恢复显示。

## [0.16.0-fixed.6.3] - 2026-11-20

> **本次重点：书源适配书山 v6 接口。** 书山服务端已升级到 v6（登录令牌、章节授权串、返回字段顺序都有变化），旧驱动按 v5 的格式请求和解析，于是出现「点开书一直转圈」「目录卡住」「正文和章节标题对不上」。本次把书源驱动整体适配到 v6，同时保留对新旧两种返回结构的兼容，老书新书都能打开。**书源随插件自动更新，不需要重新导入**，书架、阅读进度和已下载章节都不受影响。

### ✨ 新增
- 翻页动画改为四档：关 / 快 / 正常 / 慢（阅读设置里一个按钮循环切换，设置会被记住）。档位同时决定条带数与间隔，快档刷新次数更少、明显更快。
- 书源适配书山 v6 接口：令牌过期自动重登、授权串自动刷新、新旧返回格式自动识别；旧目录缓存自动作废重建。
- 书旗段评可看：改从章节评论里按原文引用匹配回段落（覆盖热门前 60 条）。
- 打开书籍详情页即预取第一章，冷门章节不用再白等。
- 段评凭证后台预热：读到有段评的章节就提前备好登录令牌，首次点气泡不用再等「人机验证 + 登录」（慢设备上可能要几十秒）。

### 🐛 修复
- 段评弹窗顶部引用的段落原文显示为乱码或直接没了（QQ 阅读尤其明显）：改为优先使用本地章节里的原文，服务端只作兜底。
- 点段评气泡偶尔没反应：命中范围放宽到气泡所在整行，不再要求精准点到小气泡上。
- 段评气泡挂错段落：原按气泡出现顺序编号，现按气泡实际所在段号定位。
- 七猫段评点开为空：改用段落内容指纹查询（不是段号）。
- QQ 阅读段评点开为空：恢复 1 基段号（`para` 0 是章节标题槽）。
- 段评计数长期不更新：有评论 7 天、空结果 12 小时。

### ⚡ 优化
- 请求启用 gzip：目录 973KB → 78KB（约 6.5 秒 → 0.4–1.4 秒），搜索约 8 秒 → 1.3 秒。
- 正文与段评计数并行请求，内存紧张时自动退回串行。
- 后台预取章节时顺带预热段评计数。
- 接口节点按实测延迟排序，慢节点沉底，摘掉一个长期 502 的节点。
- 冷门章节首次抓取超时 30 → 60 秒。
- 段评「人机验证」求解改用系统 libcrypto 加速：慢设备上从最长几十秒降到约 1 秒；库不可用时自动回退原实现。

## [0.16.0-fixed.6.2] - 2026-11-07
### ✨ 新增
- QQ 阅读段评支持「继续加载」：此前 QQ 段评只显示接口返回的第一屏十几条、底部没有翻页按钮；现在按服务端的时间戳游标逐页拉取，首次打开约 24 条，每点一次「继续加载」再追加约 10 条，翻到最后一页自动收起按钮。番茄、七猫的段评行为不变。

### ⚡ 优化
- 段评气泡里的数字字号由正文的 80% 调大到 90%（27px 正文下由 21px 变为 24px），气泡更容易点中。

### 📝 补记（6.1 附件就地更新，当时版本号与日志未变）
- 页眉右上角移除时间，只留 Wi-Fi 与电池图标，并在电池图标旁补回电量百分比（如 `85%`）；左上的章节名不变。
- 页脚左下角由书名改为当前时间，每分钟自动走字；右下角仍是本章页数与全书进度（如 `12/37  32.15%`）。
- 以上随 6.1 的附件替换一起发布；6.1 条目里「页脚左侧显示书名」「图标取代电量百分比文字」是 11-01 初版的描述，最终以本节为准。6.2 保持此布局。

## [0.16.0-fixed.6.1] - 2026-11-01
### ✨ 新增
- 页脚显示本章的精确页数：`12/37` 表示本章第 12 页、本章共 37 页（原来只有「本章 45%」）。章页表在后台分批构建，构建期间显示 `--/--`，不影响翻页手感。
- 页脚显示全书进度，精确到小数点后两位（如 `32.15%`），与本章页数并排显示。
- 页脚左侧改为显示书名。右侧数字占多宽就实时让位，只有书名确实放不下时才截断成「…」。
- 页眉右侧新增 Wi-Fi 与电池图标，取代原来的电量百分比文字；时间每分钟自动走字，Wi-Fi 连接、充电状态变化时自动更新。

## [0.16.0-fixed.6] - 2026-10-24
### ✨ 新增
- 新增「清理目录缓存」。目录缓存远比正文占空间（十来本书可达十几 MB），之前只有「清理已下载章节」所以清理效果不明显。清理后书架、进度、已下载章节保留，下次打开需联网重新解析目录。
- 新增「目录缓存和已下载章节」一键清理。

### ⚡ 优化
- 存储管理页由 14 行精简为 6 行，按「临时缓存 / 书籍缓存 / 日志与导出 / 诊断信息」分组，功能一项不少。
- 「已下载章节」改显章节文件的真实大小（之前显示整个书籍目录的占用，数字与清理效果对不上）。
- 目录缓存自动瘦身，同一本书约省 20%，旧缓存自动兼容。
- 子菜单里完成清理后停留在当前分组，不再弹回第一屏。
- 段评弹窗：评论之间加淡灰分隔线，评论字号接近正文（作者·点赞行小一档）；字重跟随正文字重四档设置，字色与正文对齐，长评论不再比正文扎眼。
- 段评弹窗移除长按操作菜单（复制 / 二维码），读评论手感更接近普通正文。

## [0.16.0-fixed.5] - 2026-10-20
### ✨ 新增
- 正文新增「字重」设置：正常 / 微粗 / 中粗 / 加粗，只影响正文文字，选择后立即生效并保存。
- 排版设置新增「恢复默认」，一键还原字号、字重、行距、缩进、段距、边距和页眉页脚（不会换掉你选的字体）。
- 书籍详情页显示阅读进度：把原来的「章节：158」改为「第 12/158 章 · 8%」，一眼看出读到第几章；没读过的书仍显示「共 158 章」。

### ⚡ 优化
- 阅读设置菜单重新分组，由两页压缩为一页，不用翻页就能点到「关闭」。
- 字号点一下加 1，长按才弹数字键盘。
- 字重按钮长按直接回到「正常」。
- 段评关闭时「本页段评」置灰并注明「段评已关」。
- 移除「镜像：xxx」一行，镜像本来就由内置书源自动轮换。

### 🐛 修复
- 修复书籍详情页封面没有铺满、上下留白的问题，现在封面与卡片等宽等高。

### ♻️ 重构
- 精简正文排版与段评相关的代码和注释，功能与显示效果不变。

## [0.16.0-fixed.4] - 2026-10-15（小迭代）
### ⚡ 优化
- 七猫段评表情兼容更多写法：除下划线外，`[小七:神评]`、`[小七*微笑]` 这类写法也能正确识别（原来只认下划线形式）；另补充「二哈」表情。
### 🐛 修复
- 修复点击段评气泡时命中区偏移、点不中的问题；现在点气泡不会再误触发翻页。

## [0.16.0-fixed.4] - 2026-10-14（小迭代）
### ✨ 新增
- 段评支持显示表情符号。番茄、QQ阅读、七猫三个平台的段评中常见的表情码现在能正确还原为表情符号显示（如番茄的 `[奸笑]`、QQ阅读的 `[emot=default,21/]`、七猫的 `[小七_笑哭]` 等）。插件内置了开源表情字体并随包分发，安装后重启阅读器即可生效。
### 🐛 修复
- 修复 QQ 阅读段评整体错位一段。QQ阅读的段落编号以 1 起始、且 0 号专指章节标题，此前三平台统一按 0 起始发送请求，导致 QQ 每段评论都前移一段（第 k 段的评论显示在第 k-1 段）。现已按平台分别处理编号基准，QQ阅读的段评与正文逐段对齐。

## 0.16.0-fixed.4（本地定制版）
### ⚡ 优化
- 书架界面改版。封面改为网格排列并直接拉伸填满卡片（带圆角与阴影），条目仅显示一行书名；点击或长按均进入书籍详情页，阅读从详情页「继续阅读」按钮发起。采用稳定版书架实现，避免此前版本的崩溃问题。

## 0.16.0-fixed.3（本地定制版，原 0.17.24）
- **修复：段评弹窗切到评论少的段时，仍残留上一个段的「继续加载」按钮**。弹窗按位置池化复用（`ReviewPopup._pool` + `widget:_reopen`），`_reopen` 对 `more_text` / `on_more` 用了 `if opts.xxx ~= nil then` 守卫——切到「没有更多评论」的段时调用方传 `nil`（或不传），守卫判定为「不更新」，于是旧段的按钮文字和它的回调（指向旧段下一页 cursor）被原样保留，新弹窗底部仍挂着旧按钮，点了会去拉错一段的下一页。改为与首次构造一致、每次都无条件覆盖（含 `nil`）；「同一段续拉」与「拉完最后一页应隐藏按钮」两种路径也一并正确。
  - 回归：改动文件 luaparse 语法检查通过；走查确认切段 / 续拉 / 拉完三种路径下 more 按钮状态均正确。

## 0.17.23（本地定制版）
- **修复：段评弹窗点新气泡不从第一页看起**。弹窗按位置池化复用（`ReviewPopup._pool` + `widget:_reopen`），旧逻辑在 `_reopen` 里无条件把上一次弹窗的滚动偏移量恢复过来——这只对「同一段继续加载」有意义，点另一个段的新气泡时复用的还是被滚到一半的那个 widget，于是新弹窗也从中途位置开始。
  - 给弹窗带上段标识 `paragraph_key = chapter_index:paragraph_index`（`_presentParaComments` 传入，`widget` 记录在 `_para_key`）。`_reopen` 只在 `paragraph_key` 与池中一致（即同一段续拉）时保留滚动位置；换了新一段一律归零从第一页看起。
  - 回归：段评单测 167 项 PASS、0 FAIL；三文件 luaparse 语法检查通过。

## 0.17.22（本地定制版）
- **新增：清理已下载章节**。存储管理页里「已下载章节」原来只是灰色的占用显示，章节文件一直只能按书逐本删（书籍菜单 → 删除本地数据）。现在这一行变成可清理项：点「清理已下载章节」→ 二次确认，把**全部书籍**（含已移出书架但文件还在的目录）的章节文件一次清空。
  - 书架、阅读进度、目录、封面、书籍元数据全部保留；重新打开某章时会自动重新下载（章节在不在磁盘上本来就是按文件存在性实时判断的，`chapterOnDisk` 读 `lfs.attributes`，所以清掉目录即可自愈，不需要重写 `toc.lua` 的 `downloaded/path` 标记）。
  - 清理前逐本取消整本缓存任务（`BookService:cancelFullBookCache`），避免低优先级子进程在删除后又把 `chapters/` 目录重建出来——与「删除本地数据」同一条防线。
  - `Storage` 新增 `listBookDataIds` / `clearBookChapters` / `clearAllBookChapters`；「存储占用」说明文案同步更新。
- 回归：全套离线单测 **341 项 PASS、0 FAIL**（identity 38 + shushan 78 + para 167 + tmpname 7 + native_diag 51）；改动文件 luaparse 语法检查通过。

## 0.17.21（本地定制版）
- **新增：七猫小说的段评**（此前只有番茄 / QQ阅读）。七猫的协议与前两家完全不同，三处差异都实测钉死后才落码：
  - **定位方式是内容指纹而不是段号**：`/para?source=qm` 回的 `paragraph_id` 是 `md5(段落原文)[:8]`。口径实测（《全球灾变之末日游戏》第 1 章 198 段）：按「去掉首尾空白后的段落原文」算 md5 能命中 196 个且与段落顺序逐一对齐，不处理只命中 1 个。关键在首尾空白——七猫每段以两个全角空格（U+3000）开头，而 Lua 的 `%s` **不匹配 U+3000**，所以归一化把全角空格 / NBSP 的字节显式写进字符类。指纹对不上的段（约 2 段/章，后端文本与当前正文有细微版本差异）自然落空不出气泡，绝不会把评论错位挂到别的段上。
  - **item_id / content_md5 只在目录给的原始章节 url（curl）里**，不在章节 url 载荷的固定字段里（载荷字段集不能随便加：一改已落盘目录就会解包错位），所以从 curl 解析；缺 content_md5 时计数直接早失败并说明原因，不让读者白等一次注定失败的网络往返。
  - **评论一次给全、没有分页**：`/paras/proxy_qmidea?action=paragraph_first` 把一段的评论分成 hot_zone（实测 5 条）与 time_zone（实测 30 条）两区，合并按 comment_id 去重（网页端同款做法）；续拉接口 `paragraph_more` 实测无论怎么传 `next_id`/`hot` 都回 0 条、`paragraph_first` 顶层 `next_id` 恒为空（书山后端的七猫分页是坏的，网页端的「加载更多」同样出不来），所以「继续加载」在七猫上不出现——与 QQ 同策略。
- 指纹计算用 leko 自带的纯 Lua `Leko/Digest`（不依赖 KOReader 的模块布局），在分页子进程里一章几百段的 md5 开销可忽略；计数结果换算成与番茄 / QQ 完全相同的 `{段号 = 计数}` 格式，分页器与弹窗不需要知道平台差异。
- 离线单测 `tools/lua_para_test.js` 扩到 **157 项 + 10 项结构检查**：新增「七猫」一节 23 项（curl 解析、指纹口径含全角缩进交叉验证、指纹→段号映射、计数 URL 带 content_md5、缺 md5 早失败、评论一次给全 35 条、无下一页、越界/空白段算不出指纹时如实报错）。测试沙箱为真跑 `Digest.lua` 补了 LuaJIT 语义的 `bit` 垫片（fengari 是 32 位有符号整数，`0xffffffff` 字面量是浮点、直接进位运算会抛错；`rshift` 按逻辑右移用除法模拟），md5/sha1/sha256 输出与 Python hashlib 逐字一致。全量回归 **331 项**通过。

## 0.17.20（本地定制版）
- **去掉段评弹窗里的「分段提示」**。0.17.18 引入的想法式弹窗，在「段落号与服务端对不上」时会往列表最前面插一条 `⚠ 这一段的分段与服务端不一致，下面的评论只作参考。`——现在整条移除。读者点开弹窗是为了看评论，不是看我们的分段假设对不对；而实测真正会踩到它的场合（番茄的 `para_src_content` 回 `"1"` 这类短 token、QQ 的 `lineContent` 为空）本来就已被判成「服务端没给原文」，剩下的触发面既窄又不可预期。
- 顺带清掉**只为这条提示存在**的整条判定链：`ParaComments.verifyAlignment` 连同注释一并删除，ReaderView 侧的 `options.alignment` / `ctx.alignment` 传递也随之去掉（续拉回调不必再把上一次的比对结果带下去）。段号越界依旧会被丢弃（0.17.18 的行为不变），只是不再向读者播报。
- 离线单测相应调整：删掉 7 条「对齐校验」断言；另有三处原本借 `verifyAlignment` 表达契约的断言，改为直接断言 `fetchComments` 的返回值（短 token 噪声被过滤成空串、服务端回传的段落原文非空）。段评单测 **134 项 + 10 项结构检查**通过，全量回归 **308 项**通过。

## 0.17.19（本地定制版）
- **段评取数改到子进程，不再冻结界面**（参考番茄插件的做法：横幅提示 + 请求丢子进程）。原来段评是同步阻塞的：服务端每页稳定 4–5 秒（实测 `count=20` 均值 4.3s，`count=40` 直接被拒），首屏还要连拉两页，于是「翻章自动补计数」和「点气泡拉正文」都会让整台机器几秒内不响应任何输入。现在新增 `Leko/AsyncParaReview`，把计数与评论两类请求都交给子进程跑，父进程轮询、到点回调；并发仍走 `Leko/ProcessBudget` 排队（不能自开一条路，Kindle 上多个子进程同时 fork 会把内存峰值推上去、严重时框架重启）——正文走前台道（读者刚点的），自动补计数走后台道（前台书籍任务要跑时让路）。
- **可取消的等待提示**：延迟 0.4 秒才出现（缓存命中只要一两百毫秒，一上来就盖遮罩会白闪），出现后**点一下就能取消**，不用干等；请求在换章 / 关阅读器后回来会被 token 判为过期直接丢弃，不会在别处凭空弹出弹窗。
- **修复：排队超时会把 ProcessBudget 的额度漏掉**（这条是异步化新引入的缺陷，被单测设计时逮到）。排队期间票只在 ProcessBudget 的队列里，超时后不退票的话，这张票将来一定被派发：那时 `spawn` 会真的 fork，而 `_poll` 一看 `finished` 就立刻返回、永远走不到释放，于是这条 lane 被一张不会释放的票堵死——之后自动补计数乃至前台书籍任务都排不上队。现在超时会退票，并置 `cancelled` 让「万一已经派发到」的那次 spawn 立刻把票还回去。
- **修复：续拉可能把同一批评论重复追加**。续拉点改为永远取**缓存尾部**（以服务端游标为准，因为它会跳过被丢掉的纯图片评论），调用方给的 `cursor` 只用来表达「我这不是首次打开」，不参与定位。原实现允许从已加载区间的中间再拉一次，而缓存是读-改-写，重复条目会一直留在里面。
- **镜像记忆要同步回父进程**：子进程里选中的镜像只写在它自己的 source 副本上，不同步回来会有两处代价——下一次 `hostOrder` 又把失效镜像先试一遍（白等一个注定失败的往返，正是「很慢」的一部分），以及「这批计数是不是当前镜像取的」永远判成过期，每翻一章都重拉一次。现在子进程把实际使用的镜像一并回传，父进程用 `rememberSourceHost` 写回 `source.login_info`。
- **气泡规格对齐番茄插件**：番茄侧的 CSS 是 `a.para-comment { font-size: 0.8em; font-weight: bold; margin: 0 1px }`，现在 leko 的气泡也改成**正文字体族 × 0.8 加粗**并留一道缝（原来是 `smallinfofont` 0.72 不加粗）。分页器预留宽度与渲染落点共用 `geometry` 里同一份 face / bold / gap：`bold` 必须两侧一致——`TextWidget` 内部会走 `Font:getAdjustedFace`，正文那一族若存在真实粗体变体，字宽会变，只在一侧加粗会让气泡偏出命中区、点气泡变成翻页。
- 离线单测 `tools/lua_para_test.js` 扩到 **141 项 + 10 项结构检查**。新增第 10 节「异步取数层」：沙箱里 `ProcessBudget` 与 `SubprocessPayload` 都是**真实现**在跑（只有 fork 与时钟是假的），覆盖「计数表带 pid=0 跨 JSON 边界不走形」「评论首屏两页 / 续拉从缓存尾部接上」「取消后回调不再开窗且额度归还」「重复发起顶掉旧请求」「排队超时退票（含反证：裸映射过 JSON 后读不到 pid0）」；另加 10 项静态结构检查钉住 ReaderView / Paginator 的关键接线与气泡规格。全量回归 **315 项**（另 10 项结构检查）通过。

## 0.17.18（本地定制版）
- **段评弹窗改为微信读书「想法」式富排版**——弹窗顶部是这一段的引文，之后每条评论是「▸ 昵称 · ♥赞」一行加正文，长内容在底部弹窗内上下滚动；点左右半屏翻页、点弹窗外或按返回键关闭。排版管线（分段 / 分页 / 位图缓存）移植自番茄插件的 review_popup，字体与字号直接跟随当前正文排版（`style.body_font` / `body_face.size`），不走 crengine 解析。分段对不上时在最前面插一条提示，评论只作参考（该提示已于 0.17.20 移除）。
- **修复：不管多少条评论，点开只有 20 条**。三处成因：
  - 服务端只稳定接受 `count=20`（`count=30/40` 一律回「获取评论失败」，`count=50` 三成概率挂 20 秒以上），所以「看到更多」不能靠调大单页，改为**首次打开连拉两页**，底部再挂「继续加载（还剩 N 条）」按服务端 `cursor` 续拉。
  - **镜像会对同一段回「空壳」响应**：`200` + 空 `data_list` + 连 `common_list_info` 都没有（实测 v3 时好时坏，同时刻 v4 正常）。原先的校验只看 `data` 是不是表，于是请求停在坏镜像并把空页当成结果。现在要求响应「要么真有条目，要么明确 `has_more=false`」，不满足就当这台没给出数据、继续轮换下一台。
  - 第二页失败不再被当成「到底了」：保留已取到的内容并保持 `has_more=true`，读者再点一次即可重试同一游标。
- **修复：续拉可能让条数反而变少**。评论缓存按镜像分桶（同一段在不同镜像上是两份数据），原生源在某次请求里换镜像后，当前桶里没有「上一次那批」；若照着调用方给的游标直接拉，会交出一份中间缺几十条的列表。现在游标只在「本地这批确实覆盖到那里」时才作数，否则退回从本地尾部接着拉（缓存为空时即重新连拉两页），绝不交出带空洞的列表。
- **修复：协议参数不能带小数点**。`cursor` / `para` / `count` 改用整数格式化：`tonumber(服务端 JSON)` 得到的是浮点数，某些实现下 `tostring` 会给出 `"20.0"`，服务端不接受（段号本身也是从分页器一路算出来的）。
- **段评气泡更小、超过 99 显示 99+**：气泡字号改为正文字号 ×0.72（下限 11），并只按气泡自身字高占位，不再按正文行高撑开；计数超过 99 时显示 `[99+]`，三位数不会把段末行的留白撑宽。QQ 阅读侧服务端不支持翻页，一律不显示「继续加载」（否则同一批评论会被追加一遍）。
- 离线单测 `tools/lua_para_test.js` 扩到 **105 项**：新增「首次打开连拉两页」「续拉只请求一页且不重复前面几页」「热段落（后端报十万条）三页链」「坏镜像空壳响应必须被拒并继续轮换」「部分失败不宣称到底」「旧缓存（无续拉位置）兼容」六组；测试桩件的 `requestJson` 改为与真实现同语义（validate 通过才停下，可指定某台镜像返回什么）。真实响应 fixture 补 `comments_fq_p2.json`（同段第二页）与 `comments_hot_p1/p2/p3.json`（《十日终焉》第1章 para=0，后端报 105118 条）、`comments_hot_degraded.json`（空壳响应按实测形状复刻）。全量回归 279 项通过。

## 0.17.17（本地定制版）
- **新增：段评（段落评论气泡）—— 番茄小说 + QQ阅读**。排版菜单里打开后，本章有评论的段落末尾会出现 `[N]` 气泡，点气泡即读该段评论；另有「本页段评」一次列出本页有评论的段落。
  - 数据走书山聚合后端：计数 `GET /para?source=<fq|qq>&book_id=&chapter_id=`；
    评论正文 番茄 `/idea_comment?api=1&...`、QQ `/qq_comment?ajax=1&bid=&cid=&para=`。
  - 请求全部走原生书山驱动的通道（镜像轮换 / 凭据刷新 / 设备头统一），段评与正文天然落在同一镜像。
  - 排版：分页器只为「本段最后一行」预留气泡宽度（`fitBodyLines` 的 `tail_reserve`），
    末行装得下就完全不重排 ⇒ 不开段评时排版与之前逐像素一致。
  - 命中区按 OverlapGroup 实测落点建屏幕矩形，气泡优先于左右翻页分区判定。
  - 计数/评论都有内存 + 磁盘缓存（计数 1h、评论 6h），失败只在模型上留「本次会话别再试」标记，不阻塞翻页。
  - 实测：番茄的 `para_src_content`、QQ 的 `lineContent` 常为空或短 token ⇒ 段落对齐无法判定时按「无法判定」处理，
    并丢弃越界段落号，避免把评论挂错段或误报「分段不一致」。
  - **平台识别必须解 url 载荷**：书山目录落盘后章节只剩 `{title, url}`，`source`/`bookid`/`itemid`
    打包在 url 的 base64 载荷里（`CHAPTER_FIELDS`/`unpack_fields`）。只看 `chapter.source`
    会让「重启阅读器之后」的所有章节都判成「不支持段评」（装上了却永远不出气泡）；
    现在按需向 `Shushan:parseUrl` 解一次并按 url 记忆，内存章节不受影响。
- 新增离线单测 `tools/lua_para_test.js`（68 项，真实响应 fixture，含「落盘章节」与「镜像分桶」两组回归）；
  `tools/lua_shushan_test.js` 补章节载荷 pack/unpack 往返（真机 toc.lua 原文载荷）；全量回归 242 项通过。
## 0.17.16（本地定制版）
- **目录缓存格式版本化（TOC_FORMAT=2）**——0.17.15 改了章节描述符编码，但书架上已添加的书仍持有旧编码的持久化目录，QQ阅读等非番茄源开书依旧 503。现在 Storage 的目录缓存带 toc_format 版本，旧缓存一次性失效并自动重新拉取（主目录 + 阅读档案目录）。
## 0.17.15（本地定制版）
- **修复：非番茄源目录为空/正文失败——对齐 legado 书山新版协议**——书山 /catalog 对多数站点不再返回章节 url，legado 客户端用 buildChapterUrl 现场拼请求参数。leko 原来强制要求 item.url 非空 ⇒ 爱下/猫眼/速读谷等 20+ 站全部「目录规则返回空内容」；且 /content 请求体多了 name、非番茄分支用 book_id 而非 bookid/chapterid ⇒ 书旗/QQ阅读 503。现在：目录不再依赖章节 url（卷头跳过、按 legado 规则拼 cid/source/url(book)/bookid/chapterid/item_id/qm_url）；正文请求体与 legado 完全一致；响应 content 为 base64 时自动解码。PC 实测：书旗/爱下/猫眼/速读谷/圣武《诡秘之主》第1章全部 200 出正文。
## 0.17.14（本地定制版）
- **搜索排序：作者多数投票加权 + 镜像不去重（Sean 要求逐行展示）**——PC 实测《十日终焉》精确同名 28 行里 22 行是杀虫队队员真书（21+ 站点镜像）、6 行是同名假书（晋江同人或 1 章短故事）。rankedSearchResults 对精确同名行做作者投票：得票最多的作者（原书作者）加权置顶、作者为空小幅保留、不同作者（假书）沉底；同书镜像不再合并、逐行展示。
## 0.17.12（本地定制版）

- **修复：聚合源仍只出 1 条（第 5 个、真正的收尾点）**——LegadoSource 搜索结果解析循环里，global 关键词搜索遇到第 1 个 1000 分精确命中就 break（该早退只为换源设计）。设备文件日志铁证：ranked=10 但 UI 只收到 1 行。现在 global 模式不再提前 break，解析满「每源上限」。

## 0.17.11（本地定制版）

- **正文请求最多试 3 台镜像**（原为全池 6 台 × 30s，最坏 3 分钟，必被前台 45s 看门狗杀掉，表现为「书籍处理连续 45 秒没有新进展」）。快速失败并给出真实原因。

## 0.17.10（本地定制版）

- **错误透传：正文 201/403 不再只显示裸状态码**——书山服务端用非 200 夹带业务原因（实测 201=「VIP会员专享」），requestJson 现在解析响应 body 展示真实原因；VIP/付费/版权类原因直接终止镜像遍历，提示改为「换其他站点版本」。

## 0.17.9（本地定制版）

- **修复：聚合源仍只出 1 条（真正的根因）**——LegadoSource:search 懒解析分支里 global 模式  只保留 1 行并设 ，之前两层修复都在它下游。改为 ：扫描窗口扩到 60 行，去重排序后保留最多 N 行；精确同名命中仍提前结束。

## 0.17.8（本地定制版）

- **修复：聚合源仍只出 1 条（0.17.7 修复不彻底）**——inspect_limit 截断发生在去重之前，书山把同一本书的几十个站点镜像排在最前，前 N 条去重后只剩 1 行。改为对全量结果打分排序去重后再截断。

## 0.17.7（本地定制版）

- **修复：聚合源搜索只出 1 条**——global 模式每个书源只保留 1 条「最佳结果」，书山这类聚合源（单源返回几百条）被压成 1 行。改为 ：按相关性打分排序、同书（归一化标题+作者）去重、每源最多保留「每条书源最多 N 个结果」条。
- 新增 identity 断言（去重/排序/截断），全套 166 checks 全绿。

## 0.17.6（本地定制版）

- **修复：搜索结果仍只显示书源名**——origin 字段被中间层白名单（compactResult / SearchResultCache / 规则抽取）丢掉，三处放行后才真正到达结果行。

## 0.17.5（本地定制版）

- **搜索结果显示底层站点**：书山聚合的每条结果右侧现在显示真实来源（番茄小说 / QQ阅读 / 七猫……），不再只显示「书山聚合（原生）」。
- **只保留小说**：搜索结果过滤掉非 `novel` tab（漫画/短剧等不进结果）。
- 最新章节名不再重复拼站点前缀。

## 0.17.4（本地定制版）

- **修复开书必崩（全平台）**：0.17.3 里 `AsyncBookOperation` 调用了 `Util.tmpname()` 却漏了 `require("Leko/Util")`，全局 `Util` 为 nil，点开任何书都会弹「界面操作失败」（Kindle 与模拟器均复现）。已补上 require。

## 0.17.3（本地定制版）

修「搜索能出结果，但点开书崩溃」。MuMu 实测：0.17.2 之后搜「十日终」能出《十日终焉》，点开即弹「界面操作失败：unable to generate a unique filename」。

- **根因**：`AsyncBookOperation:start` 给后台开书进程生成进度文件时直接调 `os.tmpname()`。Android（bionic）没有可用的 `tmpnam`，该调用直接抛 `unable to generate a unique filename`——PC / Kindle / Kobo 不受影响，只有安卓必炸。
- **修复**：新增 `Util.tmpname()`——先试 `os.tmpname()` 并验证返回路径真的可写（先建后删），不可用就回退到 `<leko>/cache/leko-tmp-<时间>-<计数>.tmp`（各平台都挂在 KOReader 数据目录下，父子进程都可写）。`AsyncBookOperation` 与 `CryptoCompat` 的 3 处 `os.tmpname()` 全部替换（后者是 openssl CLI 兜底路径，防患于未然）。
- **回归**：新增 `tools/lua_tmpname_test.js`（7 项断言，fengari 模拟 Android 两种失败模式：tmpname 抛错 / 返回不可写路径），连同既有三套共 **159 项断言全绿**。

## 0.17.2（本地定制版）

修「全局搜索返回 0 个结果」与三处会崩的隐藏缺陷。起因是 MuMu 安卓模拟器实测：打开「📚书山聚合（原生）」→ 搜「十日终」，列表永远空，且没有任何报错。

### 全局搜索 0 结果（核心）

- **根因**：`BookIdentity:searchMatch` 里，3 个字及以上的关键词**只接受标题完全相等**（`normalized_title == title_query`），部分匹配分支被 `query_length <= 2` 卡住。书山 `/search` 实测正常返回 596 条（《十日终焉》排第一），但「十日终」对《十日终焉》全部被相关性过滤器丢弃——`AsyncSourceSearch` 不抛错、不记失败源，界面上只剩「找到 0 个结果」，毫无线索。
- **修复**：放开长度闸门，所有长度的关键词都走部分匹配；命中且锚定在标题开头的给 700 分、出现在中间的给 620 分（之前只有 ≤2 字才给 700/620）。精确相等仍走上面独立的 1000 分支，排序契约不变。
- **附带防线**：`AsyncSourceSearch:_finishIfIdle` 在结果为 0 但「已有源成功响应、且没有被跳过」时，补一句「**书源有响应，但没有标题与关键词相关的条目**」，以后这种静默空不再被误读成「源坏了」。

### 三处闭包捕获 nil 导致的崩溃

Lua 的局部变量作用域从声明语句**之后**才开始，所以 `local x = constructor{ callback = function() return x end }` 里回调捕获的是**全局 `x`（nil）**，触发 `attempt to index global 'x'`。这三处都在「取消不可中断的阶段」时才崩，平时不触发，属静默型缺陷：

- `SearchView.lua`：打开搜索结果页（`local view = SearchResults:new{... onBookAdded = function() ... view:... end }`）即崩，正是截图里 MuMu 崩溃的那次。
- `MainMenuView.lua`：取消「导入书源」进度时崩。
- `SourceBackupView.lua`：取消「恢复书源备份」进度时崩。

修复统一为「先 `local x`、再 `x = constructor{...}`」两行写法。

- **工具化**：把这类缺陷固化成 `tools/check_local_capture.js`（基于 luaparse 的 AST 扫描，排除字段名误报），扫全插件 98 个文件 0 命中（含 `QuickJS.lua` 的 `goto`——那是 LuaJIT 语法，luaparse 按 5.1 才报错，属预期，扫描器已豁免）。

### 验证

- 新增 `tools/lua_identity_test.js`（fengari 真跑 `BookIdentity:searchMatch` / `bestSearchResult`，配套 `identity_test_scenarios.lua`）：**30 项断言全绿**，覆盖「片段命中正解书名」「精确命中优先」「作者匹配」「空结果边界」。
- 三套离线测试合计 **152 项断言（identity 30 + shushan 71 + native_diag 51）全绿**。
- `version` 升到 0.17.2；`compatibility_version` 维持 9（本版不触及诊断档案，无需重播）。

## 0.17.1（本地定制版）

修「📚书山聚合（原生）」在书源列表与详情里的**错误诊断文案**。起因是真机截图：

```
状态：可使用
内容类型：文字
需要的功能：需要 JavaScript          ← 错
• 包含可选的登录功能
连接情况 / 连接结果：连接失败          ← 错
说明：没有可探测的 HTTP 地址           ← 错
```

三处都错，而且都是「诊断层不认识原生源」造成的，与书源能不能用无关。`compatibility_version` 由 8 升到 9，升级后会自动重算已存书源的兼容档案（内置源原地更新，保留 `enabled` 与运行态），无需手工操作。

- **能力文案**：`SourceStatus:capability` 现在先问一句「这是不是本机原生源」。是的话直接报 `<源名>内置原生驱动（不执行 JavaScript）`，不再走按规则体推断的 JavaScript 档案——书山的规则体里只有一个 `loginUi`，旧逻辑据此把它判成「兼容运行时 ⇒ 需要 JavaScript」，可实际上上游 JavaScript 一行都不会被加载。
- **不再计入 JS 惩罚**：`LegadoSource:analyzeCompatibility` 对原生源跳过 `jsLib` / 登录闸门 / 「使用内置 JavaScript 兼容运行时」这几条评分，等级保持 A，并改为记录一条正面说明。
- **连接探测改问原生驱动**：`SourceHealth:probe` 遇到 `leko://` 源时不再拿 `searchUrl` 去找 HTTP 地址（它当然找不到，于是恒定报「没有可探测的 HTTP 地址 / 连接失败」），而是调用驱动自己的 `Shushan:probe`，真实访问镜像的 `/detection` 并回填真实耗时与检查地址。列表行与详情随之显示「请求成功 120ms」「检查地址：https://v2.vossc.com/detection」。
- **探测必须待得住子进程的死线**：连接检查跑在 fork 出来的子进程里，`AsyncSourceProbe.SOURCE_DEADLINE = 7s` 到点就杀。因此 `Shushan:probe` 不走 `检测节点` 那种六台全扫，而是有明确的墙钟预算（`PROBE_BUDGET = 5s`、最多 `PROBE_HOSTS = 2` 台），超预算就收手并把已探到的原因列出来。
- **探测只读**：`Shushan:probe` 不调用 `_rememberHost`，不写首选节点。探测在子进程里跑，在那里落盘会和父进程的运行态缓存打架；真正改节点仍由 `检测节点` 按钮负责。
- **200 不等于活着**：镜像可能进程活着而上游已死（实测 v1 的 `/detection` 正常应答「书山聚合」而其 `/search` 返回空），也可能根本是另一台服务器回了 200。故把「这个镜像是活的」抽成 `Shushan:detectionOk`，`checkNodes` 与 `probe` 共用同一条判据（要求 HTTP 200 **且** 响应体含「书山」），避免健康检查说「请求成功」而搜索实际不可用。
- **内置说明源也一并修**：`leko://fixture` 这类本机内置资源现在记录为可用（说明「本机内置资源，不经过网络」），不再被判离线。真正没有 HTTP 地址的普通源仍保留原来的「没有可探测的 HTTP 地址」。
- 普通 HTTP 源的探测路径**逐行未改**（HEAD 优先、5xx 回退 GET、4xx 视为服务器可连接）。
- 离线验证：新增 `tools/lua_native_diag_test.js`（fengari 沙箱同时真跑 `BuiltinSources` / `SourceStatus` / `SourceHealth` / `Shushan` 四个模块源码，配套 `native_diag_preamble.lua` / `native_diag_scenarios.lua`），8 组场景 **51 项断言全绿**：原生源识别、能力文案、故障转移、坏响应体、全不通、探测预算、内置资源、以及普通源行为不变的对照组。该套测试在编写过程中就抓出上面「200 不等于活着」这一条真实缺陷。

## 0.17.0（本地定制版）

新增内置书源**「📚书山聚合（原生）」**：把书山聚合从「书源 JSON + JavaScript」改成 **Leko 自己用 Lua 实现的本地协议源**。`catalog_version` 与 `compatibility_version` 未变动，无数据迁移；`builtin_sources_version` 由 2 升到 3，升级后会自动重播内置源（原地更新，保留 `enabled` 与运行态）。

- 新增 `Leko/Shushan.lua`：登录（`/login`）、搜索（`/search`）、目录（`/catalog`）、正文（`/content`）四个接口的纯 Lua 实现，**不执行上游书源里的任何 JavaScript**，不再依赖 QuickJS，因而没有脚本求值超时、没有 6MB realm 内存上限、也不需要 WebView 处理登录页。
- 走 Leko 既有的本地协议短路钩子：`BuiltinSources:request` 接管 `leko://` 地址（原先只接管 `leko://fixture`，现已放宽到整个 `leko://` 前缀），书源规则退化成普通的 JSONPath 选择器 + 正文的 HTML 选择器，规则引擎其余流程完全不变。`LegadoSource:request` / `requestBinary` 现在会把 `source` 透传给钩子，原生驱动才能读到该源的登录信息。
- **多镜像逐请求轮换**：书山有 6 台镜像（`v1`–`v4`.vossc.com 与两个 IP:7001），各接口的可用性并不一致（实测 `v1` 的搜索上游已失效，返回空结果，而 `v2`–`v4` 正常）。因此不做「一次选定、长期固定」，每次请求都按「上次成功的节点 → 其余节点」的顺序尝试，某台返回业务级空数据就自动换下一台；只有 4xx 才提前中止（换个镜像也修不好一个坏请求）。失败的节点会逐台列进报错信息。
- **凭据失效自动重登**：遇到「缺少登录凭证 / 访问被拒绝 / 登录已过期」这类应答时，自动重新登录并把请求重试一次（每请求只重试一次，避免打转）。
- **登录信息落在书源运行态里**：邮箱／密码／设备ID 存在 `source.login_info`，密钥与当前节点存在 `_api_key` / `_host` 两个内部键（不出现在配置界面）。这些都写在 `sources/runtime/<id>.lua`，重新导入或重播内置源只覆盖规则体，**不会冲掉登录状态**。
- 登录界面（`loginUi`）在原生源上改为**原生按钮**：「登录书山」「检测节点」直接调用 `Leko/Shushan.lua`，不经过 QuickJS；同时跳过 QuickJS 按钮的静态能力闸门，原生源不再受「本机不支持该按钮」限制。
- 正文请求带 `X-Device-Id`（用户填写的已登记设备号）与 `X-Device-Type: android`，协议版本 `12`；正文是服务端直出的纯文本，本地再包成 `<article id="content">` 交给正文规则。缺少设备ID、设备号无效、服务端协议版本升级这三种情况都会给出可读的中文提示。
- **书本身份必须稳定**：Leko 用 `book_id = hashId(source_id .. "\n" .. book_url)` 认书，因此写进 `leko://shushan/book?d=…` 的字段只能是**不会随时间漂移**的（书源 / 阅读地址 / 书名 / 分类 / 作者 / 封面 / 简介 / 标签）。`wordCount` 与 `latestChapterTitle` 被刻意排除：它们随连载更新而变，一旦包进地址，书每次更新都会算成一本新书（书架多出一本、阅读进度接不上）。这两项本来也不需要——`ruleSearch` 直接从搜索响应里取。
- 离线验证：新增 `tools/lua_shushan_test.js`（fengari 沙箱真跑 `Leko/Shushan.lua`，配套 `shushan_test_preamble.lua` / `shushan_test_scenarios.lua` 与真实录制的响应夹具），13 个场景 **71 项断言全绿**，覆盖节点故障转移、密钥失效重登、卷头跳过、设备头与协议版本、正文 HTML 化、缺设备ID 提示、书本身份稳定等。该套测试在开发中就抓出三个真实缺陷：`Storage:saveSourceRuntime` 被以点调用（`self` 错位导致密钥静默落盘失败）、目录返回的数字 `cid` 被格式化成 `"1.0"` 回传给服务端，以及书本身份会被连载更新冲掉。

## 0.16.2（本地定制版）

新增番茄章节的**段评**（段落评论）。数据版本号（catalog / compatibility / builtin_sources）均未变动，无数据迁移。

- 排版菜单新增「段评：开/关」与「本页段评」两个入口，**仅当当前章节是番茄章节**（章节地址里带 `item_id`）时显示，其他书源看不到这一行。
- 开启后，本章「有读者评论」的段落会在段末行的行尾显示 `[N]` 气泡（计数超过 999 显示 `[999+]`）；点击气泡弹出该段的评论列表（评论人 / 正文 / 点赞数 / 作者标识），「本页段评」则汇总当前页所有带评论的段落。
- 新增数据层 `Leko/ParaComments.lua`：`/para` 取每段评论计数（内存 + 磁盘缓存，TTL 1 小时），`/idea_comment` 取评论正文（TTL 6 小时）。分页过程只做纯内存查询，**绝不在排版路径上发网络请求**；请求在页面绘制完成后异步发起，失败只记日志、不打断阅读。
- 段落号对齐：番茄的 `paragraph_id` 与 `Util.splitParagraphs` 产出的非空段落一一对应（0 基）。取评论正文时会用后端回传的 `para_src_content` 做一次对齐校验，对不上就不显示气泡，避免把评论挂到别的段落上。
- 分页器为气泡预留行尾宽度（`fitBodyLines` 新增 `tail_reserve`），且**只在「本段最后一行正好落在本页」时预留**，中间窗口不预留，因此未开启段评时或无需让位时，分页结果与改动前完全一致。
- 新增设置键 `para_review_enabled`（默认关闭）。

## 0.16.1（本地定制版）

- 「跨章净屏」改为调用 KOReader 的全局刷新：跨章翻页不再播放本地黑白条带波，而是整屏 "full" 刷新一次（`Screen.refreshFull`，与 KOReader 对角线滑动的整屏全刷走同一条 UIManager 刷新队列）。
- 该开关与「动画效果」解耦：关闭「动画效果」后同章翻页不再有动画，跨章净屏仍然生效；关闭「跨章净屏」则跨章翻页回到普通局部刷新。
- 移除 `Leko/ChapterWaveRefresh.lua`（条带波的实现与全部调用点），跨章净屏不再创建整屏临时 framebuffer。
- 设置键沿用 `chapter_clean_wave_enabled`，老配置无需迁移。

## 0.16.0（本地定制版）

基于上游 0.16.0（2026-09-09 发布）逐条移植本地定制，功能与 0.15.50 定制版保持一致：

- 翻页动画为“擦除渐显”（wipe）：旧页作底、新页逐条带显现，帧延迟 15ms，设备有硬件原生 swipe 也统一走软件动画。
- 排版设置：字号弹框手填（14–72）、字体粗细（正常 / 粗体两档）、首行缩进（关 / 2 字符 / 4 字符）、上边距 / 下边距独立调节（页眉固定在顶部不随上边距移动）。
- 页眉：左侧章名、右侧时间 + 电量（`[nn%]` 方括号），距屏幕顶 5px。
- 夜间模式：黑底白字（正文、标题、页眉、页脚同步适配）。

同时保留上游 0.16.0 全部更新：

- 中文整字行宽优化：行尾剩余空间平分给左右边距；页边距档位改为保证整列递减（ReaderMargins），修复左右留白不均与档位重复。
- 修复长段落、空白尾段与跨章边界产生的空白页。
- 页眉 / 页脚字号收紧；页眉显示时间。
- 翻页触控区重划：中央小块呼出菜单、左窄条上翻、其余下翻；支持的设备可在排版菜单直接调“屏幕亮度”。
- 接入 KOReader 原生阅读统计。
- 书源与引擎：聚合书源登录（loginUi）支持、目录增量复用（检查更新只重解析新增/变化章节）、搜索与检查更新性能优化、加密体系升级（PureCrypto）。
- 阅读设置菜单标题改为“阅读设置”。

## 0.15.50（本地定制基线，基于 0.15.49）

- 翻页动画改为“擦除渐显”（wipe）效果：旧页作底、新页逐条带显现，动画帧延迟默认 15ms，参考 Swipe_Animation.koplugin 实现；支持硬件原生 swipe 的设备也统一使用该软件动画。
- 排版新增“上边距”“下边距”两个独立设置：上边距调整页眉（或屏幕顶部）到正文的留白，下边距调整正文底部到屏幕下边缘的留白，页眉固定在顶部不随上边距移动。
- 首行缩进支持 2 字符 / 4 字符两档，替代原来的开/关开关，旧设置自动兼容为 2 字符。
- 页眉改为左侧显示章名、右侧显示当前时间和电池电量（电量以 [nn%] 方括号显示），且固定在屏幕顶部不随上边距移动。
- 字号由固定档位改为弹框手填数字（范围 14–72），不再限定几个档位。
- 排版新增“字体粗细”（正常 / 粗体，两档切换）和“夜间模式”（黑底白字，开关）两项设置。

## 0.15.49

- 精确保存并恢复章节内阅读位置，减少退出、重排版和换源后的跳读。
- 修复缓存进度条在排版、跳转等弹窗关闭后消失的问题。
- 补齐 Kindle 实体翻页键映射。
- 优化换源后的返回与续读流程，直接回到当前章节。
- 优化手动优先书源的搜索调度与超时重试顺序。
- 修复已有阅读器中从书籍详情点击“继续阅读”可能导致 KOReader 闪退的问题。
