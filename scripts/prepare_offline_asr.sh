#!/usr/bin/env bash
# 在 xcodegen 前准备 arm64 真机库。上游预编译包最低 iOS 16.4，Near 仍支持 16.0。
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/ios/OfflineASR"
assets="$out/OfflineSpeech"
mkdir -p "$assets" "$out/include"
fetch() {
    local url=$1 digest=$2 file=$3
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
tar -xzf "$out/source.tar.gz" -C "$out"
src="$out/whisper.cpp-1.8.3"
cp "$src/LICENSE" "$assets/whisper.cpp-LICENSE.txt"
cp "$src/include/whisper.h" "$src"/ggml/include/*.h "$out/include/"
cmake -S "$src" -B "$out/build" -G Xcode \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
    -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF \
    -DWHISPER_BUILD_SERVER=OFF -DWHISPER_COREML=OFF -DGGML_NATIVE=OFF \
    -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=ON -DGGML_OPENMP=OFF
cmake --build "$out/build" --config Release --target whisper --parallel 3
libs=()
for name in whisper ggml ggml-base ggml-cpu; do
    lib=$(find "$out/build" -type f -name "lib$name.a" -print -quit)
    [[ -n "$lib" ]] || { echo "missing lib$name.a" >&2; exit 1; }
    libs+=("$lib")
done
xcrun libtool -static -o "$out/libNearWhisper.a" "${libs[@]}"
xcrun lipo -verify_arch arm64 "$out/libNearWhisper.a"
