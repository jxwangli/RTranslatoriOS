import SwiftUI

@MainActor
struct ConversationView: View {
    @EnvironmentObject private var engineState: EngineState
    @StateObject private var ble = BluetoothConversationService()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var myLanguage: Language = .chineseSimplified
    @State private var peerLanguage: Language = .english
    @State private var inputText: String = ""
    @State private var translations: [UUID: String] = [:]

    var body: some View {
        NavigationStack {
            List {
                Section("语言") {
                    Picker("我的语言", selection: $myLanguage) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("对方语言", selection: $peerLanguage) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                }

                Section("连接") {
                    HStack {
                        Button {
                            ble.isHosting ? ble.stopHosting() : ble.startHosting()
                        } label: {
                            Label(ble.isHosting ? "停止广播" : "创建对话", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            ble.isScanning ? ble.stopScanning() : ble.startScanning()
                        } label: {
                            Label(ble.isScanning ? "停止搜索" : "搜索设备", systemImage: "radar")
                        }
                        .buttonStyle(.bordered)
                    }

                    Text(ble.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let name = ble.connectedPeerName {
                        HStack {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            Text("已连接：\(name)")
                            Spacer()
                            Button("断开") { ble.disconnect() }
                                .buttonStyle(.bordered)
                        }
                    }

                    ForEach(ble.discoveredPeers, id: \.identifier) { peer in
                        HStack {
                            Image(systemName: "iphone")
                            Text(peer.name ?? "未命名设备")
                            Spacer()
                            Button("连接") { ble.connect(to: peer) }
                                .buttonStyle(.bordered)
                        }
                    }
                }

                Section("消息") {
                    if ble.messages.isEmpty {
                        Text("连接后，双方发送的文本会显示在这里。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(ble.messages) { message in
                            VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 4) {
                                Text(message.text)
                                    .padding(10)
                                    .background(message.isFromMe ? Color.accentColor.opacity(0.18) : Color.gray.opacity(0.15))
                                    .clipShape(RoundedRectangle(cornerRadius: 12))

                                if !message.isFromMe, let translated = translations[message.id] {
                                    Text("译文：\(translated)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: message.isFromMe ? .trailing : .leading)
                        }
                    }
                }

                Section("发送") {
                    TextField("输入要发送的文本", text: $inputText)
                    Button {
                        ble.send(inputText)
                        inputText = ""
                    } label: {
                        Label("发送", systemImage: "paperplane")
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("对话")
            .onChange(of: ble.messages) { _, messages in
                for message in messages where !message.isFromMe && translations[message.id] == nil {
                    Task { await translateAndSpeak(message) }
                }
            }
        }
    }

    private func translateAndSpeak(_ message: ChatMessage) async {
        do {
            let text = try await engineState.engine.translate(
                message.text,
                from: peerLanguage,
                to: myLanguage
            )
            translations[message.id] = text
            synthesizer.speak(text, language: myLanguage)
        } catch {
            translations[message.id] = "翻译失败：\(error.localizedDescription)"
        }
    }
}
