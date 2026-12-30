// XiaoShiPinPluginEntry.swift — 小视频扩展插件入口（缝合怪容器扩展形态）
// 宿主 dlopen 本插件动态库后，按 manifest.entryClass 用 NSClassFromString
// 找到本类并在主线程调用 register()。类名用 @objc 钉死，不依赖 Swift 符号。
// register() 只做注册，不碰 UI、不构造业务单例（宿主启动期同步执行，
// 卡死/崩溃即宿主卡启动）；环境注入推迟到 makeRootView。

import Foundation
import GnoixPluginKit

// public：导出 _OBJC_CLASS_$_XiaoShiPinPluginEntry 符号（internal 的 @objc 类
// 符号默认 hidden，nm -gU 看不到）；@_used 防链接器 dead-strip 丢弃入口类。
@_used
@objc(XiaoShiPinPluginEntry)
public final class XiaoShiPinPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        ModuleRegistry.shared.register(RegisteredModule(
            descriptor: XiaoShiPinModule.descriptor,
            capabilities: XiaoShiPinModule.capabilities,
            makeModule: { XiaoShiPinModule() }))
    }
}
