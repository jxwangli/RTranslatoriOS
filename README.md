# RTranslator iOS 移植骨架

基于 [niedev/RTranslator](https://github.com/niedev/RTranslator) 的 iOS App 工程骨架。目标是在 iOS 上复刻 RTranslator 的离线实时翻译体验，但**当前仓库不是可直接上架的成品 IPA**：它包含完整的 SwiftUI 界面、可运行的默认翻译后端，以及接入 RTranslator ONNX 模型所需的接口骨架。

> 生成环境为 Windows，但已配置 GitHub Actions，在 macOS runner 上自动构建 iOS Simulator 版本并上传产物。

## 当前状态

| 功能 | 状态 | 说明 |
|---|---|---|
| 文本翻译 | 可运行 | 默认使用 iOS 17.4+ 系统 `Translation` 框架；无该框架时回退到 Mock 引擎 |
| 对讲机模式 | 已完成（Apple 语音栈） | `SFSpeechRecognizer` 识别 + 翻译 + `AVSpeechSynthesizer` 朗读；Whisper ONNX 为可选替换后端 |
| 对话模式 | 已完成 | CoreBluetooth 主机广播 / 设备扫描 / 连接 / 双向文本收发 / 收到即翻译朗读 |
| RTranslator ONNX 引擎 | 接口 + 模型检查 | 推理代码留 TODO，需在 Mac 上把 C++ 核心编译为 iOS 静态库 |
| 模型下载/导入 | 可运行 | 支持直链下载到 Documents，或手动文件共享导入 |
| 蓝牙耳机输出 | 已完成 | 手机麦克风拾音，译文通过当前音频路由输出到蓝牙耳机 |
| 视频声音翻译 | 已完成（本 App 内视频） | `SFSpeechURLRecognitionRequest` 识别文件音轨 → 翻译 → 蓝牙耳机朗读 |
| GitHub 编译 | 已配置 | Actions 自动构建 iOS Simulator 版本并上传 `RTranslatoriOS-Simulator.app.zip` |

## 目录结构

```
RTranslatoriOS/
├── RTranslatoriOS.xcodeproj/        # Xcode 工程
├── project.yml                      # XcodeGen 配置（可选）
├── RTranslatoriOS/
│   ├── App/                         # App 入口、TabView、Info.plist
│   ├── Core/                        # 翻译引擎、语音、TTS、模型管理、音频路由、BLE
│   ├── Features/                    # 文本翻译 / 对讲机 / 对话 / 视频音频 / 设置
│   └── Resources/                   # Assets 与模型目录
├── Scripts/                         # 工程生成脚本
├── LICENSE.txt
└── README.md
```

## 在 Mac 上构建

1. 确保安装 Xcode 15+，目标 iOS 17.0+。
2. 直接双击 `RTranslatoriOS.xcodeproj` 打开；或用 XcodeGen 重新生成工程：
   ```bash
   brew install xcodegen
   xcodegen generate
   ```
3. 选择模拟器或真机 Target，设置 `com.rtranslator.ios` 对应的 Team 与签名。
4. 运行后：
   - “文本翻译”在 iOS 17.4+ 真机/模拟器上可直接翻译。
   - “设置”里可切换引擎、下载或删除模型文件。

## 视频声音翻译与蓝牙输出

- **可以做到**：视频在本 App 内播放时，用 `SFSpeechURLRecognitionRequest` 直接识别文件音轨 → 翻译 → TTS → 蓝牙耳机。工程已加入“视频音频”标签页与相册选视频、系统路由选择器。
- **不能直接做到**：iOS 不允许 App 捕获其他 App（如视频网站、微信）的系统音频。可行替代是 ReplayKit 广播扩展（需用户从控制中心启动广播，且取决于对方 App 是否输出音频样本），或让视频源 App 配合。
- **蓝牙耳机**：支持 HFP / A2DP / LE Audio 的耳机可被系统路由选中；HFP 兼容最好但音质较低，A2DP 音质更高但通常只用手机麦克风拾音。

## 接入 RTranslator 真实模型

RTranslator v2/v3 的关键组件：

- 翻译：NLLB-Distilled-600M / Bergamot / Madlad 400 3B / HY-MT 1.5 1.8B，ONNX int8 + KV cache。
- 语音识别：Whisper-Small-244M，ONNX int8 + KV cache。
- 分词/语言识别：SentencePiece、fastText、Lingua。
- 通信：BluetoothCommunicator（Android BLE）。

`ONNXTranslationEngine.swift` 已定义统一接口，并会检查 `Documents/RTranslatorModels/<源>-<目标>.onnx` 是否存在。后续需要：

1. 在 Mac 上用 CMake 把 RTranslator 的 C++ 子模块交叉编译为 iOS 静态库：
   - `app/src/main/cpp/src/libs/sentencepiece`
   - `app/src/main/cpp/src/bergamot_translator/libs/bergamot`
   - `app/src/main/cpp/src/libs/protobuf-lite`
   - `app/src/main/cpp/src/fasttext/libs/fastText`
2. 添加 ONNX Runtime iOS 依赖（SwiftPM/CocoaPods）。
3. 把 `ORTSession`、SentencePiece tokenizer、KV-cache decoder、beam search 填入 `ONNXTranslationEngine.translate`。
4. 按 RTranslator 的拆分模型方式把模型文件放入 App Bundle 或下载到 Documents。
5. 如需与 Android 版 RTranslator 互通，把现有 CoreBluetooth 文本协议替换为与 `BluetoothCommunicator` 完全一致的 GATT 服务/特征值定义。

## 许可证

- 本骨架代码：Apache-2.0，与 RTranslator 主项目一致。
- RTranslator 模型与第三方库有各自许可证，尤其 NLLB 标注为非商用；商业上架前请逐个核对。

## GitHub Actions 自动编译

`.github/workflows/ios.yml` 会在 `main` 分支 push 或手动触发时：

1. 在 `macos-14` runner 上执行 `xcodebuild`
2. 以 Release 配置构建 iOS Simulator 版本（无需签名）
3. 把 `RTranslatoriOS.app` 打包为 `RTranslatoriOS-Simulator.app.zip`
4. 作为 Actions artifact 上传，可在仓库 Actions 页面下载

如需真机 IPA / TestFlight，需额外配置 Apple Developer 证书与 Provisioning Profile，并把构建命令改为 `archive` + `exportArchive`。

## 仓库地址

https://github.com/jxwangli/RTranslatoriOS

本工程已推送到上述仓库，默认分支为 `main`。
