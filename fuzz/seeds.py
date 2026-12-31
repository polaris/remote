#!/usr/bin/env python3
"""Writes the seeds of the fuzzers into corpus/: msgpack-rpc messages of every kind that a
connection receives, so that the fuzzers start from valid messages rather than from nothing.

Run it from any directory after changing the messages below:

    python3 fuzz/seeds.py
"""

import pathlib
import struct


def pack(value) -> bytes:
    """Packs value as msgpack, in the shortest form, as msgpack-c does."""
    if value is None:
        return b'\xc0'
    if value is False:
        return b'\xc2'
    if value is True:
        return b'\xc3'
    if isinstance(value, int):
        if 0 <= value <= 0x7f:
            return bytes([value])
        if -32 <= value < 0:
            return struct.pack('b', value)
        if value > 0:
            for marker, fmt, top in ((0xcc, '>B', 0xff), (0xcd, '>H', 0xffff), (0xce, '>I', 0xffffffff)):
                if value <= top:
                    return bytes([marker]) + struct.pack(fmt, value)
            return b'\xcf' + struct.pack('>Q', value)
        for marker, fmt, bottom in ((0xd0, '>b', -0x80), (0xd1, '>h', -0x8000), (0xd2, '>i', -0x80000000)):
            if value >= bottom:
                return bytes([marker]) + struct.pack(fmt, value)
        return b'\xd3' + struct.pack('>q', value)
    if isinstance(value, float):
        return b'\xcb' + struct.pack('>d', value)
    if isinstance(value, str):
        data = value.encode()
        if len(data) <= 31:
            return bytes([0xa0 | len(data)]) + data
        return b'\xd9' + bytes([len(data)]) + data
    if isinstance(value, bytes):
        return b'\xc4' + bytes([len(value)]) + value
    if isinstance(value, list):
        return bytes([0x90 | len(value)]) + b''.join(pack(item) for item in value)
    if isinstance(value, dict):
        return bytes([0x80 | len(value)]) + b''.join(pack(k) + pack(v) for k, v in value.items())
    raise TypeError(f'cannot pack {value!r}')


# Error codes of remote::error.
UNKNOWN_PROCEDURE = 4
SHUTTING_DOWN = 11

MESSAGES = {
    'request': [0, 1, 'add', [1, 2]],
    'request_without_params': [0, 2, 'remote.procedures', []],
    'request_with_struct': [0, 3, 'kv.put', ['greeting', {'text': 'hello', 'tags': ['a', 'b'], 'score': 1.5,
                                                          'urgent': True, 'reply_to': None}]],
    'request_with_limits': [0, 0xffffffff, 'convert', [-1, -200, 0x1ffffffff, -0x1ffffffff, b'\x00\x01\x02']],
    'response': [1, 1, None, 3],
    'error_response': [1, 2, [UNKNOWN_PROCEDURE, "unknown procedure 'sub'"], None],
    'error_response_refused': [1, 3, [SHUTTING_DOWN, 'shutting down'], None],
    'error_response_from_elsewhere': [1, 4, 'failed', None],
    'error_response_of_any_shape': [1, 5, {'code': -32601, 'message': 'not found'}, None],
    'notification': [2, 'log', ['hello']],
    'cancel': [2, 'remote.cancel', [1]],
    'credit': [2, 'remote.credit', [7, 16]],
    'item': [2, 'remote.item', [7, 'line']],
}


def concat(*names) -> bytes:
    return b''.join(pack(MESSAGES[name]) for name in names)


# A receive seed starts with the size of the pipe less one, then the limits; see fuzz_receive.cpp.
DEFAULT_LIMITS = 0x0f
SMALL_LIMITS = 0x00

RECEIVE = {
    # Every kind of message, through a pipe that holds 256 bytes.
    'all_kinds': bytes([0xff, DEFAULT_LIMITS]) + concat(*MESSAGES),
    # A call and its response, one byte at a time.
    'one_byte_at_a_time': bytes([0x00, DEFAULT_LIMITS]) + concat('request', 'response'),
    # A stream: the request, the credit, items and the response that ends it.
    'stream': bytes([0x0f, DEFAULT_LIMITS]) + pack([0, 7, 'lines', [3]]) + concat('credit')
              + pack([2, 'remote.item', [7, 'one']]) + pack([2, 'remote.item', [7, 'two']]) + pack([1, 7, None, None]),
    # Messages beyond limits of 16 bytes and 4 elements.
    'beyond_small_limits': bytes([0x06, SMALL_LIMITS]) + concat('request_with_struct'),
}


def main():
    corpus = pathlib.Path(__file__).resolve().parent / 'corpus'
    for harness, seeds in (('parse_message', {name: pack(m) for name, m in MESSAGES.items()}), ('receive', RECEIVE)):
        directory = corpus / harness
        directory.mkdir(parents=True, exist_ok=True)
        for old in directory.iterdir():
            old.unlink()
        for name, data in seeds.items():
            (directory / name).write_bytes(data)


if __name__ == '__main__':
    main()
