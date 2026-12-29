#!/usr/bin/env bash
# 一键完成 FFmpeg-5.1.11 裁剪编译与 FFmpegKit.xcframework 打包

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "${SCRIPT_DIR}/build_ffmpeg.sh"
bash "${SCRIPT_DIR}/package_xcframework.sh"
