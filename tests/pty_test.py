"""Build the C broker in a temp directory and exercise real Unix PTYs."""
import contextlib
import os
import selectors
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def frame(kind, data=b''):
    return kind + struct.pack('!I', len(data)) + data


class Terminal:
    def __init__(self, executable, code):
        self.process = subprocess.Popen(
            [executable, '24', '80', '--', sys.executable, '-c', code],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.buffer = bytearray()

    def get(self, deadline):
        while True:
            if len(self.buffer) >= 5:
                kind, length = struct.unpack_from('!cI', self.buffer)
                if len(self.buffer) >= 5 + length:
                    data = bytes(self.buffer[5:5 + length])
                    del self.buffer[:5 + length]
                    return kind, data
            remaining = max(0.0, deadline - time.monotonic())
            if not self.selector.select(remaining):
                raise AssertionError('broker output timed out')
            chunk = os.read(self.process.stdout.fileno(), 32768)
            if not chunk:
                raise AssertionError('broker closed output before final frame')
            self.buffer.extend(chunk)

    def until(self, needle):
        data = bytearray()
        deadline = time.monotonic() + 4
        while needle not in data:
            kind, body = self.get(deadline)
            if kind != b'O':
                raise AssertionError(f'expected {needle!r}, got {kind!r} frame {body!r} after {data!r}')
            data.extend(body)
        return data

    def finish(self):
        data = bytearray()
        errors = []
        deadline = time.monotonic() + 5
        while True:
            kind, body = self.get(deadline)
            if kind == b'X':
                actual = self.process.wait(timeout=2)
                if actual:
                    raise AssertionError(f'broker exit {actual}: {self.process.stderr.read()!r}')
                return struct.unpack('!I', body)[0], bytes(data), errors
            if kind == b'O':
                data.extend(body)
            elif kind == b'E':
                errors.append(body)
            else:
                raise AssertionError(f'unexpected frame {kind!r}')

    def write(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def close(self):
        self.selector.close()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        for pipe in (self.process.stdin, self.process.stdout, self.process.stderr):
            pipe.close()


class PtyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory(prefix='orca-pty-')
        cls.addClassCleanup(directory.cleanup)
        cls.executable = str(Path(directory.name) / 'broker')
        subprocess.run([os.environ.get('CC', 'cc'), '-std=c17', '-Wall', '-Wextra', '-Werror', '-O2',
                        str(ROOT / 'android/native/pty_broker.c'), '-o', cls.executable], check=True)

    @contextlib.contextmanager
    def terminal(self, code):
        tty = Terminal(self.executable, code)
        try:
            yield tty
        finally:
            tty.close()

    def test_binary_input_output_resize_and_status(self):
        with self.terminal('''
import os, signal, tty
assert all(os.isatty(fd) for fd in range(3))
assert os.tcgetpgrp(0) == os.getpgrp()
assert os.get_terminal_size() == (80, 24)
tty.setraw(0)
def resize(*_):
    size = os.get_terminal_size()
    os.write(1, f'SIZE={size.lines}x{size.columns}\\n'.encode())
signal.signal(signal.SIGWINCH, resize)
os.write(1, b'READY\\n')
assert os.read(0, 1) == b'\\xff'
os.write(1, b'PAYLOAD=\\xff\\n')
raise SystemExit(7)
''') as tty:
            tty.until(b'READY\n')
            packet = frame(b'R', struct.pack('!HH', 33, 120))
            for byte in packet:
                tty.write(bytes([byte]))
            tty.until(b'SIZE=33x120\n')
            tty.write(frame(b'I', b'\xff'))
            self.assertEqual(tty.finish(), (7, b'PAYLOAD=\xff\n', []))

    def test_ctrl_c_reaches_foreground_process(self):
        with self.terminal('''
import os, signal, sys
signal.signal(signal.SIGINT, lambda *_: sys.exit(42))
os.write(1, b'READY\\n')
signal.pause()
''') as tty:
            tty.until(b'READY\r\n')
            tty.write(frame(b'I', b'\x03'))
            self.assertEqual(tty.finish()[0], 42)

    def test_stop_escalates_when_term_is_ignored(self):
        with self.terminal('''
import os, signal
signal.signal(signal.SIGTERM, signal.SIG_IGN)
os.write(1, b'READY\\n')
while True: signal.pause()
''') as tty:
            tty.until(b'READY\r\n')
            tty.write(frame(b'Q'))
            self.assertEqual(tty.finish(), (137, b'', []))

    def test_sigterm_to_broker_stops_child(self):
        with self.terminal('''
import os, signal
os.write(1, b'READY\\n')
signal.pause()
''') as tty:
            tty.until(b'READY\r\n')
            tty.process.terminate()
            self.assertEqual(tty.finish(), (143, b'', []))

    def test_binary_output_larger_than_single_frame(self):
        with self.terminal('''
import os, tty
tty.setraw(0)
blob = memoryview(bytes(range(256)) * 1024)
while blob:
    blob = blob[os.write(1, blob):]
''') as tty:
            self.assertEqual(tty.finish(), (0, bytes(range(256)) * 1024, []))

    def test_invalid_length_and_disconnect_stop_the_child(self):
        for bad_frame in (True, False):
            with self.subTest(bad_frame=bad_frame), self.terminal('''
import os, signal
os.write(1, b'READY\\n')
signal.pause()
''') as tty:
                tty.until(b'READY\r\n')
                if bad_frame:
                    tty.write(struct.pack('!cI', b'I', 0xffffffff))
                else:
                    tty.process.stdin.close()
                code, _, errors = tty.finish()
                self.assertEqual(code, 143)
                self.assertEqual(errors, [b'invalid PTY input frame'] if bad_frame else [])


if __name__ == '__main__':
    unittest.main()
