#!/usr/bin/env bash
# 编译 C 桥接层与纯 Swift 封装层，构建 Dynamic Framework 并合并打包为 FFmpegKit.xcframework

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

SWIFT_SOURCES=(
    "${ROOT_DIR}/Sources/FFmpegKit/AudioFileInfo.swift"
    "${ROOT_DIR}/Sources/FFmpegKit/AudioDecodeOptions.swift"
    "${ROOT_DIR}/Sources/FFmpegKit/FFmpegAudioDecoder.swift"
)

write_info_plist() {
    local plist_path="$1"
    local platform_name="$2" # iPhoneOS | iPhoneSimulator

    cat > "${plist_path}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${FRAMEWORK_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_IDENTIFIER}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${FRAMEWORK_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>${FRAMEWORK_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${FRAMEWORK_BUILD}</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>${platform_name}</string>
    </array>
    <key>MinimumOSVersion</key>
    <string>${MIN_IOS_VERSION}</string>
</dict>
</plist>
EOF
}

build_framework_slice() {
    local sdk="$1"              # iphoneos | iphonesimulator
    local target_triple="$2"    # arm64-apple-ios18.0 | arm64-apple-ios18.0-simulator
    local module_triple="$3"    # arm64-apple-ios | arm64-apple-ios-simulator
    local min_ver_flag="$4"     # -miphoneos-version-min=18.0 | -mios-simulator-version-min=18.0
    local platform_name="$5"    # iPhoneOS | iPhoneSimulator

    local arch="arm64"
    local slice_name="${sdk}-${arch}"
    local ffmpeg_install="${FFMPEG_INSTALL_ROOT}/${slice_name}"
    local obj_dir="${FRAMEWORK_BUILD_ROOT}/obj/${slice_name}"
    local framework_dir="${FRAMEWORK_BUILD_ROOT}/${slice_name}/${FRAMEWORK_NAME}.framework"
    local swiftmodule_dir="${framework_dir}/Modules/${FRAMEWORK_NAME}.swiftmodule"
    local sdk_path
    sdk_path="$(xcrun --sdk "${sdk}" --show-sdk-path)"

    echo "============================================================"
    echo "==> 构建 ${FRAMEWORK_NAME}.framework [${slice_name}]"
    echo "============================================================"

    if [[ ! -f "${ffmpeg_install}/lib/libavformat.a" ]]; then
        echo "错误：未找到 FFmpeg 静态库 ${ffmpeg_install}/lib/libavformat.a，请先执行 build_ffmpeg.sh" >&2
        exit 1
    fi

    rm -rf "${obj_dir}" "${framework_dir}"
    mkdir -p "${obj_dir}" "${swiftmodule_dir}"

    # 1. 编译内部 C 桥接层（所有 C 符号默认隐藏，不对外暴露）
    echo "    [1/4] 编译 C 桥接层 ff_audio_decoder.c ..."
    xcrun --sdk "${sdk}" clang \
        -arch "${arch}" \
        "${min_ver_flag}" \
        -isysroot "${sdk_path}" \
        -Os \
        -fPIC \
        -fvisibility=hidden \
        -ffunction-sections \
        -fdata-sections \
        -I"${ROOT_DIR}/csrc" \
        -I"${ffmpeg_install}/include" \
        -c "${ROOT_DIR}/csrc/ff_audio_decoder.c" \
        -o "${obj_dir}/ff_audio_decoder.o"

    # 2. 编译纯 Swift 对外封装层（开启 Module Stability，仅生成公开 .swiftinterface）
    echo "    [2/4] 编译 Swift 封装层（Swift 6 + Library Evolution）..."
    xcrun --sdk "${sdk}" swiftc \
        -target "${target_triple}" \
        -sdk "${sdk_path}" \
        -swift-version 6 \
        -Osize \
        -whole-module-optimization \
        -parse-as-library \
        -module-name "${FRAMEWORK_NAME}" \
        -enable-library-evolution \
        -I "${ROOT_DIR}/csrc" \
        -emit-object \
        -o "${obj_dir}/${FRAMEWORK_NAME}_swift.o" \
        -emit-module \
        -avoid-emit-module-source-info \
        -emit-module-path "${swiftmodule_dir}/${module_triple}.swiftmodule" \
        -emit-module-interface-path "${swiftmodule_dir}/${module_triple}.swiftinterface" \
        -verify-emitted-module-interface \
        "${SWIFT_SOURCES[@]}"

    # 3. 链接为 Dynamic Framework，并使用 -hidden-l 隐藏全部 FFmpeg 静态库符号 + -dead_strip 极致瘦身
    echo "    [3/4] 链接 Dynamic Framework 并执行符号隐藏与 dead_strip ..."
    xcrun --sdk "${sdk}" swiftc \
        -target "${target_triple}" \
        -sdk "${sdk_path}" \
        -emit-library \
        -module-name "${FRAMEWORK_NAME}" \
        -o "${framework_dir}/${FRAMEWORK_NAME}" \
        "${obj_dir}/${FRAMEWORK_NAME}_swift.o" \
        "${obj_dir}/ff_audio_decoder.o" \
        -L "${ffmpeg_install}/lib" \
        -Xlinker -install_name -Xlinker "@rpath/${FRAMEWORK_NAME}.framework/${FRAMEWORK_NAME}" \
        -Xlinker -compatibility_version -Xlinker "${FRAMEWORK_VERSION}" \
        -Xlinker -current_version -Xlinker "${FRAMEWORK_VERSION}" \
        -Xlinker -dead_strip \
        -Xlinker -hidden-lavformat \
        -Xlinker -hidden-lavcodec \
        -Xlinker -hidden-lswresample \
        -Xlinker -hidden-lavutil \
        -lz \
        -framework Foundation

    # 4. 剥离本地非导出符号，写入 Info.plist，验证 .swiftinterface 无内部模块泄漏
    echo "    [4/4] 执行 strip -x 与写入 Info.plist ..."
    xcrun --sdk "${sdk}" strip -x "${framework_dir}/${FRAMEWORK_NAME}"
    write_info_plist "${framework_dir}/Info.plist" "${platform_name}"

    if grep -q "FFmpegKitInternal" "${swiftmodule_dir}/${module_triple}.swiftinterface"; then
        echo "错误：${module_triple}.swiftinterface 意外泄漏了内部模块 FFmpegKitInternal！" >&2
        exit 1
    fi

    echo "==> 完成 [${slice_name}]，Framework 二进制大小："
    ls -lh "${framework_dir}/${FRAMEWORK_NAME}"
}

build_framework_slice \
    "iphoneos" \
    "arm64-apple-ios${MIN_IOS_VERSION}" \
    "arm64-apple-ios" \
    "-miphoneos-version-min=${MIN_IOS_VERSION}" \
    "iPhoneOS"

build_framework_slice \
    "iphonesimulator" \
    "arm64-apple-ios${MIN_IOS_VERSION}-simulator" \
    "arm64-apple-ios-simulator" \
    "-mios-simulator-version-min=${MIN_IOS_VERSION}" \
    "iPhoneSimulator"

echo "============================================================"
echo "==> 合并生成 ${XCFRAMEWORK_PATH}"
echo "============================================================"

mkdir -p "${OUTPUT_DIR}"
rm -rf "${XCFRAMEWORK_PATH}"

xcodebuild -create-xcframework \
    -framework "${FRAMEWORK_BUILD_ROOT}/iphoneos-arm64/${FRAMEWORK_NAME}.framework" \
    -framework "${FRAMEWORK_BUILD_ROOT}/iphonesimulator-arm64/${FRAMEWORK_NAME}.framework" \
    -output "${XCFRAMEWORK_PATH}"

echo "============================================================"
echo "==> 产物校验报告"
echo "============================================================"
du -sh "${XCFRAMEWORK_PATH}"
for slice_bin in \
    "${XCFRAMEWORK_PATH}/ios-arm64/${FRAMEWORK_NAME}.framework/${FRAMEWORK_NAME}" \
    "${XCFRAMEWORK_PATH}/ios-arm64-simulator/${FRAMEWORK_NAME}.framework/${FRAMEWORK_NAME}"; do
    echo "--- ${slice_bin} ---"
    ls -lh "${slice_bin}"
    lipo -info "${slice_bin}"
    echo "动态库依赖 (otool -L):"
    otool -L "${slice_bin}"
    leaked_ff_syms="$(nm -gU "${slice_bin}" | grep -E " _(av|avpriv|swr|ff)_" || true)"
    if [[ -n "${leaked_ff_syms}" ]]; then
        echo "警告：检测到未隐藏的 FFmpeg/C 符号："
        echo "${leaked_ff_syms}" | head -n 20
        exit 1
    else
        echo "符号隔离检查：通过（零 FFmpeg/C 内部符号泄漏）"
    fi
done

echo "==> FFmpegKit.xcframework 构建并校验成功！"
