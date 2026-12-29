#!/usr/bin/env python3
"""Summarize one isolated window per log. Never sum individual process peaks."""
import argparse
import json
import math
import sys
from pathlib import Path


def summarize(path):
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
            if pending:
                idle[pending] = pair
                pending = None
        elif kind == 'idle' and fields[2] == '30':
            pending = fields[1]
        elif kind == 'group':
            groups.append((fields[1], fields[2], float(fields[3])))
        elif kind == 'probe':
            probes[fields[1]] = float(fields[3])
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
    parser.add_argument('--speed', nargs=2, type=Path, metavar=('BASELINE', 'CURRENT'),
                        help='compare warm P95 across three laps in the same order')
    parser.add_argument('logs', type=Path, nargs='*')
    args = parser.parse_args()
    if not args.logs and not args.speed:
        parser.error('supply at least one log')
    failed = False
    for path in args.logs:
        try:
            summarize(path)
        except (ValueError, OSError, KeyError) as problem:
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
