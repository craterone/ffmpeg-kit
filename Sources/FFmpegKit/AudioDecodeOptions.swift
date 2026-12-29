import Foundation

/// 音频解码与重采样配置
public struct AudioDecodeOptions: Sendable, Equatable, Hashable {
    /// 目标采样率（whisper.cpp 标准要求为 16000 Hz）
    public var targetSampleRate: Int
    /// 目标声道数（whisper.cpp 标准要求为 1，即单声道）
    public var targetChannels: Int
    /// 起始裁剪时间（秒，默认 0 表示从头开始）
    public var startTime: TimeInterval
    /// 解码时长（秒，nil 表示解码到文件结尾）
    public var duration: TimeInterval?
    /// 指定音频流索引（nil 表示自动选择最佳音频流）
    public var streamIndex: Int?

    /// whisper.cpp 推荐默认配置（16kHz / 单声道 / 全程解码）
    public static let whisperDefault = AudioDecodeOptions()

    public init(
        targetSampleRate: Int = 16_000,
        targetChannels: Int = 1,
        startTime: TimeInterval = 0,
        duration: TimeInterval? = nil,
        streamIndex: Int? = nil
    ) {
        self.targetSampleRate = targetSampleRate
        self.targetChannels = targetChannels
        self.startTime = startTime
        self.duration = duration
        self.streamIndex = streamIndex
    }
}

/// 解码后可直接输入 whisper.cpp 的 PCM 数据包
public struct WhisperAudioData: Sendable {
    /// 归一化到 [-1.0, 1.0] 的 32-bit Float PCM 样本数组
    public let samples: [Float]
    /// 样本对应的采样率（默认 16000）
    public let sampleRate: Int
    /// 样本对应的声道数（默认 1）
    public let channels: Int
    /// 原始输入音频文件的元信息
    public let info: AudioFileInfo

    /// 实际解码出的音频时长（秒）
    public var decodedDuration: TimeInterval {
        guard sampleRate > 0, channels > 0 else { return 0 }
        return TimeInterval(samples.count) / TimeInterval(sampleRate * channels)
    }

    public init(samples: [Float], sampleRate: Int, channels: Int, info: AudioFileInfo) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.channels = channels
        self.info = info
    }
}

/// 流式分块解码输出的单个音频块
public struct AudioChunk: Sendable {
    /// 当前块的 32-bit Float PCM 样本（默认 16kHz Mono）
    public let samples: [Float]
    /// 当前块在原音频中的起始时间戳（秒）
    public let timestamp: TimeInterval
    /// 采样率
    public let sampleRate: Int
    /// 声道数
    public let channels: Int

    /// 当前块的时长（秒）
    public var duration: TimeInterval {
        guard sampleRate > 0, channels > 0 else { return 0 }
        return TimeInterval(samples.count) / TimeInterval(sampleRate * channels)
    }

    public init(samples: [Float], timestamp: TimeInterval, sampleRate: Int, channels: Int) {
        self.samples = samples
        self.timestamp = timestamp
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

/// 解码与探查错误类型
public enum AudioDecoderError: Error, LocalizedError, Sendable, Equatable {
    case invalidArgument(String)
    case fileNotFound(URL)
    case openFailed(String)
    case noAudioStream
    case unsupportedCodec(String)
    case decodeFailed(String)
    case cancelled
    case outOfMemory

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let message):
            return "参数无效：\(message)"
        case .fileNotFound(let url):
            return "音频文件不存在：\(url.path)"
        case .openFailed(let message):
            return "无法打开音频文件：\(message)"
        case .noAudioStream:
            return "输入文件中未找到音频流"
        case .unsupportedCodec(let message):
            return "不支持的音频编码格式：\(message)"
        case .decodeFailed(let message):
            return "音频解码或重采样失败：\(message)"
        case .cancelled:
            return "音频解码已中止"
        case .outOfMemory:
            return "内存不足，无法完成音频解码"
        }
    }
}
