import Foundation

/// 输入音频（或视频容器内音轨）的元信息，可用于界面展示与日志输出
public struct AudioFileInfo: Sendable, Equatable, Hashable, CustomStringConvertible {
    /// 输入文件 URL
    public let url: URL
    /// 总时长（秒）
    public let duration: TimeInterval
    /// 原始采样率（Hz）
    public let sampleRate: Int
    /// 原始声道数
    public let channels: Int
    /// 码率（bps）
    public let bitRate: Int64
    /// 文件大小（字节）
    public let fileSize: Int64
    /// 选中的音频流索引
    public let audioStreamIndex: Int
    /// 音频编码名称（如 "aac"、"mp3"、"opus"、"flac"）
    public let codecName: String
    /// 容器格式名称（如 "mov,mp4,m4a,3gp,3g2,mj2"、"wav"）
    public let formatName: String
    /// 原始采样格式（如 "fltp"、"s16"）
    public let sampleFormatName: String

    public init(
        url: URL,
        duration: TimeInterval,
        sampleRate: Int,
        channels: Int,
        bitRate: Int64,
        fileSize: Int64,
        audioStreamIndex: Int,
        codecName: String,
        formatName: String,
        sampleFormatName: String
    ) {
        self.url = url
        self.duration = duration
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitRate = bitRate
        self.fileSize = fileSize
        self.audioStreamIndex = audioStreamIndex
        self.codecName = codecName
        self.formatName = formatName
        self.sampleFormatName = sampleFormatName
    }

    /// 格式化时长（如 "03:25" 或 "01:02:15"）
    public var formattedDuration: String {
        let totalSeconds = max(0, Int(duration.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// 格式化码率（如 "128 kbps"）
    public var formattedBitRate: String {
        guard bitRate > 0 else { return "未知" }
        return "\(bitRate / 1000) kbps"
    }

    /// 格式化文件大小（如 "2.4 MB"）
    public var formattedFileSize: String {
        guard fileSize > 0 else { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    /// 单行可读摘要，便于直接在 UI 或日志中展示输入音频文件信息
    public var summary: String {
        let chDesc = channels == 1 ? "Mono" : (channels == 2 ? "Stereo" : "\(channels)ch")
        return "\(url.lastPathComponent) | \(codecName.uppercased()) (\(formatName)) | \(formattedDuration) | \(sampleRate) Hz \(chDesc) | \(formattedBitRate) | \(formattedFileSize)"
    }

    public var description: String {
        summary
    }
}
