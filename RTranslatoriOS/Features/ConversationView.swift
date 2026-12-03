import SwiftUI

struct ConversationView: View {
    @State private var peers: [String] = ["iPhone-模拟设备 A", "iPad-模拟设备 B"]
    @State private var myLanguage: Language = .chineseSimplified

    var body: some View {
        NavigationStack {
            List {
                Section("我的语言") {
                    Picker("语言", selection: $myLanguage) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                }

                Section("附近设备") {
                    ForEach(peers, id: \.self) { peer in
                        HStack {
                            Image(systemName: "iphone")
                            Text(peer)
                            Spacer()
                            Button("连接") {}
                                .buttonStyle(.bordered)
                        }
                    }
                }

                Section {
                    Text("对话模式对应 RTranslator 的 Bluetooth LE 多设备实时翻译。iOS 侧需要使用 CoreBluetooth 重写 Android 的 BluetoothCommunicator 协议，包括设备发现、连接、文本分片与确认。当前原型先保留界面与数据结构，Bluetooth 层标记为 TODO。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("对话")
        }
    }
}
