"""APFS-only inputs for the isolated whole-window library stress run."""
from collections import Counter
import ctypes
import hashlib
from pathlib import Path
import os
from random import Random
import shutil
import sys

from race_inputs import status


def sources(root):
    seen = set()
    for path in sorted(root.rglob('*')):
        if path.suffix.lower() != '.arw' or path.is_symlink() or not path.is_file():
            continue
        if not path.resolve().is_relative_to(root) or status(path) != 'ok':
            continue
        with path.open('rb') as f:
            h = hashlib.sha256()
            while chunk := f.read(1024 * 1024):
                h.update(chunk)
        if h.digest() not in seen:
            seen.add(h.digest())
            yield path


def main(root, out, count):
    if not out.is_dir() or any(out.iterdir()) or not 0 < count <= 100000:
        raise ValueError('expected an empty scratch folder and 1–100000 items')
    files = list(sources(root))
    if not files:
        raise ValueError('no tiled ARWs')
    if len(files) < 26 or count < 100:
        raise ValueError('need at least 26 different RAWs and 100 copies')
    Random(94).shuffle(files)
    files = files[:count]
    print('inputs', len(files), 'unique SHA-256,', count-len(files), 'repeats, by month',
          sorted(Counter(f.parent.name[:7] for f in files).items()), flush=True)
    clone = ctypes.CDLL(None, use_errno=True).clonefile
    clone.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    clone.restype = ctypes.c_int
    (out.parent / "source-count").write_text(str(len(files)))
    before = shutil.disk_usage(out).free
    inodes = set()
    for i in range(count):
        if i % 1000 == 0:
            free = shutil.disk_usage(out).free
            if free < 20 * 2**30 or before-free > 12 * 2**30:
                raise OSError('disk budget')
        path = files[i % len(files)]
        dest = out / f'shot{i:05d}.arw'
        if clone(os.fsencode(path), os.fsencode(dest), 1):
            raise OSError(ctypes.get_errno(), 'APFS clone required')
        st = dest.stat()
        if st.st_ino in inodes or st.st_nlink != 1 or st.st_size != path.stat().st_size:
            raise ValueError('invalid copy')
        inodes.add(st.st_ino)
    print('separate files', len(inodes), 'disk change MiB', (before-shutil.disk_usage(out).free)//2**20, flush=True)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]), int(sys.argv[3]))
