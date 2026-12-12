## 目标
用户不用再管源：搜一部片只看到一张卡，点开自动播放当前网络下最好的源；播着卡了或断了，自动换到同画质的源，接着刚才的位置播。想手动时，排好序的源列表、画质菜单一步就到。

原则：
- 全部在 App 内完成，数据只存在本机，不依赖服务器
- 没把握就不自动换，宁可让你选
- 尽量写在新文件里，少改上游代码，方便继续合并映匣更新
- 只借鉴思路，不抄 LunaTV 等项目的代码

## 一、现有能直接用的基础
- **SourceHealth**：每个源的失败次数、响应耗时、冷却期（连败 2 次停 30 分钟，最长 6 小时），记录保留 7 天
- **SourceCheck**：“检查源”功能，3 个一组请求每个源首页
- **SourceStrategy**：把订阅里同一个站的多个变体归成一个“频道”，已有初步去重
- **搜索合并**：“按影片”模式已按片名+年份合并，卡片画质是从标题文字猜的
- **播放器信息**：右下角徽章读取的是真实视频流（分辨率、编码、HDR、帧率、音频）
- **同源换线路**：PlaybackLineFallback，每集最多自动换 2 次，只在同一个源内

结论：第一期在 SourceHealth 基础上扩展，不另起一套。

## 二、第一期：源体检与自动分类

### 1. 记录什么（每个源，按天汇总，保留 90 天）
- 搜索：次数、成功、平均耗时
- 详情：次数、成功、平均耗时
- 起播：次数、成功、首帧耗时
- 播放中：卡顿次数、卡顿总时长、播放失败
- 真实画质：每次播放结束记下播放器读到的分辨率、HDR、码率、编码
- 网盘额外：是否登录、是否转码版、实测下载速度

两种来源：
- **被动**：你平时搜索、播放时顺手记录，不额外耗流量
- **主动**：“一键体检”或定时体检，每次 3 个源并发，每个源 8 秒超时

### 2. 综合评分（0–100）
| 项目 | 权重 | 怎么算 |
|---|---|---|
| 画质 | 35 | 4K 100，2K 85，1080P 75，720P 55，480P 35，更低 20；HDR/杜比视界 +5 |
| 速度 | 25 | 实测下载速度 ÷ 视频码率，≥2 倍满分，1 倍 60 分，<0.7 倍 0 分 |
| 起播 | 15 | 首帧 <1 秒满分，3 秒 60 分，>8 秒 0 分 |
| 稳定 | 25 | 近期起播成功率和不卡顿率，越近的记录权重越高（14 天减半） |

新源没有历史时，稳定项先按 70 分算并标“数据少”，用几次后自然修正。

### 3. 自动分类（每个源只进一个主分组，按优先级判断）
1. **失效**：最近 3 次都失败，且 7 天内没成功过；或 5 次以上请求失败率 >80%
2. **需登录**：网盘没登录账号（不算失效，不扣分）
3. **4K**：一半以上的实测播放是 2160P，且稳定分 ≥60
4. **1080P**：多数实测 ≥1080P，且稳定分 ≥60
5. **稳定**：成功率 ≥90%，卡顿少，起播 <3 秒
6. **普通**：其余

另加类型小标签：采集站、爬虫站、网盘（可筛选）。直播源不参与。

### 4. 去重与自动隐藏
- 同站多变体：沿用 SourceStrategy 的频道合并，体检时只保留分最高的一个，其余提示“可合并”
- 失效源：开启“自动隐藏”后移到折叠的“失效”组，不再参与搜索；之后体检恢复正常会自动回来，也可手动恢复

## 三、第二期：一部片一张卡 + 自动选最佳源

### 1. 同一部片的判断（可信度分三级）
- **A 级**：豆瓣 ID 或 TMDB ID 相同（剧集加季号）→ 可自动
- **B 级**：标准化片名+年份相同，集数差 ≤1，探测时单集时长差 <3% → 可自动
- **C 级**：只有片名对得上 → 不自动，放进“可能是同一部”分组让你选

没有 ID 的源，用片名+年份查一次 TMDB 补 ID，结果缓存在本机。

### 2. 同一集的判断
统一解析集数（第N集、EP03、S01E03 等），排除预告、花絮、特辑；有时长时再核对一遍。

### 3. 播放前探测
- 对排名前 4 的源并发探测，每个 4 秒超时
- 读 m3u8：分辨率、码率、HDR（VIDEO-RANGE）、编码；顺便下载一个分片测速
- m3u8 没写分辨率的，用静音的隐藏播放器预加载读出真实分辨率
- 探测结果按“源+这部片”缓存 24 小时
- 先出结果的先算，不等最慢的

### 4. 选源规则（三种模式）
- **自适应（默认）**：只考虑速度 ≥1.2 倍码率的源，在里面挑画质最高的，同画质看稳定和起播
- **画质优先**：画质权重最高，速度只要“够播”就行
- **流畅优先**：起播和速度权重最高，画质其次

网盘：按实测数据和其他源一起比，不因为类型加分。有会员的网盘原片通常会胜出，免费账号的转码版一般不会。

### 5. 手动画质
播放器加“画质”菜单：自动 / 4K / 1080P / 720P。
- 当前源有多档：直接切档
- 没有：换到有这个画质的源
- 手动选了就锁定，之后自动换源也只换同画质

### 6. 先播后升（待你决定）
先用起播最快的直链秒开，后台把更高画质的源缓冲好，再在合适时机无缝切上去。

## 四、第三期：无缝换源

### 1. 备用源
主源稳定播放 30 秒后，后台准备一个备用源：同画质档、A/B 级匹配、分数最高。提前拿到这一集的地址，每 10 分钟刷新一次（防链接过期）；检测到卡顿风险时再预缓冲。

### 2. 什么时候换
- 播放失败：立刻换
- 卡顿：60 秒内卡 2 次，或单次卡超过 8 秒
- 预判：速度连续 20 秒跟不上码率，缓冲快见底时提前换

顺序：先试同源的其他线路（时间轴一致，最准），再换备用源。

### 3. 接续位置
- 两边时长差 <1%：同一时间点，回退 3 秒
- 差 1–3%（片头或广告长短不同）：按差值估算，回退 8 秒，提示“已回退 8 秒”
- 差 >3%：不自动换，弹候选

注：需要用到播放器的实时进度。你之前说“换线路不能精准续播”的修复先不动，到第三期时再跟你确认一起处理。

### 4. 限制与撤销
- 每集最多自动换 3 次，之后停下来弹出源列表
- 换完显示 8 秒提示“已切换到 XX 源 · 撤销”
- 每次换源的原因都记入体检档案，坏源的分会自然掉下去

## 五、界面
1. **源管理页**：自动分组（4K、1080P、稳定、普通、需登录、失效）；健康圆点、分数、成功率、上次体检时间；类型标签筛选；一键体检
2. **搜索**：一部片一张卡，标实测最佳画质和可用源数
3. **详情页**：“已选：XX 源 · 4K HDR · 12Mbps”；换源列表按分数排序；不确定的单独一组
4. **播放器**：画质菜单；换源提示带撤销；没把握时弹候选
5. **设置**：选源模式、自动换源开关和每集上限、自动隐藏失效源、体检频率、先播后升

## 六、数据
都存在本机的 LookupDatabase（不上传）：
- 源每日统计（90 天）
- 片与源的探测缓存（24 小时）
- 片名与豆瓣/TMDB ID 的对应缓存

## 七、测试与验证
- 评分、分类、m3u8 解析、片名和集数匹配、续播位置计算、换源策略，都写成纯逻辑和单元测试，我这边就能跑
- 界面和播放器部分要在 Mac 上用 Xcode 编译，或者用 GitHub 的 macOS 云编译

## 八、开发顺序
1. 第一期纯逻辑：统计记录、评分、分类，加测试
2. 第一期界面：源管理页分组和体检
3. 第二期：匹配、探测、自动选源、画质菜单
4. 第三期：备用源、自动换源、续播、撤销

## 九、待你确认
- 要不要“先播后升”
- 有会员的网盘是否参与自动换源
- 有没有 Mac 用来编译测试
- 要不要在服务器上每天自动同步映匣上游

## v2 升级项（用户 2026-12-12 13:47 确认并入）
分期归属：1期加入第3项(按网络/时段记分)、第5项(轮换探测)、第6项(广告段识别扣分)；2期加入第1项(EXTINF 分片指纹对齐，作为匹配A级+精确偏移)；3期加入第4项(下一集预选)，续播优先用分片对齐偏移；新增4期=第2项(分片级无缝换源，本地 HLS 中转)。
1. 分片指纹对齐：比对 m3u8 EXTINF 时长序列，判定同一转码并算精确偏移（含片头广告差），用于精确续播和提升匹配可信度
2. 分片级无缝换源（建议第四期）：本地 HLS 中转，单个分片失败时从对齐好的备用源取同一段；只对同转码源生效
3. 按网络环境（WiFi/蜂窝、时段）分开记分
4. 下一集提前选好源、拿好地址
5. 少量轮换探测排名靠后的源，保持数据新鲜
6. 识别 m3u8 插播广告段，扣分并在对齐时排除（接 AdSkip.swift）
不做：多人共享健康数据（需服务器）

## 测试方案（2026-12-12 13:48 发给用户）
1 单元测试(Linux Swift 沙箱)：评分/分类、匹配ABC+集数解析、EXTINF 对齐、换源决策状态机
2 故障模拟源：服务器上小服务，模拟慢/断/分片404/多画质/片头偏移/插广告；短片现生成；跑服务前问用户
3 macOS 编译+verify.sh+播放器集成测试（Mac 或 GitHub macOS CI）
4 真机：调试浮层（当前源/分数/备用/换源原因）、清单逐项、一键导出日志
5 新旧对比 1–2 周：总开关；起播时间、卡顿/小时、平均画质、换源成功率、续播误差 → 写进 PR

## Implementation map
- Logic (Foundation only, tested on Linux too): `Sources/TVCore/SmartSource/` — SmartQuality, SmartSourceStats (record, profile, score, class, exploration), SmartHLS + SegmentAlignment, SmartTitleMatch + SmartEpisode, SmartPicker + SmartSwitchPolicy + ResumeMapping, SmartStitch.
- Storage: `SmartSourceStore` → LookupDatabase migration 4, table `source_stats` (one JSON record per source, 90 days).
- Fed by: `CatalogClient.request` (search/detail), Check Sources (checkup), the player (`App/SmartPlayback.swift`: start time, stalls, seconds played, speed ÷ bitrate, real picture).
- Player: `SmartPlaybackCenter`/`SmartPlayback` (standby, automatic moves, undo, quality lock), hooks in `PlaybackSession` (picture shown, 1 s sample, fallback after the source's own lines), `SmartSwitchNoticeView`, `SmartQualityItems` in the Quality menu.
- Phase 4: `SmartStitch` + `HLSProxy.relay` — a failed segment is served from the aligned standby. Active whenever playback goes through the local proxy (always on the Mac; on iPhone/iPad when the proxy is in use).
- Settings › Playback › Smart Source (`App/SmartSourceSettingsView.swift`); Sources page tag `SmartClassTag`; search and Change Source order by score.
- Tests: `Tests/TVCoreTests/SmartSourceTests.swift`, `SmartSourceEndToEndTests.swift` with `Tools/smart-source-faults/server.py`; CI `.github/workflows/smart-source.yml`.

## After the first device test (2026-12-13)
- **Tier without measurements** (`SmartTierGuess`): from the line, episode and title names (4K/2160/UHD/蓝光4K, 1080/FHD/蓝光, 720/HD/超清/高清, 标清) and a master playlist's RESOLUTION; what the player shows (`AVPlayerItem.presentationSize`, read each second) and a probe always win. The source's own record counts only when nothing about the copy says anything. The picture really shown is filed when playback ends.
- **Quality lock is never silent**: "正在其他源找 4K…", then "已切到 XX 源 · 4K", "当前源已是 4K" or "没有找到 4K 的源" (with the name-only candidates offered as a chooser). A locked tier this copy plainly lacks is looked for as soon as the picture shows.
- **Every no-op names its reason** (`SmartNoOp`) in the log under "smart": ranking start/end (candidates, automatic, name-only, drives, probed, tiers), standby chosen/none and why, lock requested/result, each move and why it wasn't made.
- **Background standby search** (`SmartCandidateSearch`, `SmartCandidateSearchPlan`): only after 30 s of stall-free playback (a stall restarts the count), 3 sources at a time (4 when the viewer locks a quality), best-scored first, at most 40 (80), stops at 4 (8) decisive matches or 30 s (40 s); slow plugins aren't waited for. Change Source still searches every source.
- **Search skips sources whose searches keep failing** (`SmartSearchCooldown`): 3 failed searches in a row hold a source out of search for 30 min, doubling to 6 h, even when its home page answers (which reset `SourceHealth`). A search that answers, or Check Sources started by the viewer, clears it. It stays in every source list.
- **Position across the move**: taken when the move is decided; a later reading is used only while the picture still plays on (`SmartResumePoint`).
- **Standby address**: refreshed with the standby every 10 minutes, and fetched again before a move when older than that (`SmartStandbyAge`).
- **Drives** (Cloud Files, Telegram, Quark, Baidu, AList, Emby…) are never a standby or an automatic move (`SmartDrive`); they stay selectable by hand.
- **One owner per failure** (`SmartFailureOwner`): the source's own lines first, then smart source; while a smart move loads, a failure waits for it, and a stall-driven move waits while a line switch or an episode is loading.
- **Test mode** (Settings › Smart Source › Test Mode, off by default): an overlay with the tier playing (and where it came from), the standby and its tier and age, the lock and switches, and buttons that act out a long stall or a failure through the real move.
- **Title page** (Discover): Play Best, and the qualities the title has across the sources ("4K · 3 个源"); a quality plays its best-scored copy and locks the title to it. "已选：XX 源 · 4K" under them.
- **Next episode**: near the end of an episode (last 2 minutes or 90%), when the lock is unmet here, this source stalled twice, or the standby is sharper, the standby is checked for the next episode and the next episode moves there as it starts.

## After the second on-device test (round 3)

- **Measured over named.** The picture the player decoded (`presentationSize`, or the remux's own stream size for a
  drive file or repackaged HLS, `SmartDecodedPicture`) is kept per source + title + line (`SmartMeasuredTiers`, 30 days).
  It beats the line/group/file name and the playlist everywhere: the playing tier, the lock, ranking, the title page's
  quality chips. A name stating 4K glued to letters ("VIP4K") now counts, and explicit 4K/2160 beats a generic 高清.
- **Who may be moved to** (`SmartEligibility`, logged as `rank buckets …`): same Douban id; same name + year; or same
  name + an episode list that agrees (count within one, or it holds the playing episode's number). Search results carry
  no episodes, so the best-scored name-only copies (8 per ranking) have their details read first. A later season listed
  under the show's first year is judged by its episodes. Films with no year stay name-only (remakes).
- **Episode mapping** (`SourceSwitch.episodeOrCounterpart`): drive files numbered SxxEyy, and a film whose line holds
  several versions against another copy's single feature.
- **Probes** log one line per candidate (`probe <key> ok|failed: detail/play/stream: why`), run in waves of 4 (up to 3,
  until one answers; under a lock, until one in the locked tier answers), retry a busy plugin once, read only a file's
  first bytes, never drop a playlist because its segment sample was slow, and refuse a web page.
- **No downgrade, no ping-pong** (`SmartMoveGuard`, `SmartRecentMoves`): a stall never moves to a lower known tier; a
  copy left by a move isn't moved back to for 10 min; a copy the viewer turned away from (Undo, or going back by hand
  within 10 min) isn't moved to for 30 min. A failure may still go anywhere that plays.
- **One decision at a time** (`SmartMoveGate`): stall moves at most every 3 s and never while one is deciding.
- Test mode's simulate buttons file nothing (only the episode's in-memory policy and the move). The search log splits
  `skippedCooling` into `health` (two failed answers running) and `search` (three failed searches).
