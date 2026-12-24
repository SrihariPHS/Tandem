#!/bin/sh
# Builds the host for Android. Needs ANDROID_NDK_HOME and `rustup target add aarch64-linux-android`.
set -e
cd "$(dirname "$0")/../.."
bin=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)
t=aarch64-linux-android
export CC_aarch64_linux_android="$bin/${t}29-clang" CXX_aarch64_linux_android="$bin/${t}29-clang++" AR_aarch64_linux_android="$bin/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$bin/${t}29-clang"
cargo build --release -p tandem-android --target $t
target=${CARGO_TARGET_DIR:-target}/$t/release
mkdir -p apps/android/native/out/jni/arm64-v8a
cp "$target/libtandem.so" apps/android/native/out/jni/arm64-v8a/
jar=$(find -L "${CARGO_TARGET_DIR:-target}/release/build" -path "*android-arm64*" -name libwebrtc.jar | head -1)
cp "$jar" apps/android/native/out/
ls -l apps/android/native/out/jni/arm64-v8a apps/android/native/out/libwebrtc.jar
