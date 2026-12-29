# FFmpegKit 接口文档（Swift API）

本文档说明 `FFmpegKit.xcframework` 对外提供的全部 Swift 接口，以及与 [LibWhisper.swift](../LibWhisper.swift) 对接的标准用法。

- **模块名称**：`FFmpegKit`
- **最低系统版本**：iOS 18.0（真机 `arm64` + 模拟器 `arm64` / `x86_64`）
- **链接方式**：Dynamic XCFramework（支持 Module Stability / Swift 6）

---

## 1. 集成方式

### 方式 A：通过 Swift Package Manager（推荐）

在 `Package.swift` 中添加本地依赖，或在 Xcode 中 `Add Local...` 指向本项目目录：

```swift
dependencies: [
    .package(path: "../ffmpeg-kit")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "FFmpegKit", package: "ffmpeg-kit")
        ]
    )
]
```

### 方式 B：直接拖入 XCFramework

将 `output/FFmpegKit.xcframework` 拖入 Xcode Target 的 **Frameworks, Libraries, and Embedded Content**，设置为 **Embed & Sign**。

---

## 2. 数据模型

### 2.1 `AudioFileInfo`

输入音频（或视频容器内音轨）的元信息，遵循 `Sendable`、`Equatable`、`Hashable`、`CustomStringConvertible`。

| 属性 | 类型 | 说明 |
| :--- | :--- | :--- |
| `url` | `URL` | 输入文件 URL |
| `duration` | `TimeInterval` | 总时长（秒） |
| `sampleRate` | `Int` | 原始采样率（Hz） |
| `channels` | `Int` | 原始声道数 |
| `bitRate` | `Int64` | 码率（bps） |
| `fileSize` | `Int64` | 文件大小（字节） |
| `audioStreamIndex` | `Int` | 选中的音频流索引 |
| `codecName` | `String` | 音频编码名称（如 `"aac"`、`"mp3"`、`"opus"`、`"flac"`） |
| `formatName` | `String` | 容器格式名称（如 `"mov,mp4,m4a,3gp,3g2,mj2"`、`"wav"`） |
| `sampleFormatName` | `String` | 原始采样格式（如 `"fltp"`、`"s16"`） |
| `formattedDuration` | `String` | 格式化时长（如 `"03:25"` 或 `"01:02:15"`） |
| `formattedBitRate` | `String` | 格式化码率（如 `"128 kbps"`） |
| `formattedFileSize` | `String` | 格式化文件大小（如 `"2.4 MB"`） |
| `summary` | `String` | 一行可读摘要，便于直接在 UI / 日志中展示 |

### 2.2 `AudioDecodeOptions`

解码与重采样参数配置，默认静态属性 `AudioDecodeOptions.whisperDefault` 直接对齐 `whisper.cpp` 要求。

| 属性 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `targetSampleRate` | `Int` | `16_000` | 目标采样率（Hz） |
| `targetChannels` | `Int` | `1` | 目标声道数（1 = Mono） |
| `startTime` | `TimeInterval` | `0` | 起始时间（秒，支持精准前导帧裁剪） |
| `duration` | `TimeInterval?` | `nil` | 解码时长（秒，`nil` 表示解码至文件结束） |
| `streamIndex` | `Int?` | `nil` | 指定音频流索引（`nil` 表示自动选择最佳音频流） |

### 2.3 `WhisperAudioData`

一次性解码输出对象，可直接传递给 `WhisperContext.fullTranscribe(samples:)`。

| 属性 | 类型 | 说明 |
| :--- | :--- | :--- |
| `samples` | `[Float]` | 归一化在 `[-1.0, 1.0]` 的 32-bit Float PCM 样本（默认 16kHz Mono） |
| `sampleRate` | `Int` | 输出采样率（默认 `16000`） |
| `channels` | `Int` | 输出声道数（默认 `1`） |
| `info` | `AudioFileInfo` | 原始输入音频文件元信息 |
| `decodedDuration` | `TimeInterval` | 实际解码样本对应的时长（秒） |

### 2.4 `AudioChunk`

流式分块解码输出的单个音频片段。

| 属性 | 类型 | 说明 |
| :--- | :--- | :--- |
| `samples` | `[Float]` | 当前块的 Float32 PCM 样本 |
| `timestamp` | `TimeInterval` | 当前块在原音频中的起始时间戳（秒） |
| `sampleRate` | `Int` | 采样率 |
| `channels` | `Int` | 声道数 |
| `duration` | `TimeInterval` | 当前块时长（秒） |

### 2.5 `AudioDecoderError`

统一错误枚举（遵循 `Error`、`LocalizedError`、`Sendable`、`Equatable`）：

- `.invalidArgument(String)`：非本地文件 URL、参数非法等
- `.fileNotFound(URL)`：文件不存在
- `.openFailed(String)`：文件损坏或无法识别容器
- `.noAudioStream`：输入文件不包含音频流
- `.unsupportedCodec(String)`：编码不在当前裁剪白名单内
- `.decodeFailed(String)`：解码或重采样失败
- `.cancelled`：被 `shouldAbort` 或 `Task.cancel()` 主动中止
- `.outOfMemory`：内存不足

---

## 3. 核心 API（`FFmpegAudioDecoder`）

### 3.1 获取内置 FFmpeg 版本

```swift
let version = FFmpegAudioDecoder.ffmpegVersion // "5.1.11"
```

### 3.2 快速解析并展示输入音频文件信息

```swift
public static func probe(
    url: URL,
    streamIndex: Int? = nil
) throws -> AudioFileInfo
```

示例：

```swift
import FFmpegKit

let info = try FFmpegAudioDecoder.probe(url: audioURL)
print(info.summary)
// 示例输出：meeting.m4a | AAC (mov,mp4,m4a,3gp,3g2,mj2) | 05:12 | 48000 Hz Stereo | 128 kbps | 4.9 MB
```

### 3.3 同步解码转出 Whisper PCM

```swift
public static func decodeForWhisper(
    url: URL,
    options: AudioDecodeOptions = .whisperDefault,
    onProgress: (@Sendable (Double) -> Void)? = nil,
    shouldAbort: (@Sendable () -> Bool)? = nil
) throws -> WhisperAudioData
```

- `onProgress`：解码进度 `0.0 ... 1.0`。
- `shouldAbort`：返回 `true` 时立即终止解码循环，释放底层资源并抛出 `AudioDecoderError.cancelled`。

### 3.4 异步解码转出 Whisper PCM（推荐用于 UI / SwiftUI）

```swift
public static func decodeForWhisper(
    url: URL,
    options: AudioDecodeOptions = .whisperDefault,
    onProgress: (@Sendable (Double) -> Void)? = nil
) async throws -> WhisperAudioData
```

自动在后台线程执行，调用方取消外层 `Task` 时会自动触发 C 层中止回调并抛出 `.cancelled`。

### 3.5 流式分块解码（超长音频低内存方案）

1小时 16kHz Mono Float32 PCM 约占用 230 MB 内存。针对 1~3 小时以上超长录音，推荐使用分块接口：

**回调式：**
```swift
@discardableResult
public static func decodeChunks(
    url: URL,
    chunkDuration: TimeInterval = 30.0,
    options: AudioDecodeOptions = .whisperDefault,
    onProgress: (@Sendable (Double) -> Void)? = nil,
    shouldAbort: (@Sendable () -> Bool)? = nil,
    onChunk: @escaping (_ samples: [Float], _ timestamp: TimeInterval) -> Bool
) throws -> AudioFileInfo
```

**`AsyncThrowingStream` 式：**
```swift
public static func audioChunks(
    url: URL,
    chunkDuration: TimeInterval = 30.0,
    options: AudioDecodeOptions = .whisperDefault,
    onProgress: (@Sendable (Double) -> Void)? = nil
) -> AsyncThrowingStream<AudioChunk, Error>
```

示例：

```swift
for try await chunk in FFmpegAudioDecoder.audioChunks(url: longRecordingURL, chunkDuration: 30) {
    let ok = await whisper.fullTranscribe(samples: chunk.samples)
    if !ok { break }
    let text = await whisper.getTranscription()
    print("[\(chunk.timestamp)s] \(text)")
}
```

---

## 4. 与 `LibWhisper.swift` 完整对接示例

配合仓库中的 [WhisperAudioBridge.swift](../WhisperAudioBridge.swift)，可直接一键完成「展示音频信息 → 转码 → Whisper 识别」：

```swift
import Foundation
import FFmpegKit

func runTranscription(modelPath: String, audioURL: URL) async throws -> String {
    let whisper = try WhisperContext.createContext(path: modelPath)

    let succeeded = try await whisper.transcribeAudioFile(
        at: audioURL,
        onAudioInfo: { info in
            // 展示输入音频文件元信息
            print("输入音频：\(info.summary)")
        },
        onDecodeProgress: { progress in
            print(String(format: "解码进度：%.0f%%", progress * 100))
        },
        onTranscribeProgress: { percent in
            print("识别进度：\(percent)%")
        }
    )

    guard succeeded else {
        throw CancellationError()
    }
    return await whisper.getTranscription()
}
```

如需截取特定区间（例如只转写第 60 秒起的 30 秒片段）：

```swift
let options = AudioDecodeOptions(startTime: 60, duration: 30)
let audio = try await FFmpegAudioDecoder.decodeForWhisper(url: audioURL, options: options)
await whisper.fullTranscribe(samples: audio.samples)
```
