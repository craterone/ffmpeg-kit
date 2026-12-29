import Foundation
internal import FFmpegKitInternal

/// 线程安全的取消标志，用于在 Swift Task 取消与 C 层中止回调之间零竞态同步
private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// 用于将 Swift 回调安全桥接到 C 回调函数指针
private final class DecodeCallbackBridge {
    let onProgress: (@Sendable (Double) -> Void)?
    let shouldAbort: (@Sendable () -> Bool)?
    let onChunk: (([Float], TimeInterval) -> Bool)?

    init(
        onProgress: (@Sendable (Double) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil,
        onChunk: (([Float], TimeInterval) -> Bool)? = nil
    ) {
        self.onProgress = onProgress
        self.shouldAbort = shouldAbort
        self.onChunk = onChunk
    }
}

/// 精简版 FFmpeg 音频解析与解码器，专为 whisper.cpp 输入数据优化
public enum FFmpegAudioDecoder {
    /// 内置 FFmpeg 版本号（如 "5.1.11"）
    public static var ffmpegVersion: String {
        guard let cStr = ff_audio_ffmpeg_version() else {
            return "unknown"
        }
        return String(cString: cStr)
    }

    /// 快速解析输入音频（或视频容器）的元信息，不执行完整解码
    /// - Parameters:
    ///   - url: 本地音频或视频文件 URL
    ///   - streamIndex: 指定音频流索引，nil 表示自动选择最佳音频流
    /// - Returns: 音频元信息，可直接用于界面展示
    public static func probe(url: URL, streamIndex: Int? = nil) throws -> AudioFileInfo {
        let path = try validateFileURL(url)
        var rawInfo = FFAudioInfo()
        var errBuf = [CChar](repeating: 0, count: 512)

        let status = path.withCString { cPath in
            ff_audio_probe(
                cPath,
                Int32(streamIndex ?? -1),
                &rawInfo,
                &errBuf,
                errBuf.count
            )
        }

        if status != FF_AUDIO_OK.rawValue {
            throw mapError(status: status, url: url, errBuf: errBuf)
        }
        return makeAudioFileInfo(from: rawInfo, url: url)
    }

    /// 同步解码输入音频并重采样为 whisper.cpp 所需 Float32 PCM（默认 16kHz 单声道）
    /// - Parameters:
    ///   - url: 本地音频或视频文件 URL
    ///   - options: 解码与重采样配置，默认 16kHz Mono
    ///   - onProgress: 可选解码进度回调（0.0 ... 1.0）
    ///   - shouldAbort: 可选中止回调（返回 true 时立即停止解码并抛出 `.cancelled`）
    /// - Returns: 包含 `[Float]` PCM 样本与原始音频元信息的 `WhisperAudioData`
    public static func decodeForWhisper(
        url: URL,
        options: AudioDecodeOptions = .whisperDefault,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil
    ) throws -> WhisperAudioData {
        let path = try validateFileURL(url)
        var cOpts = makeCOptions(from: options)
        var rawInfo = FFAudioInfo()
        var samplesPtr: UnsafeMutablePointer<Float>?
        var sampleCount: Int = 0
        var errBuf = [CChar](repeating: 0, count: 512)

        let bridge = DecodeCallbackBridge(onProgress: onProgress, shouldAbort: shouldAbort)

        let status: Int32 = withExtendedLifetime(bridge) {
            let userData = Unmanaged.passUnretained(bridge).toOpaque()
            let progressCB: FFAudioProgressCallback? = onProgress != nil ? { progress, ctx in
                guard let ctx else { return }
                let obj = Unmanaged<DecodeCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
                obj.onProgress?(progress)
            } : nil

            let abortCB: FFAudioAbortCallback? = shouldAbort != nil ? { ctx in
                guard let ctx else { return false }
                let obj = Unmanaged<DecodeCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
                return obj.shouldAbort?() ?? false
            } : nil

            return path.withCString { cPath in
                ff_audio_decode_pcm_f32(
                    cPath,
                    &cOpts,
                    &samplesPtr,
                    &sampleCount,
                    &rawInfo,
                    progressCB,
                    abortCB,
                    userData,
                    &errBuf,
                    errBuf.count
                )
            }
        }

        defer {
            if let samplesPtr {
                ff_audio_free_samples(samplesPtr)
            }
        }

        if status != FF_AUDIO_OK.rawValue {
            throw mapError(status: status, url: url, errBuf: errBuf)
        }

        let samples: [Float]
        if let samplesPtr, sampleCount > 0 {
            let buffer = UnsafeBufferPointer(start: samplesPtr, count: sampleCount)
            samples = Array(buffer)
        } else {
            samples = []
        }

        let info = makeAudioFileInfo(from: rawInfo, url: url)
        return WhisperAudioData(
            samples: samples,
            sampleRate: Int(cOpts.target_sample_rate),
            channels: Int(cOpts.target_channels),
            info: info
        )
    }

    /// 异步解码输入音频为 whisper.cpp 所需 `[Float]` PCM（自动在后台执行并响应 Swift Task 取消）
    public static func decodeForWhisper(
        url: URL,
        options: AudioDecodeOptions = .whisperDefault,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> WhisperAudioData {
        if Task.isCancelled {
            throw AudioDecoderError.cancelled
        }

        let cancelFlag = AtomicCancelFlag()
        let worker = Task.detached(priority: .userInitiated) {
            try decodeForWhisper(
                url: url,
                options: options,
                onProgress: onProgress,
                shouldAbort: { cancelFlag.isCancelled || Task.isCancelled }
            )
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            cancelFlag.cancel()
            worker.cancel()
        }
    }

    /// 流式分块解码（适合长音频，按固定时长分块回调以控制内存峰值）
    /// - Parameters:
    ///   - url: 本地音频或视频文件 URL
    ///   - chunkDuration: 每块时长（秒，默认 30 秒）
    ///   - options: 解码与重采样配置
    ///   - onProgress: 可选进度回调（0.0 ... 1.0）
    ///   - shouldAbort: 可选中止回调
    ///   - onChunk: 分块回调，返回 `true` 继续解码，返回 `false` 提前正常结束
    /// - Returns: 输入音频文件元信息
    @discardableResult
    public static func decodeChunks(
        url: URL,
        chunkDuration: TimeInterval = 30.0,
        options: AudioDecodeOptions = .whisperDefault,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil,
        onChunk: @escaping (_ samples: [Float], _ timestamp: TimeInterval) -> Bool
    ) throws -> AudioFileInfo {
        guard chunkDuration > 0 else {
            throw AudioDecoderError.invalidArgument("chunkDuration 必须大于 0")
        }
        let path = try validateFileURL(url)
        var cOpts = makeCOptions(from: options)
        var rawInfo = FFAudioInfo()
        var errBuf = [CChar](repeating: 0, count: 512)

        let chunkSampleCount = max(
            Int(cOpts.target_channels),
            Int((chunkDuration * Double(cOpts.target_sample_rate)).rounded()) * Int(cOpts.target_channels)
        )

        let bridge = DecodeCallbackBridge(
            onProgress: onProgress,
            shouldAbort: shouldAbort,
            onChunk: onChunk
        )

        let status: Int32 = withExtendedLifetime(bridge) {
            let userData = Unmanaged.passUnretained(bridge).toOpaque()
            let chunkCB: FFAudioChunkCallback = { ptr, count, pts, ctx in
                guard let ctx, let ptr, count > 0 else { return true }
                let obj = Unmanaged<DecodeCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
                let array = Array(UnsafeBufferPointer(start: ptr, count: count))
                return obj.onChunk?(array, pts) ?? false
            }

            let progressCB: FFAudioProgressCallback? = onProgress != nil ? { progress, ctx in
                guard let ctx else { return }
                let obj = Unmanaged<DecodeCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
                obj.onProgress?(progress)
            } : nil

            let abortCB: FFAudioAbortCallback? = shouldAbort != nil ? { ctx in
                guard let ctx else { return false }
                let obj = Unmanaged<DecodeCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
                return obj.shouldAbort?() ?? false
            } : nil

            return path.withCString { cPath in
                ff_audio_decode_stream_f32(
                    cPath,
                    &cOpts,
                    chunkSampleCount,
                    &rawInfo,
                    chunkCB,
                    progressCB,
                    abortCB,
                    userData,
                    &errBuf,
                    errBuf.count
                )
            }
        }

        if status != FF_AUDIO_OK.rawValue {
            throw mapError(status: status, url: url, errBuf: errBuf)
        }
        return makeAudioFileInfo(from: rawInfo, url: url)
    }

    /// 返回 `AsyncThrowingStream` 形式的流式分块解码，支持 `for try await chunk in ...`
    public static func audioChunks(
        url: URL,
        chunkDuration: TimeInterval = 30.0,
        options: AudioDecodeOptions = .whisperDefault,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream { continuation in
            let cancelFlag = AtomicCancelFlag()
            let worker = Task.detached(priority: .userInitiated) {
                do {
                    let targetSR = options.targetSampleRate > 0 ? options.targetSampleRate : 16_000
                    let targetCh = options.targetChannels > 0 ? options.targetChannels : 1
                    try decodeChunks(
                        url: url,
                        chunkDuration: chunkDuration,
                        options: options,
                        onProgress: onProgress,
                        shouldAbort: { cancelFlag.isCancelled || Task.isCancelled },
                        onChunk: { samples, timestamp in
                            guard !cancelFlag.isCancelled && !Task.isCancelled else { return false }
                            let chunk = AudioChunk(
                                samples: samples,
                                timestamp: timestamp,
                                sampleRate: targetSR,
                                channels: targetCh
                            )
                            continuation.yield(chunk)
                            return true
                        }
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                cancelFlag.cancel()
                worker.cancel()
            }
        }
    }

    // MARK: - Internal Helpers

    private static func validateFileURL(_ url: URL) throws -> String {
        guard url.isFileURL else {
            throw AudioDecoderError.invalidArgument("仅支持本地文件 URL（当前不支持网络流）：\(url.absoluteString)")
        }
        let path = url.path
        guard !path.isEmpty else {
            throw AudioDecoderError.invalidArgument("文件路径为空")
        }
        return path
    }

    private static func makeCOptions(from options: AudioDecodeOptions) -> FFDecodeOptions {
        FFDecodeOptions(
            target_sample_rate: Int32(options.targetSampleRate > 0 ? options.targetSampleRate : 16_000),
            target_channels: Int32(options.targetChannels > 0 ? options.targetChannels : 1),
            start_seconds: max(0.0, options.startTime),
            duration_seconds: options.duration ?? 0.0,
            stream_index: Int32(options.streamIndex ?? -1)
        )
    }

    private static func cStringFromTuple<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let ptr = raw.bindMemory(to: CChar.self)
            guard let base = ptr.baseAddress else { return "" }
            // 确保在固定长度内安全截断
            var len = 0
            while len < ptr.count && base[len] != 0 {
                len += 1
            }
            let bytes = UnsafeRawBufferPointer(start: base, count: len)
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func makeAudioFileInfo(from raw: FFAudioInfo, url: URL) -> AudioFileInfo {
        AudioFileInfo(
            url: url,
            duration: raw.duration_seconds,
            sampleRate: Int(raw.sample_rate),
            channels: Int(raw.channels),
            bitRate: raw.bit_rate,
            fileSize: raw.file_size,
            audioStreamIndex: Int(raw.audio_stream_index),
            codecName: cStringFromTuple(raw.codec_name),
            formatName: cStringFromTuple(raw.format_name),
            sampleFormatName: cStringFromTuple(raw.sample_format_name)
        )
    }

    private static func mapError(status: Int32, url: URL, errBuf: [CChar]) -> AudioDecoderError {
        let message = errBuf.withUnsafeBufferPointer { buf -> String in
            guard let base = buf.baseAddress else { return "Unknown error" }
            return String(cString: base)
        }

        switch status {
        case FF_AUDIO_ERR_INVALID_ARG.rawValue:
            return .invalidArgument(message)
        case FF_AUDIO_ERR_FILE_NOT_FOUND.rawValue:
            return .fileNotFound(url)
        case FF_AUDIO_ERR_OPEN_FAILED.rawValue:
            return .openFailed(message)
        case FF_AUDIO_ERR_NO_AUDIO_STREAM.rawValue:
            return .noAudioStream
        case FF_AUDIO_ERR_UNSUPPORTED_CODEC.rawValue:
            return .unsupportedCodec(message)
        case FF_AUDIO_ERR_CANCELLED.rawValue:
            return .cancelled
        case FF_AUDIO_ERR_NOMEM.rawValue:
            return .outOfMemory
        default:
            return .decodeFailed(message)
        }
    }
}
