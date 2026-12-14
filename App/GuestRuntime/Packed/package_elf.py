#!/usr/bin/env python3
"""Wrap the single relocation-free NEON function in a dependency-free ELF DSO."""

from pathlib import Path
import struct
import sys


HEADER = struct.Struct("<16sHHIQQQIHHHHHH")
PROGRAM = struct.Struct("<II6Q")
SECTION = struct.Struct("<II4QII2Q")
SYMBOL = struct.Struct("<IBBHQQ")
DYNAMIC = struct.Struct("<QQ")
ELF_IDENT = b"\x7fELF\x02\x01\x01" + bytes(9)
NAME = b"steaming_pack_xrgb8888_bgr888"
SONAME = b"libsteaming-packed-bgr.so"
AARCH64 = 183
PAGE = 65536


def align(position, boundary):
    return (position + boundary - 1) & -boundary


def text_from_object(data):
    ident, kind, machine, version, _, _, offset, flags, size, _, _, entry_size, count, string_index = HEADER.unpack_from(data)
    if (ident, kind, machine, version, flags, size, entry_size) != (ELF_IDENT, 1, AARCH64, 1, 0, HEADER.size, SECTION.size):
        raise ValueError("Expected a plain little-endian AArch64 relocatable object")
    if not 0 < string_index < count or offset + count * entry_size > len(data):
        raise ValueError("Invalid input section table")
    sections = [SECTION.unpack_from(data, offset + index * entry_size) for index in range(count)]

    def contents(section):
        start, length = section[4:6]
        if start + length > len(data):
            raise ValueError("Input section is truncated")
        return data[start:start + length]

    strings = contents(sections[string_index])
    named = {strings[item[0]:strings.index(0, item[0])]: (index, item) for index, item in enumerate(sections)}
    for name, (_, item) in named.items():
        if item[5] and (item[1] in (4, 9) or (item[2] & 2 and name != b".text")):
            raise ValueError("The encoder must have no relocations or other allocated sections")

    index, text = named[b".text"]
    _, symbols = named[b".symtab"]
    symbol_names = contents(sections[symbols[6]])
    globals_ = []
    for item in SYMBOL.iter_unpack(contents(symbols)):
        if item[1] >> 4:
            name = symbol_names[item[0]:symbol_names.index(0, item[0])]
            globals_.append((name, *item[1:]))
    if globals_ != [(NAME, 0x12, 0, index, 0, text[5])] or not text[5] or text[2] != 6:
        raise ValueError("Expected one exported function occupying the RX text section")
    return contents(text)


def shared_object(code):
    strings = b"\0" + NAME + b"\0" + SONAME + b"\0"
    section_names = b"\0.text\0.dynstr\0.dynsym\0.hash\0.dynamic\0.shstrtab\0"
    code_offset = align(HEADER.size + 4 * PROGRAM.size, 16)
    strings_offset = code_offset + len(code)
    symbols_offset = align(strings_offset + len(strings), 8)
    symbols = bytes(SYMBOL.size) + SYMBOL.pack(1, 0x12, 0, 1, code_offset, len(code))
    hash_offset = symbols_offset + len(symbols)
    table = struct.pack("<5I", 1, 2, 1, 0, 0)
    read_end = hash_offset + len(table)
    dynamic_offset = align(read_end, PAGE)
    dynamic = b"".join(DYNAMIC.pack(tag, value) for tag, value in (
        (4, hash_offset), (5, strings_offset), (6, symbols_offset), (10, len(strings)),
        (11, SYMBOL.size), (14, len(NAME) + 2), (0, 0),
    ))
    section_strings_offset = dynamic_offset + len(dynamic)
    section_offset = align(section_strings_offset + len(section_names), 8)
    image = bytearray(section_offset + 7 * SECTION.size)

    HEADER.pack_into(image, 0, ELF_IDENT, 3, AARCH64, 1, 0, HEADER.size, section_offset, 0,
                     HEADER.size, PROGRAM.size, 4, SECTION.size, 7, 6)
    for index, (kind, flags, offset, length, alignment) in enumerate((
        (1, 5, 0, read_end, PAGE), (1, 6, dynamic_offset, len(dynamic), PAGE),
        (2, 6, dynamic_offset, len(dynamic), 8), (0x6474E551, 6, 0, 0, 16),
    )):
        PROGRAM.pack_into(image, HEADER.size + index * PROGRAM.size,
                          kind, flags, offset, offset, offset, length, length, alignment)

    for offset, payload in ((code_offset, code), (strings_offset, strings), (symbols_offset, symbols),
                            (hash_offset, table), (dynamic_offset, dynamic), (section_strings_offset, section_names)):
        image[offset:offset + len(payload)] = payload

    for index, (name, kind, flags, offset, length, link, info, alignment, item_size) in enumerate((
        (b".text", 1, 6, code_offset, len(code), 0, 0, 16, 0),
        (b".dynstr", 3, 2, strings_offset, len(strings), 0, 0, 1, 0),
        (b".dynsym", 11, 2, symbols_offset, len(symbols), 2, 1, 8, SYMBOL.size),
        (b".hash", 5, 2, hash_offset, len(table), 3, 0, 4, 4),
        (b".dynamic", 6, 3, dynamic_offset, len(dynamic), 2, 0, 8, DYNAMIC.size),
        (b".shstrtab", 3, 0, section_strings_offset, len(section_names), 0, 0, 1, 0),
    ), 1):
        SECTION.pack_into(image, section_offset + index * SECTION.size, section_names.index(name),
                          kind, flags, offset if flags else 0, offset, length, link, info, alignment, item_size)
    return image


if __name__ == "__main__":
    source, output = map(Path, sys.argv[1:3])
    if sys.argv[3:] == ["--frame-equality"]:
        NAME = b"steaming_frames_equal"
        SONAME = b"libsteaming-frame-equal.so"
    elif sys.argv[3:] == ["--shared-frame"]:
        NAME = b"steaming_shared_frame"
        SONAME = b"libsteaming-shared-frame.so"
    elif sys.argv[3:]:
        raise SystemExit("Unknown display helper")
    output.write_bytes(shared_object(text_from_object(source.read_bytes())))
