#!/usr/bin/env python3
"""Read a signed qualify window log. Report historical runs without applying new gates."""
import argparse
import math
import sys
from pathlib import Path


def number(s):
    value = float(s)
    if not math.isfinite(value) or value <= 0:
        raise ValueError('invalid measurement')
    return value


def p95(xs):
    return sorted(xs)[math.ceil(.95 * len(xs)) - 1]


def summarize(path, baseline):
    visits, peaks, idle, drags, detail, exports = [], {}, {}, {}, {}, {}
    pending = camera = None
    errors, embedded = {}, {}
    decoder_seen = False
    stage = 'open'
    complete = False
    for line in path.read_text().splitlines():
        f = line.split()
        if not f:
            continue
        if f[0] == 'visit':
            _, kind, idx, model, hit, first, total = f
            visits.append((kind, int(idx), model, hit, number(first), number(total)))
        elif f[0] in ('provisional', 'placeholder') and len(visits) <= 64:
            if not visits or visits[-1][1] != int(f[1]):
                raise ValueError('unmatched preview')
            values = errors if f[0] == 'provisional' else embedded
            value = float(f[-1])
            if not math.isfinite(value) or value < 0 or int(f[1]) in values:
                raise ValueError('invalid preview data')
            values[int(f[1])] = value
        elif f[0] == 'interact':
            camera = f[1]
            stage = camera
        elif f[0] == 'drag':
            data = dict(zip(f[2::2], f[3::2]))
            key = camera, f[1]
            if key in drags or int(data['observed']) > int(data['rendered']) or int(data['updates']) < 600:
                raise ValueError('invalid sweep')
            drags[key] = (number(data['fps']), number(data['p95ms']), int(data['missed60']),
                          number(data['energy_nj']) / 1e9)
        elif f[0] == 'native':
            detail[f[1]] = number(f[2])
        elif f[0] == 'exporting':
            stage = 'export-' + f[1]
        elif f[0] == 'exported':
            exports[f[1]] = number(f[2])
            # The TIFF is still alive as the next photo begins opening.
            stage = 'post-export'
        elif f[0] == 'idle' and f[2] == '30':
            pending = f[1]
        elif f[0] == 'sample':
            pair = [int(x) / 2**20 for x in f[2:4]]
            if len(pair) != 2 or min(pair) < 0:
                raise ValueError('unavailable footprint')
            decoder_seen |= pair[1] > 0
            peaks[stage] = max(peaks.get(stage, 0), sum(pair))
            if pending:
                idle[pending] = sum(pair)
                pending = None
        elif f[0] == 'FAIL':
            raise ValueError(line)
        elif f[0] == 'PASS':
            complete = True
    indices = [i * 17 % 64 for i in range(64)] + [48] + [47, 48] * 32 + [0, 1]
    if not complete or not decoder_seen or [v[1] for v in visits] != indices:
        raise ValueError('incomplete visit sequence')
    cameras = ('ILCE-7CR', 'ILCE-7M5')
    for i, (kind, idx, model, hit, first, total) in enumerate(visits):
        warm = 65 <= i < 129
        if (kind != ('warm' if warm else 'cold') or hit != str(warm).lower()
                or model != cameras[idx % 2] or first > total):
            raise ValueError(f'invalid visit {i}')
    print(path.name, 'first ms %.1f / %.1f' % visits[0][-2:])
    failures = []
    if not baseline:
        expected = {v[1] for v in visits[:64] if v[4] < v[5]}
        if set(errors) != expected or not errors or max(errors.values()) >= 3:
            failures.append('provisional frame quality')
        else:
            print('provisional', len(errors), 'worst MAE %.3f' % max(errors.values()))
    if embedded:
        print('embedded', len(embedded), 'P95 ms %.1f' % p95(list(embedded.values())))
    for camera in cameras:
        cold = [v for v in visits[:64] if v[2] == camera]
        warm = [v for v in visits[65:129] if v[2] == camera]
        placeholders = [embedded[v[1]] for v in cold if v[1] in embedded]
        print(camera, 'first ms %.1f / %.1f' % cold[0][-2:],
              'embedded %d/%d' % (len(placeholders), len(cold)),
              'P95 ms %.1f' % p95(placeholders) if placeholders else 'unavailable')
        times = p95([v[4] for v in cold]), p95([v[5] for v in cold]), p95([v[5] for v in warm])
        print(camera, 'cold/fit/warm P95 ms %.1f %.1f %.1f' % times,
              'native/export ms %.1f %.1f' % (detail[camera], exports[camera]))
        if any(t >= limit for t, limit in zip(times, [150, 800, 50])):
            failures.append(camera + ' latency')
        for step in ('exposure', 'shadows', 'mask'):
            sweep = drags[camera, step]
            print(' ', step, 'fps %.1f gap %.2f missed %d main J %.3f' % sweep)
            if sweep[0] < 60:
                failures.append(camera + ' ' + step)
        if idle['single-' + camera] >= 1536:
            failures.append(camera + ' idle')
    print('peak MiB', {k: round(v, 1) for k, v in peaks.items()})
    print('idle MiB', {k: round(v, 1) for k, v in idle.items()})
    if idle['finalgrid'] >= 500 or max(peaks['open'], peaks[cameras[0]]) >= 3072:
        failures.append('memory')
    if failures and not baseline:
        raise ValueError(', '.join(failures))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', action='store_true')
    parser.add_argument('logs', type=Path, nargs='+')
    args = parser.parse_args()
    failed = False
    for log in args.logs:
        try:
            summarize(log, args.baseline)
        except (ValueError, KeyError, IndexError) as exc:
            print(log.name, exc, file=sys.stderr)
            failed = True
    sys.exit(int(failed))
