#!/usr/bin/env python3
"""Summarize one isolated window per log. Never sum individual process peaks."""
import argparse
import json
import math
import sys
from pathlib import Path


def summarize(path, thousand=False, cycle=False):
    checkpoints, saved, exported, frames = [], [], [], []
    verified = False
    operations = []
    measuring_detail = False
    detail_peaks = []
    samples, idle, groups, probes = [], {}, [], {}
    pending = None
    finished = False
    for line in path.read_text().splitlines():
        fields = line.split()
        if not fields:
            continue
        kind = fields[0]
        if kind == 'sample':
            pair = tuple(int(value) / 2**20 for value in fields[2:4])
            if len(pair) != 2 or min(pair) < 0:
                raise ValueError('footprint unavailable')
            samples.append(pair)
            if measuring_detail:
                detail_peaks[-1] = max(detail_peaks[-1], sum(pair))
            if len(checkpoints) < len(groups):
                checkpoints.append(pair)
            if pending:
                idle[pending] = pair
                pending = None
        elif kind == 'idle' and fields[2] == '30':
            pending = fields[1]
        elif kind == 'group':
            if thousand and len(checkpoints) != len(groups):
                raise ValueError('missing checkpoint')
            groups.append((fields[1], fields[2], float(fields[3])))
        elif kind == 'probe':
            if thousand:
                times = json.loads(line.split(maxsplit=4)[4])
                if len(times) != 25 or any(not math.isfinite(t) or t <= 0 for t in times):
                    raise ValueError('invalid navigation probe')
                probes[fields[1]] = sorted(times)[23]
            else:
                probes[fields[1]] = float(fields[3])
        elif thousand and kind == 'settled':
            if measuring_detail:
                raise ValueError('missing native frame')
            detail_peaks.append(0)
            measuring_detail = True
        elif thousand and kind == 'detail':
            measuring_detail = False
        elif (thousand or cycle) and kind == 'frame':
            frames.append((int(fields[1]), int(fields[2])))
        elif thousand and kind == 'saved':
            saved.append(int(fields[1]))
        elif thousand and kind == 'export':
            exported.append((int(fields[1]), int(fields[2])))
        elif thousand and kind in ('sync', 'undo'):
            operations.append(kind)
        elif thousand and kind == 'verified':
            verified = fields[1:] == ['1000']
        elif kind == 'FAIL':
            raise ValueError(line)
        elif kind == 'PASS':
            finished = True
    if not finished or 'finalgrid' not in idle or not any(xpc for _, xpc in samples):
        raise ValueError('incomplete window run or no decoder samples')

    def mib(pair):
        return f'{pair[0]:.1f} + {pair[1]:.1f} = {sum(pair):.1f}'

    print(path.name, 'MiB peak', mib(max(samples, key=sum)))
    failures = []
    for name, pair in idle.items():
        print(' ', name, mib(pair))
        limit = {'grid': 500, 'finalgrid': 500, 'jpg': 1024, 'raw': 1536}.get(name, math.inf)
        if sum(pair) > limit or (name in ('grid', 'finalgrid', 'raw') and sum(pair) == limit) or pair[1] > 100:
            failures.append(name)
    if thousand:
        expected = list(range(100, 1001, 100))
        if (measuring_detail or len(detail_peaks) != 10 or not all(detail_peaks) or not verified
                or operations != ['sync', 'undo'] or 'undo' not in idle or saved != expected
                or frames != [(1, n) for n in range(1, 1001)]
                or exported != [(n, int(n % 100 == 50)) for n in range(50, 1001, 50)]
                or [(r, n) for r, n, _ in groups] != [('1', str(n)) for n in expected]
                or any(not math.isfinite(p) or p <= 0 for _, _, p in groups)
                or len(checkpoints) != 10 or set(probes) != {'begin', 'end'}):
            raise ValueError('incomplete thousand-photo edit, export or undo')
        print('  MiB during 1:1', ', '.join(f'{n:.1f}' for n in detail_peaks))
        if max(detail_peaks) >= 3072:
            failures.append('native interaction')
        print('  MiB after each 100', ', '.join(f'{sum(pair):.1f}' for pair in checkpoints))
    if cycle:
        if (frames != [(r, n) for r in (1, 2, 3) for n in range(1, 101)]
                or [(r, n) for r, n, _ in groups] != [(str(r), '100') for r in (1, 2, 3)]
                or any(not math.isfinite(p) or p <= 0 for _, _, p in groups)
                or any(sum(idle.get(f'round{r}', ())) <= 0 for r in (1, 2, 3))):
            raise ValueError('incomplete three-round navigation or idle samples')
    if 'round3' in idle:
        growth = sum(idle['round3']) / sum(idle['round1']) - 1
        print(f'  growth {growth:.2%}')
        if growth > 0.05:
            failures.append('growth')
    if groups:
        print('  P95 per group (ms)', ', '.join(f'{p95:.1f}' for _, _, p95 in groups))
    if probes:
        growth = probes['end'] / probes['begin'] - 1
        print(f'  probe P95 (ms) {probes["begin"]:.1f} → {probes["end"]:.1f} ({growth:+.2%})')
        if growth > 0.1:
            failures.append('probe')
    if failures:
        raise ValueError('over budget: ' + ', '.join(failures))


def latency(path):
    laps = {}
    complete = False
    for line in path.read_text().splitlines():
        if line.startswith('timed '):
            _, lap, _, _, data = line.split(maxsplit=4)
            times = json.loads(data)
            if lap in laps or not isinstance(times, list) or not times or not all(
                type(t) in (float, int) and math.isfinite(t) and t > 0 for t in times
            ):
                raise ValueError(f'{path.name}: invalid lap {lap}')
            laps[lap] = times
        elif line.startswith('FAIL'):
            raise ValueError(line)
        elif line.startswith('PASS '):
            complete = True
    if not complete or list(laps) != ['0', '1', '2', '3'] or any(len(t) != 99 for t in laps.values()):
        raise ValueError(f'{path.name}: expected one warmup and three 100-photo runs')
    samples = sorted(laps['1'] + laps['2'] + laps['3'])
    return samples[math.ceil(len(samples) * 0.95) - 1]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--cycle', action='store_true', help='require three 100-photo rounds and their idle samples')
    mode.add_argument('--thousand', action='store_true', help='require a full 1000-photo edit log')
    parser.add_argument('--speed', nargs=2, type=Path, metavar=('BASELINE', 'CURRENT'),
                        help='compare warm P95 across three laps in the same order')
    parser.add_argument('logs', type=Path, nargs='*')
    args = parser.parse_args()
    if not args.logs and not args.speed:
        parser.error('supply at least one log')
    failed = False
    for path in args.logs:
        try:
            summarize(path, args.thousand, args.cycle)
        except (ValueError, OSError, KeyError, IndexError, TypeError) as problem:
            print(path.name, problem, file=sys.stderr)
            failed = True
    if args.speed:
        try:
            before, after = map(latency, args.speed)
            change = after / before - 1
            print(f'Warm P95 (ms) {before:.2f} → {after:.2f} ({change:+.2%})')
            if after > before * 1.1:
                raise ValueError('over budget: warm P95')
        except (ValueError, OSError) as problem:
            print(problem, file=sys.stderr)
            failed = True
    sys.exit(int(failed))
