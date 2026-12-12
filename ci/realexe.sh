#!/usr/bin/env bash
set -euo pipefail
mkdir -p .cache/realexe
out=.cache/realexe/librealexe.so
if [[ -s "$out" ]]; then exit 0; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
url=https://jitpack.io/com/github/DevAlisina/librealexe/v1.0.0/librealexe-v1.0.0.aar
if curl -fL --connect-timeout 20 --max-time 180 --retry 1 "$url" -o "$work/realexe.aar" &&
   unzip -p "$work/realexe.aar" jni/x86_64/librealexe.so > "$work/librealexe.so" &&
   [[ -s "$work/librealexe.so" ]]; then
  :
else
  curl -fL --retry 3 https://github.com/DevAlisina/librealexe/releases/download/v1.0.0/librealexe-x86_64.so -o "$work/librealexe.so"
  echo "90deaba283fef7a8299c3d61cb71ef8f5148fd88f5fa2e92c9ab5bcfd05dfc44  $work/librealexe.so" | sha256sum -c -
fi
readelf -h "$work/librealexe.so" | grep -q 'Advanced Micro Devices X86-64'
mv "$work/librealexe.so" "$out"
