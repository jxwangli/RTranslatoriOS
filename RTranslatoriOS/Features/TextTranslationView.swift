import SwiftUI

@MainActor
struct TextTranslationView: View {
    @EnvironmentObject private var engineState: EngineState
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var source: Language = .chineseSimplified
    @State private var target: Language = .english
    @State private var inputText: String = ""
    @State private var outputText: String = ""
    @State private var isBusy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("语言") {
                    Picker("源语言", selection: $source) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("目标语言", selection: $target) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                    Button {
                        swap(&source, &target)
                        swap(&inputText, &outputText)
                    } label: {
                        Label("交换语言", systemImage: "arrow.left.and.right")
                    }
                }

                Section("输入") {
                    TextEditor(text: $inputText)
                        .frame(minHeight: 110)
                    Button {
                        Task { await translate() }
                    } label: {
                        if isBusy {
                            ProgressView()
                        } else {
                            Label("翻译", systemImage: "arrow.right.circle.fill")
                        }
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                }

                Section("结果") {
                    Text(outputText.isEmpty ? "翻译结果将显示在这里" : outputText)
                        .foregroundStyle(outputText.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                    Button {
                        synthesizer.speak(outputText, language: target)
                    } label: {
                        Label("朗读", systemImage: "speaker.wave.2")
                    }
                    .disabled(outputText.isEmpty)
                }

                if let errorMessage {
                    Section("错误") {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Text("当前引擎：\(engineState.engine.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("文本翻译")
        }
    }

    private func translate() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            outputText = try await engineState.engine.translate(inputText, from: source, to: target)
        } catch {
            outputText = ""
            errorMessage = error.localizedDescription
        }
    }
}
