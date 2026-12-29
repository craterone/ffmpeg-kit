import Foundation
import FFmpegKit

/// WhisperContext 音频文件直连扩展（基于 LibWhisper.swift）
///
/// 使用方式：
/// 1. 在工程中引入 `FFmpegKit.xcframework` 与 `LibWhisper.swift`
/// 2. 将本文件加入应用 Target，即可直接传入任意本地音频或视频文件完成解码与识别
public extension WhisperContext {
    /// 读取本地音频（或视频容器内音轨），可选回调文件元信息，解码并重采样为 16kHz Mono Float32 后直接送入 whisper.cpp 推理
    /// - Parameters:
    ///   - url: 本地音频或视频文件 URL
    ///   - options: 解码配置（默认 16kHz / 单声道 / 全程）
    ///   - onAudioInfo: 解码前或完成后回传音频元信息（可用于 UI 展示时长、格式、采样率等）
    ///   - onDecodeProgress: FFmpeg 解码进度回调（0.0 ... 1.0）
    ///   - onTranscribeProgress: Whisper 推理进度回调（0 ... 100）
    ///   - shouldAbort: 中止回调（返回 true 时立即中止解码或 Whisper 推理）
    /// - Returns: 推理是否完整成功（若被中止或推理失败返回 false）
    @discardableResult
    func transcribeAudioFile(
        at url: URL,
        options: AudioDecodeOptions = .whisperDefault,
        onAudioInfo: (@Sendable (AudioFileInfo) -> Void)? = nil,
        onDecodeProgress: (@Sendable (Double) -> Void)? = nil,
        onTranscribeProgress: (@Sendable (Int) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil
    ) throws -> Bool {
        // 先快速探查并回传文件信息，便于 UI 第一时间展示音频摘要
        let probedInfo = try FFmpegAudioDecoder.probe(url: url, streamIndex: options.streamIndex)
        onAudioInfo?(probedInfo)

        if shouldAbort?() == true {
            return false
        }

        // 解码并重采样为 whisper.cpp 所需的 16kHz Mono Float32 PCM
        let audio = try FFmpegAudioDecoder.decodeForWhisper(
            url: url,
            options: options,
            onProgress: onDecodeProgress,
            shouldAbort: shouldAbort
        )

        if shouldAbort?() == true {
            return false
        }

        return fullTranscribe(
            samples: audio.samples,
            onProgress: onTranscribeProgress,
            shouldAbort: shouldAbort
        )
    }

    /// 异步版本：在后台线程完成音频解码，随后在 WhisperContext actor 上执行语音识别
    @discardableResult
    func transcribeAudioFile(
        at url: URL,
        options: AudioDecodeOptions = .whisperDefault,
        onAudioInfo: (@Sendable (AudioFileInfo) -> Void)? = nil,
        onDecodeProgress: (@Sendable (Double) -> Void)? = nil,
        onTranscribeProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Bool {
        let probedInfo = try FFmpegAudioDecoder.probe(url: url, streamIndex: options.streamIndex)
        onAudioInfo?(probedInfo)

        try Task.checkCancellation()

        let audio = try await FFmpegAudioDecoder.decodeForWhisper(
            url: url,
            options: options,
            onProgress: onDecodeProgress
        )

        try Task.checkCancellation()

        return fullTranscribe(
            samples: audio.samples,
            onProgress: onTranscribeProgress,
            shouldAbort: { Task.isCancelled }
        )
    }
}
