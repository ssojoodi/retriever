#!/usr/bin/python3
"""Test-only SFTP proxy for delayed replies and interrupted transfers."""
import pathlib
import struct
import subprocess
import sys
import time

PACKET_LENGTH = struct.Struct('>I')
PACKET_TYPE_OFFSET = PACKET_LENGTH.size
REQUEST_HEADER = struct.Struct('>BI')  # Type and request ID
FILE_OFFSET = struct.Struct('>Q')

CLOSE = 4
READ = 5
WRITE = 6
RENAME = 18
EXTENDED = 200

LATE_WRITE_OFFSET_BYTES = 1_150_000_000
EXPECTED_RESUMED_WRITE_OFFSET_BYTES = 32 * 1024
VERIFICATION_DELAY_SECONDS = 1
REPLY_DELAY_SECONDS = 2
HOLD_TIMEOUT_SECONDS = 10
MARKER_POLL_SECONDS = 0.02
CHILD_EXIT_TIMEOUT_SECONDS = 2


def read_write_offset(request):
    handle_length_offset = PACKET_TYPE_OFFSET + REQUEST_HEADER.size
    handle_length, = PACKET_LENGTH.unpack_from(request, handle_length_offset)
    offset_field = handle_length_offset + PACKET_LENGTH.size + handle_length
    offset, = FILE_OFFSET.unpack_from(request, offset_field)
    return offset


def packet(stream):
    header = stream.read(PACKET_LENGTH.size)
    if len(header) != PACKET_LENGTH.size:
        raise EOFError
    length = PACKET_LENGTH.unpack(header)[0]
    body = stream.read(length)
    if len(body) != length:
        raise EOFError
    return header + body


def forward(data, stream):
    stream.write(data)
    stream.flush()


def main():
    marker = pathlib.Path(sys.argv[1])
    child = subprocess.Popen(sys.argv[2:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    try:
        wrote = False
        while True:
            request = packet(sys.stdin.buffer)
            forward(request, child.stdin)
            response = packet(child.stdout)
            kind = request[PACKET_TYPE_OFFSET]
            if kind == WRITE:
                wrote = True
            mode = marker.read_text() if marker.exists() else ''
            late_write = False
            if mode == 'drop-write-late' and kind == WRITE:
                offset = read_write_offset(request)
                late_write = offset >= LATE_WRITE_OFFSET_BYTES
            if (mode == 'drop-write' and kind == WRITE) or late_write or (mode == 'drop-rename' and kind in (RENAME, EXTENDED)):
                marker.unlink()
                break
            if kind == READ and mode in ('drop-next-read', 'expect-resumed-read'):
                offset = read_write_offset(request)
                if mode == 'drop-next-read' and offset > 0:
                    marker.unlink()
                    break
                if mode == 'expect-resumed-read':
                    marker.unlink()
                    if offset == 0:
                        break
            # The interrupted write fixture has one 32 KiB chunk on the server.
            if mode == 'verify-resumed-write':
                if kind == READ:
                    time.sleep(VERIFICATION_DELAY_SECONDS)
                if kind == WRITE:
                    offset = read_write_offset(request)
                    if offset != EXPECTED_RESUMED_WRITE_OFFSET_BYTES:
                        raise AssertionError(f"First resumed write started at {offset}")
                    marker.unlink()
            if mode == 'delay-read' and kind == READ:
                marker.unlink()
                time.sleep(REPLY_DELAY_SECONDS)
            if (kind == READ and mode == 'hold-read') or (kind == CLOSE and wrote and mode == 'hold-close'):
                deadline = time.monotonic() + HOLD_TIMEOUT_SECONDS
                while marker.exists() and time.monotonic() < deadline:
                    time.sleep(MARKER_POLL_SECONDS)
            if kind == CLOSE and wrote:
                wrote = False
                if mode in ('delay', 'drop'):
                    marker.unlink()
                    if mode == 'delay':
                        time.sleep(REPLY_DELAY_SECONDS)
                    else:
                        break
            forward(response, sys.stdout.buffer)
    except (EOFError, BrokenPipeError):
        pass
    finally:
        child.terminate()
        try:
            child.wait(timeout=CHILD_EXIT_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


if __name__ == "__main__":
    main()
