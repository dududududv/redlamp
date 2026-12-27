"""Read-only checks for the tiled little-endian Sony files in the race rehearsal."""
from collections import Counter
import csv
from pathlib import Path
import struct
import sys


def status(path):
    size = path.stat().st_size
    if size == 0:
        return "empty"
    with path.open("rb") as stream:
        def read(pos, count):
            if pos < 0 or pos + count > size or count > 65536:
                raise ValueError
            stream.seek(pos)
            return stream.read(count)

        def values(entry):
            dtype, count, offset = struct.unpack("<HII", entry[2:])
            fmt = {3: "H", 4: "I"}[dtype]
            length = struct.calcsize(fmt) * count
            data = entry[8:8 + length] if length <= 4 else read(offset, length)
            return struct.unpack("<" + str(count) + fmt, data)

        try:
            if read(0, 4) != b"II*\0":
                return "unknown header"
            queue = [struct.unpack("<I", read(4, 4))[0]]
            seen = set()
            while queue and len(seen) < 32:
                pos = queue.pop()
                if not pos or pos in seen:
                    continue
                seen.add(pos)
                n = struct.unpack("<H", read(pos, 2))[0]
                entries = read(pos + 2, n * 12 + 4)
                tags = {struct.unpack_from("<H", entries, i)[0]: entries[i:i + 12]
                        for i in range(0, n * 12, 12)}
                queue.append(struct.unpack_from("<I", entries, n * 12)[0])
                if 330 in tags:
                    queue.extend(values(tags[330]))
                if 324 not in tags or values(tags[258]) != (14,):
                    continue
                offsets, lengths = values(tags[324]), values(tags[325])
                width, height, tw, th = (values(tags[tag])[0] for tag in (256, 257, 322, 323))
                expected = ((width + tw - 1) // tw) * ((height + th - 1) // th)
                if len(offsets) != len(lengths) or len(lengths) != expected:
                    return "invalid tile count"
                if not all(a > 0 and b > 0 and a + b <= size for a, b in zip(offsets, lengths)):
                    return "tile past end"
                return "ok"
            return "unverified layout"
        except (ValueError, KeyError, struct.error, ZeroDivisionError, IndexError):
            return "unreadable directory"


def scan(folder):
    return [(x, status(x)) for x in sorted(folder.iterdir())
            if x.suffix.lower() == ".arw" and not x.is_symlink() and x.is_file()]


if __name__ == "__main__":
    writer = csv.writer(sys.stdout)
    writer.writerow(["folder", "file", "bytes", "status"])
    for arg in sys.argv[1:]:
        rows = scan(Path(arg))
        print(Path(arg).name, Counter(s for _, s in rows), file=sys.stderr)
        for path, result in rows:
            if result != "ok":
                writer.writerow([path.parent.name, path.name, path.stat().st_size, result])
