"""R018. Supply four consecutive A7M5 frames then three full-size A7CR controls."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from race_inputs import status


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.digest()


def trial(root, mode, files, before):
    folder = root / mode
    photos = folder / 'photos'
    photos.mkdir(parents=True)
    home = folder / 'home'
    home.mkdir()
    copies = [photos / f'frame{i}.ARW' for i in range(len(files))]
    for source, dest in zip(files, copies):
        shutil.copyfile(source, dest)
    # Only the editor's local, temporary review socket can bind. No outbound connections.
    bind = ('(allow network-bind (local unix-socket (regex #"^/private/tmp/redlamp-[0-9A-F-]+/editor$")))'
            if mode == 'agy' else '')
    print(mode, flush=True)
    try:
        subprocess.run([
            '/usr/bin/sandbox-exec', '-D', f'ROOT={root}',
            '-p', '(version 1)(allow default)(deny network*)' + bind +
                  '(deny file-write* (require-all (subpath "/Users") (require-not (subpath (param "ROOT")))))',
            root / 'check', mode, folder,
        ], cwd=folder, env=dict(os.environ, CFFIXED_USER_HOME=str(home)), check=True, timeout=300)
    finally:
        if list(map(digest, copies)) != before:
            raise RuntimeError("Working RAW bytes changed")
        print('7 working copies verified', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--with-agy', action='store_true', help='Request two fixed slider targets over ACP')
    parser.add_argument('photos', nargs=7, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    products = Path('build/DerivedData-test/Build/Products/Debug').resolve()
    Path('build/r018').mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path('build/r018').resolve()) as temp:
        root = Path(temp)
        subprocess.run([
            'xcrun', 'swiftc', '-D', 'DELIVERY_TRIAL', '-O', '-parse-as-library',
            '-target', 'arm64-apple-macos26.0', '-F', products, '-I', products / 'include',
            '-I', 'vendor/build/libjxl.xcframework/macos-arm64/Headers',
            '-I', 'vendor/build/libraw.xcframework/macos-arm64/Headers',
            '-Xlinker', '-rpath', '-Xlinker', products,
            'scripts/race-delivery.swift', 'scripts/trial-delivery.swift',
            'packages/RedlampLibrary/Tests/StackTestSupport.swift', '-o', root / 'check',
        ], check=True)
        if args.with_agy:
            (root / 'agy').mkdir()
            subprocess.run([root / 'check', 'suggest', root / 'agy'], cwd=root, check=True, timeout=150)
        if any(p.is_symlink() or not p.is_file() or status(p) != 'ok' for p in args.photos):
            parser.error("Expected seven valid local ARW files")
        before = list(map(digest, args.photos))
        if len(set(before)) != 7:
            parser.error("Expected seven distinct originals")
        try:
            trial(root, 'offline', args.photos, before)
            if args.with_agy:
                trial(root, 'agy', args.photos, before)
        finally:
            if list(map(digest, args.photos)) != before:
                raise RuntimeError("Originals changed")
            print("7 originals verified, SHA256 of ordered digests", hashlib.sha256(b''.join(before)).hexdigest())


if __name__ == '__main__':
    main()
