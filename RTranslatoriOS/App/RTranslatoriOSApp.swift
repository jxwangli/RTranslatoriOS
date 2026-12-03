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
        }
    }
}
