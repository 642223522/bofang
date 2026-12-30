// XiaoShiPinRootView.swift — 根视图（独立 App 与容器扩展插件共用）
// 四 Tab 顺序固定：主页 / 检测 / 源 / 我的。收藏在「我的」第一层入口里；
// 第二项是检测（线路竞速 / 网络诊断 / 真机探针 / 同步与健康）。
// 独立 App 由 @main 入口挂载；插件形态由插件入口 makeRootView 挂载，
// 挂载前插件入口已注入 XiaoShiPinEnv（资源/存储/defaults/版本）。

import SwiftUI

/// Tab 跳转路由器：主页空态「去导入源」按钮靠它切到「源」Tab。
final class TabRouter: ObservableObject {
    @Published var selectedTab = 0
}

struct XiaoShiPinRootView: View {
    @StateObject private var store = SourceStore.shared
    @StateObject private var favorites = FavoritesStore.shared
    @StateObject private var downloader = Downloader.shared
    @StateObject private var tabRouter = TabRouter()

    /// 外观：0 跟随系统 / 1 浅色 / 2 深色（SettingsView 写入同一 key）。
    @AppStorage("appearanceMode", store: XiaoShiPinEnv.defaults) private var appearanceMode = 0

    var body: some View {
        TabView(selection: $tabRouter.selectedTab) {
            NavigationStack {
                HomeView()
            }
            .tabItem { Label("主页", systemImage: "house") }
            .tag(0)

            NavigationStack {
                DiagnosticsView()
            }
            .tabItem { Label("检测", systemImage: "stethoscope") }
            .tag(1)

            NavigationStack {
                SourcesView()
            }
            .tabItem { Label("源", systemImage: "square.stack.3d.up") }
            .tag(2)

            NavigationStack {
                MyView()
            }
            .tabItem { Label("我的", systemImage: "person") }
            .tag(3)
        }
        .environmentObject(store)
        .environmentObject(favorites)
        .environmentObject(downloader)
        .environmentObject(tabRouter)
        .preferredColorScheme(
            appearanceMode == 1 ? .light
            : appearanceMode == 2 ? .dark
            : nil
        )
        .onAppear {
            // 异步探测 hls.js / dash.js 在本机 WebView 里是否可用
            // （ManagedMediaSource + Hls.isSupported()，运行时实测，不用版本号判断），
            // 不阻塞启动；探到可用才置 PlaybackCapabilities.hasHLSJS/hasDASH，
            // 路由才选这两路（B 路 WebPlayerCapabilityProbe，探完即释放隐藏 WebView）。
            WebPlayerCapabilityProbe.start()
        }
    }
}
