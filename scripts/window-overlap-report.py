#!/usr/bin/env python3
"""Check five full TIFFs and the simultaneous footprint during a four-photo reversal."""
import argparse
import re
from pathlib import Path


def read(path, reverse):
    samples, steps, pixels = [], [], []
    active = ready = complete = finished = verified = False
    for line in path.read_text().splitlines():
        f = line.split()
        if not f:
            continue
        if f[:3] == ['queued', '5', 'tiff']:
            if active or finished:
                raise ValueError(f'{path.name}: duplicate queue')
            active = True
        elif active and f[0] == 'sample':
            pair = tuple(map(int, f[2:4]))
            if len(pair) != 2 or min(pair) < 0:
                raise ValueError(f'{path.name}: missing footprint')
            samples.append(pair)
        elif active and f[0] == 'back':
            steps.append(int(f[1]))
        elif active and f == ['settled', 'true']:
            if ready or steps != [1, 2, 3, 4]:
                raise ValueError(f'{path.name}: unexpected settle')
            ready = True
        elif active and f == ['export-finished']:
            finished = True
            active = False
        elif finished and f[0] == 'pixel' and re.fullmatch('[0-9a-f]{64}', f[-1]):
            pixels.append(f[-1])
        elif finished and f == ['verified', '5', 'cancelled', '0']:
            verified = True
        elif verified and f[0] == 'PASS' and f[-1] == 'false':
            complete = True
        elif f[0] == 'FAIL':
            raise ValueError(line)
    if (active or not complete or len(pixels) != 5 or len(set(pixels)) != 5
            or not any(a > 0 and b > 0 for a, b in samples)
            or steps != ([1, 2, 3, 4] if reverse else []) or ready != reverse):
        raise ValueError(f'{path.name}: incomplete TIFF or navigation sequence')
    pair = max(samples, key=sum)
    peak = sum(pair) / 2**20
    print(f'{path.name}: {peak:.1f} MiB ({pair[0] / 2**20:.1f} + {pair[1] / 2**20:.1f})')
    return peak, pixels


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('before', type=Path)
    parser.add_argument('after', type=Path)
    parser.add_argument('--background', nargs='+', type=Path, default=[])
    args = parser.parse_args()
    old, expected = read(args.before, True)
    new, actual = read(args.after, True)
    if actual != expected or any(read(p, False)[1] != expected for p in args.background):
        raise SystemExit('TIFF pixels differ')
    print(f'Mixed peak change: {new / old - 1:+.2%}')
    if new > old * 0.90:
        raise SystemExit('less than 10% improvement')
