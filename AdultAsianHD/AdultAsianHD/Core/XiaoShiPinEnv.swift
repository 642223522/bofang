// XiaoShiPinEnv.swift — 运行环境 provider（独立 App / 容器扩展插件双形态共用）
// 默认值 = 独立 App 现行为；插件形态下由插件入口在呈现 UI 前注入
// （资源 bundle、数据/缓存根目录、UserDefaults suite、版本号、Keychain service）。
// 目的：同一份 Core/Views 源码两种形态构建，独立 App 行为不变。

import Foundation

enum XiaoShiPinEnv {
    /// .js.txt 等文本资源所在 bundle。独立 App = 主 bundle；插件 = 插件 framework bundle。
    static var resourceBundle: Bundle = .main

    /// 数据根目录（Sources/、Downloads/、sources.json 等的父目录）。
    /// 独立 App = 沙箱 Documents；插件 = 宿主给的模块数据目录。
    static var documentsRoot: URL =
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

    /// 缓存根目录（CoverImageCache 的父目录）。
    static var cachesRoot: URL =
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!

    /// 偏好存储。独立 App = standard；插件 = 独立 suite，避免与宿主/其他插件撞 key。
    static var defaults: UserDefaults = .standard

    /// 版本标识（显示 + CF 学习结论失效判定）。
    /// 独立 App 从 Info.plist 读；插件由入口注入插件版本。
    static var versionText: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0.3"
        if let build = info?["CFBundleVersion"] as? String, !build.isEmpty {
            return "\(version) (\(build))"
        }
        return version
    }()

    /// Keychain service（只存 Gitee token）。
    /// 插件形态换独立 service，与独立 App 的 token 互不干扰（插件内需重填一次）。
    static var keychainService = "com.liudehen.xiaoshipin"

    /// 形态标识（关于页展示）。独立 App 显示 Bundle ID，插件显示插件 id。
    static var identityText = "Bundle ID：com.liudehen.xiaoshipin"
}
