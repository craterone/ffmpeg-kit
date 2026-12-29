# FFmpegKit 架构与裁剪设计方案

## 1. 设计目标

`FFmpegKit.xcframework` 是面向 iOS 18+ 的极简音频解析与解码动态库，专为 `whisper.cpp`（参考 [LibWhisper.swift](../LibWhisper.swift)）设计：

- **快速展示输入音频信息**：无需全量解码即可提取容器格式、音频编码、总时长、采样率、声道数、码率与文件大小。
- **内存直出 Whisper 标准 PCM**：零临时 WAV 文件落地，直接将音频或视频音轨解码重采样为 **16kHz / Mono / 32-bit Float（`[-1.0, 1.0]`）** `[Float]` 数组。
- **极致精简体积**：基于 FFmpeg 5.1.11 源码白名单裁剪，零第三方外部依赖，仅保留纯音频解封装、解码与重采样核心能力。
- **纯 Swift Dynamic XCFramework**：开启 Library Evolution（Module Stability），对外仅暴露简洁的 Swift 6 并发安全接口，彻底隐藏全部 FFmpeg C 头文件与内部符号。

---

## 2. 系统架构

```mermaid
flowchart LR
    App["宿主 App / WhisperContext"] --> SwiftAPI["Swift 公开接口层 (FFmpegKit.swiftmodule)"]
    subgraph XCF["FFmpegKit.xcframework (Dynamic Framework, iOS 18+ arm64 / x86_64)"]
        SwiftAPI -->|"internal import FFmpegKitInternal"| CBridge["隐藏 C 桥接层 (ff_audio_decoder.c)"]
        CBridge --> AVFormat["libavformat (白名单解封装)"]
        CBridge --> AVCodec["libavcodec (白名单音频解码)"]
        CBridge --> SWResample["libswresample (16kHz Mono Float32 重采样)"]
        CBridge --> AVUtil["libavutil"]
    end
    SwiftAPI -->|"AudioFileInfo"| UI["音频信息展示"]
    SwiftAPI -->|"[Float] samples"| Whisper["WhisperContext.fullTranscribe"]
```

### 分层职责

1. **FFmpeg 5.1.11 静态裁剪层**（`.build_tmp/ffmpeg-install/`）
   - 仅构建 `libavutil.a`、`libavcodec.a`、`libavformat.a`、`libswresample.a`。
   - 全部使用 `-Os -fvisibility=hidden -ffunction-sections -fdata-sections -fno-unwind-tables` 编译。
2. **内部 C 桥接层**（`csrc/ff_audio_decoder.h`、`csrc/ff_audio_decoder.c`）
   - 统一处理文件探查、最佳音频流选择、解码器打开、动态参数变更时的 `SwrContext` 自动重建、尾部冲刷（decoder flush + resampler flush）、seek 精确前导帧裁剪、Float 样本限幅（过滤 `NaN`/`Inf` 并限幅到 `[-1.0, 1.0]`）、以及流式分块缓冲。
   - 通过 `csrc/module.modulemap` 暴露给内部 Swift 源码使用，**不打入 Framework 的 `Headers/` 目录**。
3. **对外纯 Swift 封装层**（`Sources/FFmpegKit/*.swift`）
   - 使用 `internal import FFmpegKitInternal`，开启 `-enable-library-evolution` 生成干净的 `.swiftinterface`（仅依赖 `Foundation`）。
   - 提供 `AudioFileInfo`、`AudioDecodeOptions`、`WhisperAudioData`、`AudioChunk`、`AudioDecoderError` 及 `FFmpegAudioDecoder`（同步、`async/await`、流式回调、`AsyncThrowingStream`）。
4. **Whisper 桥接层**（[WhisperAudioBridge.swift](../WhisperAudioBridge.swift)）
   - 保持 `FFmpegKit.xcframework` 与 `whisper` 模块解耦；宿主工程按需引入该桥接文件即可获得 `WhisperContext.transcribeAudioFile(...)`。

---

## 3. FFmpeg 5.1.11 裁剪清单（方案 A）

### 3.1 平台与构建目标

- **源码版本**：FFmpeg 5.1.11（LGPL-2.1+，未启用任何 GPL/nonfree 模块）
- **支持切片**：
  - `ios-arm64`（真机，最低 iOS 18.0）
  - `ios-arm64_x86_64-simulator`（Apple Silicon `arm64` + Intel `x86_64` 通用模拟器，最低 iOS 18.0）
- **剔除项**：不包含任何命令行工具（`ffmpeg/ffprobe`）、不包含网络协议栈（`--disable-network`）、不包含视频/字幕解码器、不包含滤镜/编码器/封装器；`x86_64` 模拟器编译使用 `--disable-x86asm` 以免依赖外部 `nasm/yasm`。

### 3.2 白名单模块明细

| 类别 | 启用模块 | 覆盖格式 / 用途 |
| :--- | :--- | :--- |
| **核心库** | `avutil`, `avcodec`, `avformat`, `swresample` | 最小解码重采样链路 |
| **协议** | `file` | 本地文件读取 |
| **解封装器 (Demuxers)** | `wav`, `mp3`, `aac`, `flac`, `ogg`, `mov`, `caf`, `aiff`, `amr`, `w64`, `matroska`, `mpegts`, `flv` | 覆盖 `wav/mp3/aac/m4a/flac/ogg/opus/caf/aiff/amr/w64` 以及 `mp4/mov/mkv/webm/ts/flv` 视频容器音轨提取 |
| **音频解码器 (Decoders)** | `pcm_s16le`, `pcm_s16be`, `pcm_s24le`, `pcm_s24be`, `pcm_s32le`, `pcm_s32be`, `pcm_f32le`, `pcm_f32be`, `pcm_u8`, `pcm_alaw`, `pcm_mulaw`, `mp3`, `mp2`, `aac`, `aac_latm`, `alac`, `flac`, `opus`, `vorbis`, `amrnb`, `amrwb`, `ac3`, `eac3` | 覆盖常见 PCM、有损压缩、无损压缩及常见视频音轨编码 |
| **解析器 (Parsers)** | `aac`, `aac_latm`, `mpegaudio`, `flac`, `opus`, `vorbis`, `ac3` | 支持裸流与分帧音频解析 |
| **系统依赖** | `libz`、`Foundation` | 仅链接 iOS 系统自带库，零三方库依赖 |

---

## 4. 体积与符号隔离策略

1. **静态库编译级优化**：启用 `--enable-small` + `-Os -ffunction-sections -fdata-sections -fvisibility=hidden`。
2. **链接级符号隐藏与死代码消除**：
   - 使用 Apple `ld` 的 `-hidden-lavformat -hidden-lavcodec -hidden-lswresample -hidden-lavutil`，将全部 FFmpeg 内部 C 与 ARM64 汇编符号标记为 hidden，彻底避免与宿主工程其他 SDK 发生符号冲突。
   - 使用 `-Wl,-dead_strip` 剔除未引用函数与数据段，最后执行 `strip -x`。
3. **Swift 接口净化**：
   - 使用 Swift 6 `internal import FFmpegKitInternal`，并在构建脚本中自动断言生成的 `.swiftinterface` 不包含 `FFmpegKitInternal`。

---

## 5. 目录结构与构建命令

```text
ffmpeg-kit/
├── ffmpeg-5.1.11/                      # 本地 FFmpeg 5.1.11 源码（构建过程只读不污染）
├── LibWhisper.swift                    # Whisper 封装参考
├── WhisperAudioBridge.swift            # WhisperContext.transcribeAudioFile 扩展
├── Package.swift                       # SPM 配置（直接分发 FFmpegKit.xcframework）
├── csrc/
│   ├── ff_audio_decoder.h              # 内部 C 接口头文件
│   ├── ff_audio_decoder.c              # 核心探查/解码/重采样实现
│   └── module.modulemap                # 内部 Clang module 定义
├── Sources/FFmpegKit/
│   ├── AudioFileInfo.swift             # 音频元信息结构体
│   ├── AudioDecodeOptions.swift        # 配置、输出与错误类型
│   └── FFmpegAudioDecoder.swift        # 核心 Swift API
├── scripts/
│   ├── config.sh                       # 裁剪白名单与平台参数
│   ├── build_ffmpeg.sh                 # 交叉编译 FFmpeg 静态库
│   ├── package_xcframework.sh          # 编译封装层并合并生成 XCFramework
│   └── build_all.sh                    # 一键全量构建
├── docs/
│   ├── DESIGN.md                       # 本文档（架构与裁剪方案）
│   └── API.md                          # Swift 接口文档与使用示例
└── output/
    └── FFmpegKit.xcframework           # 最终交付产物
```

### 一键构建与验证命令

```bash
# 1. 一键裁剪编译 FFmpeg 5.1.11 并打包 output/FFmpegKit.xcframework
bash scripts/build_all.sh

# 2. 在 iOS 18+ 模拟器中运行多格式解码、精度、流式与 Whisper 桥接端到端验证
bash scripts/verify_xcframework.sh
```

---

## 6. 实测体积与校验结果

基于 Xcode 26.3（Swift 6.2.4 / iOS SDK 26.2）实测结果：

| 指标 | 实测值 |
| :--- | :--- |
| **`ios-arm64/FFmpegKit.framework/FFmpegKit`** | **1.05 MB**（`1,099,824` bytes，单架构 `arm64`） |
| **`ios-arm64_x86_64-simulator/FFmpegKit.framework/FFmpegKit`** | **2.20 MB**（`2,304,328` bytes，通用胖二进制：`arm64` ~1.04 MB + `x86_64` ~1.12 MB） |
| **整个 `output/FFmpegKit.xcframework`（全部切片总计）** | **3.7 MB** |
| **导出符号数量（`nm -gU`）** | 仅纯 Swift 符号，**`arm64` 与 `x86_64` 均 0 个 FFmpeg/C 符号泄漏** |
| **动态库依赖（`otool -L`）** | 仅依赖 iOS 系统库（`Foundation`、`libz.1.dylib`、`libSystem`、`libswift*`） |
| **实测通过格式（iOS 18 Simulator）** | `WAV`、`AIFF`、`CAF (ALAC)`、`FLAC`、`M4A (AAC)`、`MP2`、`OGG (Opus)`、`MP4` 视频音轨、`MKV` 视频音轨 |

