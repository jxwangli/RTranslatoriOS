import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            TextTranslationView()
                .tabItem {
                    Label("文本翻译", systemImage: "text.bubble")
                }

            WalkieTalkieView()
                .tabItem {
                    Label("对讲机", systemImage: "waveform")
                }

            ConversationView()
                .tabItem {
                    Label("对话", systemImage: "person.2")
                }

            VideoAudioTranslationView()
                .tabItem {
                    Label("视频音频", systemImage: "film")
                }

            SystemAudioTranslationView()
                .tabItem {
                    Label("系统音频", systemImage: "rectangle.on.rectangle")
                }

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
        }
    }
}
