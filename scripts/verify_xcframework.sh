#!/usr/bin/env bash
# 自动化验证脚本：
# 1. 生成多格式测试音频（WAV / M4A(AAC) / CAF(ALAC) / AIFF / FLAC，如宿主机有 ffmpeg 额外测试 MP3 / OGG / MP4 音轨）
# 2. 编译纯 Swift iOS 模拟器测试程序，直接链接 output/FFmpegKit.xcframework
# 3. 校验 WhisperAudioBridge.swift 与 LibWhisper.swift 接口类型匹配
# 4. 在 iOS 模拟器中真实运行解码、精度、分段、流式与中止测试

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

VERIFY_DIR="${BUILD_TMP_DIR}/verify"
AUDIO_DIR="${VERIFY_DIR}/audio"
rm -rf "${VERIFY_DIR}"
mkdir -p "${AUDIO_DIR}"

echo "==> [1/4] 生成多格式测试音频（2.0s, 48kHz Stereo, 440Hz 正弦波）..."
python3 - "${AUDIO_DIR}/test.wav" <<'PY'
import math, struct, sys, wave

out_path = sys.argv[1]
sr = 48000
duration = 2.0
n_frames = int(sr * duration)
freq = 440.0

with wave.open(out_path, "wb") as wf:
    wf.setnchannels(2)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    buf = bytearray()
    for i in range(n_frames):
        val = int(0.5 * 32767.0 * math.sin(2.0 * math.pi * freq * i / sr))
        buf += struct.pack("<hh", val, val)
    wf.writeframes(buf)
PY

afconvert -f m4af -d aac -b 128000 "${AUDIO_DIR}/test.wav" "${AUDIO_DIR}/test.m4a"
afconvert -f caff -d alac "${AUDIO_DIR}/test.wav" "${AUDIO_DIR}/test.caf"
afconvert -f AIFF -d BEI16 "${AUDIO_DIR}/test.wav" "${AUDIO_DIR}/test.aiff"
afconvert -f flac -d flac "${AUDIO_DIR}/test.wav" "${AUDIO_DIR}/test.flac"

if command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg -y -loglevel error -i "${AUDIO_DIR}/test.wav" -c:a libmp3lame -b:a 128k "${AUDIO_DIR}/test.mp3" 2>/dev/null || \
        ffmpeg -y -loglevel error -i "${AUDIO_DIR}/test.wav" -c:a mp2 -b:a 128k "${AUDIO_DIR}/test.mp2" 2>/dev/null || true
    ffmpeg -y -loglevel error -i "${AUDIO_DIR}/test.wav" -c:a libopus -b:a 64k "${AUDIO_DIR}/test.ogg" 2>/dev/null || true
    ffmpeg -y -loglevel error -f lavfi -i color=c=black:s=64x64:d=2 -i "${AUDIO_DIR}/test.wav" -c:v mpeg4 -c:a aac -shortest "${AUDIO_DIR}/test_video.mp4" 2>/dev/null || true
    ffmpeg -y -loglevel error -f lavfi -i color=c=black:s=64x64:d=2 -i "${AUDIO_DIR}/test.wav" -c:v mpeg4 -c:a libopus -shortest "${AUDIO_DIR}/test_video.mkv" 2>/dev/null || true
fi

ls -lh "${AUDIO_DIR}"

echo "==> [2/4] 编译验证：校验 WhisperAudioBridge.swift 与 LibWhisper.swift 签名完全兼容..."
cat > "${VERIFY_DIR}/WhisperStub.swift" <<'SWIFT'
import Foundation

// 与 LibWhisper.swift 中 WhisperContext.fullTranscribe 完全一致的公开签名桩
public actor WhisperContext {
    @discardableResult
    public func fullTranscribe(
        samples: [Float],
        onProgress: (@Sendable (Int) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil
    ) -> Bool {
        onProgress?(100)
        return !(shouldAbort?() ?? false) && !samples.isEmpty
    }
}
SWIFT

SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SIM_FW_DIR="${XCFRAMEWORK_PATH}/ios-arm64_x86_64-simulator"
IOS_FW_DIR="${XCFRAMEWORK_PATH}/ios-arm64"

# 同时验证真机 arm64 与模拟器 x86_64 的 .swiftinterface 及链接兼容性
xcrun --sdk iphoneos swiftc \
    -target "arm64-apple-ios${MIN_IOS_VERSION}" \
    -sdk "${IOS_SDK}" \
    -swift-version 6 \
    -typecheck \
    -F "${IOS_FW_DIR}" \
    "${VERIFY_DIR}/WhisperStub.swift" \
    "${ROOT_DIR}/WhisperAudioBridge.swift"
echo "    真机切片 (ios-arm64) Swift 6 接口类型检查：通过"

xcrun --sdk iphonesimulator swiftc \
    -target "x86_64-apple-ios${MIN_IOS_VERSION}-simulator" \
    -sdk "${SIM_SDK}" \
    -swift-version 6 \
    -typecheck \
    -F "${SIM_FW_DIR}" \
    "${VERIFY_DIR}/WhisperStub.swift" \
    "${ROOT_DIR}/WhisperAudioBridge.swift"
echo "    模拟器切片 (x86_64-simulator) Swift 6 接口类型检查：通过"

echo "==> [3/4] 编译 iOS 模拟器端到端测试程序..."
cat > "${VERIFY_DIR}/main.swift" <<'SWIFT'
import Foundation
import FFmpegKit

final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func update(_ body: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&_value)
    }
}

@main
struct VerifyRunner {
    static func assertTrue(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("FAIL: \(msg)\n", stderr)
            exit(1)
        }
    }

    static func estimateFrequencyHz(samples: [Float], sampleRate: Double) -> Double {
        // 统计从负到正的过零次数，对纯 440Hz 正弦波精度极高
        var crossings = 0
        for i in 1..<samples.count {
            if samples[i - 1] <= 0 && samples[i] > 0 {
                crossings += 1
            }
        }
        let duration = Double(samples.count) / sampleRate
        return Double(crossings) / duration
    }

    static func runSyncChecks(audioDir: URL) throws {
        // 1. 版本检查
        let version = FFmpegAudioDecoder.ffmpegVersion
        print("[OK] FFmpeg version: \(version)")
        assertTrue(version == "5.1.11", "Expected FFmpeg 5.1.11, got \(version)")

        // 2. 遍历所有生成的测试格式，验证 probe + 同步 decodeForWhisper + 音高保真度
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        assertTrue(files.count >= 4, "Expected at least 4 test audio files")

        for fileURL in files {
            let info = try FFmpegAudioDecoder.probe(url: fileURL)
            print("[PROBE] \(info.summary)")
            assertTrue(info.duration > 1.8 && info.duration < 2.3, "Unexpected duration \(info.duration) for \(fileURL.lastPathComponent)")
            assertTrue(info.sampleRate >= 44100, "Unexpected sampleRate \(info.sampleRate) for \(fileURL.lastPathComponent)")
            assertTrue(info.channels == 2, "Unexpected channels \(info.channels) for \(fileURL.lastPathComponent)")

            let progressBox = LockedBox<[Double]>([])
            let decoded = try FFmpegAudioDecoder.decodeForWhisper(
                url: fileURL,
                options: .whisperDefault,
                onProgress: { p in progressBox.update { $0.append(p) } }
            )

            assertTrue(decoded.sampleRate == 16000, "Output sampleRate must be 16000")
            assertTrue(decoded.channels == 1, "Output channels must be 1")
            // 2.0s @ 16kHz = 32000 samples，允许编解码器 padding 带来极小误差
            assertTrue(
                decoded.samples.count >= 30_500 && decoded.samples.count <= 34_000,
                "Unexpected sample count \(decoded.samples.count) for \(fileURL.lastPathComponent)"
            )
            assertTrue(progressBox.value.last == 1.0, "Final progress should be 1.0")

            var maxAbs: Float = 0
            for s in decoded.samples {
                assertTrue(s.isFinite && s >= -1.0 && s <= 1.0, "Sample out of range [-1, 1] or non-finite")
                maxAbs = max(maxAbs, abs(s))
            }
            assertTrue(maxAbs > 0.25 && maxAbs <= 0.75, "Unexpected amplitude \(maxAbs) for \(fileURL.lastPathComponent)")

            // 取中间 1 秒样本验证 440Hz 基频保留准确
            let midSlice = Array(decoded.samples[8000..<24000])
            let freq = estimateFrequencyHz(samples: midSlice, sampleRate: 16000.0)
            print(String(format: "[DECODE] %@ -> %d samples (%.3fs), peak=%.3f, freq=%.1f Hz",
                         fileURL.lastPathComponent, decoded.samples.count, decoded.decodedDuration, maxAbs, freq))
            assertTrue(abs(freq - 440.0) < 5.0, "Frequency mismatch \(freq) Hz for \(fileURL.lastPathComponent)")
        }

        let wavURL = audioDir.appendingPathComponent("test.wav")

        // 3. 分段区间解码（0.5s 起取 1.0s）
        let clip = try FFmpegAudioDecoder.decodeForWhisper(
            url: wavURL,
            options: AudioDecodeOptions(startTime: 0.5, duration: 1.0)
        )
        assertTrue(abs(clip.samples.count - 16000) <= 64, "Clip sample count mismatch: \(clip.samples.count)")
        print("[OK] Range clip decode (0.5s + 1.0s): \(clip.samples.count) samples")

        // 4. 回调式流式分块解码
        var chunkCounts: [Int] = []
        try FFmpegAudioDecoder.decodeChunks(url: wavURL, chunkDuration: 0.5) { samples, _ in
            chunkCounts.append(samples.count)
            return true
        }
        assertTrue(chunkCounts == [8000, 8000, 8000, 8000], "Unexpected chunk sizes: \(chunkCounts)")

        // 5. 中止回调与错误处理验证
        do {
            _ = try FFmpegAudioDecoder.decodeForWhisper(url: wavURL, shouldAbort: { true })
            assertTrue(false, "Expected cancelled error")
        } catch let err as AudioDecoderError {
            assertTrue(err == .cancelled, "Expected .cancelled, got \(err)")
        }

        do {
            _ = try FFmpegAudioDecoder.probe(url: URL(fileURLWithPath: "/nonexistent/file.wav"))
            assertTrue(false, "Expected fileNotFound error")
        } catch let err as AudioDecoderError {
            if case .fileNotFound = err {
                // expected
            } else {
                assertTrue(false, "Expected .fileNotFound, got \(err)")
            }
        }

        do {
            _ = try FFmpegAudioDecoder.probe(url: URL(string: "https://example.com/a.mp3")!)
            assertTrue(false, "Expected invalidArgument error for network URL")
        } catch let err as AudioDecoderError {
            if case .invalidArgument = err {
                // expected
            } else {
                assertTrue(false, "Expected .invalidArgument, got \(err)")
            }
        }
        print("[OK] Sync decode, streaming callback, cancellation & error handling checks passed")
    }

    static func main() async {
        do {
            let args = CommandLine.arguments
            assertTrue(args.count >= 2, "Missing audio directory argument")
            let audioDir = URL(fileURLWithPath: args[1], isDirectory: true)

            try runSyncChecks(audioDir: audioDir)

            let wavURL = audioDir.appendingPathComponent("test.wav")

            // 6. 异步解码 + AsyncThrowingStream + WhisperAudioBridge 集成测试
            let asyncAudio = try await FFmpegAudioDecoder.decodeForWhisper(url: wavURL)
            assertTrue(asyncAudio.samples.count == 32000, "Async WAV sample count expected 32000, got \(asyncAudio.samples.count)")

            // 验证异步解码能正确响应外层 Task 取消并抛出 AudioDecoderError.cancelled
            let cancelledTask = Task {
                try await FFmpegAudioDecoder.decodeForWhisper(url: wavURL)
            }
            cancelledTask.cancel()
            do {
                _ = try await cancelledTask.value
                assertTrue(false, "Expected async decodeForWhisper to throw .cancelled when Task is cancelled")
            } catch let err as AudioDecoderError {
                assertTrue(err == .cancelled, "Expected .cancelled for cancelled async Task, got \(err)")
            }

            var streamTotal = 0
            for try await chunk in FFmpegAudioDecoder.audioChunks(url: wavURL, chunkDuration: 0.5) {
                streamTotal += chunk.samples.count
            }
            assertTrue(streamTotal == 32000, "AsyncThrowingStream total mismatch: \(streamTotal)")

            let whisper = WhisperContext()
            let infoReceived = LockedBox(false)
            let transcribed = try await whisper.transcribeAudioFile(
                at: wavURL,
                onAudioInfo: { _ in infoReceived.update { $0 = true } }
            )
            assertTrue(transcribed && infoReceived.value, "WhisperAudioBridge integration failed")
            print("[OK] Async decode, AsyncThrowingStream & WhisperContext.transcribeAudioFile passed")

            print("=== ALL VERIFICATION TESTS PASSED ===")
        } catch {
            fputs("UNEXPECTED ERROR: \(error)\n", stderr)
            exit(1)
        }
    }
}
SWIFT

xcrun --sdk iphonesimulator swiftc \
    -target "arm64-apple-ios${MIN_IOS_VERSION}-simulator" \
    -sdk "${SIM_SDK}" \
    -swift-version 6 \
    -parse-as-library \
    -F "${SIM_FW_DIR}" \
    -framework "${FRAMEWORK_NAME}" \
    -Xlinker -rpath -Xlinker "${SIM_FW_DIR}" \
    "${VERIFY_DIR}/WhisperStub.swift" \
    "${ROOT_DIR}/WhisperAudioBridge.swift" \
    "${VERIFY_DIR}/main.swift" \
    -o "${VERIFY_DIR}/verify_runner"

xcrun --sdk iphonesimulator swiftc \
    -target "x86_64-apple-ios${MIN_IOS_VERSION}-simulator" \
    -sdk "${SIM_SDK}" \
    -swift-version 6 \
    -parse-as-library \
    -F "${SIM_FW_DIR}" \
    -framework "${FRAMEWORK_NAME}" \
    -Xlinker -rpath -Xlinker "${SIM_FW_DIR}" \
    "${VERIFY_DIR}/WhisperStub.swift" \
    "${ROOT_DIR}/WhisperAudioBridge.swift" \
    "${VERIFY_DIR}/main.swift" \
    -o "${VERIFY_DIR}/verify_runner_x86_64"
echo "    模拟器 x86_64 完整编译与链接验证：通过"

echo "==> [4/4] 在 iOS 模拟器中运行真实动态库测试..."
SIM_UDID="$(xcrun simctl list devices available | grep -E "Booted" | head -n 1 | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/' || true)"
WE_BOOTED=0
if [[ -z "${SIM_UDID}" ]]; then
    SIM_UDID="$(xcrun simctl list devices available | grep -i "iPhone 16 Pro (" | head -n 1 | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/' || true)"
    if [[ -z "${SIM_UDID}" ]]; then
        SIM_UDID="$(xcrun simctl list devices available | grep -i "iPhone" | head -n 1 | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/')"
    fi
    echo "    启动临时模拟器 ${SIM_UDID} ..."
    xcrun simctl boot "${SIM_UDID}"
    WE_BOOTED=1
fi

trap 'if [[ "${WE_BOOTED}" -eq 1 ]]; then xcrun simctl shutdown "${SIM_UDID}" >/dev/null 2>&1 || true; fi' EXIT

xcrun simctl spawn "${SIM_UDID}" "${VERIFY_DIR}/verify_runner" "${AUDIO_DIR}"
