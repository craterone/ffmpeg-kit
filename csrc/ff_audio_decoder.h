#ifndef FF_AUDIO_DECODER_H
#define FF_AUDIO_DECODER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 错误码定义
typedef enum {
    FF_AUDIO_OK = 0,
    FF_AUDIO_ERR_INVALID_ARG = -1,
    FF_AUDIO_ERR_FILE_NOT_FOUND = -2,
    FF_AUDIO_ERR_OPEN_FAILED = -3,
    FF_AUDIO_ERR_NO_AUDIO_STREAM = -4,
    FF_AUDIO_ERR_UNSUPPORTED_CODEC = -5,
    FF_AUDIO_ERR_DECODE_FAILED = -6,
    FF_AUDIO_ERR_CANCELLED = -7,
    FF_AUDIO_ERR_NOMEM = -8
} FFAudioStatus;

// 音频文件元数据
typedef struct {
    double duration_seconds;      // 总时长（秒），未知时为 0
    int32_t sample_rate;          // 原始采样率（Hz）
    int32_t channels;             // 原始声道数
    int64_t bit_rate;             // 码率（bps）
    int64_t file_size;            // 文件大小（bytes）
    int32_t audio_stream_index;   // 选中的音频流索引
    char codec_name[64];          // 编码名称，如 "aac", "mp3", "opus"
    char format_name[64];         // 容器格式名称，如 "mov,mp4,m4a,3gp,3g2,mj2"
    char sample_format_name[32];  // 原始采样格式，如 "fltp", "s16"
} FFAudioInfo;

// 解码与重采样配置
typedef struct {
    int32_t target_sample_rate;   // 目标采样率（<=0 默认 16000）
    int32_t target_channels;      // 目标声道数（<=0 默认 1）
    double start_seconds;         // 起始时间（秒，<=0 表示从头开始）
    double duration_seconds;      // 解码时长（秒，<=0 表示直到文件结束）
    int32_t stream_index;         // 指定音频流索引（<0 表示自动选择最佳音频流）
} FFDecodeOptions;

// 回调类型定义
typedef void (*FFAudioProgressCallback)(double progress, void *user_data);
typedef bool (*FFAudioAbortCallback)(void *user_data);
typedef bool (*FFAudioChunkCallback)(const float *samples, size_t sample_count, double pts_seconds, void *user_data);

/// 获取内置 FFmpeg 版本字符串
const char *ff_audio_ffmpeg_version(void);

/// 探查输入音频（或视频容器）文件元信息，不执行完整解码
int32_t ff_audio_probe(
    const char *path,
    int32_t stream_index,
    FFAudioInfo *out_info,
    char *err_buf,
    size_t err_buf_len
);

/// 一次性解码并重采样为连续 Float32 PCM 缓冲区（默认 16kHz Mono，归一化 [-1.0, 1.0]）
/// 调用方使用完成后必须调用 ff_audio_free_samples 释放 *out_samples
int32_t ff_audio_decode_pcm_f32(
    const char *path,
    const FFDecodeOptions *options,
    float **out_samples,
    size_t *out_sample_count,
    FFAudioInfo *out_info,
    FFAudioProgressCallback progress_cb,
    FFAudioAbortCallback abort_cb,
    void *user_data,
    char *err_buf,
    size_t err_buf_len
);

/// 流式分块解码并重采样为 Float32 PCM，按 chunk_sample_count 分块回调
int32_t ff_audio_decode_stream_f32(
    const char *path,
    const FFDecodeOptions *options,
    size_t chunk_sample_count,
    FFAudioInfo *out_info,
    FFAudioChunkCallback chunk_cb,
    FFAudioProgressCallback progress_cb,
    FFAudioAbortCallback abort_cb,
    void *user_data,
    char *err_buf,
    size_t err_buf_len
);

/// 释放由 ff_audio_decode_pcm_f32 分配的样本缓冲区
void ff_audio_free_samples(float *samples);

#ifdef __cplusplus
}
#endif

#endif // FF_AUDIO_DECODER_H
