#!/usr/bin/env python3
import argparse
import json
import os
import pathlib
import select
import signal
import socket
import subprocess
import time
import termios
import tty

FLASH_SIZE = 4 * 1024 * 1024
UART = ("127.0.0.1", 18080)
CONTROL = ("127.0.0.1", 18081)
EN_RELEASE_DELAY = 0.015
QUEUE_LIMIT = 256 * 1024


def connect(address, process, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"ESP emulator exited: {process.returncode}")
        try:
            return socket.create_connection(address, timeout=1)
        except OSError:
            time.sleep(0.1)
    raise TimeoutError(f"Socket not ready: {address}")


def levels(flags):
    dtr, rts = bool(flags & 1), bool(flags & 2)
    return not (rts and not dtr), not (dtr and not rts)


class Board:
    def __init__(self, args):
        self.args = args
        self.directory = pathlib.Path(args.state).resolve()
        self.directory.mkdir(parents=True, exist_ok=True)
        self.flash = self.directory / "flash.bin"
        seed = pathlib.Path(args.seed).read_bytes()
        if len(seed) > FLASH_SIZE:
            raise ValueError("Seed exceeds flash capacity")
        self.flash.write_bytes(seed + b"\xff" * (FLASH_SIZE - len(seed)))
        self.master, self.slave = os.openpty()
        tty.setraw(self.slave)
        os.set_blocking(self.master, False)
        self.pending = bytearray()
        self.to_chip = bytearray()
        self.tty_path = self.directory / "serial"
        self.tty_path.unlink(missing_ok=True)
        self.tty_path.symlink_to(os.ttyname(self.slave))
        self.modem_path = self.directory / "modem.sock"
        self.modem_path.unlink(missing_ok=True)
        self.modem = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.modem.bind(str(self.modem_path))
        self.log = (self.directory / "esp-emulator.log").open("ab", buffering=0)
        self.uart_log = (self.directory / "uart.log").open("ab", buffering=0)
        self.events = (self.directory / "events.jsonl").open("a", buffering=1)
        self.tx_log = (self.directory / "uart-tx.bin").open("ab", buffering=0)
        self.delivered_log = (self.directory / "uart-delivered.bin").open("ab", buffering=0)
        self.trace = (self.directory / "uart-trace.jsonl").open("a", buffering=1)
        self.started = time.monotonic()
        self.process = self.uart = None
        self.flags = 0
        self.held = False
        self.release_at = None
        self.mode = None

    def event(self, kind, **fields):
        self.events.write(json.dumps({"event": kind, "t": time.monotonic() - self.started, **fields}) + "\n")

    def traffic(self, direction, data):
        self.trace.write(json.dumps({"t": time.monotonic() - self.started,
                                     "mode": self.mode, "direction": direction,
                                     "size": len(data), "hex": data.hex()}) + "\n")

    def control(self, command):
        with connect(CONTROL, self.process) as conn:
            conn.settimeout(15)
            conn.sendall((command + "\n").encode())
            conn.shutdown(socket.SHUT_WR)
            with conn.makefile("rb") as stream:
                response = stream.readline().decode().strip()
            if not response.startswith("ok"):
                raise RuntimeError(f"Control {command}: {response}")

    def stop_chip(self):
        if self.uart is not None:
            self.uart.close()
            self.uart = None
        if self.process is not None:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
            self.process = None

    def boot(self, mode):
        self.stop_chip()
        strap = "0x02" if mode == "download" else "0x08"
        self.process = subprocess.Popen([
            self.args.emulator, "--chip", "esp32c3", "--firmware", str(self.flash),
            "--strap-mode", strap, "--uart-tcp", f"{UART[0]}:{UART[1]}",
            "--control-tcp", f"{CONTROL[0]}:{CONTROL[1]}",
        ], stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.uart = connect(UART, self.process)
        self.uart.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.uart.setblocking(False)
        self.control("ping")
        self.mode = mode
        self.event("boot", mode=mode)

    def update_lines(self, flags):
        self.flags = flags
        en, boot = levels(flags)
        self.event("lines", dtr=bool(flags & 1), rts=bool(flags & 2),
                   en=int(en), boot=int(boot))
        if not en:
            self.release_at = None
            if not self.held:
                self.control("en low")
                self.event("reset-flush", to_host=len(self.pending), to_chip=len(self.to_chip))
                self.pending.clear()
                self.to_chip.clear()
                termios.tcflush(self.slave, termios.TCIOFLUSH)
                self.held = True
                self.event("reset-held")
        elif self.held and self.release_at is None:
            self.release_at = time.monotonic() + EN_RELEASE_DELAY

    def release_reset(self):
        en, boot = levels(self.flags)
        if not en:
            return
        snapshot = self.directory / "flash-next.bin"
        self.control(f"read-region 0 {FLASH_SIZE} {snapshot}")
        if snapshot.stat().st_size != FLASH_SIZE:
            raise RuntimeError("Incomplete flash snapshot")
        self.stop_chip()
        snapshot.replace(self.flash)
        self.held = False
        self.release_at = None
        self.boot("normal" if boot else "download")

    def run(self):
        self.boot("normal")
        (self.directory / "ready").touch()
        while True:
            if self.process.poll() is not None:
                raise RuntimeError(f"ESP emulator exited: {self.process.returncode}")
            if self.release_at is not None and time.monotonic() >= self.release_at:
                self.release_reset()
            readers = [self.modem]
            if len(self.to_chip) < QUEUE_LIMIT:
                readers.append(self.master)
            if self.held or len(self.pending) < QUEUE_LIMIT:
                readers.append(self.uart)
            writers = []
            if not self.held:
                if self.pending:
                    writers.append(self.master)
                if self.to_chip:
                    writers.append(self.uart)
            ready, writable, _ = select.select(readers, writers, [], 0.01)
            if self.modem in ready:
                self.update_lines(self.modem.recv(1)[0])
            if self.master in ready:
                try:
                    data = os.read(self.master, min(65536, QUEUE_LIMIT - len(self.to_chip)))
                except BlockingIOError:
                    data = b""
                if data:
                    self.traffic("usb-to-bridge" if not self.held else "usb-during-reset", data)
                    if not self.held:
                        self.to_chip.extend(data)
            if self.uart in ready:
                try:
                    data = self.uart.recv(65536 if self.held else
                                          min(65536, QUEUE_LIMIT - len(self.pending)))
                except BlockingIOError:
                    data = None
                if data == b"":
                    raise RuntimeError("UART disconnected")
                if data:
                    self.uart_log.write(data)
                    self.traffic("chip-to-bridge", data)
                    if not self.held:
                        self.pending.extend(data)
            if self.uart in writable and self.to_chip and not self.held:
                try:
                    count = self.uart.send(self.to_chip)
                    data = bytes(self.to_chip[:count])
                    self.tx_log.write(data)
                    self.traffic("bridge-to-chip", data)
                    del self.to_chip[:count]
                except BlockingIOError:
                    pass
            if self.master in writable and self.pending and not self.held:
                try:
                    count = os.write(self.master, self.pending)
                    data = bytes(self.pending[:count])
                    self.delivered_log.write(data)
                    self.traffic("bridge-to-usb", data)
                    del self.pending[:count]
                except BlockingIOError:
                    pass

    def close(self):
        self.stop_chip()
        self.modem.close()
        os.close(self.master)
        os.close(self.slave)
        self.log.close()
        self.uart_log.close()
        self.events.close()
        self.tx_log.close()
        self.delivered_log.close()
        self.trace.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--emulator", required=True)
    parser.add_argument("--seed", required=True)
    parser.add_argument("--state", required=True)
    args = parser.parse_args()
    board = Board(args)
    def terminate(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, terminate)
    try:
        board.run()
    except KeyboardInterrupt:
        pass
    finally:
        board.close()


if __name__ == "__main__":
    main()
