# RTranslator iOS 移植

基于 [niedev/RTranslator](https://github.com/niedev/RTranslator) 的 iOS App 工程。包含完整的 SwiftUI 界面，**并且已实现 RTranslator 原版 NLLB ONNX 推理链路**（不只是接口骨架）：ONNX Runtime C API + SentencePiece BPE + encoder/decoder/KV cache 全部在 iOS 上可用。

> 构建产物是 iOS Simulator 版 `.app`（未签名）。真机 IPA / TestFlight 仍需 Apple Developer 证书。

> 生成环境为 Windows，但已配置 GitHub Actions，在 macOS runner 上自动构建 iOS Simulator 版本并上传产物。

## 当前状态

| 功能 | 状态 | 说明 |
|---|---|---|
| 文本翻译 | 可运行 | 默认使用 iOS 18.0+ 系统 `Translation` 框架；iOS 26 起走直连 session |
| 对讲机模式 | 已完成（Apple 语音栈） | `SFSpeechRecognizer` 识别 + 翻译 + `AVSpeechSynthesizer` 朗读；Whisper ONNX 为可选替换后端 |
| 对话模式 | 已完成 | CoreBluetooth 主机广播 / 设备扫描 / 连接 / 双向文本收发 / 收到即翻译朗读 |
| RTranslator ONNX 引擎 | 已实现 | 原版 NLLB 推理链路：ORT C API + SentencePiece BPE + encoder/cache_init/decoder(KV cache)/lm_head，导入 5 个模型文件即可离线翻译 |
| Marian / opus-mt 引擎 | 已实现 | 对应 v3 那条 Marian 路线的 ONNX 版本：按语言对安装，单对约 400 MB，缺直连自动经英语中转 |
| 模型下载/导入 | 可运行 | 支持直链下载到 Documents，或手动文件共享导入 |
| 蓝牙耳机输出 | 已完成 | 手机麦克风拾音，译文通过当前音频路由输出到蓝牙耳机 |
| 视频字幕（录屏视频） | 已完成 | 相册选视频 → 按静音切片识别（绕开单次约 1 分钟上限）→ 句级双语字幕 → 播放高亮 / 点句跳转 / 导出 srt |
| 系统音频（广播扩展） | 已完成，扩展已编进包 | 控制中心长按「屏幕录制」启动「RTranslator 系统音频」，扩展把声音经 `127.0.0.1` 的 TCP 送进 App |
| 系统音频（麦克风外放） | 已完成 | 零签名门槛：手机外放 + 麦克风实时识别翻译；戴耳机时收不到声音 |
| GitHub 编译 | 已配置 | Actions 自动构建模拟器包 + 真机 ipa（默认轻量版，约 3 MB） |

## 目录结构

```
RTranslatoriOS/
├── RTranslatoriOS.xcodeproj/        # Xcode 工程
├── project.yml                      # XcodeGen 配置（可选）
├── RTranslatoriOS/
│   ├── App/                         # App 入口、TabView、Info.plist
│   ├── Core/                        # 翻译引擎、语音、TTS、模型管理、音频路由、BLE
│   │   ├── Bridge/                  # ORT C API 桥接头 + onnxruntime_c_api.h
│   │   └── ORT/                     # NLLB 推理：ORTRuntime / SentencePieceTokenizer / NLLBTranslator
│   ├── Features/                    # 文本翻译 / 对讲机 / 对话 / 视频字幕 / 系统音频 / 设置
│   ├── ThirdParty/onnxruntime/      # CI 注入的 libonnxruntime.a（不入库）
│   └── Resources/                   # Assets 与模型目录
├── BroadcastExtension/              # ReplayKit 广播扩展（编成 appex 嵌进 App）
├── Scripts/                         # 工程生成脚本
├── LICENSE.txt
└── README.md
```

## 在 Mac 上构建

1. 确保安装 Xcode 15+，**最低部署目标 iOS 18.0**（Apple 设备端翻译框架的要求）。
2. 直接双击 `RTranslatoriOS.xcodeproj` 打开；或用 XcodeGen 重新生成工程：
   ```bash
   brew install xcodegen
   xcodegen generate
   ```
3. 选择模拟器或真机 Target，设置 `com.rtranslator.ios` 对应的 Team 与签名。
4. 运行后：
   - “文本翻译”在 iOS 18.0+ 真机/模拟器上可直接翻译；首次使用某语言会弹系统语言包下载。
   - “设置”里可切换引擎、下载或删除模型文件。

## 视频字幕：看别的 App 的视频怎么翻译

关键事实：iOS 不允许 App 直接抓其他 App 的系统音频，但**控制中心的屏幕录制会把正在播放的声音一起录进视频**。所以最稳的一条路是：

1. 下拉打开控制中心，点「屏幕录制」开始录屏；
2. 去要看的视频里正常播放（外放，别戴耳机）；
3. 停止录屏，回到 App 的「视频字幕」页，选刚录的那段视频，点「生成字幕」；
4. 得到双语字幕列表，可导出 `.srt` 给任何播放器加载。

这条路径**不需要广播扩展、不需要付费开发者账号**，装上就能用。

实现上有两个坑必须处理，否则长视频只能译出第一分钟：

- `SFSpeechRecognizer` 单次请求约 1 分钟上限 → 整条音轨先解码成 16kHz 单声道，再按能量最低点切成 12~45 秒片段逐段识别，绝不在词中间剪断；
- 返回的 `segments` 是**词级**的 → 按标点 / 6 秒 / 42 字合并成句，加上片段起始偏移得到绝对时间轴。

页面支持：播放时高亮当前句并自动滚动、点句子跳到对应时间、导出 SRT、朗读当前句译文。

限制：受 DRM 保护的内容（Netflix 之类）录屏会静音或黑屏，抓不到音频。

- **蓝牙耳机**：支持 HFP / A2DP / LE Audio 的耳机可被系统路由选中；HFP 兼容最好但音质较低，A2DP 音质更高但通常只用手机麦克风拾音。

## 系统音频翻译（ReplayKit 广播扩展）

参考 [voiceping-ai/ios-android-offline-speech-translation](https://github.com/voiceping-ai/ios-android-offline-speech-translation) 与研究文章 <https://voiceping.net/zh/blog/research-offline-speech-translation-app/>，加入了“系统音频”标签页：

- `BroadcastExtension/SampleHandler.swift`：`RPBroadcastSampleHandler`，取 `.audioApp` 采样，重采样成 16kHz 单声道。
- `Core/SystemAudio/AudioSocket.swift`：主 App 与扩展之间的通道。**故意不用 App Group**——App Groups 能力不支持免费个人证书，免费重签时扩展拿不到共享容器，整条链路就断。改用 `127.0.0.1` 的 TCP：扩展是服务端（广播在跑就一直在），App 是客户端，断线每 0.4 秒重连；帧格式为 1 字节类型 + 4 字节长度 + 载荷。回环不经过网络栈，延迟可忽略，也不需要任何 entitlement。
- `Core/SystemAudio/SystemAudioSource.swift`：收到的音频送 `SFSpeechRecognizer`（强制端侧识别），成句后翻译。
- 启动方式：控制中心 → 长按「屏幕录制」→ 选「RTranslator 系统音频」→ 开始直播 → 回到 App 点开始。iOS 不允许 App 自己启动广播，这是系统限制。
- `Core/SystemAudio/SharedAudioRingBuffer.swift` 是早期 App Group 方案，现已不再被引用，保留只为将来有付费账号时做零拷贝分发。
- 已知限制：App 切到后台会被 iOS 挂起，实时界面只在 App 前台有效；要在别的 App 上叠字幕得另做画中画浮窗。

## 系统音频翻译（麦克风外放）

系统音频页可以切换来源，「麦克风外放」不需要任何签名能力：手机放外放，麦克风拾音后实时识别翻译。

- 优点：立刻可用，不需要扩展、不需要重签；
- 代价：音质差、环境噪声干扰，**戴耳机就完全收不到声音**；外放会吵到别人。

### 麦克风启动失败：`com.apple.coreaudio.avfaudio 561145187`

这个码是 `AVAudioSessionErrorCodeCannotStartRecording`（四字符码 `'!rec'`），意思是音频会话没能打开输入 IO，**不是权限问题**——权限缺失会直接提示「未获得麦克风权限」。

真机上抓到过一次完整的现场，值得记住：5 套类别全报同一个错，但每一套失败时的快照都是「输入路由=MicrophoneBuiltIn / 可用输入=MicrophoneBuiltIn / 入 1 路 / 48000Hz」，而且**分段兜底的 `AVAudioRecorder.record()` 也返回 false**。RemoteIO（AudioUnit）和 AudioQueue 是两类不同的录音客户端，能被同时拒掉只剩一种解释：**系统层拒绝了这个进程开麦**，这时候再换类别、再等路由都没用。常见来源：

1. 设置 → 辅助功能 → **语音控制** 或 **声音识别** 开着（这两项会长期占住麦克风，第三方 App 一律 `'!rec'`）；
2. 蓝牙耳机处在 HFP（通话）档，系统把唯一一路输入留给了它；
3. 控制中心正在录屏/直播，或后台有通话、会议、微信语音；
4. 屏幕使用时间 → 内容与隐私限制 → 隐私 → 麦克风被设成「不允许」；
5. 重签安装后 TCC 里的授权记录与当前签名对不上（界面显示「已允许」，底层按未授权处理）——`设置 → 隐私与安全性 → 麦克风 → 关掉再打开` 能清掉这份记录，最彻底是 `通用 → 传输或还原 iPhone → 还原 → 还原位置与隐私`。

**自检报告怎么读**：如果第 1 层里 `recordPermission = granted` 且 `authorizationStatus = authorized` 两条一致，就可以直接排除第 5 条（TCC/签名问题）；如果第 2 层 `setCategory + setActive 成功`、路由和通道数都正常，就排除「路由没就位」。这时候第 3 层 `prepare=true / record=false` 加第 4 层 `'!rec'` 同时出现，基本可以定死是上面 1–4 条之一在占麦。自检还会打印「正在进行的通话」（CallKit）以及原生采样率下的录音结果，用来区分格式不兼容和硬占用。

现在的处理（`Core/AudioSessionController.swift` + `Core/SpeechRecognitionService.swift` + `Core/MicSelfCheck.swift`）：

- **内置五层自检**（对讲机页「麦克风自检（五层）」）：权限（`AVAudioApplication.recordPermission` 与 `AVCaptureDevice.authorizationStatus(.audio)` 必须一致）→ 会话激活与路由 → AudioQueue 探测（三种采样格式：`prepareToRecord` + `record()` + 0.7 秒后的 `currentTime`）→ RemoteIO 探测（新 `AVAudioEngine.start()`）→ **AVCaptureSession 探测**（`Core/CaptureAudioRecorder.swift`，走媒体采集服务，独立于上面两条音频 IO）。报告可直接复制，结论会直接写「哪几层通、哪几层被拒」。
- 启动顺序：激活 → 等路由（≤1 秒，顺带把内置麦克风设为首选）→ 启引擎；**第一次尝试不先 `setActive(false)`**（没东西要释放，反而会打乱刚建好的路由），只有重试才「先松手」。
- 引擎启动单独重试 3 次，每次间隔 250ms 且换新引擎（失败过的引擎会一直停在坏状态）；`outputFormat` 为 0 声道时退回 `inputFormat`。
- 5 套配置依次尝试：`playAndRecord/voiceChat[allowBluetooth]` → `playAndRecord/default[allowBluetooth,allowBluetoothA2DP]` → `playAndRecord/voiceChat[]` → `playAndRecord/default[]` → `record/measurement[]`。
- **实时通道全线失败时自动切「分段模式」**：改用 `AVAudioRecorder` 每 4 秒录一段、整段识别（`SFSpeechURLRecognitionRequest`）。这条链路走 AudioQueue，不经过 RemoteIO，是真正独立的第二条通道，代价是译文晚 4–6 秒。分段通道会把 `prepareToRecord() == false`（App 侧参数问题）和 `record() == false`（系统拒绝）分开报，并且 PCM `.wav` 失败后自动换 AAC `.m4a` 再试。
- **分段也失败时再切「采集模式」**（第三条通道）：用 `AVCaptureSession` + `AVCaptureAudioDataOutput` 采集麦克风，样本解成 16kHz 单声道 Float32 后写成 WAV，仍走 `SFSpeechURLRecognitionRequest` 整段识别。它经过媒体采集服务与 `AVCaptureDevice` 授权，**不经过 AVAudioSession 的 RemoteIO / AudioQueue 启动路径**——上面两条同时被系统拒绝时，这一条往往仍能拿到声音。界面会显示橙色「采集模式」提示。
- 全 App 只允许一个识别实例持有麦克风，新页面启动前会先把旧的停掉。
- 失败时每一套配置都附「当时的现场快照」（输入路由 / 可用输入 / 入路数 / 采样率），加展开「诊断信息」：类别、模式、选项、路由、权限、是否静音、是否有别的音频在播——截图即可定位。界面还会固定显示一份「排查顺序」清单。
- 顺带修掉的两个「用着用着就断」：来电/其他 App 打断结束后自动重连麦克风，蓝牙耳机接入导致引擎重建后自动恢复；单次识别约 1 分钟上限，到点自动续接，不用再点一次「开始聆听」。

### 键盘听写：绕开本 App 的麦克风

如果自检结论是「系统层面拒绝本进程开麦」，而且上面 1–6 步都试过还不行，对讲机页可以直接点 **「改用键盘听写（绕过本 App 麦克风）」**：

- 识别改由**系统键盘的听写进程**完成，本 App 只接收已经识别好的文字，全程不申请也不使用麦克风；
- 点输入框，再点键盘上的麦克风键说话，文字出现后停顿 0.4 秒自动翻译并朗读；
- 这同时是一个很有用的判定：**键盘听写能用 = 手机麦克风硬件和系统是好的，问题只出在本 App 的授权/签名上**；键盘听写也不能用 = 系统层面的占用（语音控制、声音识别、录屏、通话）还没排掉；
- 代价：不是连续流式，说完一句要再点一次键盘麦克风键。

## 扩展 target 与签名

`BroadcastExtension` 是独立的 app-extension target，由 `Scripts/generate_pbxproj.py` 生成，App 通过 Embed App Extensions 阶段把它放进 `PlugIns/BroadcastExtension.appex`。CI 会硬校验这个文件存在，缺了直接失败。

两个 bundle id 都从 `RTR_BUNDLE_ID` 派生（`$(RTR_BUNDLE_ID)` / `$(RTR_BUNDLE_ID).BroadcastExtension`），所以换包名时只要改这一个变量，不会出现「扩展 id 不是 App id 前缀」的签名错误。

- 免费证书：两个 entitlements 都是空的，不申请 App Groups，Sideloadly / AltStore 重签时不会因为能力不支持而失败；但重签工具必须会把 appex 一起签（不支持扩展的工具会把 `PlugIns` 丢掉，那就又看不到广播了）。
- 付费账号：在 Apple 后台为 App 和扩展各建一个 App ID（扩展 id 前缀必须是 App id），配好 `TEAM_ID` / `P12_BASE64` / `PROVISIONING_PROFILE_BASE64` / `PROFILE_NAME` 后，CI 直接出签名 ipa。

用法：在“系统音频”页点击广播选择器，或在控制中心启动“RTranslator 系统音频”广播，然后点“开始识别系统音频”。

> 注意：广播扩展与主 App 之间走 `127.0.0.1` 回环 TCP，不依赖 App Groups，所以免费证书也能用；但重签工具必须把 `PlugIns/BroadcastExtension.appex` 一起签，不支持扩展的工具会把它丢掉（那就又看不到广播了）。

## 三条翻译引擎路线

| 引擎 | 模型体积 | 适用场景 |
| --- | --- | --- |
| Apple `Translation` 框架（iOS 18.0+） | 系统内置，零下载 | **默认引擎**，轻量版 ipa 约 3 MB 装完即用；统一走 `translationTask` 以拿到下载授权 |
| Marian / opus-mt ONNX | 每语言对约 400 MB（int8 量化） | 想要模型可控、可换，或需要 18 以下设备时使用；需要单独导入 |
| RTranslator NLLB ONNX | 约 1.2 GB | 需要 v2 原版的翻译质量，能接受内存开销 |

## 怎么验证翻译效果

**设置页 → 翻译自检 → 跑 10 句看实际效果**。会用当前引擎翻 10 句固定内容
（含中英双向、长句、数字、否定），逐条显示译文和耗时，成功数汇总在末尾。

命令行也能跑（自动化用）：

```bash
xcrun simctl launch --console <device> com.rtranslator.ios --selftest
```

### 一个必须知道的前提

**Apple 的 `Translation` 框架在 iOS / iPadOS 模拟器上不工作**，这是 Apple 的硬性限制，
不是本项目的问题。模拟器里跑只会拿到 `unsupportedLanguagePairing` 或 `unableToTranslate`。

所以：

| 环境 | 能验证什么 |
| --- | --- |
| 模拟器 | 启动不崩、引擎被正确调用、错误提示是否正确、超时保护是否生效 |
| **真机** | **真实译文与质量**。首次翻译某语言会弹系统「下载语言包」授权 |

另外，`TranslationSession(installedSource:target:)`（iOS 26 新增）只认**设备上已安装**的语言包，
它拿到的 session 无法请求用户下载，首次使用会直接 `notInstalled`。因此本项目统一走
`translationTask` —— 那是系统唯一能弹出下载授权的入口。

## Marian 小模型引擎（v3 路线）

RTranslator v3.00 用的是 **Bergamot (Marian NMT) + SentencePiece + fastText**，但 Bergamot 自身是 C++ 推理引擎，没有 iOS 构建目标，模型是 Marian 私有 `.bin` 格式，且核心的 intgemm 针对 x86 SSE/AVX 调优——直接把它编进 iOS 需要交叉编译整条 C++ 依赖链并适配 ARM NEON，成本很高且没有先例。

因此本工程走等价路线：**消费 Marian 架构的 ONNX 导出**。Marian 本身就是标准 encoder-decoder transformer，用 ONNX Runtime 跑即可，既能拿到「小模型」的体积优势，又不必碰 Bergamot 的编译链。

### 导出模型

在任意装有 Python 的机器上执行（每语言对一次）：

```bash
pip install "optimum[exporters]" transformers torch sentencepiece

optimum-cli export onnx \
  --model Helsinki-NLP/opus-mt-en-zh \
  --task text2text-generation-with-past \
  opus-mt-en-zh/
```

产物目录里会有：

```
encoder_model.onnx            编码器（构建时转成 .ort）
decoder_model.onnx            首步解码（吃 encoder_hidden_states）
decoder_with_past_model.onnx  后续步解码（复用 KV cache）
config.json                   层数 / 头数 / d_model / 特殊 token
source.spm / target.spm       源端、目标端各自的 SentencePiece unigram 分词模型
vocab.json                    两端合并后的联合词表（模型真正的 id 空间）
```

**六个文件一个都不能少，尤其不能把 `vocab.json` 当成可选的。**

### 为什么需要 vocab.json

这是这套模型最容易踩的坑。optimum 导出的 ONNX 里，embedding 与 lm_head 的行号
对应的**不是** `.spm` 的 id，而是合并后的联合词表 `vocab.json`。两者顺序完全不同：

| piece | `source.spm` 里的 id | `vocab.json` 里的 id |
| --- | --- | --- |
| `</s>` | 2 | 0 |
| `,` | 4 | 2 |
| `▁of` | 5 | 4 |

直接把 spm 的 id 喂给 encoder，等于让每个词都指向另一个 token，表现为
「整句翻错、中文变乱码、同一个词复读到撞上句长上限」。所以编码前要把
spm id 按 piece 字符串换算成联合词表 id，解码时也要用联合词表还原文本。

`MarianVocabulary.swift` 负责这件事：加载 `vocab.json`，为源端预生成一张
「spm id → 联合词表 id」查找表（约 3.2 万项，只算一次）。

### 为什么还要转成 `.ort`

iOS 上用的 `onnxruntime.xcframework` 是 **minimal 构建**，编译期就把 ONNX
protobuf 解析器去掉了。直接喂 `.onnx` 会报：

```
ONNX Runtime 错误：ONNX format model is not supported in this build.
```

所以 `Scripts/fetch-models.sh` 会用官方工具把三个模型转成 `.ort`
（`python -m onnxruntime.tools.convert_onnx_models_to_ort --optimization_style Fixed`），
转换成功后删掉 `.onnx` 控制体积。`MarianTranslator` 按 `.ort` → `.onnx` 顺序查找，
换了完整版 runtime 时 `.onnx` 也能直接用。

另外两个必须遵守的细节，也都写在 `MarianTranslator.swift` 里：

1. **源端必须以 `</s>` 收尾**。少了它解码器收不到「输入结束」信号，输出会退化成
   繁体、复读或乱码。
2. **加重复惩罚（1.1）**。贪心解码遇上极短输入（如 `Hello`）会一路复读同一个词，
   实测不加惩罚会输出「你好 你好 你好…」直到撞上步数上限。

### 模型在哪

搜索顺序：**App 包内置目录 → 用户目录**。

| 位置 | 说明 |
| --- | --- |
| `<App.app>/Marian/<源>-<目标>/` | 构建时内置（`models=true` 的包才有），设置页标「内置」，不可删除 |
| `Documents/RTranslatorModels/Marian/<源>-<目标>/` | 用户自己导入或下载的语言对，可删除 |

默认发布的轻量版 ipa **不含**模型，走 Apple 系统翻译引擎；要自带模型就在手动触发时把 `models` 设为 `true`。

内置模型由 `Scripts/fetch-models.sh` 在构建前拉到 `RTranslatoriOS/Resources/Models/Marian/`，
工程里以 folder reference 的方式整体拷进 `.app`。仓库本身不存二进制。

```bash
# 本地构建时要内置模型
HF_ENDPOINT=https://hf-mirror.com bash Scripts/fetch-models.sh en-zh zh-en
```

想换成别的语言对，改 CI 的 `pairs` 输入即可，例如 `ja-en ko-en`（每对约 400 MB）。

例如英译中就是 `Documents/RTranslatorModels/Marian/en-zh/`。设置页会列出已装齐的语言对、以及某个语言对还缺哪些文件；也支持填一个文件基地址，由 App 逐个下载这 6 个文件。

App 已开启 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`，所以也可以直接在 iOS 的「文件」App 里打开「我的 iPhone / RTranslator iOS」，把导出的整个目录拖进 `RTranslatorModels/Marian/` 下。

没有直连模型时会自动经英语中转（`zh→en→ja` 需要同时装 `zh-en` 和 `en-ja`），与 Bergamot 的 pivot 策略一致。

### 推理实现

- `Core/ORT/MarianTranslator.swift`：encoder → 首步 decoder → `decoder_with_past` 自回归循环，层数 / 头数 / d_model / BOS / EOS 全部从 `config.json` 读取，不写死模型参数。
- `Core/MarianTranslationEngine.swift`：App 层适配，把同步推理放到后台队列，并在模型缺失时给出可读提示。
- `Core/ORT/SentencePieceTokenizer.swift`：同一个解析器同时支持 **BPE**（NLLB）与 **unigram**（Marian/opus-mt），按模型文件里的 `model_type` 自动选择算法。

### 实测结果（iOS 模拟器，真实 ORT 推理）

`Marian Self-Test` 工作流产出的日志，`en-zh` int8 模型，iPhone 模拟器 iOS 26.5：

| 原文 | 译文 | 耗时 |
| --- | --- | --- |
| Hello. | 你好,我叫艾莉森 | 3.48s（含建 session） |
| How are you today? | 今天怎么样? | 0.04s |
| Where is the nearest subway station? | 最近的地铁站在哪里? | 0.06s |
| I would like a cup of coffee with milk, no sugar. | 我想喝杯咖啡,牛奶,没有糖 | 0.08s |
| The meeting has been postponed until next Monday. | 会议推迟到下星期一举行。 | 0.06s |
| I don't think he will come. | 我想他不会来的 | 0.04s |

`SELFTEST DONE ok=6 fail=0 avg=0.63s`。

**唯一不稳的是「Hello.」这种单词输入**：greedy 解码在极短、高歧义的句子上会顺着训练语料里的
"Hello, my name is …" 继续编下去。整句输入（也就是语音翻译的真实场景）不受影响。
真正的解法是 beam search，但要在手写的 KV cache 循环里维护多条候选，代价远大于收益，暂不做。

## 原版 ONNX 推理（已实现）

推理代码完整移植自 RTranslator v2.00 的 `Translator.java`（NLLB_CACHE 模式），不是占位接口：

- `Core/Bridge/`：ONNX Runtime v1.20.1 C API 头文件 + Objective-C bridging header。
- `Core/ORT/ORTRuntime.swift`：ORT C API 的 Swift 封装（Env / SessionOptions / Session / Tensor / Run / 输出读取）。
- `Core/ORT/SentencePieceTokenizer.swift`：纯 Swift 的 SentencePiece 分词器（BPE 与 unigram 双算法），内置最小 protobuf wire reader，按官方 `sentencepiece_model.proto` 字段号解析 `.model` 文件，无需交叉编译 sentencepiece C++ 库。
- `Core/ORT/NLLBTranslator.swift`：完整推理流程——
  1. 分词 → NLLB id 映射（`id+1`，特殊 id `1→3/2→0/3→2`）→ 源语言 token + EOS
  2. `encoder(input_ids, attention_mask)` → `last_hidden_state`
  3. `cache_initializer(encoder_hidden_states)` → 12 层 encoder K/V
  4. 自回归 decoder：每步 `embed_matrix` → `decoder`（12 层 × KV cache）→ `embed_and_lm_head(use_lm_head=true)` → argmax，共 202 种 NLLB 语言 token
  5. detokenize（跳过特殊 token 与语言 token，`id-1` 还原 sp piece）

### 使用离线翻译

把以下 5 个文件放到 App 的 `Documents/RTranslatorModels/`（设置页可查看路径，支持直链下载或 Finder 文件共享导入）：

```
NLLB_encoder.onnx
NLLB_decoder.onnx
NLLB_cache_initializer.onnx
NLLB_embed_and_lm_head.onnx
sentencepiece_bpe.model
```

这些是 RTranslator v2.00 的 NLLB 模型文件（约 1.2GB），不在本仓库中，需从 RTranslator 官方 Release 获取。文件齐全后，在设置页把引擎切到 “RTranslator ONNX（NLLB 离线）” 即可。模型不完整时引擎会列出缺失文件。

### 与 Android 版互通

如需与 Android 版 RTranslator 互通，把现有 CoreBluetooth 文本协议替换为与 `BluetoothCommunicator` 完全一致的 GATT 服务/特征值定义。

## 许可证

- 本骨架代码：Apache-2.0，与 RTranslator 主项目一致。
- RTranslator 模型与第三方库有各自许可证，尤其 NLLB 标注为非商用；商业上架前请逐个核对。

## GitHub Actions 自动编译

`.github/workflows/ios.yml` 会在 `main` 分支 push 或手动触发时并行跑两个 job：

1. **Simulator**：`-sdk iphonesimulator` 构建，产出 `RTranslatoriOS-Simulator.app.zip`（无需签名，解压拖进模拟器）
2. **Device IPA**：`-sdk iphoneos` 构建 arm64 真机包，按 `Payload/RTranslatoriOS.app` 结构打包为 **`RTranslatoriOS-unsigned.ipa`**

两个 job 都会先执行 `Scripts/fetch-ort.sh <device|simulator>`，从 DeNA 预编译的 `onnxruntime.xcframework` 中取对应 slice 的静态库到 `ThirdParty/onnxruntime/`。

Device job 还会执行 `Scripts/fetch-models.sh`，从 HuggingFace 拉 opus-mt 的 int8 三件套塞进 bundle
（`en-zh` + `zh-en` 约 870 MB，成包 ipa 约 690 MB）。手动触发时可选：

| 输入 | 默认 | 说明 |
| --- | --- | --- |
| `models` | `false` | 默认不带模型 → `RTranslatoriOS-unsigned-lite.ipa`（约 3 MB）；设为 `true` 才拉模型内置 |
| `quant` | `int8` | 可选 `fp32`（更大更准） |
| `pairs` | `en-zh zh-en` | 内置哪些语言对，空格分隔 |

### 在模拟器里实测 Marian 引擎

`.github/workflows/marian-check.yml` 是独立的单 job 工作流（Actions 页面手动点 **Run workflow** 即可）：
它会下载 `en-zh` 模型、转成 `.ort`、构建模拟器包，然后在模拟器里跑真实 ORT 推理，
日志形如 `SELFTEST en->zh OK 0.31s | I don't think he will come. | 我不认为他会来。`。
苹果的系统翻译框架在模拟器上不可用，而 Marian 是纯 CPU 推理，所以这条链路能在 CI 里跑通、结果可验证。

单独拆一个 workflow 是有原因的：放在 `ios.yml` 里时它要排在两个 build 之后，
macOS runner 排队超过十几分钟会被直接回收（表现为 `cancelled`、零个步骤），
一个 workflow 只含一条 macOS 任务则几乎立刻就能拿到机器。

### 已发布的预编译包

https://github.com/jxwangli/RTranslatoriOS/releases

- `RTranslatoriOS-unsigned-lite.ipa`：未签名真机包（iOS 18.0+，约 3 MB，走系统翻译引擎），用 Sideloadly / AltStore / TrollStore 重签后安装（免费证书 7 天有效）

模拟器包不打进 Release（它只对装了 Xcode 的人有用），在对应那次构建的
Actions 页面 → Artifacts → `RTranslatoriOS-Simulator` 下载，解压后拖进 iOS Simulator。

### 产出已签名的 ipa

未签名 ipa 无法直接双击安装，这是 iOS 的签名机制限制。要拿到可直接安装 / TestFlight 的包，在仓库 Settings → Secrets 里配置：

| Secret | 说明 |
| --- | --- |
| `TEAM_ID` | Apple Developer Team ID（10 位） |
| `P12_BASE64` | 导出证书 `.p12` 的 base64 |
| `P12_PASSWORD` | 导出 p12 时设置的密码 |
| `PROVISIONING_PROFILE_BASE64` | `.mobileprovision` 的 base64 |
| `PROFILE_NAME` | Profile 名称（与开发者后台一致） |
| `EXPORT_METHOD` | 可选，`development` / `ad-hoc` / `app-store`，默认 `ad-hoc` |
| `BUNDLE_ID` | 可选，默认 `com.rtranslator.ios` |

配置后 CI 会执行 `xcodebuild archive` + `exportArchive`，产出 `RTranslatoriOS-signed.ipa`，其签名有效性与设备 UDID 会在日志里打印出来。

## 仓库地址

https://github.com/jxwangli/RTranslatoriOS

本工程已推送到上述仓库，默认分支为 `main`。
