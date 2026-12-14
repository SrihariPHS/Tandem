#!/bin/bash
set -eu
cd "$(dirname "$0")"
export ANDROID_HOME="${ANDROID_HOME:-$PWD/.toolchain/sdk}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"
export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$PWD/.toolchain/cache}"
exec "${GRADLE:-$PWD/.toolchain/gradle-8.10.2/bin/gradle}" --no-daemon --max-workers=3 :app:assembleDebug "$@"
