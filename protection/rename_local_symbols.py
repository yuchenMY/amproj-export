"""Rename only unshared local nlist strings in a thin arm64 Mach-O dylib."""

from bisect import bisect_left
from collections import Counter
import argparse
import hashlib
import json
from pathlib import Path
import secrets
import string
import struct


def rename_local_symbols(original):
    if struct.unpack_from('<III', original)[:2] != (0xfeedfacf, 0x0100000c):
        raise ValueError('Expected thin ARM64 Mach-O')
    command_count, command_size = struct.unpack_from('<II', original, 16)
    cursor = 32
    table = None
    for _ in range(command_count):
        kind, length = struct.unpack_from('<II', original, cursor)
        if length < 8 or cursor + length > 32 + command_size:
            raise ValueError('Invalid Mach-O load commands')
        if kind == 2:
            if table is not None or length != 24:
                raise ValueError('Invalid LC_SYMTAB')
            table = struct.unpack_from('<4I', original, cursor + 8)
        cursor += length
    if table is None or cursor != 32 + command_size:
        raise ValueError('Missing or malformed symbol table')
    offsets, count, strings, size = table
    end = strings + size
    if offsets + count * 16 > strings or end > len(original):
        raise ValueError('Invalid symbol string table bounds')
    entries = []
    for index in range(count):
        name, kind, section, _, _ = struct.unpack_from('<IBBHQ', original, offsets + index * 16)
        if not name:
            continue
        absolute = strings + name
        if absolute >= end:
            raise ValueError('Symbol name outside string table')
        stop = original.index(b'\0', absolute, end)
        entries.append((absolute, stop, kind, section))
    starts = sorted({start for start, _, _, _ in entries})
    counts = Counter(start for start, _, _, _ in entries)
    names = {original[start:stop] for start, stop, _, _ in entries}
    last_stop = strings
    output = bytearray(original)
    mapping = []
    for start, stop, kind, section in sorted(entries):
        overlaps_previous = start < last_stop
        last_stop = max(last_stop, stop)
        next_index = bisect_left(starts, start + 1)
        overlaps_next = next_index < len(starts) and starts[next_index] < stop
        if kind != 0x0e or not section or counts[start] != 1 or stop - start < 8 or overlaps_previous or overlaps_next:
            continue
        before = original[start:stop]
        while True:
            after = ('_' + ''.join(secrets.choice(string.ascii_letters) for _ in range(len(before) - 1))).encode()
            if after not in names:
                names.add(after)
                break
        output[start:stop] = after
        mapping.append({'start': start, 'end': stop, 'old': before.decode('utf8', 'backslashreplace'), 'new': after.decode()})
    cursor = 0
    for item in mapping:
        if output[cursor:item['start']] != original[cursor:item['start']]:
            raise RuntimeError('Bytes outside a local name changed')
        cursor = item['end']
    if output[cursor:] != original[cursor:]:
        raise RuntimeError('Bytes outside a local name changed')
    return bytes(output), mapping


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('private_map', type=Path)
    args = parser.parse_args()
    original = args.input.read_bytes()
    output, mapping = rename_local_symbols(original)
    if args.private_map.exists() or args.output.exists():
        raise FileExistsError('Output and symbol map must use new paths')
    report = {'count': len(mapping), 'sha256': hashlib.sha256(output).hexdigest(), 'symbols': mapping}
    args.private_map.write_text(json.dumps(report, indent=2), encoding='utf8')
    args.output.write_bytes(output)
    print(f'{args.output.name}: {len(mapping)} local names; sha256={report["sha256"]}')


if __name__ == '__main__':
    main()
