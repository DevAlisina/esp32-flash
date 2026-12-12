import os
import pathlib
import pty
import subprocess
import sys
import tempfile
import termios
import unittest
from board import levels


class ResetCircuitTest(unittest.TestCase):
    def test_truth_table(self):
        self.assertEqual([levels(x) for x in range(4)],
                         [(True, True), (True, False),
                          (False, True), (True, True)])


class SerialTransportTest(unittest.TestCase):
    def test_binary_pty(self):
        with tempfile.TemporaryDirectory() as tmp:
            library = pathlib.Path(tmp) / "modem.so"
            source = pathlib.Path(__file__).with_name("modem.c")
            subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "-fPIC",
                            "-shared", str(source), "-ldl", "-o", str(library)],
                           check=True)
            master, slave = pty.openpty()
            try:
                env = dict(os.environ, LD_PRELOAD=str(library),
                           ESP32_SERIAL_TTY=os.ttyname(slave))
                script = """
import os, sys, termios
fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY)
attrs = termios.tcgetattr(fd)
attrs[0] |= termios.ICRNL | termios.IXON
attrs[1] |= termios.OPOST | termios.ONLCR
attrs[3] |= termios.ICANON | termios.ECHO
termios.tcsetattr(fd, termios.TCSANOW, attrs)
os.write(fd, bytes(range(256)))
os.close(fd)
"""
                subprocess.run([sys.executable, "-c", script, os.ttyname(slave)],
                               env=env, check=True, timeout=10)
                self.assertFalse(termios.tcgetattr(slave)[1] & termios.OPOST)
                os.set_blocking(master, False)
                received = bytearray()
                while len(received) < 256:
                    try:
                        received.extend(os.read(master, 256 - len(received)))
                    except BlockingIOError:
                        self.fail("Incomplete PTY output")
                self.assertEqual(received, bytes(range(256)))
            finally:
                os.close(master)
                os.close(slave)


if __name__ == "__main__":
    unittest.main()
