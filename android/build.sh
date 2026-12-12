#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p out
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tools="$ANDROID_HOME/build-tools/36.0.0"
platform="$ANDROID_HOME/platforms/android-36/android.jar"
cc="$ANDROID_HOME/ndk/27.3.13750724/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android29-clang"
mkdir -p "$work/classes" "$work/dex" "$work/apk/lib/x86_64" "$work/assets"
cp .cache/firmware/target.bin "$work/assets/firmware.bin"
javac --release 8 -encoding UTF-8 -classpath "$platform" -d "$work/classes" android/Runner.java
jar cf "$work/classes.jar" -C "$work/classes" .
"$tools/d8" --min-api 29 --lib "$platform" --output "$work/dex" "$work/classes.jar"
"$cc" -std=c11 -D_GNU_SOURCE -O2 -Wall -Wextra -Werror -fPIC -shared \
  android/spawn.c -o "$work/apk/lib/x86_64/libflashspawn.so"
"$tools/aapt2" link -I "$platform" --manifest android/AndroidManifest.xml \
  -A "$work/assets" -o "$work/unsigned.apk"
cp "$work/dex"/classes*.dex "$work/apk/"
cp .cache/realexe/librealexe.so "$work/apk/lib/x86_64/librealexe.so"
(cd "$work/apk" && zip -q -r "$work/unsigned.apk" .)
"$tools/zipalign" -f -p 4 "$work/unsigned.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.jks" -storepass android -keypass android \
  -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=ESP32 Flash'
"$tools/apksigner" sign --ks "$work/debug.jks" --ks-pass pass:android \
  --key-pass pass:android --out out/flash.apk "$work/aligned.apk"
"$tools/apksigner" verify out/flash.apk
