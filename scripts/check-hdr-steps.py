#!/usr/bin/env python3
"""Read Redlamp's six-step RAW regression PNGs independently of Core Graphics."""
import argparse
import struct
import zlib
from pathlib import Path


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def paeth(a, b, c):
    p = a + b - c
    return min((a, b, c), key=lambda value: abs(value - p))


def samples(path):
    require(path.stat().st_size < 2**20, "expected a small test fixture")
    data = path.read_bytes()
    require(data[:8] == b"\x89PNG\r\n\x1a\n", "PNG signature")
    pos = 8
    chunks = {}
    while pos < len(data):
        length, name = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        crc, = struct.unpack_from(">I", data, end)
        require(zlib.crc32(data[pos + 4:end]) == crc, "chunk checksum")
        chunks.setdefault(name, []).append(data[pos + 8:end])
        pos = end + 4
    require(chunks[b"cICP"] == [bytes([9, 16, 0, 1])], "expected full-range BT.2020 PQ RGB")
    require(b"sRGB" not in chunks and b"iCCP" in chunks, "unexpected color profile")
    w, h, bits, kind, compression, filters, interlace = struct.unpack(">IIBBBBB", chunks[b"IHDR"][0])
    require((w, h) in ((384, 128), (192, 64)), "expected the full or half-size staircase")
    require((bits, kind, compression, filters, interlace) == (16, 2, 0, 0, 0), "expected RGB16")
    stride = w * 6
    decoder = zlib.decompressobj()
    raw = decoder.decompress(b"".join(chunks[b"IDAT"]), (stride + 1) * h + 1)
    require(decoder.eof and len(raw) == (stride + 1) * h, "scanline length")
    prev = bytearray(stride)
    for y in range(h // 2 + 1):
        offset = y * (stride + 1)
        mode = raw[offset]
        row = bytearray(raw[offset + 1:offset + 1 + stride])
        for i in range(stride):
            a = row[i - 6] if i >= 6 else 0
            b = prev[i]
            c = prev[i - 6] if i >= 6 else 0
            predictor = (0, a, b, (a + b) // 2, paeth(a, b, c))[mode]
            row[i] = (row[i] + predictor) & 255
        prev = row
    return [struct.unpack_from(">HHH", prev, (2 * i + 1) * w // 12 * 6) for i in range(6)]


def nits(code):
    x = (code / 65535) ** (32 / 2523)
    return 10000 * (max(0, x - 3424 / 4096) / (2413 / 128 - 2392 / 128 * x)) ** (16384 / 2610)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="REDLAMP_HDR_TEST_OUTPUT directory")
    args = parser.parse_args()
    results = []
    for width in [384, 192]:
        pixels = samples(args.directory / f"steps-{width}.png")
        values = [sum(nits(c) * k for c, k in zip(pixel, (0.2627, 0.6780, 0.0593))) for pixel in pixels]
        print(width, "RGB16 BT.2100 PQ, cd/m²", [round(x, 2) for x in values])
        require(values[0] < 203 < values[-3] < values[-2] < values[-1] <= 813, "lost highlight steps")
        results.append(values)
    require(max(abs(a - b) for a, b in zip(*results)) < 1.5, "inconsistent downscaling")
