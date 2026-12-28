#!/usr/bin/env bash
# 在 xcodegen 前准备 arm64 真机库。上游预编译包最低 iOS 16.4，Near 仍支持 16.0。
set -Eeuo pipefail
step() {
    stage=$1
    printf '\n[OfflineASR] %s\n' "$stage"
}
stage=setup
trap 'printf "::error file=scripts/prepare_offline_asr.sh,line=%s::OfflineASR %s (exit %s) %s\n" "$LINENO" "$stage" "$?" "$BASH_COMMAND" >&2' ERR

cd "$(dirname "$0")/.."
out="$PWD/ios/OfflineASR"
assets="$out/OfflineSpeech"
mkdir -p "$assets" "$out/include"
fetch() {
    local url=$1 digest=$2 file=$3
    step "SHA256 ${file##*/}"
    if [[ ! -f "$file" ]] || ! echo "$digest  $file" | shasum -a 256 -c - >/dev/null; then
        curl -fLsS --retry 3 --connect-timeout 15 --max-time 180 "$url" -o "$file.part"
        echo "$digest  $file.part" | shasum -a 256 -c -
        mv "$file.part" "$file"
    fi
}
fetch https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.8.3 \
    870ba21409cdf66697dc4db15ebdb13bc67037d76c7cc63756c81471d8f1731a "$out/source.tar.gz"
fetch https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny-q5_1.bin \
    818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7 "$assets/ggml-tiny-q5_1.bin"
fetch https://raw.githubusercontent.com/openai/whisper/v20250625/LICENSE \
    b5d65a59060e68c4ff940e1eddfa6f94b2d68fdf58ed7f4dd57721c997e35e9d "$assets/Whisper-LICENSE.txt"
step "Extract whisper.cpp v1.8.3 and copy headers"
tar -xzf "$out/source.tar.gz" -C "$out"
src="$out/whisper.cpp-1.8.3"
cp "$src/LICENSE" "$assets/whisper.cpp-LICENSE.txt"
cp "$src/include/whisper.h" "$src"/ggml/include/*.h "$out/include/"
step "Configure Xcode (iphoneos arm64, iOS 16.0)"
cmake --version
xcrun --sdk iphoneos --show-sdk-path
# 只收本次 Release 的产物，避免混入旧缓存、模拟器库或 CMake 的探测库。
build=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
products="$build/archives"
cmake -S "$src" -B "$build" -G Xcode \
    -DCMAKE_ARCHIVE_OUTPUT_DIRECTORY_RELEASE="$products" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
    -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS=iphoneos -DCMAKE_XCODE_ATTRIBUTE_ONLY_ACTIVE_ARCH=NO \
    -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF \
    -DWHISPER_BUILD_SERVER=OFF -DWHISPER_COREML=OFF -DGGML_NATIVE=OFF \
    -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=ON -DGGML_OPENMP=OFF
step "Build Release"
cmake --build "$build" --config Release --parallel 3

step "Collect Release archives in $products"
shopt -s nullglob
libs=("$products"/*.a)
if (( ${#libs[@]} == 0 )); then
    echo "::error::No Release archives in $products. All archives in the build tree:" >&2
    find "$build" -type f -name '*.a' -print >&2
    exit 1
fi
printf '  %s\n' "${libs[@]}"

step "Merge static libraries"
archive="$build/libNearWhisper.a"
xcrun libtool -static -o "$archive" "${libs[@]}"
step "Verify arm64"
xcrun lipo -info "$archive"
# -verify_arch 会把后续所有参数都当成架构名，输入文件必须放在它前面。
xcrun lipo "$archive" -verify_arch arm64

# 按导出符号确认 whisper、ggml、基础算子和 CPU 后端齐全，不依赖拆库方式。
step "Read archive symbols"
xcrun nm -gU "$archive" > "$build/symbols.txt"
for symbol in whisper_full ggml_backend_reg_count ggml_init ggml_backend_cpu_init; do
    step "Verify symbol _$symbol"
    grep -Eq "[[:space:]]_${symbol}$" "$build/symbols.txt"
done
mv "$archive" "$out/libNearWhisper.a"
step "Ready $out/libNearWhisper.a"
