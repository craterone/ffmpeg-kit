#!/usr/bin/env bash
# 交叉编译精简裁剪版 FFmpeg 5.1.11（iOS 18+ arm64 真机 + arm64/x86_64 模拟器）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

resolve_ffmpeg_source() {
    if [[ -d "${FFMPEG_SRC_DIR}" && -f "${FFMPEG_SRC_DIR}/configure" ]]; then
        echo "${FFMPEG_SRC_DIR}"
        return
    fi

    if [[ -f "${FFMPEG_TARBALL}" ]]; then
        local extract_dir="${BUILD_TMP_DIR}/src"
        mkdir -p "${extract_dir}"
        if [[ ! -f "${extract_dir}/ffmpeg-${FFMPEG_VERSION}/configure" ]]; then
            echo "==> 解压本地源码包 ${FFMPEG_TARBALL} ..." >&2
            tar -xzf "${FFMPEG_TARBALL}" -C "${extract_dir}"
        fi
        echo "${extract_dir}/ffmpeg-${FFMPEG_VERSION}"
        return
    fi

    echo "错误：未找到 ${FFMPEG_SRC_DIR} 或 ${FFMPEG_TARBALL}" >&2
    exit 1
}

build_ffmpeg_slice() {
    local sdk="$1"              # iphoneos | iphonesimulator
    local arch="$2"             # arm64 | x86_64
    local min_ver_flag="$3"     # -miphoneos-version-min=18.0 | -mios-simulator-version-min=18.0
    local src_dir="$4"

    local slice_name="${sdk}-${arch}"
    local build_dir="${FFMPEG_BUILD_ROOT}/${slice_name}"
    local install_dir="${FFMPEG_INSTALL_ROOT}/${slice_name}"
    local sdk_path
    sdk_path="$(xcrun --sdk "${sdk}" --show-sdk-path)"

    local cc_bin
    cc_bin="$(xcrun --sdk "${sdk}" --find clang)"
    local ar_bin
    ar_bin="$(xcrun --sdk "${sdk}" --find ar)"
    local ranlib_bin
    ranlib_bin="$(xcrun --sdk "${sdk}" --find ranlib)"
    local strip_bin
    strip_bin="$(xcrun --sdk "${sdk}" --find strip)"

    echo "============================================================"
    echo "==> 开始编译 FFmpeg ${FFMPEG_VERSION} [${slice_name}]"
    echo "    SDK: ${sdk_path}"
    echo "============================================================"

    rm -rf "${build_dir}" "${install_dir}"
    mkdir -p "${build_dir}" "${install_dir}"

    local cflags=(
        -arch "${arch}"
        "${min_ver_flag}"
        -isysroot "${sdk_path}"
        -Os
        -fvisibility=hidden
        -ffunction-sections
        -fdata-sections
        -fno-unwind-tables
        -Wno-incompatible-function-pointer-types
        -Wno-int-conversion
        -Wno-deprecated-declarations
    )

    local ldflags=(
        -arch "${arch}"
        "${min_ver_flag}"
        -isysroot "${sdk_path}"
    )

    local extra_configure_flags=()
    if [[ "${arch}" == "x86_64" ]]; then
        # Intel 模拟器无需依赖外部 nasm/yasm 汇编器
        extra_configure_flags+=(--disable-x86asm)
    fi

    pushd "${build_dir}" >/dev/null

    "${src_dir}/configure" \
        --prefix="${install_dir}" \
        --enable-cross-compile \
        --target-os=darwin \
        --arch="${arch}" \
        --cc="${cc_bin}" \
        --as="${cc_bin}" \
        --ar="${ar_bin}" \
        --ranlib="${ranlib_bin}" \
        --strip="${strip_bin}" \
        --sysroot="${sdk_path}" \
        --extra-cflags="${cflags[*]}" \
        --extra-ldflags="${ldflags[*]}" \
        "${FFMPEG_CONFIGURE_FLAGS[@]}" \
        "${extra_configure_flags[@]}" \
        > configure.log 2>&1 || {
            echo "错误：configure 失败 [${slice_name}]，最后 40 行日志：" >&2
            tail -n 40 configure.log >&2
            exit 1
        }

    make -j"${CPU_COUNT}" > build.log 2>&1 || {
        echo "错误：make 失败 [${slice_name}]，最后 40 行日志：" >&2
        tail -n 40 build.log >&2
        exit 1
    }

    make install > install.log 2>&1

    popd >/dev/null

    echo "==> 编译完成 [${slice_name}]，静态库体积："
    ls -lh "${install_dir}/lib/"*.a
}

SRC_DIR="$(resolve_ffmpeg_source)"
echo "==> 使用 FFmpeg 源码目录：${SRC_DIR}"

# 可选通过环境变量 SKIP_EXISTING=1 跳过已编译好的架构（加速增量构建）
maybe_build_slice() {
    local sdk="$1"
    local arch="$2"
    local min_ver_flag="$3"
    local install_dir="${FFMPEG_INSTALL_ROOT}/${sdk}-${arch}"
    if [[ "${SKIP_EXISTING:-0}" == "1" && -f "${install_dir}/lib/libavformat.a" ]]; then
        echo "==> 跳过已编译架构 [${sdk}-${arch}]"
        return
    fi
    build_ffmpeg_slice "${sdk}" "${arch}" "${min_ver_flag}" "${SRC_DIR}"
}

maybe_build_slice "iphoneos" "arm64" "-miphoneos-version-min=${MIN_IOS_VERSION}"
maybe_build_slice "iphonesimulator" "arm64" "-mios-simulator-version-min=${MIN_IOS_VERSION}"
maybe_build_slice "iphonesimulator" "x86_64" "-mios-simulator-version-min=${MIN_IOS_VERSION}"

echo "==> 全部 FFmpeg 架构静态库编译完成。"
