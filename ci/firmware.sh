#!/usr/bin/env bash
set -euo pipefail
mkdir -p .cache/firmware
if [[ -s .cache/firmware/baseline.bin && -s .cache/firmware/target.bin ]]; then exit 0; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -a firmware/. "$work/"
mkdir -p "$work/images"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$work:/work" -w /work espressif/idf:v5.5.2 bash -c '
    set -e
    for variant in baseline target; do
      marker=ESP32_BASELINE
      if [ "$variant" = target ]; then marker=ESP32_FLASH_OK; fi
      idf.py -B "build-$variant" -D IDF_TARGET=esp32c3 -D BOOT_MARKER="$marker" build
      idf.py -B "build-$variant" merge-bin -o "/work/images/$variant.bin"
    done
  '
cp "$work/images/"*.bin .cache/firmware/
