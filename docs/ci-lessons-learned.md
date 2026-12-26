# Plozz 历次失败复盘精华与推送前巡检清单

> 活文档（Living Document）：每次 `git push` 前必须先跑 `python tools/local-preflight.py`；每次 CI / IPA / 真机出现新失败，**必须**在本文件新增或更新条目，并将可静态检测的模式固化进 `tools/local-preflight.py`。

数据来源：全量拉取 `looooown2006/Plozz` 历史 **76 次失败运行**（2026-12-11 ~ 2026-12-24：CI 40 次、Build iOS Unsigned IPA 34 次、TestFlight issue resolutions 2 次，其中 6 次早期日志已过期）。

---

## 一、九大同类失败模式总览

| 编号 | 类别 | 历史命中 | 根因 | 自动化状态 |
| :--- | :--- | :---: | :--- | :--- |
| **C1** | 架构分层违例（`arch-guard.py`） | 32 次 CI | 跨层依赖未走 `Package.swift` 规范（如 `FeaturePersonalMedia` 与下层互相耦合） | 已硬拦：`local-preflight.py` |
| **C2** | Swift 6.2.4 类型检查超时 | 11 次 IPA | 长 SwiftUI `body`、长 `+` 数组/字符串拼接、长 `map/sort` 链、`??` 嵌套链 | 规范约束 + 启发式提醒 |
| **C3** | 跨模块 `import` 遗漏 / `internal` 可见性错误 | 4 次 IPA | 跨模块调用未 `import`，或目标类型为 `internal`/`private`（如 `CloudDriveRefreshCoordinator`、`CloudDriveHTTPPool`、`ThemePalette`、`private init`） | 已硬拦：`R1` + `R1b` + `KNOWN_MODULE_TYPES` |
| **C4** | SwiftUI 子视图遗漏 `@Environment` | 1 次 IPA | 在同文件独立 `private struct ...: View` 中直接引用 `palette.` 未声明 `@Environment(\.themePalette)` | 已硬拦：`R2` |
| **C5** | API / 符号 / 参数签名漂移 | 10+ 次 IPA | 重命名后未同步测试或调用方（如 `.pansouAPI`、`CloudDriveTokenExpiryWatcher`、`AccountID` vs `String`、`scopes` 多余参数、`lastWatchedAt` vs `lastPlayedAt`、`LocalizedStringResource` vs `String`、`DanmakuImportResult.count`） | 已硬拦：`R7` 黑名单 + 跨模块引用复核 |
| **C6** | 非 Optional 绑定 / 泛型推断失败 / 平台守卫缺失 | 4 次 IPA | `if let` 绑定非 Optional 的 `String.Index(utf16Offset:in:)`；无类型标注 `compactMap`/空字典；`VTFrameRateConversionParameters` 缺少 `!targetEnvironment(simulator)` | 已硬拦：`R4` + `R5` |
| **C7** | 初始化顺序 / 协变 `Self` / 闭包捕获未声明 | 3 次 IPA | class 存储属性默认值用 `Self.`；`init` 内闭包提前捕获 `self.endSeconds`；闭包捕获未声明变量 | 已硬拦：`stored_self_re` |
| **C8** | iOS Simulator / 运行时行为回归 | 3 轮（10 测） | `NWListener` 先 `start` 后绑定 `stateUpdateHandler`（`-1001`）；`NWEndpoint.Port.hostPort` 误用；ICU raw regex `#"..."#` 双重转义 `\\d`；Keychain `-34018`（模拟器缺 entitlement）；Loopback `127.0.0.1` `-1005`；多链接提取码串码；百度 `surl` 前导 `1`；`MediaFilenameParser` 年份解析；AB Loop 次数边界 | 已硬拦：`R3` + `R6` + `R7` |
| **C9** | CI 设置搜索覆盖门禁（`test_settings_search_guard.py`） | 5 次 CI | 存量 196 个未登记控件 + 缺少 `HomeRowNameEditor`，阻断 CI 后续 `app-build` / `package-tests` / `hosted-focus` | 可选巡检：`--include-settings-guard` |
| **C10** | GitHub 托管 runner 抢占超时 | 1 轮（CI+IPA） | `steps: []`、整 15m 取消：`The job was not acquired by Runner of type hosted even after multiple attempts` | 运维处理：`gh run rerun <id>`（无需改代码） |

---

## 二、同类问题明细与避坑铁律

### C1. 架构分层 (`arch-guard.py`)
- **历史记录**：2026-12-11 (`e3c76ba`, `48823578059`) ~ 2026-12-16 (`0f4b77d`, `49691433603`)，连续 32 次 CI 报 6~7 条 violation；2026-12-19 (`0b4e372`) 修复归零。
- **铁律**：新增跨模块引用必须先核对 `Package.swift` 依赖方向；严禁绕过 `arch-guard.py`。

### C2. Swift 6.2.4 编译器类型检查超时
- **历史记录**（11 个独立文件）：
  - `CoreModels/SettingsSearch.swift:569` (`4ef1745`)
  - `Tests/MediaTransportFTPTests/FTPTransferLifecycleTests.swift:58` (`b0e01d2`)
  - `Tests/ProviderJellyfinTests/ExpandedRecentlyAddedTests.swift:209` (`0b0386e`)
  - `CoreUI/FallbackAsyncImage.swift:391` (`552d18b`)
  - `FeaturePlayback/OpenSubtitlesFiles.swift:17` (`98e94d1`)
  - `FeatureSettings/PreferenceDetailViews.swift:682` (`aaec4c6`)
  - `FeatureLiveTV/LiveTVSettingsSourceList.swift:63` (`a9f6151`)
  - `FeatureHomeCore/PersonDetailViewModel.swift:431` (`a6decf0`)
  - `FeatureLiveTV/LiveTVPrototypeSidebar.swift:86` (`c4e90ff`)
  - `AppShelliOS/PlozziOSRootView.swift:2231` (`ef1d53a`)
  - `AppShelliOS/PlozziOSPlayerControlsOverlay.swift:93` (`4e40152`)
- **铁律**：
  - SwiftUI `body` 超过 ~60 行或嵌套 >4 层容器时，拆分为 `private var`/`@ViewBuilder` 子属性。
  - 数组/字符串拼接超过 3 次 `+` 时，改为显式变量或 `append(contentsOf:)`。
  - 链式 `map`/`compactMap`/`filter`/`sorted` 或 `CGFloat` 算术拆分并标注中间类型。

### C3. 跨模块 `import` 与 `public` 可见性
- **历史记录**：
  - `0f4b77d` (`49691433454`)：`MediaFilenameMetadataAndCache.swift:269` 引用 `CloudDriveHTTPPool` 漏 `import MediaTransportCloudDrive`。
  - `448f639` (`51626197223`)：`PanSearchSupportSheets.swift:259` 调用 `CloudDriveRefreshCoordinator.shared.refresh(...)`，但 `CloudDriveRefreshCoordinator` 在 `CloudDriveMediaTransport.swift:6` 为 `internal actor`。
  - `edc6509` (`51631318136` rerun)：`CloudAndLocalBrowserView.swift:891` 引用 `ThemePalette.brandBlue` 漏 `import CoreUI`（已补充 `ThemePalette` / `NativeActionButton` / `SettingsSectionSurface` 到 `local-preflight.py` `KNOWN_MODULE_TYPES`，并剥离字符串字面量防止注释/字符串误报）。
  - `ef1d53a` (`48959300021`)：`PlozziOSDownloadsTabLabel` / `PlozziOSHomeLandingView` / `PlozziOSSearchTitle` 构造器为 `private`。
- **铁律**：跨模块使用的类型、静态属性、构造器、方法及所有参数类型必须全部声明为 `public`；改完调用方必查被调方声明的访问级别；每次引用 `CoreUI` / `MediaTransportCloudDrive` 符号必须确认文件头部有对应 `import`。

### C4. SwiftUI 独立子 `View` 作用域
- **历史记录**：
  - `448f639` (`51626197223`)：`PanResourceSearchView.swift:1143-1144` 在 `private struct PanResourceResultRow: View` 中使用了 `palette.fill` / `palette.secondaryText`，但 `@Environment(\.themePalette) private var palette` 只加在父视图 `PanResourceSearchView` 中。
- **铁律**：给同一个文件里的多个 `struct ...: View` 接入 `@Environment(\.themePalette)`（或其他环境值）时，必须逐个确认每个 `struct` 头部均有声明。

### C5. 符号重命名 / 签名不匹配 / 类型字面量
- **历史记录**：
  - `0b4e372` (`50431904513`)：测试仍用旧名 `PanSearchSourceKind.pansouAPI`（现为 `.panSouAPI`）与 `CloudDriveTokenExpiryWatcher`（现为 `CloudDriveTokenPreWarner`）。
  - `ce181de` (`49556684188`)：`AccountID` 传入期望 `String` 的参数。
  - `554f759` (`49469111709`)：`Self.deduplicatedCookieHeader` 不存在。
  - `97b07a4` (`49451400282`)：`CloudDriveOAuthConfig` 多传 `scopes` 参数。
  - `6f43d90` (`48955729552`)：`DanmakuImportResult` 无 `.count`/`.first`；元组无 `.count`。
  - `965000e` (`48951923801`)：`[Float]` 字面量混入 `Double` 表达式。
  - `ef1d53a` (`48959300021`)：`WatchHistoryEntry` 无 `lastWatchedAt`（应为 `lastPlayedAt`）；`String` 传入 `LocalizedStringResource`。
  - `59b5776` (`49062001158`)：`UITabBarController.Sidebar` 无 `isAvailable`；歧义运算符 `-`。
- **铁律**：每次改名或改函数签名，必全仓 grep（包括 `Sources/` 与 `Tests/`）清理所有调用点；新增的废除符号写入 `local-preflight.py` 的 `FORBIDDEN_IDENTIFIERS`。

### C6. 非 Optional 绑定 / 泛型推断 / 模拟器平台宏
- **历史记录**：
  - `ba751ab` (`51622679808`)：`PanResourceAggregator.swift:1696`、`ShareLinkImportParser.swift:111` 对 `String.Index(utf16Offset:in:)` 使用 `if let`（其返回非 Optional `String.Index`，应改用 `Range(nsRange, in:)?.lowerBound`）。
  - `566df6f` (`49234601812`)：`QuarkPanClient.swift:581,1429` `compactMap` 无法推断 `ElementOfResult`。
  - `8e030c6` (`49123623865`)：`BaiduPanClient.swift:670` 空字典/header 映射无法推断 `Key`/`Value`。
  - `4678049` (`48946078040`)：`AppleFrameInterpolationEngine.swift:1279,1461` `VTFrameRateConversionParameters` 缺少 `#if !targetEnvironment(simulator)`。
- **铁律**：NSRange 转 `String.Index` 一律使用 `Range(nsRange, in:)`；复杂 `compactMap` / 空字典显式写类型；VideoToolbox 帧插值 API 必须包在 `#if !targetEnvironment(simulator)` 内。

### C7. 初始化前捕获 `self` 与协变 `Self`
- **历史记录**：
  - `0f4b77d` (`49691433454`)：`PlozzLiveDebugBridgeView.swift:34` class 存储属性初始化器使用 `Self.`。
  - `ca8edad` (`48953798491`)：`PlaybackEnhancementsModels.swift:755` 闭包在 `self.endSeconds` 初始化前捕获了它。
  - `e3c76ba` (`48825114362`)：`HomeContentPager.swift:85` 闭包在 `sources` 声明前捕获了它。
- **铁律**：class 内静态常量用 `TypeName.member` 或 `lazy var`；`init` 里先完成全部存储属性赋值或用局部常量再进入闭包。

### C8. iOS Simulator / 运行时行为回归
- **历史记录**：
  - `b6ed785` (`51926537647`)：`PersonalMediaHomeDashboardView.swift:948` 混用 `.frame(maxWidth: .infinity, height: 500)`（SwiftUI `frame` 不允许同时传 `min/maxWidth` 与 `height`，应改用 `minHeight: 500, maxHeight: 500`）。
  - `af61b98` (`49241368395`)：`CloudMediaLoopbackProxy.swift:33` 误写 `NWEndpoint.Port.hostPort(...)`（应为 `NWEndpoint.hostPort(host:port:)`）。
  - `484de56` (`50604490323`)：`CloudMediaLoopbackProxy` `listener.start` 早于 `stateUpdateHandler =` 导致 5 秒超时（`-1001`）。
  - `a01b5f3` (`49246464229`)：Keychain 在未签名 iOS Simulator 返回 `NSOSStatusErrorDomain Code=-34018`（需模拟器 fallback）；`QuarkPan` 明文 HTTP 转码地址未拒绝。
  - `a0e0a20` (`49259257554`)：Loopback 代理 `127.0.0.1` 返回 `-1005`（socket flush / 状态竞态）。
  - `484de56` (`50604490323`)：`MediaFilenameParser` `"1917 2019"` 年份识别失败、`ShareLinkImportParser` 多链接提取码串码 & 百度 `surl` 前导 `1` 重复、`CloudDriveRangeByteSource` `sourceChanged` 误判。
  - `307d450` (`51817327016`)：全仓 0 编译错误、`66/70` 通过，仅 2 个测试失败：① `MediaFilenameParser` 年份正则消费了分隔符 `.` 导致 `"1917.2019"` 漏匹配第二个年份（改为零宽断言 `(?:(?<=[\s._\-\(\[])|^)...(?=$|[\s._\-\)\]])`）；② `LoopbackTestUpstreamServer.respond` 未剥离 query string（`/movie.mp4?x-oss-signature=sig123` 命中 404）且未模拟 `bytes=0-0` 返回 `206 Content-Range: bytes 0-0/10`。
  - `cd209b5` / `ae5524c`：ICU raw regex `#"..."#` 内双重转义、AB Loop `maxRepeats` 第二次触发边界、快捷操作数量变更、性能基准阈值抖动。
- **铁律**：
  - `NWListener` 必须先设 `stateUpdateHandler` 和 `newConnectionHandler`，再调用 `start(queue:)`。
  - Raw string regex `#"..."#` 内只用单反斜杠 `\d` / `\s` / `\w`，禁止 `\\d`。
  - 可能相邻重复匹配的正则（如年份 `1917.2019`）必须使用零宽断言边界，禁止消费分隔符。
  - 模拟 HTTP 服务解析 request-target 时必须先剥离 `?query` 再匹配路径。
  - 分享链接 / HTML 正文解析禁止全局跨链接回退提取码，必须按链接边界隔离。
  - 敏感请求头（Cookie / Authorization）在 HTTP 降级或跨域名重定向时必须剥离（大小写不敏感）。

### C9. CI 存量门禁债 (`test_settings_search_guard.py`)
- **历史记录**：`484de56` (`50604490388`)、`62becb8` (`51619063177`)、`448f639` (`51626197335`)，因 `test_current_settings_controls_have_reviewed_coverage`（196 个未登记控件）与 `test_refactored_editors_still_reject_new_unregistered_preferences`（缺 `HomeRowNameEditor`）在 `Deterministic preflight` 提前阻断整个 CI 流水线。
- **处理状态**：待专项清理（需同步登记设置控件或更新基线）；日常非设置搜索改动可用 `python tools/local-preflight.py --include-settings-guard` 复核。

---

## 三、维护协议（每次必做）

1. **推送前巡检**：
   ```powershell
   $env:PYTHONUTF8='1'; python tools/local-preflight.py
   ```
   全绿后再 `git push`。
2. **出错即沉淀**：
   - 拉取失败日志：`gh run view <run-id> --repo looooown2006/Plozz --log-failed`
   - 归入上述 C1–C9 或新增 C10+，补全 run ID / commit / 根因 / 铁律。
   - 若可静态识别，同步向 `tools/local-preflight.py` 追加 `R*` 检测规则并跑一遍全仓验证。
3. **本机边界声明**：Windows 无 Xcode / Swift Toolchain，本地脚本只能覆盖架构、卫生、语法模式与 Python 门禁；最终编译、XCTest 与真机表现以 macOS CI / IPA runner 为准。
