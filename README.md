# FFmpegKit（Whisper 极简音频解码 XCFramework）

基于 **FFmpeg 5.1.11** 深度裁剪构建的 iOS 18+ 纯 Swift Dynamic XCFramework（`FFmpegKit.xcframework`），用于快速解析展示输入音频文件信息，并将主流音频与视频容器音轨在内存中直接解码重采样为 `whisper.cpp` 所需的 **16kHz / Mono / Float32** PCM 数据。

## 核心特性

- **极致精简体积**：仅启用 `libavformat` / `libavcodec` / `libavutil` / `libswresample` 中的白名单音频解封装与解码模块，零第三方依赖、无视频解码器、无网络协议栈。
- **纯 Swift Dynamic XCFramework**：支持 Module Stability（Swift 6），隐藏全部 FFmpeg 头文件与底层符号（`-hidden-l` + `-dead_strip` + `strip -x`），杜绝符号冲突。
- **零临时文件**：直接从任意本地音频/视频音轨输出 `[Float]` PCM，支持同步、`async/await`、进度回调、即时中止以及超长音频流式分块解码。
- **无缝对接 Whisper**：提供 [WhisperAudioBridge.swift](WhisperAudioBridge.swift)，直接适配 [LibWhisper.swift](LibWhisper.swift) 的 `WhisperContext`。

## 文档索引

- 架构与裁剪设计方案：[docs/DESIGN.md](docs/DESIGN.md)
- Swift 接口文档与示例：[docs/API.md](docs/API.md)

## 快速构建与验证

确保本地已存在 `ffmpeg-5.1.11/` 目录或 `ffmpeg-5.1.11.tar.gz`，执行：

```bash
# 一键裁剪编译并打包 XCFramework
bash scripts/build_all.sh

# 运行多格式音频解码与 Whisper 桥接端到端验证（iOS Simulator）
bash scripts/verify_xcframework.sh
```

构建产物位于 `output/FFmpegKit.xcframework`（真机 `ios-arm64` 仅 **~1.05 MB**，模拟器 `ios-arm64_x86_64-simulator` 为 **~2.20 MB**，整个 XCFramework 总计 **3.7 MB**）。

