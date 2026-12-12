import json
import pathlib
import sys
import time

state = pathlib.Path(sys.argv[1])
deadline = time.monotonic() + 60
while time.monotonic() < deadline:
    events = [json.loads(line) for line in (state / "events.jsonl").read_text().splitlines()]
    modes = [e["mode"] for e in events if e["event"] == "boot"]
    uart = (state / "uart.log").read_bytes()
    if (modes and modes[0] == "normal" and "download" in modes
            and modes[-1] == "normal"
            and b"ESP32_BASELINE" in uart and b"ESP32_FLASH_OK" in uart):
        print("Flash, automatic reset and firmware boot verified")
        break
    time.sleep(1)
else:
    raise SystemExit("Missing baseline, download transition or flashed firmware boot")
