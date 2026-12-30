# 小视频扩展插件（缝合怪容器形态）

把咱们播放器做成扩展，放进缝合怪（LiveContainer-Ultimate-custom）里面跑。
我们自己的样子：主页 / 检测 / 源 / 我的四 Tab 原样，JS 源导入 + 码云同步、
直链 + 嵌页双播放器、下载、收藏全保留。独立 App 形态不受影响，同一份源码双形态构建。

## 契约（宿主仓库核实，HEAD 3557398 / 3.8.18）

- 包格式 `.fhgplugin`（zip）：根目录 `manifest.json` + `XiaoShiPinPlugin.framework`。
  manifest 必填 id/name/version/apiVersion(=1，与宿主严格相等)/entryClass；
  binaryPath 支持子路径（宿主 `LCExtensions.locateBinary` 前缀校验后直达）。
- 入口：`@objc(XiaoShiPinPluginEntry)` 实现 `GnoixPluginEntryPoint`，
  宿主 dlopen 后 `NSClassFromString(entryClass)` → 主线程 `register()` →
  `ModuleRegistry.shared.register(...)`。可见入口由宿主给（容器页直达行 + 扩展页），
  不自己挂悬浮按钮。导入/启停后直达行需重启宿主才刷新。
- 模块：`GnoixModule.makeRootView(context:)` 返回四 Tab 根视图；
  context.storage = `Documents/Modules/com.liudehen.xiaoshipin.plugin/`（+Cache/）。
- 链接：插件链接宿主内嵌的 `GnoixPluginKit.framework`（@rpath，
  rpath 含 `@executable_path/Frameworks`）。Vendor/ 里是契约层子集源码（MIT），
  仅供链接期取 swiftmodule，**绝不打进插件包**（双份 ModuleRegistry 会注册错份）。
- 签名：产物未签名；导入时宿主用免 JIT 同 Team 证书自动重签（或 JIT 开启绕过库校验）。
  插件无自己的 entitlements，继承宿主进程权限。
- 宿主 Info.plist 已核：ATS `NSAllowsArbitraryLoads=true`（http 流 + 回环代理可用）、
  方向竖+双横（横屏全屏可用）；后台模式含 audio（灵动岛风险见下）。

## 形态适配（XiaoShiPinEnv 注入，独立 App 默认值不变）

| 项 | 独立 App | 插件 |
|---|---|---|
| 资源 bundle（.js.txt） | 主 bundle | 插件 framework bundle |
| 数据根 | 沙箱 Documents | context.storage.dataDirectory |
| 缓存根 | 沙箱 Caches | context.storage.cacheDirectory |
| UserDefaults | standard | suite `com.liudehen.xiaoshipin.plugin` |
| Keychain service | com.liudehen.xiaoshipin | com.liudehen.xiaoshipin.plugin（需重填 token） |
| 版本/身份 | Info.plist / Bundle ID | 1.0.3 (4) 插件 / 插件 ID |

源/下载/收藏不从独立 App 迁移（不同容器），插件内重新同步/导入。
Downloader 改进程级单例，关 UI 重开不丢下载列表。
播放器铁律不变：`automaticallyWaitsToMinimizeStalling=true`、无自动续播、
不设 Now Playing、不声明 backgroundAudio 能力。

## 构建

macOS + Xcode 27.2 + xcodegen：`./scripts/build_plugin.sh`
→ `dist/XiaoShiPinPlugin.fhgplugin`（+ .zip）。门禁：arm64、入口符号、
5 个 .js.txt 齐全、包内 0 个 .js、不含 GnoixPluginKit 本体、已链接契约层。
CI：`.github/workflows/build-plugin.yml`（假设 plugin/ 与 v2/ 同仓同级）。

## 安装（真机）

缝合怪容器页右上拼图按钮 → 扩展页「本地导入扩展」选 .fhgplugin.zip
（或从文件 App 打开），启用后彻底重启宿主，容器页直达行点「小视频」。

## 风险 / 未验证（无本地 Swift 工具链，未编译）

1. **Swift ABI**：契约层无官方 SDK 发布物，Vendor 子集自建 framework 与宿主内嵌版
   的 ABI 兼容未经真机验证（已对齐 Swift 5.0 + BUILD_LIBRARY_FOR_DISTRIBUTION + iOS 16）。
   先拿宿主 docs/extension-test 的 HelloExtension 在目标宿主跑通导入链路再上本插件。
2. **用户设备宿主版本**：仓库 HEAD 是 3.8.18 瘦身版，README 前半的 3.8.15
   Ultimate-ThemeMod 描述已过期；设备上实际版本未知，apiVersion/契约以设备版为准。
3. **灵动岛**：宿主后台模式含 audio，切后台/关插件 UI 时 AVPlayer 是否继续出声、
   是否弹 Now Playing 卡，需真机确认（代码侧不设 Now Playing/音频会话）。
4. **suite defaults**：无 app group 的 suiteName 隔离行为需真机确认；
   不可靠则退路 standard + 全键加前缀。
5. **单例热状态**：16 个 shared 单例 + 回环代理监听 + 常驻 WebView 在关 UI 后
   留在宿主进程；二次打开是热状态（多数无害）。CFLearnedModeStore 等若在
   环境注入前被构造，会捕获旧 defaults——入口 register 不碰业务单例已规避主路径。
6. **WKWebsiteDataStore.default()** 与宿主共享 cookie 仓（CF 通关状态跨插件保留，
   也是污染面）；keyWindow overlay/全屏 present 假设插件 UI 在 key window 顶层，
   多任务小窗形态需真机验证。
7. framework 资源落点：.js.txt 预期在 framework 根，Bundle(for:) 可达；
   构建门禁只验存在，真机首跑验 Widget.html/crypto/hls.js 三路不静默降级。

## 许可证

宿主仓整体 AGPL-3.0；契约层 GnoixPluginKit 为 MIT（Vendor 内含 LICENSE，
保留版权声明）。本插件不含宿主 AGPL 代码，仅链接 MIT 契约层；私人自用不触发
分发义务。公开发行前建议再评估动态链接的组合衍生作品争议。
