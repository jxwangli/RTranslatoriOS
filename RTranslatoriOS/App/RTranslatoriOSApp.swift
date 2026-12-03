import SwiftUI

@main
@MainActor
struct RTranslatoriOSApp: App {
    @StateObject private var engineState = EngineState()
    @StateObject private var audioRoute = AudioRouteManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engineState)
                .environmentObject(audioRoute)
                .background {
                    // iOS 18–25 上 Apple 翻译引擎要靠这个 0 尺寸视图拿到 TranslationSession
                    if #available(iOS 18.0, *) {
                        AppleTranslationBridgeHost()
                    }
                }
                .task {
                    // 只有带 --selftest 启动参数时才跑，正常使用不受影响
                    if SelfTest.isEnabled {
                        await SelfTest.runAndExit(engineState: engineState)
                    }
                }
        }
    }
}
