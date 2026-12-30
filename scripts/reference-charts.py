"""Generate metadata-free RGB test charts for reference and lighting-group QA."""

from pathlib import Path
from struct import pack
import sys
import zlib


def chunk(kind, data):
    return pack(">I", len(data)) + kind + data + pack(">I", zlib.crc32(kind + data))


def chart(path, gain, tint, contrast):
    width, height = 1024, 384
    rows = bytearray()
    for band in range(4):
        row = bytearray([0])
        for x in range(width):
            tone = 119 + (x / (width - 1) - 0.5) * contrast
            for channel, offset in enumerate((tint, 0, -tint)):
                patch = 19 if band == channel else 0
                row.append(min(255, max(0, round(gain * (tone + offset + patch)))))
        rows.extend(row * (height // 4))
    header = pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
                     + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


if __name__ == "__main__":
    root = Path(sys.argv[1])
    root.mkdir(parents=True, exist_ok=False)
    for index, parameters in enumerate([(1, 19, 125), (1.12, 25, 165), (0.32, 18, 115),
                                        (1, -24, 150), (0.97, -23, 150)]):
        chart(root / f"{index}.png", *parameters)
