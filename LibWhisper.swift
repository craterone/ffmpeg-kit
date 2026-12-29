import Foundation
import UIKit
import whisper

enum WhisperError: Error {
    case couldNotInitializeContext
}

/// 用于将 Swift 进度与中止回调桥接到 whisper.cpp 的 C 回调
private final class WhisperCallbackContext {
    let onProgress: (@Sendable (Int) -> Void)?
    let shouldAbort: (@Sendable () -> Bool)?

    init(
        onProgress: (@Sendable (Int) -> Void)?,
        shouldAbort: (@Sendable () -> Bool)?
    ) {
        self.onProgress = onProgress
        self.shouldAbort = shouldAbort
    }
}

// Meet Whisper C++ constraint: Don't access from more than one thread at a time.
actor WhisperContext {
    private var context: OpaquePointer

    init(context: OpaquePointer) {
        self.context = context
    }

    deinit {
        whisper_free(context)
    }

    @discardableResult
    func fullTranscribe(
        samples: [Float],
        onProgress: (@Sendable (Int) -> Void)? = nil,
        shouldAbort: (@Sendable () -> Bool)? = nil
    ) -> Bool {
        // Leave 2 processors free (i.e. the high-efficiency cores).
        let maxThreads = max(1, min(8, cpuCount() - 2))
        print("Selecting \(maxThreads) threads")
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        let callbackContext = WhisperCallbackContext(
            onProgress: onProgress,
            shouldAbort: shouldAbort
        )

        return withExtendedLifetime(callbackContext) {
            let userData = Unmanaged.passUnretained(callbackContext).toOpaque()

            return "en".withCString { en in
                // Adapted from whisper.objc
                params.print_realtime   = true
                params.print_progress   = false
                params.print_timestamps = true
                params.print_special    = false
                params.translate        = false
                params.language         = en
                params.n_threads        = Int32(maxThreads)
                params.offset_ms        = 0
                params.no_context       = true
                params.single_segment   = false
                params.token_timestamps = true
                params.max_len          = 1

                // 绑定进度回调（0...100）
                if onProgress != nil {
                    params.progress_callback_user_data = userData
                    params.progress_callback = { _, _, progress, userData in
                        guard let userData else { return }
                        let ctx = Unmanaged<WhisperCallbackContext>.fromOpaque(userData).takeUnretainedValue()
                        ctx.onProgress?(Int(progress))
                    }
                }

                // 绑定中止回调（返回 true 时立即中止推理）
                if shouldAbort != nil {
                    params.abort_callback_user_data = userData
                    params.abort_callback = { userData in
                        guard let userData else { return false }
                        let ctx = Unmanaged<WhisperCallbackContext>.fromOpaque(userData).takeUnretainedValue()
                        return ctx.shouldAbort?() ?? false
                    }
                }

                whisper_reset_timings(context)
                print("About to run whisper_full")
                var result: Int32 = -1
                samples.withUnsafeBufferPointer { samples in
                    result = whisper_full(context, params, samples.baseAddress, Int32(samples.count))
                }
                if result != 0 {
                    print("Failed to run the model or transcription was aborted (code: \(result))")
                    return false
                } else {
                    whisper_print_timings(context)
                    return !(shouldAbort?() ?? false)
                }
            }
        }
    }

    func getTranscription() -> String {
        var transcription = ""
        for i in 0..<whisper_full_n_segments(context) {
            transcription += String.init(cString: whisper_full_get_segment_text(context, i))
            var t0 = whisper_full_get_segment_t0(context, i)
            var t1 = whisper_full_get_segment_t1(context, i)
            print("t0 \(t0), t1 \(t1)")
        }
        return transcription
    }

    static func benchMemcpy(nThreads: Int32) async -> String {
        return String.init(cString: whisper_bench_memcpy_str(nThreads))
    }

    static func benchGgmlMulMat(nThreads: Int32) async -> String {
        return String.init(cString: whisper_bench_ggml_mul_mat_str(nThreads))
    }

    private func systemInfo() -> String {
        var info = ""
        //if (ggml_cpu_has_neon() != 0) { info += "NEON " }
        return String(info.dropLast())
    }

    func benchFull(modelName: String, nThreads: Int32) async -> String {
        let nMels = whisper_model_n_mels(context)
        if (whisper_set_mel(context, nil, 0, nMels) != 0) {
            return "error: failed to set mel"
        }

        // heat encoder
        if (whisper_encode(context, 0, nThreads) != 0) {
            return "error: failed to encode"
        }

        var tokens = [whisper_token](repeating: 0, count: 512)

        // prompt heat
        if (whisper_decode(context, &tokens, 256, 0, nThreads) != 0) {
            return "error: failed to decode"
        }

        // text-generation heat
        if (whisper_decode(context, &tokens, 1, 256, nThreads) != 0) {
            return "error: failed to decode"
        }

        whisper_reset_timings(context)

        // actual run
        if (whisper_encode(context, 0, nThreads) != 0) {
            return "error: failed to encode"
        }

        // text-generation
        for i in 0..<256 {
            if (whisper_decode(context, &tokens, 1, Int32(i), nThreads) != 0) {
                return "error: failed to decode"
            }
        }

        // batched decoding
        for _ in 0..<64 {
            if (whisper_decode(context, &tokens, 5, 0, nThreads) != 0) {
                return "error: failed to decode"
            }
        }

        // prompt processing
        for _ in 0..<16 {
            if (whisper_decode(context, &tokens, 256, 0, nThreads) != 0) {
                return "error: failed to decode"
            }
        }

        whisper_print_timings(context)

        let deviceModel = await UIDevice.current.model
        let systemName = await UIDevice.current.systemName
        let systemInfo = self.systemInfo()
        let timings: whisper_timings = whisper_get_timings(context).pointee
        let encodeMs = String(format: "%.2f", timings.encode_ms)
        let decodeMs = String(format: "%.2f", timings.decode_ms)
        let batchdMs = String(format: "%.2f", timings.batchd_ms)
        let promptMs = String(format: "%.2f", timings.prompt_ms)
        return "| \(deviceModel) | \(systemName) | \(systemInfo) | \(modelName) | \(nThreads) | 1 | \(encodeMs) | \(decodeMs) | \(batchdMs) | \(promptMs) | <todo> |"
    }

    static func createContext(path: String) throws -> WhisperContext {
        var params = whisper_context_default_params()
#if targetEnvironment(simulator)
        params.use_gpu = false
        print("Running on the simulator, using CPU")
#else
        params.use_gpu = true
        params.flash_attn = true // Enabled by default for Metal
#endif
        let context = whisper_init_from_file_with_params(path, params)
        if let context {
            return WhisperContext(context: context)
        } else {
            print("Couldn't load model at \(path)")
            throw WhisperError.couldNotInitializeContext
        }
    }
}

fileprivate func cpuCount() -> Int {
    ProcessInfo.processInfo.processorCount
}
