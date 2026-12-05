#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/lib/android-sdk}}"
NDK_DIR="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_HOME:-}}"
if [[ -z "$NDK_DIR" && -d "$ANDROID_SDK/ndk" ]]; then
    NDK_DIR="$(ls -1d "$ANDROID_SDK/ndk/"* | sort -V | tail -n1)"
fi

if [[ -z "$NDK_DIR" || ! -d "$NDK_DIR" ]]; then
    echo "ERROR: Android NDK not found. Set ANDROID_NDK_LATEST_HOME or ANDROID_NDK_HOME." >&2
    exit 1
fi

BUILD_TOOLS="$(ls -1d "$ANDROID_SDK/build-tools/"* | sort -V | tail -n1)"
PLATFORM_DIR="$(ls -1d "$ANDROID_SDK/platforms/android-"* | sort -V | tail -n1)"
ANDROID_JAR="$PLATFORM_DIR/android.jar"

TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
CC="$TOOLCHAIN/aarch64-linux-android24-clang"
if [[ ! -x "$CC" ]]; then
    CC="$(ls -1 "$TOOLCHAIN/aarch64-linux-android"*"-clang" | sort -V | head -n1)"
fi

AAPT2="$BUILD_TOOLS/aapt2"
ZIPALIGN="$BUILD_TOOLS/zipalign"
APKSIGNER="$BUILD_TOOLS/apksigner"

echo "Using NDK:         $NDK_DIR"
echo "Using Build-Tools: $BUILD_TOOLS"
echo "Using Platform:    $PLATFORM_DIR"
echo "Using Compiler:    $CC"

rm -rf build
mkdir -p build/lib/arm64-v8a

echo "[1/5] Compiling ARM64 assembly + minimal C glue..."
"$CC" \
    -shared -fPIC \
    -Oz -s \
    -ffunction-sections -fdata-sections \
    -fno-unwind-tables -fno-asynchronous-unwind-tables \
    -fomit-frame-pointer -fno-stack-protector \
    -fvisibility=hidden \
    -Wall -Wextra \
    -Wl,--gc-sections -Wl,--strip-all -Wl,--as-needed -Wl,--build-id=none \
    src/main.s src/glue.c \
    -landroid \
    -o build/lib/arm64-v8a/libnanoapk.so

SO_BYTES=$(wc -c < build/lib/arm64-v8a/libnanoapk.so)
echo "  -> libnanoapk.so size: ${SO_BYTES} bytes ($(awk "BEGIN {printf \"%.2f\", $SO_BYTES/1024}") KB)"

echo "[2/5] Linking minimal AndroidManifest.xml with aapt2..."
"$AAPT2" link \
    -I "$ANDROID_JAR" \
    --manifest AndroidManifest.xml \
    --min-sdk-version 24 \
    --target-sdk-version 34 \
    -o build/unsigned.apk

echo "[3/5] Packaging arm64-v8a native library..."
(cd build && zip -q -u -9 unsigned.apk lib/arm64-v8a/libnanoapk.so)

echo "[4/5] Aligning APK with zipalign..."
"$ZIPALIGN" -f -p 4 build/unsigned.apk build/aligned.apk

KEYSTORE="${KEYSTORE_PATH:-$ROOT_DIR/debug.keystore}"
if [[ ! -f "$KEYSTORE" ]]; then
    echo "  -> Generating debug.keystore..."
    keytool -genkeypair -v \
        -keystore "$KEYSTORE" \
        -storepass android \
        -keypass android \
        -alias androiddebugkey \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=NanoAPK,O=Android,C=US" >/dev/null 2>&1
fi

echo "[5/5] Signing APK with apksigner..."
"$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias androiddebugkey \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out build/nano-apk-finder.apk \
    build/aligned.apk

"$APKSIGNER" verify build/nano-apk-finder.apk

APK_BYTES=$(wc -c < build/nano-apk-finder.apk)
APK_KB=$(awk "BEGIN {printf \"%.2f\", $APK_BYTES/1024}")
echo "=============================================="
echo "BUILD SUCCESS: build/nano-apk-finder.apk"
echo "FINAL APK SIZE: ${APK_BYTES} bytes (${APK_KB} KB)"
echo "=============================================="
