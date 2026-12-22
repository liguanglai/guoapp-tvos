import SwiftUI

@main
struct GuoAppTVApp: App {
    @StateObject private var appState = AppState()
    /// 不用 @StateObject：根视图不需要跟着 Store 的每次变化重算：tvOS 27 上根视图一重算，正在全屏播放的页面会被拆掉重建，
    /// 而播放时每 5 秒存一次进度就会让 Store 发布变化，于是播放器反复重启。
    private let store = Store()

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
                .environmentObject(appState)
                .environmentObject(store)
        }
    }
}
