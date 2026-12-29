#!/usr/bin/env bash
# FFmpeg-5.1.11 极简裁剪与 iOS 18+ arm64 构建公共配置

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 产物与版本配置
FRAMEWORK_NAME="FFmpegKit"
BUNDLE_IDENTIFIER="com.twig.FFmpegKit"
FRAMEWORK_VERSION="1.0.0"
FRAMEWORK_BUILD="1"
MIN_IOS_VERSION="18.0"

# FFmpeg 源码位置（优先使用已解压目录，其次自动解压本地 tarball）
FFMPEG_VERSION="5.1.11"
FFMPEG_SRC_DIR="${ROOT_DIR}/ffmpeg-${FFMPEG_VERSION}"
FFMPEG_TARBALL="${ROOT_DIR}/ffmpeg-${FFMPEG_VERSION}.tar.gz"

# 临时构建与输出目录
BUILD_TMP_DIR="${ROOT_DIR}/.build_tmp"
FFMPEG_BUILD_ROOT="${BUILD_TMP_DIR}/ffmpeg-build"
FFMPEG_INSTALL_ROOT="${BUILD_TMP_DIR}/ffmpeg-install"
FRAMEWORK_BUILD_ROOT="${BUILD_TMP_DIR}/frameworks"
OUTPUT_DIR="${ROOT_DIR}/output"
XCFRAMEWORK_PATH="${OUTPUT_DIR}/${FRAMEWORK_NAME}.xcframework"

# 并行编译核心数
CPU_COUNT="$(sysctl -n hw.ncpu)"

# 方案 A：极简纯音频 + 视频容器提取音轨（不含任何视频/字幕解码器、不含网络流）
FFMPEG_CONFIGURE_FLAGS=(
    # 全局裁剪：白名单模式
    --disable-everything
    --disable-all
    --disable-programs
    --disable-doc
    --disable-debug
    --disable-autodetect
    --disable-network
    --disable-avdevice
    --disable-avfilter
    --disable-swscale
    --disable-postproc
    --disable-bsfs
    --disable-hwaccels
    --disable-encoders
    --disable-muxers
    --disable-indevs
    --disable-outdevs
    --disable-iconv
    --disable-bzlib
    --disable-lzma
    --disable-securetransport
    --disable-audiotoolbox
    --disable-videotoolbox
    --disable-coreimage
    --disable-appkit
    --disable-avfoundation
    --disable-shared
    --enable-static
    --enable-pic
    --enable-small
    --enable-zlib

    # 仅启用 4 个核心库
    --enable-avutil
    --enable-avcodec
    --enable-avformat
    --enable-swresample

    # 仅启用本地文件协议
    --enable-protocol=file

    # 方案 A 解封装器：主流纯音频 + 常见视频容器（提取音轨）
    --enable-demuxer=wav
    --enable-demuxer=mp3
    --enable-demuxer=aac
    --enable-demuxer=flac
    --enable-demuxer=ogg
    --enable-demuxer=mov
    --enable-demuxer=caf
    --enable-demuxer=aiff
    --enable-demuxer=amr
    --enable-demuxer=w64
    --enable-demuxer=matroska
    --enable-demuxer=mpegts
    --enable-demuxer=flv

    # 方案 A 音频解码器（全部为 FFmpeg 内置 LGPL 实现，零第三方依赖）
    --enable-decoder=pcm_s16le
    --enable-decoder=pcm_s16be
    --enable-decoder=pcm_s24le
    --enable-decoder=pcm_s24be
    --enable-decoder=pcm_s32le
    --enable-decoder=pcm_s32be
    --enable-decoder=pcm_f32le
    --enable-decoder=pcm_f32be
    --enable-decoder=pcm_u8
    --enable-decoder=pcm_alaw
    --enable-decoder=pcm_mulaw
    --enable-decoder=mp3
    --enable-decoder=mp2
    --enable-decoder=aac
    --enable-decoder=aac_latm
    --enable-decoder=alac
    --enable-decoder=flac
    --enable-decoder=opus
    --enable-decoder=vorbis
    --enable-decoder=amrnb
    --enable-decoder=amrwb
    --enable-decoder=ac3
    --enable-decoder=eac3

    # 音频流解析器
    --enable-parser=aac
    --enable-parser=aac_latm
    --enable-parser=mpegaudio
    --enable-parser=flac
    --enable-parser=opus
    --enable-parser=vorbis
    --enable-parser=ac3
)
