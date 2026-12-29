#include "ff_audio_decoder.h"

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/error.h>
#include <libavutil/log.h>
#include <libavutil/mathematics.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>

static pthread_once_t g_ffmpeg_log_init_once = PTHREAD_ONCE_INIT;

static void init_ffmpeg_logging(void) {
    // 关闭冗余调试日志，仅输出严重错误，避免刷屏
    av_log_set_level(AV_LOG_ERROR);
}

static void write_error(char *err_buf, size_t err_buf_len, const char *prefix, int av_err) {
    if (!err_buf || err_buf_len == 0) {
        return;
    }
    if (av_err != 0) {
        char av_msg[128] = {0};
        av_strerror(av_err, av_msg, sizeof(av_msg));
        snprintf(err_buf, err_buf_len, "%s: %s (code %d)", prefix, av_msg, av_err);
    } else {
        snprintf(err_buf, err_buf_len, "%s", prefix);
    }
}

static void copy_string_safe(char *dst, size_t dst_size, const char *src) {
    if (!dst || dst_size == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    snprintf(dst, dst_size, "%s", src);
}

static int64_t get_local_file_size(const char *path) {
    struct stat st;
    if (stat(path, &st) == 0) {
        return (int64_t)st.st_size;
    }
    return -1;
}

static void fill_audio_info(
    const char *path,
    AVFormatContext *fmt_ctx,
    int stream_idx,
    const AVCodec *codec,
    FFAudioInfo *out_info
) {
    if (!out_info) {
        return;
    }
    memset(out_info, 0, sizeof(*out_info));

    AVStream *stream = fmt_ctx->streams[stream_idx];
    AVCodecParameters *par = stream->codecpar;

    double duration = 0.0;
    if (stream->duration != AV_NOPTS_VALUE && stream->duration > 0 &&
        stream->time_base.num > 0 && stream->time_base.den > 0) {
        duration = (double)stream->duration * av_q2d(stream->time_base);
    } else if (fmt_ctx->duration != AV_NOPTS_VALUE && fmt_ctx->duration > 0) {
        duration = (double)fmt_ctx->duration / (double)AV_TIME_BASE;
    }

    int channels = par->ch_layout.nb_channels;
    if (channels <= 0) {
        channels = 1;
    }

    int64_t bit_rate = par->bit_rate > 0 ? par->bit_rate : fmt_ctx->bit_rate;
    int64_t file_size = -1;
    if (fmt_ctx->pb) {
        file_size = avio_size(fmt_ctx->pb);
    }
    if (file_size < 0) {
        file_size = get_local_file_size(path);
    }
    if (file_size < 0) {
        file_size = 0;
    }

    out_info->duration_seconds = duration > 0.0 ? duration : 0.0;
    out_info->sample_rate = par->sample_rate;
    out_info->channels = channels;
    out_info->bit_rate = bit_rate > 0 ? bit_rate : 0;
    out_info->file_size = file_size;
    out_info->audio_stream_index = stream_idx;

    const char *codec_name = (codec && codec->name) ? codec->name : avcodec_get_name(par->codec_id);
    copy_string_safe(out_info->codec_name, sizeof(out_info->codec_name), codec_name);

    const char *fmt_name = (fmt_ctx->iformat && fmt_ctx->iformat->name) ? fmt_ctx->iformat->name : "unknown";
    copy_string_safe(out_info->format_name, sizeof(out_info->format_name), fmt_name);

    const char *sample_fmt_name = av_get_sample_fmt_name((enum AVSampleFormat)par->format);
    copy_string_safe(
        out_info->sample_format_name,
        sizeof(out_info->sample_format_name),
        sample_fmt_name ? sample_fmt_name : "unknown"
    );
}

static int open_input_and_select_stream(
    const char *path,
    int32_t requested_stream_index,
    AVFormatContext **out_fmt_ctx,
    int *out_stream_idx,
    const AVCodec **out_codec,
    char *err_buf,
    size_t err_buf_len
) {
    pthread_once(&g_ffmpeg_log_init_once, init_ffmpeg_logging);

    if (!path || path[0] == '\0') {
        write_error(err_buf, err_buf_len, "Input path is empty", 0);
        return FF_AUDIO_ERR_INVALID_ARG;
    }

    struct stat st;
    if (stat(path, &st) != 0) {
        if (errno == ENOENT) {
            write_error(err_buf, err_buf_len, "Input file does not exist", 0);
            return FF_AUDIO_ERR_FILE_NOT_FOUND;
        }
    }

    AVFormatContext *fmt_ctx = NULL;
    int ret = avformat_open_input(&fmt_ctx, path, NULL, NULL);
    if (ret < 0) {
        write_error(err_buf, err_buf_len, "Failed to open input audio file", ret);
        if (ret == AVERROR(ENOENT)) {
            return FF_AUDIO_ERR_FILE_NOT_FOUND;
        }
        return FF_AUDIO_ERR_OPEN_FAILED;
    }

    ret = avformat_find_stream_info(fmt_ctx, NULL);
    if (ret < 0) {
        write_error(err_buf, err_buf_len, "Failed to inspect stream info", ret);
        avformat_close_input(&fmt_ctx);
        return FF_AUDIO_ERR_OPEN_FAILED;
    }

    int stream_idx = -1;
    const AVCodec *codec = NULL;

    if (requested_stream_index >= 0) {
        if ((unsigned int)requested_stream_index >= fmt_ctx->nb_streams ||
            fmt_ctx->streams[requested_stream_index]->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
            write_error(err_buf, err_buf_len, "Requested stream index is not a valid audio stream", 0);
            avformat_close_input(&fmt_ctx);
            return FF_AUDIO_ERR_NO_AUDIO_STREAM;
        }
        stream_idx = requested_stream_index;
        codec = avcodec_find_decoder(fmt_ctx->streams[stream_idx]->codecpar->codec_id);
    } else {
        stream_idx = av_find_best_stream(fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, -1, &codec, 0);
        if (stream_idx == AVERROR_DECODER_NOT_FOUND) {
            // 找到音频流但当前裁剪包不包含其解码器
            for (unsigned int i = 0; i < fmt_ctx->nb_streams; ++i) {
                if (fmt_ctx->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
                    const char *cname = avcodec_get_name(fmt_ctx->streams[i]->codecpar->codec_id);
                    char msg[160];
                    snprintf(msg, sizeof(msg), "Unsupported audio codec '%s'", cname ? cname : "unknown");
                    write_error(err_buf, err_buf_len, msg, 0);
                    avformat_close_input(&fmt_ctx);
                    return FF_AUDIO_ERR_UNSUPPORTED_CODEC;
                }
            }
            write_error(err_buf, err_buf_len, "No audio stream found in input file", 0);
            avformat_close_input(&fmt_ctx);
            return FF_AUDIO_ERR_NO_AUDIO_STREAM;
        } else if (stream_idx < 0) {
            write_error(err_buf, err_buf_len, "No audio stream found in input file", stream_idx);
            avformat_close_input(&fmt_ctx);
            return FF_AUDIO_ERR_NO_AUDIO_STREAM;
        }
    }

    *out_fmt_ctx = fmt_ctx;
    *out_stream_idx = stream_idx;
    if (out_codec) {
        *out_codec = codec;
    }
    return FF_AUDIO_OK;
}

const char *ff_audio_ffmpeg_version(void) {
    return av_version_info();
}

int32_t ff_audio_probe(
    const char *path,
    int32_t stream_index,
    FFAudioInfo *out_info,
    char *err_buf,
    size_t err_buf_len
) {
    if (!out_info) {
        write_error(err_buf, err_buf_len, "out_info is NULL", 0);
        return FF_AUDIO_ERR_INVALID_ARG;
    }

    AVFormatContext *fmt_ctx = NULL;
    int selected_stream = -1;
    const AVCodec *codec = NULL;

    int status = open_input_and_select_stream(
        path,
        stream_index,
        &fmt_ctx,
        &selected_stream,
        &codec,
        err_buf,
        err_buf_len
    );
    if (status != FF_AUDIO_OK) {
        return status;
    }

    fill_audio_info(path, fmt_ctx, selected_stream, codec, out_info);
    avformat_close_input(&fmt_ctx);
    return FF_AUDIO_OK;
}

// 内部重采样器状态（支持输入帧格式/采样率/声道动态变化时自动重建）
typedef struct {
    SwrContext *swr;
    int in_sample_rate;
    enum AVSampleFormat in_sample_fmt;
    AVChannelLayout in_ch_layout;
    int out_sample_rate;
    int out_channels;
    AVChannelLayout out_ch_layout;
} ResamplerState;

static void resampler_state_free(ResamplerState *state) {
    if (!state) {
        return;
    }
    if (state->swr) {
        swr_free(&state->swr);
    }
    av_channel_layout_uninit(&state->in_ch_layout);
    av_channel_layout_uninit(&state->out_ch_layout);
    memset(state, 0, sizeof(*state));
}

static int resampler_ensure_ready(
    ResamplerState *state,
    int in_sample_rate,
    enum AVSampleFormat in_sample_fmt,
    const AVChannelLayout *in_ch_layout,
    int out_sample_rate,
    int out_channels,
    char *err_buf,
    size_t err_buf_len
) {
    AVChannelLayout resolved_in = {0};
    if (in_ch_layout && in_ch_layout->nb_channels > 0) {
        if (av_channel_layout_copy(&resolved_in, in_ch_layout) < 0) {
            write_error(err_buf, err_buf_len, "Failed to copy input channel layout", 0);
            return FF_AUDIO_ERR_NOMEM;
        }
    } else {
        av_channel_layout_default(&resolved_in, 1);
    }

    bool needs_reinit = (state->swr == NULL) ||
                        (state->in_sample_rate != in_sample_rate) ||
                        (state->in_sample_fmt != in_sample_fmt) ||
                        (state->out_sample_rate != out_sample_rate) ||
                        (state->out_channels != out_channels) ||
                        (av_channel_layout_compare(&state->in_ch_layout, &resolved_in) != 0);

    if (!needs_reinit) {
        av_channel_layout_uninit(&resolved_in);
        return FF_AUDIO_OK;
    }

    resampler_state_free(state);

    av_channel_layout_default(&state->out_ch_layout, out_channels);
    if (av_channel_layout_copy(&state->in_ch_layout, &resolved_in) < 0) {
        av_channel_layout_uninit(&resolved_in);
        resampler_state_free(state);
        write_error(err_buf, err_buf_len, "Failed to save input channel layout", 0);
        return FF_AUDIO_ERR_NOMEM;
    }
    av_channel_layout_uninit(&resolved_in);

    int ret = swr_alloc_set_opts2(
        &state->swr,
        &state->out_ch_layout,
        AV_SAMPLE_FMT_FLT,
        out_sample_rate,
        &state->in_ch_layout,
        in_sample_fmt,
        in_sample_rate,
        0,
        NULL
    );
    if (ret < 0 || !state->swr) {
        resampler_state_free(state);
        write_error(err_buf, err_buf_len, "Failed to configure SwrContext", ret);
        return FF_AUDIO_ERR_DECODE_FAILED;
    }

    ret = swr_init(state->swr);
    if (ret < 0) {
        resampler_state_free(state);
        write_error(err_buf, err_buf_len, "Failed to initialize SwrContext", ret);
        return FF_AUDIO_ERR_DECODE_FAILED;
    }

    state->in_sample_rate = in_sample_rate;
    state->in_sample_fmt = in_sample_fmt;
    state->out_sample_rate = out_sample_rate;
    state->out_channels = out_channels;
    return FF_AUDIO_OK;
}

static inline void sanitize_float_samples(float *samples, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        float v = samples[i];
        if (!isfinite(v)) {
            samples[i] = 0.0f;
        } else if (v > 1.0f) {
            samples[i] = 1.0f;
        } else if (v < -1.0f) {
            samples[i] = -1.0f;
        }
    }
}

// 统一样本接收器（同时服务于一次性全量解码和流式分块解码）
typedef struct {
    bool is_streaming;
    int out_sample_rate;
    int out_channels;

    // 区间裁剪控制（按输出帧数统计，确保 seek 后起止精确）
    int64_t skip_frames_remaining;
    int64_t max_frames_to_emit;      // < 0 表示不限制
    int64_t emitted_frames;
    double base_start_seconds;

    // 全量模式动态数组
    float *full_buf;
    size_t full_count;
    size_t full_capacity;

    // 流式模式分块缓冲
    float *chunk_buf;
    size_t chunk_filled;
    size_t chunk_target_samples;
    FFAudioChunkCallback chunk_cb;
    void *user_data;

    bool stopped_by_consumer;
} SampleSink;

static int sink_append_frames(SampleSink *sink, const float *interleaved_samples, int nb_frames) {
    if (nb_frames <= 0 || sink->stopped_by_consumer) {
        return FF_AUDIO_OK;
    }

    int64_t frame_offset = 0;
    int64_t frames_avail = nb_frames;

    // 处理 seek 后的前导帧精确裁剪
    if (sink->skip_frames_remaining > 0) {
        if (frames_avail <= sink->skip_frames_remaining) {
            sink->skip_frames_remaining -= frames_avail;
            return FF_AUDIO_OK;
        }
        frame_offset = sink->skip_frames_remaining;
        frames_avail -= sink->skip_frames_remaining;
        sink->skip_frames_remaining = 0;
    }

    // 处理 duration 上限裁剪
    if (sink->max_frames_to_emit >= 0) {
        int64_t remaining = sink->max_frames_to_emit - sink->emitted_frames;
        if (remaining <= 0) {
            sink->stopped_by_consumer = true;
            return FF_AUDIO_OK;
        }
        if (frames_avail > remaining) {
            frames_avail = remaining;
        }
    }

    const float *src = interleaved_samples + (size_t)frame_offset * (size_t)sink->out_channels;
    size_t samples_to_write = (size_t)frames_avail * (size_t)sink->out_channels;

    if (!sink->is_streaming) {
        if (sink->full_count + samples_to_write > sink->full_capacity) {
            size_t new_cap = sink->full_capacity > 0 ? sink->full_capacity : 32768;
            while (new_cap < sink->full_count + samples_to_write) {
                if (new_cap > SIZE_MAX / 2) {
                    return FF_AUDIO_ERR_NOMEM;
                }
                new_cap *= 2;
            }
            float *resized = (float *)realloc(sink->full_buf, new_cap * sizeof(float));
            if (!resized) {
                return FF_AUDIO_ERR_NOMEM;
            }
            sink->full_buf = resized;
            sink->full_capacity = new_cap;
        }
        memcpy(sink->full_buf + sink->full_count, src, samples_to_write * sizeof(float));
        sanitize_float_samples(sink->full_buf + sink->full_count, samples_to_write);
        sink->full_count += samples_to_write;
        sink->emitted_frames += frames_avail;
    } else {
        size_t consumed = 0;
        while (consumed < samples_to_write) {
            size_t space = sink->chunk_target_samples - sink->chunk_filled;
            size_t copy_n = samples_to_write - consumed;
            if (copy_n > space) {
                copy_n = space;
            }
            memcpy(sink->chunk_buf + sink->chunk_filled, src + consumed, copy_n * sizeof(float));
            sanitize_float_samples(sink->chunk_buf + sink->chunk_filled, copy_n);
            sink->chunk_filled += copy_n;
            consumed += copy_n;

            if (sink->chunk_filled == sink->chunk_target_samples) {
                double pts = sink->base_start_seconds +
                             (double)sink->emitted_frames / (double)sink->out_sample_rate;
                bool keep_going = sink->chunk_cb(sink->chunk_buf, sink->chunk_filled, pts, sink->user_data);
                sink->emitted_frames += (int64_t)(sink->chunk_filled / (size_t)sink->out_channels);
                sink->chunk_filled = 0;
                if (!keep_going) {
                    sink->stopped_by_consumer = true;
                    return FF_AUDIO_OK;
                }
            }
        }
    }

    if (sink->max_frames_to_emit >= 0 && sink->emitted_frames >= sink->max_frames_to_emit) {
        sink->stopped_by_consumer = true;
    }
    return FF_AUDIO_OK;
}

static void sink_flush_streaming_remainder(SampleSink *sink) {
    if (sink->is_streaming && sink->chunk_filled > 0 && !sink->stopped_by_consumer) {
        double pts = sink->base_start_seconds +
                     (double)sink->emitted_frames / (double)sink->out_sample_rate;
        (void)sink->chunk_cb(sink->chunk_buf, sink->chunk_filled, pts, sink->user_data);
        sink->emitted_frames += (int64_t)(sink->chunk_filled / (size_t)sink->out_channels);
        sink->chunk_filled = 0;
    }
}

static int run_decode_pipeline(
    const char *path,
    const FFDecodeOptions *options,
    bool is_streaming,
    size_t chunk_sample_count,
    float **out_samples,
    size_t *out_sample_count,
    FFAudioInfo *out_info,
    FFAudioChunkCallback chunk_cb,
    FFAudioProgressCallback progress_cb,
    FFAudioAbortCallback abort_cb,
    void *user_data,
    char *err_buf,
    size_t err_buf_len
) {
    FFDecodeOptions opts = {
        .target_sample_rate = 16000,
        .target_channels = 1,
        .start_seconds = 0.0,
        .duration_seconds = 0.0,
        .stream_index = -1
    };
    if (options) {
        if (options->target_sample_rate > 0) opts.target_sample_rate = options->target_sample_rate;
        if (options->target_channels > 0) opts.target_channels = options->target_channels;
        if (options->start_seconds > 0.0) opts.start_seconds = options->start_seconds;
        if (options->duration_seconds > 0.0) opts.duration_seconds = options->duration_seconds;
        opts.stream_index = options->stream_index;
    }

    if (is_streaming) {
        if (!chunk_cb || chunk_sample_count == 0) {
            write_error(err_buf, err_buf_len, "Invalid streaming chunk callback or size", 0);
            return FF_AUDIO_ERR_INVALID_ARG;
        }
        // 保证分块大小按声道数对齐
        if (chunk_sample_count % (size_t)opts.target_channels != 0) {
            chunk_sample_count += (size_t)opts.target_channels - (chunk_sample_count % (size_t)opts.target_channels);
        }
    } else {
        if (!out_samples || !out_sample_count) {
            write_error(err_buf, err_buf_len, "out_samples or out_sample_count is NULL", 0);
            return FF_AUDIO_ERR_INVALID_ARG;
        }
        *out_samples = NULL;
        *out_sample_count = 0;
    }

    AVFormatContext *fmt_ctx = NULL;
    int stream_idx = -1;
    const AVCodec *codec = NULL;
    AVCodecContext *dec_ctx = NULL;
    AVPacket *pkt = NULL;
    AVFrame *frame = NULL;
    ResamplerState resampler = {0};
    float *scratch_buf = NULL;
    int scratch_frames_cap = 0;
    SampleSink sink = {0};

    int status = open_input_and_select_stream(
        path,
        opts.stream_index,
        &fmt_ctx,
        &stream_idx,
        &codec,
        err_buf,
        err_buf_len
    );
    if (status != FF_AUDIO_OK) {
        return status;
    }

    if (!codec) {
        const char *cname = avcodec_get_name(fmt_ctx->streams[stream_idx]->codecpar->codec_id);
        char msg[160];
        snprintf(msg, sizeof(msg), "Unsupported audio codec '%s'", cname ? cname : "unknown");
        write_error(err_buf, err_buf_len, msg, 0);
        status = FF_AUDIO_ERR_UNSUPPORTED_CODEC;
        goto cleanup;
    }

    FFAudioInfo local_info;
    fill_audio_info(path, fmt_ctx, stream_idx, codec, &local_info);
    if (out_info) {
        *out_info = local_info;
    }

    if (abort_cb && abort_cb(user_data)) {
        write_error(err_buf, err_buf_len, "Decode cancelled before start", 0);
        status = FF_AUDIO_ERR_CANCELLED;
        goto cleanup;
    }

    dec_ctx = avcodec_alloc_context3(codec);
    if (!dec_ctx) {
        write_error(err_buf, err_buf_len, "Failed to allocate AVCodecContext", 0);
        status = FF_AUDIO_ERR_NOMEM;
        goto cleanup;
    }

    AVStream *audio_stream = fmt_ctx->streams[stream_idx];
    int ret = avcodec_parameters_to_context(dec_ctx, audio_stream->codecpar);
    if (ret < 0) {
        write_error(err_buf, err_buf_len, "Failed to copy codec parameters", ret);
        status = FF_AUDIO_ERR_DECODE_FAILED;
        goto cleanup;
    }

    dec_ctx->pkt_timebase = audio_stream->time_base;
    ret = avcodec_open2(dec_ctx, codec, NULL);
    if (ret < 0) {
        write_error(err_buf, err_buf_len, "Failed to open audio decoder", ret);
        status = FF_AUDIO_ERR_DECODE_FAILED;
        goto cleanup;
    }

    pkt = av_packet_alloc();
    frame = av_frame_alloc();
    if (!pkt || !frame) {
        write_error(err_buf, err_buf_len, "Failed to allocate AVPacket/AVFrame", 0);
        status = FF_AUDIO_ERR_NOMEM;
        goto cleanup;
    }

    // 初始化输出 Sink
    sink.is_streaming = is_streaming;
    sink.out_sample_rate = opts.target_sample_rate;
    sink.out_channels = opts.target_channels;
    sink.base_start_seconds = opts.start_seconds;
    sink.max_frames_to_emit = opts.duration_seconds > 0.0
        ? (int64_t)llround(opts.duration_seconds * (double)opts.target_sample_rate)
        : -1;
    sink.chunk_cb = chunk_cb;
    sink.user_data = user_data;

    if (is_streaming) {
        sink.chunk_target_samples = chunk_sample_count;
        sink.chunk_buf = (float *)malloc(chunk_sample_count * sizeof(float));
        if (!sink.chunk_buf) {
            write_error(err_buf, err_buf_len, "Failed to allocate chunk buffer", 0);
            status = FF_AUDIO_ERR_NOMEM;
            goto cleanup;
        }
    } else {
        // 预分配容量以减少 realloc 次数
        double est_duration = local_info.duration_seconds;
        if (opts.start_seconds > 0.0 && est_duration > opts.start_seconds) {
            est_duration -= opts.start_seconds;
        }
        if (opts.duration_seconds > 0.0 && (est_duration <= 0.0 || opts.duration_seconds < est_duration)) {
            est_duration = opts.duration_seconds;
        }
        size_t est_samples = 32768;
        if (est_duration > 0.0 && est_duration < 14400.0) { // 上限按 4 小时估算，避免异常头导致巨额预分配
            est_samples = (size_t)(est_duration * (double)opts.target_sample_rate * (double)opts.target_channels) + 4096;
        }
        sink.full_buf = (float *)malloc(est_samples * sizeof(float));
        if (!sink.full_buf) {
            write_error(err_buf, err_buf_len, "Failed to allocate output PCM buffer", 0);
            status = FF_AUDIO_ERR_NOMEM;
            goto cleanup;
        }
        sink.full_capacity = est_samples;
    }

    // 若指定了起始时间，执行向后关键帧 seek，并记录需要精确跳过的起始帧数
    bool need_exact_start_trim = (opts.start_seconds > 0.0);
    bool first_frame_trimmed = false;
    if (opts.start_seconds > 0.0) {
        int64_t seek_ts = av_rescale_q(
            (int64_t)(opts.start_seconds * (double)AV_TIME_BASE),
            AV_TIME_BASE_Q,
            audio_stream->time_base
        );
        if (av_seek_frame(fmt_ctx, stream_idx, seek_ts, AVSEEK_FLAG_BACKWARD) >= 0) {
            avcodec_flush_buffers(dec_ctx);
        }
    }

    double progress_total_sec = 0.0;
    if (opts.duration_seconds > 0.0) {
        progress_total_sec = opts.duration_seconds;
    } else if (local_info.duration_seconds > opts.start_seconds) {
        progress_total_sec = local_info.duration_seconds - opts.start_seconds;
    }
    double last_reported_progress = -1.0;

    // 预初始化重采样器（如果 codec_ctx 已有合法采样参数）
    if (dec_ctx->sample_rate > 0 && dec_ctx->sample_fmt != AV_SAMPLE_FMT_NONE) {
        status = resampler_ensure_ready(
            &resampler,
            dec_ctx->sample_rate,
            dec_ctx->sample_fmt,
            &dec_ctx->ch_layout,
            opts.target_sample_rate,
            opts.target_channels,
            err_buf,
            err_buf_len
        );
        if (status != FF_AUDIO_OK) {
            goto cleanup;
        }
    }

    bool eof_reached = false;
    while (!sink.stopped_by_consumer) {
        if (abort_cb && abort_cb(user_data)) {
            write_error(err_buf, err_buf_len, "Decode cancelled by caller", 0);
            status = FF_AUDIO_ERR_CANCELLED;
            goto cleanup;
        }

        if (!eof_reached) {
            ret = av_read_frame(fmt_ctx, pkt);
            if (ret == AVERROR_EOF) {
                eof_reached = true;
                // 发送 NULL packet 冲刷解码器内部缓冲
                ret = avcodec_send_packet(dec_ctx, NULL);
                if (ret < 0 && ret != AVERROR_EOF) {
                    write_error(err_buf, err_buf_len, "Failed to flush decoder", ret);
                    status = FF_AUDIO_ERR_DECODE_FAILED;
                    goto cleanup;
                }
            } else if (ret < 0) {
                write_error(err_buf, err_buf_len, "Failed to read audio packet", ret);
                status = FF_AUDIO_ERR_DECODE_FAILED;
                goto cleanup;
            } else {
                if (pkt->stream_index != stream_idx) {
                    av_packet_unref(pkt);
                    continue;
                }
                ret = avcodec_send_packet(dec_ctx, pkt);
                av_packet_unref(pkt);
                if (ret < 0 && ret != AVERROR(EAGAIN)) {
                    // 跳过个别损坏包以提升容错性，除非是致命错误
                    if (ret == AVERROR(ENOMEM)) {
                        write_error(err_buf, err_buf_len, "Out of memory during decode", ret);
                        status = FF_AUDIO_ERR_NOMEM;
                        goto cleanup;
                    }
                    continue;
                }
            }
        }

        // 取出所有可用解码帧
        while (!sink.stopped_by_consumer) {
            ret = avcodec_receive_frame(dec_ctx, frame);
            if (ret == AVERROR(EAGAIN)) {
                break;
            }
            if (ret == AVERROR_EOF) {
                eof_reached = true;
                break;
            }
            if (ret < 0) {
                write_error(err_buf, err_buf_len, "Error receiving decoded audio frame", ret);
                status = FF_AUDIO_ERR_DECODE_FAILED;
                goto cleanup;
            }

            if (abort_cb && abort_cb(user_data)) {
                av_frame_unref(frame);
                write_error(err_buf, err_buf_len, "Decode cancelled by caller", 0);
                status = FF_AUDIO_ERR_CANCELLED;
                goto cleanup;
            }

            // 首帧根据 PTS 计算需要跳过的精确前导帧数（处理 seek 落点早于 start_seconds 的情况）
            if (need_exact_start_trim && !first_frame_trimmed) {
                first_frame_trimmed = true;
                int64_t best_ts = frame->best_effort_timestamp;
                if (best_ts != AV_NOPTS_VALUE && audio_stream->time_base.den > 0) {
                    double frame_sec = (double)best_ts * av_q2d(audio_stream->time_base);
                    if (frame_sec < opts.start_seconds) {
                        double diff = opts.start_seconds - frame_sec;
                        sink.skip_frames_remaining = (int64_t)llround(diff * (double)opts.target_sample_rate);
                    }
                }
            }

            int frame_sr = frame->sample_rate > 0 ? frame->sample_rate : dec_ctx->sample_rate;
            enum AVSampleFormat frame_fmt = (enum AVSampleFormat)frame->format;
            if (frame_fmt == AV_SAMPLE_FMT_NONE) {
                frame_fmt = dec_ctx->sample_fmt;
            }
            const AVChannelLayout *frame_layout =
                frame->ch_layout.nb_channels > 0 ? &frame->ch_layout : &dec_ctx->ch_layout;

            status = resampler_ensure_ready(
                &resampler,
                frame_sr,
                frame_fmt,
                frame_layout,
                opts.target_sample_rate,
                opts.target_channels,
                err_buf,
                err_buf_len
            );
            if (status != FF_AUDIO_OK) {
                av_frame_unref(frame);
                goto cleanup;
            }

            int64_t delay = swr_get_delay(resampler.swr, frame_sr);
            int max_out_frames = (int)av_rescale_rnd(
                delay + frame->nb_samples,
                opts.target_sample_rate,
                frame_sr,
                AV_ROUND_UP
            );
            if (max_out_frames < 64) {
                max_out_frames = 64;
            }

            if (max_out_frames > scratch_frames_cap) {
                float *new_scratch = (float *)realloc(
                    scratch_buf,
                    (size_t)max_out_frames * (size_t)opts.target_channels * sizeof(float)
                );
                if (!new_scratch) {
                    av_frame_unref(frame);
                    write_error(err_buf, err_buf_len, "Failed to resize resampler scratch buffer", 0);
                    status = FF_AUDIO_ERR_NOMEM;
                    goto cleanup;
                }
                scratch_buf = new_scratch;
                scratch_frames_cap = max_out_frames;
            }

            uint8_t *out_planes[1] = { (uint8_t *)scratch_buf };
            int converted_frames = swr_convert(
                resampler.swr,
                out_planes,
                max_out_frames,
                (const uint8_t **)frame->extended_data,
                frame->nb_samples
            );
            av_frame_unref(frame);

            if (converted_frames < 0) {
                write_error(err_buf, err_buf_len, "Resampling failed", converted_frames);
                status = FF_AUDIO_ERR_DECODE_FAILED;
                goto cleanup;
            }

            if (converted_frames > 0) {
                status = sink_append_frames(&sink, scratch_buf, converted_frames);
                if (status != FF_AUDIO_OK) {
                    write_error(err_buf, err_buf_len, "Failed to store resampled audio", 0);
                    goto cleanup;
                }
            }

            // 节流上报解码进度（每次变化 >= 1%）
            if (progress_cb && progress_total_sec > 0.0) {
                double emitted_sec = (double)sink.emitted_frames / (double)opts.target_sample_rate;
                double progress = emitted_sec / progress_total_sec;
                if (progress < 0.0) progress = 0.0;
                if (progress > 0.99) progress = 0.99;
                if (progress - last_reported_progress >= 0.01 || last_reported_progress < 0.0) {
                    last_reported_progress = progress;
                    progress_cb(progress, user_data);
                }
            }
        }

        if (eof_reached) {
            break;
        }
    }

    // 冲刷重采样器尾部残留样本，确保音频末尾不截断
    if (!sink.stopped_by_consumer && resampler.swr) {
        while (!sink.stopped_by_consumer) {
            int flush_cap = scratch_frames_cap > 0 ? scratch_frames_cap : 1024;
            if (!scratch_buf) {
                scratch_buf = (float *)malloc((size_t)flush_cap * (size_t)opts.target_channels * sizeof(float));
                if (!scratch_buf) {
                    write_error(err_buf, err_buf_len, "Failed to allocate resampler flush buffer", 0);
                    status = FF_AUDIO_ERR_NOMEM;
                    goto cleanup;
                }
                scratch_frames_cap = flush_cap;
            }
            uint8_t *out_planes[1] = { (uint8_t *)scratch_buf };
            int flushed = swr_convert(resampler.swr, out_planes, flush_cap, NULL, 0);
            if (flushed < 0) {
                write_error(err_buf, err_buf_len, "Failed to flush resampler", flushed);
                status = FF_AUDIO_ERR_DECODE_FAILED;
                goto cleanup;
            }
            if (flushed == 0) {
                break;
            }
            status = sink_append_frames(&sink, scratch_buf, flushed);
            if (status != FF_AUDIO_OK) {
                write_error(err_buf, err_buf_len, "Failed to store flushed samples", 0);
                goto cleanup;
            }
        }
    }

    if (is_streaming) {
        sink_flush_streaming_remainder(&sink);
    } else {
        *out_samples = sink.full_buf;
        *out_sample_count = sink.full_count;
        sink.full_buf = NULL; // 所有权移交给调用方
    }

    if (progress_cb) {
        progress_cb(1.0, user_data);
    }
    status = FF_AUDIO_OK;

cleanup:
    free(scratch_buf);
    free(sink.chunk_buf);
    free(sink.full_buf);
    resampler_state_free(&resampler);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&fmt_ctx);
    return status;
}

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
) {
    return run_decode_pipeline(
        path,
        options,
        false,
        0,
        out_samples,
        out_sample_count,
        out_info,
        NULL,
        progress_cb,
        abort_cb,
        user_data,
        err_buf,
        err_buf_len
    );
}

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
) {
    return run_decode_pipeline(
        path,
        options,
        true,
        chunk_sample_count,
        NULL,
        NULL,
        out_info,
        chunk_cb,
        progress_cb,
        abort_cb,
        user_data,
        err_buf,
        err_buf_len
    );
}

void ff_audio_free_samples(float *samples) {
    free(samples);
}
