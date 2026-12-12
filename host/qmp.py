#!/usr/bin/env python3
import json
import socket
import sys
import time


def receive(stream):
    line = stream.readline()
    if not line:
        raise RuntimeError("QMP disconnected")
    message = json.loads(line)
    print(json.dumps(message), flush=True)
    return message


def command(stream, name, arguments=None):
    request = {"execute": name, "id": name}
    if arguments is not None:
        request["arguments"] = arguments
    print(json.dumps(request), flush=True)
    stream.write((json.dumps(request) + "\n").encode())
    stream.flush()
    while True:
        message = receive(stream)
        if message.get("id") == name:
            if "error" in message:
                raise RuntimeError(message["error"])
            return message.get("return")


def attach(path):
    deadline = time.monotonic() + 30
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        while True:
            try:
                connection.connect(path)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.25)
        connection.settimeout(30)
        with connection.makefile("rwb") as stream:
            greeting = receive(stream)
            if "QMP" not in greeting:
                raise RuntimeError("Missing QMP greeting")
            command(stream, "qmp_capabilities")
            command(stream, "device_add", {
                "driver": "usb-serial",
                "id": "flashserial",
                "bus": "flashusb.0",
                "chardev": "flashuart",
            })
            command(stream, "human-monitor-command", {"command-line": "info usb"})


if __name__ == "__main__":
    attach(sys.argv[1])
