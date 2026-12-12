#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="$1"
case "$mode" in prepare|test) ;; *) exit 2 ;; esac
mkdir -p .state out "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME"
state="$PWD/.state/board"
qmp="$PWD/.state/flash-qmp.sock"
rm -rf "$state"
mkdir -p "$state"
export ANDROID_SERIAL=emulator-5554
mkdir -p "$HOME/.android"
# Both emulator and adb use the same per-run key.
if [[ ! -s "$HOME/.android/adbkey" ]]; then
  adb keygen "$HOME/.android/adbkey"
fi
cp "$HOME/.android/adbkey" "$HOME/.android/adbkey.pub" "$ANDROID_USER_HOME/"
export ADB_VENDOR_KEYS="$HOME/.android/adbkey"
sudo chmod a+rw /dev/kvm
adb kill-server
adb start-server
cc -O2 -Wall -Wextra -Werror -fPIC -shared host/modem.c -ldl -o "$state/modem.so"
esp=$(find "$PWD/.cache/esp-emu" -type f -name esp-emu -print -quit)
test -x "$esp"
python3 host/board.py --emulator "$esp" --seed .cache/firmware/baseline.bin --state "$state" \
  >"out/$mode-board.log" 2>&1 &
board=$!
emu=
logcat=
snapshot_ready=false
app=org.espflash.integration

stop_emulator() {
  if [[ -n "$emu" ]]; then
    timeout 15 adb -s emulator-5554 emu kill >/dev/null 2>&1 || kill "$emu" 2>/dev/null || true
    local deadline=$((SECONDS + 45))
    while kill -0 "$emu" 2>/dev/null; do
      if (( SECONDS >= deadline )); then kill -KILL "$emu" 2>/dev/null || true; break; fi
      sleep 1
    done
    wait "$emu" 2>/dev/null || true
    emu=
  fi
}
cleanup() {
  rc=$?
  trap - EXIT
  if [[ "$mode" == test && -n "$emu" ]]; then
    mkdir -p .cache/lumina
    if timeout 120 adb exec-out run-as "$app" tar -cf - -C files/cache . > .cache/lumina/cache.tar.tmp; then
      if tar -tf .cache/lumina/cache.tar.tmp >/dev/null; then
        mv .cache/lumina/cache.tar.tmp .cache/lumina/cache.tar
      fi
    fi
    rm -f .cache/lumina/cache.tar.tmp
    mkdir -p out/android-traces
    timeout 60 adb exec-out run-as "$app" tar -cf - -C files/t . >out/android-traces.tar 2>out/android-traces/collection.log || true
    if tar -tf out/android-traces.tar >/dev/null 2>&1; then
      tar -xf out/android-traces.tar -C out/android-traces
    fi
    timeout 30 adb logcat -b all -d >out/android-logcat.log 2>&1 || true
    timeout 15 adb shell -T dumpsys usb >out/android-usb.log 2>&1 || true
    timeout 15 adb shell -T dumpsys package "$app" >out/android-package.log 2>&1 || true
    timeout 15 adb shell -T mount >out/android-mounts.log 2>&1 || true
  fi
  [[ -z "$logcat" ]] || kill "$logcat" 2>/dev/null || true
  if [[ "$rc" != 0 && -n "$emu" && "$mode" == prepare ]]; then
    timeout 15 adb logcat -d -t 500 >out/prepare-android-logcat.log 2>&1 || true
    timeout 15 adb shell -T mount >out/prepare-android-mounts.log 2>&1 || true
  fi
  stop_emulator
  if [[ "$mode" == prepare && "$rc" == 0 && "$snapshot_ready" == true ]]; then
    mkdir -p .cache/avd
    cp -a --sparse=always "$ANDROID_AVD_HOME/." .cache/avd/
    find .cache/avd -name "*.lock" -prune -exec rm -rf {} +
    echo "ready=true" >> "$GITHUB_OUTPUT"
  elif [[ "$mode" == prepare ]]; then
    echo "ready=false" >> "$GITHUB_OUTPUT"
  fi
  kill "$board" 2>/dev/null || true
  wait "$board" 2>/dev/null || true
  for log in esp-emulator.log uart.log uart-tx.bin uart-delivered.bin uart-trace.jsonl events.jsonl; do
    [[ ! -f "$state/$log" ]] || cp "$state/$log" "out/$mode-$log"
  done
  if [[ "$rc" != 0 ]]; then
    tail -n 100 "out/$mode-android-emulator.log" 2>/dev/null || true
    adb devices -l || true
  fi
  exit "$rc"
}
trap cleanup EXIT
for ((i=0;i<300;i++)); do
  [[ -e "$state/ready" ]] && break
  kill -0 "$board"
  sleep 0.1
done
test -e "$state/ready"

create_avd() {
  rm -rf "$ANDROID_AVD_HOME"
  mkdir -p "$ANDROID_AVD_HOME"
  echo no | avdmanager create avd --force -n esp32-flash \
    -k 'system-images;android-34;google_apis;x86_64' --path "$ANDROID_AVD_HOME/esp32-flash.avd"
  sed -i '/^disk.dataPartition.size=/d' "$ANDROID_AVD_HOME/esp32-flash.avd/config.ini"
  printf '\ndisk.dataPartition.size=12G\n' >> "$ANDROID_AVD_HOME/esp32-flash.avd/config.ini"
}
start_emulator() {
  export ANDROID_SERIAL=emulator-5554
  rm -f "$qmp"
  ESP32_SERIAL_TTY="$state/serial" ESP32_MODEM_SOCKET="$state/modem.sock" \
  LD_PRELOAD="$state/modem.so" \
  emulator -avd esp32-flash -port 5554 -no-window -no-audio -no-boot-anim -no-metrics \
    -no-snapshot-save -writable-system -partition-size 12288 -gpu swiftshader_indirect "$@" \
    -qemu -device qemu-xhci,id=flashusb \
    -chardev serial,id=flashuart,path="$state/serial" \
    -qmp unix:"$qmp",server=on,wait=off \
    >>"out/$mode-android-emulator.log" 2>&1 &
  emu=$!
}

boot() {
  local deadline=$((SECONDS + $1)) last=0 status= value= current_boot=
  local previous_boot="${2:-}"
  while (( SECONDS < deadline )); do
    kill -0 "$emu" && kill -0 "$board" || return 1
    status=$(timeout 5 adb get-state 2>&1 || true)
    if [[ "$status" == device ]]; then
      value=$(timeout 5 adb shell -T getprop sys.boot_completed 2>&1 || true)
      if [[ "$(printf '%s' "$value" | tr -d '\r\n')" == 1 ]]; then
        current_boot=$(timeout 5 adb shell -T cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r\n' || true)
        if [[ -z "$previous_boot" || ( -n "$current_boot" && "$current_boot" != "$previous_boot" ) ]]; then
          timeout 15 adb shell -T pm path android >/dev/null && return 0
        fi
      fi
    fi
    if (( SECONDS - last >= 15 )); then
      last=$SECONDS
      printf 'ADB %s: %s; boot=%s\n' "$ANDROID_SERIAL" "$status" "$value"
      adb devices -l
      if [[ "$status" != device && "$ANDROID_SERIAL" == emulator-5554 ]]; then
        timeout 5 adb connect 127.0.0.1:5555 || true
        if [[ "$(timeout 5 adb -s 127.0.0.1:5555 get-state 2>/dev/null || true)" == device ]]; then
          export ANDROID_SERIAL=127.0.0.1:5555
        fi
      fi
    fi
    sleep 2
  done
  return 124
}

wait_uid() {
  local expected="$1" deadline=$((SECONDS + 60)) uid=
  while (( SECONDS < deadline )); do
    uid=$(timeout 5 adb shell -T id -u 2>/dev/null | tr -d '\r\n' || true)
    [[ "$uid" != "$expected" ]] || return 0
    sleep 1
  done
  return 1
}

reboot_guest() {
  local previous_boot
  previous_boot=$(timeout 10 adb shell -T cat /proc/sys/kernel/random/boot_id | tr -d '\r\n')
  test -n "$previous_boot"
  timeout 30 adb reboot
  boot 360 "$previous_boot"
}

usb_feature() {
  timeout 15 adb shell -T pm list features | tr -d '\r' | grep -Fx 'feature:android.hardware.usb.host' >/dev/null
}

enable_usb_host() {
  if usb_feature; then return; fi
  echo "Configuring USB Host feature"
  adb root
  wait_uid 0
  adb disable-verity
  reboot_guest
  adb root
  wait_uid 0

  local remount_output
  remount_output=$(adb remount 2>&1) || {
    printf '%s\n' "$remount_output"
    return 1
  }
  printf '%s\n' "$remount_output"
  if grep -qiE 'reboot (your device|the device|for|to)|reboot.*required' <<< "$remount_output"; then
    reboot_guest
    adb root
    wait_uid 0
    adb remount
  fi

  local feature_path=/system/etc/permissions/esp32-flash-usb-host.xml
  adb push android/usb-host.xml "$feature_path"
  adb shell -T chmod 0644 "$feature_path"
  adb shell -T cat "$feature_path" | tr -d '\r' | cmp - android/usb-host.xml
  reboot_guest
  adb unroot
  wait_uid 2000
  usb_feature
}

if [[ "$mode" == test && -s .cache/avd/esp32-flash.avd/snapshots/clean_boot/snapshot.pb ]]; then
  cp -a --sparse=always .cache/avd/. "$ANDROID_AVD_HOME/"
  start_emulator -snapshot clean_boot
  if ! boot 120; then
    echo "Snapshot restore unavailable; starting clean AVD"
    stop_emulator
    adb disconnect 127.0.0.1:5555 || true
    create_avd
    start_emulator -no-snapshot-load
    boot 360
  fi
else
  create_avd
  start_emulator -no-snapshot-load
  boot 360
fi
echo "Android boot complete"
enable_usb_host
adb shell -T input keyevent 82
if [[ "$mode" == prepare ]]; then
  adb shell -T sync
  result=$(timeout 120 adb -s emulator-5554 emu avd snapshot save clean_boot 2>&1 || true)
  printf '%s\n' "$result" | tee out/prepare-snapshot.log
  if [[ "$result" == *OK* && "$result" != *KO* &&
        -s "$ANDROID_AVD_HOME/esp32-flash.avd/snapshots/clean_boot/snapshot.pb" ]]; then
    snapshot_ready=true
  fi
  exit 0
fi

echo "Attaching FTDI USB Serial"
python3 host/qmp.py "$qmp" 2>&1 | tee out/test-qmp.log
adb shell -T dumpsys usb >out/android-usb-before.log
adb shell -T getenforce >out/android-selinux.log
adb shell -T id >out/android-shell-identity.log
echo "Installing instrumentation APK"
adb install -r out/flash.apk
if [[ -s .cache/lumina/cache.tar ]]; then
  adb shell run-as "$app" mkdir -p files/cache
  adb shell -T run-as "$app" tar -xf - -C files/cache < .cache/lumina/cache.tar
fi
adb logcat -s ESP32Flash:I '*:S' &
logcat=$!
timeout 1500 adb shell am instrument -w -r -e bootstrap_sha "$BOOTSTRAP_SHA" \
  "$app/.Runner" | tee out/instrumentation.log
tr -d '\r' < out/instrumentation.log | grep -Fx 'INSTRUMENTATION_RESULT: result=PASS'
python3 host/verify.py "$state"
