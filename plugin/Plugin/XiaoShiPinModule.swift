// XiaoShiPinModule.swift — 小视频模块（我们自己的样子：四 Tab 根视图原样挂载）
// makeRootView 前注入 XiaoShiPinEnv：
// - 资源 bundle = 本插件 framework bundle（.js.txt 随插件分发）
// - 数据/缓存根 = 宿主给的模块专属目录（Documents/Modules/<id>/）
// - defaults = 独立 suite，不与宿主/其他插件撞 key
// - 版本/Keychain service/身份标识 = 插件自己的
// 播放器铁律不变：automaticallyWaitsToMinimizeStalling=true、无自动续播、
// 不设 Now Playing（不声明 backgroundAudio 能力）。

import Foundation
import SwiftUI
import GnoixPluginKit

final class XiaoShiPinModule: GnoixModule {
    static var descriptor: GnoixModuleDescriptor {
        GnoixModuleDescriptor(
            id: "com.liudehen.xiaoshipin.plugin",
            title: "小视频",
            iconSystemName: "play.rectangle.fill",
            order: 100,
            version: "1.0.3")
    }

    /// largeCache：下载落盘；localNetwork：回环代理 127.0.0.1。
    /// 不声明 backgroundAudio：不要灵动岛 Now Playing 卡。
    static var capabilities: Set<GnoixCapability> { [.largeCache, .localNetwork] }

    private var environmentInjected = false

    func makeRootView(context: GnoixModuleContext) -> AnyView {
        injectEnvironment(context: context)
        return AnyView(XiaoShiPinRootView())
    }

    func makeSettingsView(context: GnoixModuleContext) -> AnyView? {
        // 设置在「我的」Tab 内（与独立 App 一致），不另开宿主设置页。
        nil
    }

    func moduleDidActivate() {}

    func moduleDidDeactivate() {
        // 切走不强停：停播靠详情页视图销毁（与独立 App 一致）；
        // 下载/回环代理为进程级单例，关 UI 后保留，二次打开是热状态。
    }

    func moduleWillUnload() {}

    private func injectEnvironment(context: GnoixModuleContext) {
        guard !environmentInjected else { return }
        environmentInjected = true

        XiaoShiPinEnv.resourceBundle = Bundle(for: XiaoShiPinPluginEntry.self)
        XiaoShiPinEnv.documentsRoot = context.storage.dataDirectory
        XiaoShiPinEnv.cachesRoot = context.storage.cacheDirectory
        if let suite = UserDefaults(suiteName: "com.liudehen.xiaoshipin.plugin") {
            XiaoShiPinEnv.defaults = suite
        }
        XiaoShiPinEnv.versionText = "1.0.3 (4) 插件"
        XiaoShiPinEnv.keychainService = "com.liudehen.xiaoshipin.plugin"
        XiaoShiPinEnv.identityText = "插件 ID：com.liudehen.xiaoshipin.plugin"

        try? FileManager.default.createDirectory(
            at: context.storage.dataDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: context.storage.cacheDirectory, withIntermediateDirectories: true)
        context.logger.log("小视频插件根视图挂载，数据目录 \(context.storage.dataDirectory.path)",
                           level: .info, tag: "XiaoShiPinPlugin")
    }
}
