# MeetAndNote 项目架构文档

> 原项目名 WhisperCaption，macOS 15+ 原生实时双轨字幕应用。
> 文档版本：2026-10-16 · 对应提交 `9c8e376`

---

## 1. 项目定位

MeetAndNote 在单一 macOS 应用中同时捕获：

- **麦克风输入**（用户自己的声音）
- **系统音频输出**（通话对方、视频、播客等）

两条音频流独立转写、按时间线合并为聊天式字幕，支持本地 WhisperKit 与云端 Deepgram / ElevenLabs 三种转写引擎，并可在设备端翻译。

核心设计目标：

1. **隐私优先**：本地 Whisper 可完全离线；窗口可设为对屏幕录制不可见。
2. **实时性**：字幕以“气泡”形式逐句流出，而非整段输出。
3. **可扩展性**：新增转写引擎只需实现 `TranscriptionEngine` 协议。
4. **可测试性**：网络层、窗口层均可注入 mock，便于 CI 与 soak 测试。

---

## 2. 高层架构

```mermaid
flowchart TB
    subgraph Capture["音频捕获层"]
        Mic[MicCapture<br/>AVAudioEngine]
        Sys[SystemCapture<br/>CoreAudio Process Tap]
    end

    subgraph Engine["转写引擎层"]
        WE[WhisperEngine]
        DE[DeepgramEngine]
        EE[ElevenLabsEngine]
    end

    subgraph Stream["协调层"]
        CS[CaptionStream]
        BS[BubbleSplitter]
    end

    subgraph UI["UI 层"]
        Main[Main HUD<br/>双列聊天]
        CC[CC HUD<br/>单行字幕条]
        Settings[Settings]
    end

    subgraph Persistence["持久化"]
        CH[ChatHistoryStore]
        CI[ChatImageStore]
        UD[(UserDefaults)]
        KC[(Keychain)]
    end

    Mic -->|16kHz mono PCM| CS
    Sys -->|16kHz mono PCM| CS
    CS -->|samples| WE
    CS -->|samples| DE
    CS -->|samples| EE
    WE -->|Caption| BS
    DE -->|Caption| BS
    EE -->|Caption| BS
    BS -->|聚合后 Caption| CS
    CS --> Main
    CS --> CC
    CS --> CH
    CH --> CI
    UD --> Settings
    KC --> Settings
```

### 2.1 线程模型

| 层级 | 执行上下文 | 说明 |
|------|-----------|------|
| UI / `CaptionStream` / `BubbleSplitter` | `@MainActor` | 所有可观察状态与聊天模型在主线程 |
| `MicCapture` | `nonisolated` + 内部 `stateQueue` | AVAudioEngine 回调在专用 IO 队列 |
| `SystemCapture` | `nonisolated` + `stateQueue`/`ioQueue`/`listenerQueue` | CoreAudio IOProc 在 `ioQueue` |
| `WhisperEngine` | `actor` | 解码串行化，避免并发访问 WhisperKit |
| `DeepgramEngine` / `ElevenLabsEngine` | `actor` | 网络回调、重连、心跳串行化 |

所有跨层通信通过 `AsyncStream` 解耦，避免直接持有锁。

---

## 3. 目录结构

```
MeetAndNote/
├── MeetAndNote/
│   ├── MeetAndNoteApp.swift        # App 入口、生命周期、bootstrap
│   ├── ContentView.swift           # Main HUD 主视图
│   ├── Capture/                    # 音频捕获
│   │   ├── MicCapture.swift
│   │   ├── SystemCapture.swift
│   │   ├── AudioDevices.swift
│   │   └── AudioRoutingSettings.swift
│   ├── LiveCaption/                # 转写与后处理
│   │   ├── CaptionStream.swift     # 总协调
│   │   ├── TranscriptionEngine.swift
│   │   ├── WhisperEngine.swift
│   │   ├── DeepgramEngine.swift
│   │   ├── ElevenLabsEngine.swift
│   │   ├── WebSocketTransport.swift
│   │   ├── HTTPClient.swift
│   │   ├── BubbleSplitter.swift
│   │   ├── Caption.swift
│   │   ├── CaptionTranslator.swift
│   │   └── ...
│   ├── History/                    # 聊天记录持久化
│   │   ├── ChatHistoryStore.swift
│   │   ├── ChatImageStore.swift
│   │   ├── ChatSession.swift
│   │   └── ChatExporter.swift
│   ├── Window/                     # 窗口行为（HUD、防录屏、层级）
│   │   ├── CCHUDController.swift
│   │   ├── WindowSharingDefender.swift
│   │   ├── WindowLevelController.swift
│   │   └── ...
│   ├── Settings/                   # 设置面板与存储
│   │   ├── SettingsStore.swift
│   │   ├── SettingsView.swift
│   │   ├── KeychainStore.swift
│   │   └── Sections/
│   ├── MenuBar/                    # 状态栏菜单
│   ├── Hotkeys/                    # 全局快捷键
│   ├── Permissions/                # TCC 权限申请
│   ├── Display/                    # 多显示器支持
│   └── Intents/                    # Shortcuts / App Intents
├── MeetAndNoteTests/               # Swift Testing 单元测试
└── MeetAndNoteUITests/             # XCUITest
```

---

## 4. 核心模块

### 4.1 音频捕获层

#### `MicCapture`

- 基于 `AVAudioEngine.inputNode`，安装 tap 捕获原始输入。
- 通过 `AVAudioConverter` 重采样到 **16 kHz mono Float32**。
- 支持用户指定输入设备；设备不存在时自动回退系统默认。
- 输出 `AsyncStream<MicCaptureEvent>`（samples + RMS）。

#### `SystemCapture`

- 使用 **CoreAudio Process Tap** (`AudioHardwareCreateProcessTap`)，macOS 14.4+。
- 创建私有 aggregate device，将系统音频输出作为子设备，同时排除本进程避免自循环。
- 当用户切换输出设备（扬声器 ↔ 耳机）时，自动重建 aggregate device。
- 输出 `AsyncStream<SystemCaptureEvent>`。

> 设计取舍：ScreenCaptureKit 的音频路径在 macOS 15+ 失效，因此选择 Process Tap；它不需要屏幕录制权限，但需要 `NSAudioCaptureUsageDescription`。

---

### 4.2 转写引擎层

所有引擎遵循同一协议：

```swift
protocol TranscriptionEngine: Actor {
    static var supportedLanguages: [Language] { get }
    nonisolated var captions: AsyncStream<Caption> { get }
    func prepare() async
    func loadStateSnapshot() -> WhisperLoadState
    func ingest(_ samples: [Float]) async
    func reset()
    func close()
}
```

| 引擎 | 位置 | 特点 |
|------|------|------|
| `WhisperEngine` | `LiveCaption/WhisperEngine.swift` | 本地 WhisperKit，完全离线；一个 source 一个实例，通过 `WhisperKitPool` 共享同一份模型（内存减半），解码跨源串行 |
| `DeepgramEngine` | `LiveCaption/DeepgramEngine.swift` | WebSocket 流式；预检 API key；自动重连 + 心跳 |
| `ElevenLabsEngine` | `LiveCaption/ElevenLabsEngine.swift` | 先换 single-use token，再建 WebSocket；自动重连 + 心跳 |

云引擎的共性（重连、心跳、待提交音频缓冲）在两文件中高度相似，未来可抽取为 `CloudTranscriptionEngine` 基类或组合。

---

### 4.3 协调层：`CaptionStream`

`CaptionStream` 是应用的心脏，职责包括：

1. **生命周期管理**：start → 权限检查 → 引擎加载 → 捕获启动 → 泵循环 → stop。
2. **双泵模型**：
   - `micPump` / `systemPump`：从 capture 读取 PCM 并喂给对应引擎。
   - `micCaptionPump` / `systemCaptionPump`：从引擎读取 `Caption` 并交给 `BubbleSplitter`。
3. **Speakerphone Bleed Guard**：当系统音频较响时，临时丢弃 mic 样本，避免同一句被转写两次。
4. **会话与历史**：当前会话的 caption 自动保存到 `ChatHistoryStore`；支持新建/切换/重命名会话。
5. **Whisper 预加载**：在应用空闲时后台加载 Whisper 模型，使下次 Start 几乎瞬时。

```mermaid
sequenceDiagram
    participant User
    participant CS as CaptionStream
    participant Cap as Capture
    participant Eng as Engine
    participant BS as BubbleSplitter
    participant UI as SwiftUI View

    User->>CS: toggle()
    CS->>CS: request permissions
    CS->>Eng: prepare()
    CS->>Cap: start()
    loop 每块 PCM
        Cap->>CS: .samples([Float], rms)
        CS->>Eng: ingest(samples)
        Eng->>CS: Caption (interim / final)
        CS->>BS: process(caption)
        BS->>CS: [Caption]
        CS->>UI: captions array update
    end
    User->>CS: stop()
    CS->>Cap: stop()
    CS->>Eng: close()
```

---

### 4.4 气泡聚合与分割：`BubbleSplitter`

引擎输出的 caption 颗粒度不一（Whisper 短、ElevenLabs 长），`BubbleSplitter` 将其统一为：

- **聚合**：引擎的 `isFinal=true` 不会直接 finalize UI 气泡；气泡继续增长，直到触发以下任一条件：
  - 文本超过 `bubbleMaxChars`；
  - 超过 `bubbleSilenceBreakSec` 无更新（由 `CaptionStream` 的 silence task 触发）。
- **分割**：超长的气泡优先在句子结尾切分，否则在空格处切分，最后才硬切。
- **ID 稳定性**：同一条 live bubble 的 id 保持不变，SwiftUI 可原地更新而不重新创建视图。

状态模型（每个 `CaptionSource` 一个）：

```swift
struct SourceState {
    var ourId: UUID              // UI 气泡 id
    var bubbleStartedAt: Date    // UI 气泡创建时间
    var fixedPrefix: String      // 已锁定文本
    var engineId: UUID           // 当前引擎 utterance id
    var engineConsumed: Int      // 已消费的引擎文本长度
    var lastEngineText: String   // 最新完整引擎文本
}
```

---

### 4.5 持久化层

#### `ChatHistoryStore`

- 存储目录：`~/Library/Application Support/MeetAndNote/Chats/<id>/`
- 每个会话：
  - `session.json`：会话元数据 + caption 数组（不含图片字节）。
  - `images/`：截图 PNG，按文件名 `<uuid>.png` 存储。
- `@Observable` 的 `index` 供设置页与会话选择器使用；仅保存/加载 JSON，图片按需读取。
- 自动保存：caption 变化后防抖 1.5 秒写入；应用退出时同步 flush。

#### `ChatImageStore`

- 按会话隔离的图片仓库。
- 提供 `save/load/loadThumbnail/delete/deleteAll`。
- 内存 thumbnail 缓存，避免聊天滚动时反复解码大 PNG。

#### `SettingsStore`

- `@Observable`，SwiftUI 视图与窗口控制器共享同一实例。
- 普通配置存 `UserDefaults`；API key 存 `Keychain`（通过 `KeychainStore`）。

---

### 4.6 UI 层

#### 窗口体系

| 窗口 | 标识 | 用途 |
|------|------|------|
| Main HUD | `"main"` | 双列聊天式字幕主窗口 |
| CC HUD | `"cc"` | 底部单行字幕条，适合会议/观影 |
| Settings | SwiftUI `Settings` | 设置面板 |

每个 HUD 独立控制：

- 透明度
- 是否置顶
- 是否显示在所有 Spaces
- 是否对屏幕录制隐藏 (`sharingType = .none`)

#### 防录屏

`WindowSharingDefender` 监听 `settings.windowsHiddenFromCapture`，将窗口的 `sharingType` 设为 `.none`，使 Zoom、Teams、OBS、screencapture 等无法捕获窗口内容。

---

## 5. 数据流

### 5.1 一次典型 Start → Stop

```
User clicks Start
    ↓
CaptionStream.start()
    ├── PermissionsCoordinator.requestMic()
    ├── PermissionsCoordinator.requestScreenRecording()
    ├── build TranscriptionEngine(s)
    ├── engine.prepare()
    ├── MicCapture.start() / SystemCapture.start()
    └── startPumps()
        ├── micPump: MicCapture.events → micEngine.ingest()
        ├── systemPump: SystemCapture.events → systemEngine.ingest()
        ├── micCaptionPump: micEngine.captions → BubbleSplitter → captions[]
        └── systemCaptionPump: systemEngine.captions → BubbleSplitter → captions[]

User clicks Stop
    ↓
CaptionStream.stop()
    ├── cancel elapsedTask / bubbleSilenceTask
    ├── micCapture.stop() / systemCapture.stop()
    ├── await pumps exit
    ├── engine.close()
    └── preloadWhisperIfNeeded()
```

### 5.2 截图插入

1. `ScreenshotCapture` 生成 PNG。
2. `CaptionStream.appendScreenshot(pngData:label:)`：
   - 先 finalize 当前 live bubble；
   - 对两条引擎调用 `reset()`，切断待提交音频缓冲，避免重连后旧文本复现；
   - 保存 PNG 到 `ChatImageStore`；
   - 生成一条 `source=.system`、带 `imageFilename` 的 final caption。

---

## 6. 扩展点

### 6.1 新增转写引擎

实现 `TranscriptionEngine` 协议即可，无需改动 `CaptionStream`：

```swift
actor MyEngine: TranscriptionEngine {
    static let supportedLanguages: [Language] = ...
    nonisolated let captions: AsyncStream<Caption>
    func prepare() async { ... }
    func ingest(_ samples: [Float]) async { ... }
    func reset() { ... }
    func close() { ... }
}
```

然后在 `TranscriptionEngineKind` 与 `CaptionStream.makeEngine` 中注册。

### 6.2 新增设置项

1. 在 `SettingsStore` 中添加 `@Observable` 属性，并实现 `didSet` 持久化。
2. 在 `SettingsStore.Keys` 中新增 UserDefaults/Keychain key。
3. 在 `Settings/Sections/` 中添加对应 UI Section。

### 6.3 新增 HUD 类型

1. 在 `HUDDescriptor` 中定义新描述符。
2. 在 `MeetAndNoteApp` 的 `WindowGroup` 或 `MenuBarController` 中挂载。
3. 让 `WindowOpacityController` / `WindowLevelController` 识别该 descriptor。

---

## 7. 测试策略

| 测试类型 | 覆盖范围 | 关键文件 |
|---------|---------|---------|
| 单元测试 | `BubbleSplitter` 聚合/分割逻辑 | `BubbleSplitterTests.swift` |
| 单元测试 | `CaptionStream` 会话、截图、状态机 | `CaptionStreamTests.swift` |
| 单元测试 | `DeepgramEngine` 重连、401、心跳 | `DeepgramEngineTests.swift` |
| 单元测试 | `ElevenLabsEngine` token、重连 | `ElevenLabsEngineTests.swift` |
| 内存泄漏 | 引擎、stream、image store 释放 | `MemoryLeakTests.swift` |
| 性能测试 | JSON 编解码、thumbnail 生成 | `PerformanceTests.swift` |
| UI 测试 | 启动、窗口切换 | `MeetAndNoteUITests/` |

**当前缺口**：`SystemCapture` 依赖真实 CoreAudio 硬件，缺少自动化测试。建议在 CI 外运行手动/半自动集成测试：启动 capture → 播放测试音频 → 确认收到 sample 且 RMS > 0。

---

## 8. 构建与发布

- **构建系统**：Xcode 15+，Swift 5，SPM 管理 WhisperKit 等依赖。
- **CI**：`.github/workflows/ci.yml` 运行测试与构建。
- **发布**：`.github/workflows/release.yml` 构建签名应用并打包 DMG。
- **本地脚本**：
  - `scripts/install-local.sh`：本地签名安装
  - `scripts/uninstall-local.sh`：卸载
  - `scripts/build-release.sh`： release 构建

---

## 9. 关键设计取舍

| 决策 | 选项 A（已选） | 选项 B | 原因 |
|------|---------------|--------|------|
| 系统音频捕获 | CoreAudio Process Tap | ScreenCaptureKit | macOS 15+ SCKit 音频回调不触发 |
| 引擎协议 | `actor` + `AsyncStream` | delegate / Combine | actor 序列化引擎状态，AsyncStream 解耦生产者消费者 |
| 云引擎重连 | 无限退避重试 + 60s 音频缓冲 | 失败即停止 | 多小时会议中网络抖动应自愈 |
| 历史图片 | 分目录 PNG 文件 | base64 内嵌 JSON | 避免 JSON 超过 100MB，保持可读 |
| 隐私窗口 | `sharingType = .none` | 仅降低透明度 | Compositor 层过滤，录屏工具完全看不到 |

---

## 10. 注意事项

- `AboutSection.swift` 中 `TODO@example.com` 为占位邮箱，发布前需替换。
- 云引擎 `connectOnce()` 当前在 WebSocket 握手完成前即返回 `.success`，未来应等待握手成功。
- `BubbleSplitter` 使用 `String.count` 计算分割位置，对复杂 emoji/组合字符需额外边界检查。
- `SettingsStore` 的部分属性（如 opacity slider）每次变更都同步写 UserDefaults，高频拖动场景建议 debounce。

---

## 11. 相关文档

- `README.md`：用户-facing 功能说明
- `Docs/RELEASING.md`：发布流程
- `Docs/sketch-overview.svg`：UI 窗口关系示意图
