#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .state out
state="$PWD/.state"
cc -O2 -Wall -Wextra -Werror -fPIC -shared host/modem.c -ldl -o "$state/modem.so"
esp=$(find "$PWD/.cache/esp-emu" -type f -name esp-emu -print -quit)
test -x "$esp"
python3 host/board.py --emulator "$esp" --seed .cache/firmware/baseline.bin --state "$state" \
  >out/board.log 2>&1 &
board=$!
emu=
cleanup() {
  rc=$?
  trap - EXIT
  if [[ -n "$emu" ]]; then
    timeout 15 adb emu kill >/dev/null 2>&1 || kill "$emu" 2>/dev/null || true
    wait "$emu" 2>/dev/null || true
  fi
  kill "$board" 2>/dev/null || true
  wait "$board" 2>/dev/null || true
  for log in esp-emulator.log uart.log events.jsonl; do
    if [[ -f "$state/$log" ]]; then cp "$state/$log" out/; fi
  done
  exit "$rc"
}
trap cleanup EXIT
for ((i=0;i<300;i++)); do
  [[ -e "$state/ready" ]] && break
  kill -0 "$board"
  sleep 0.1
done
test -e "$state/ready"
mkdir -p "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME"
echo no | avdmanager create avd --force -n esp32-flash \
  -k 'system-images;android-34;google_apis;x86_64' --path "$ANDROID_AVD_HOME/esp32-flash.avd"
sed -i '/^disk.dataPartition.size=/d' "$ANDROID_AVD_HOME/esp32-flash.avd/config.ini"
printf '\ndisk.dataPartition.size=12G\n' >> "$ANDROID_AVD_HOME/esp32-flash.avd/config.ini"
sudo chmod a+rw /dev/kvm
adb start-server
ESP32_SERIAL_TTY="$state/serial" ESP32_MODEM_SOCKET="$state/modem.sock" \
LD_PRELOAD="$state/modem.so" \
emulator -avd esp32-flash -port 5554 -no-window -no-audio -no-boot-anim \
  -no-snapshot -writable-system -partition-size 12288 -gpu swiftshader_indirect \
  -qemu -device qemu-xhci,id=flashusb \
  -chardev serial,id=flashuart,path="$state/serial" \
  -device usb-serial,bus=flashusb.0,chardev=flashuart \
  >out/android-emulator.log 2>&1 &
emu=$!
boot() {
  local deadline=$((SECONDS + 360))
  until [[ "$(timeout 5 adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == 1 ]]; do
    kill -0 "$emu"
    kill -0 "$board"
    (( SECONDS < deadline )) || return 124
    sleep 2
  done
}
boot
adb root
adb wait-for-device
if ! adb remount; then
  adb disable-verity
  adb reboot
  boot
  adb root
  adb wait-for-device
  adb remount
fi
adb push android/usb-host.xml /system/etc/permissions/esp32-flash-usb-host.xml
adb reboot
boot
adb unroot
adb wait-for-device
adb shell input keyevent 82
adb install -r out/flash.apk
if [[ -s .cache/lumina/cache.tar ]]; then
  adb shell run-as org.espflash.integration mkdir -p files/cache
  adb shell -T run-as org.espflash.integration tar -xf - -C files/cache < .cache/lumina/cache.tar
fi
timeout 1500 adb shell am instrument -w -r -e bootstrap_sha "$BOOTSTRAP_SHA" \
  org.espflash.integration/.Runner | tee out/instrumentation.log
tr -d '\r' < out/instrumentation.log | grep -Fx 'INSTRUMENTATION_RESULT: result=PASS'
python3 host/verify.py "$state"
mkdir -p .cache/lumina
adb exec-out run-as org.espflash.integration tar -cf - -C files/cache . > .cache/lumina/cache.tar
