#!/usr/bin/env python3
"""Summarize one isolated window per log. Never sum individual process peaks."""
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
        if sum(pair) > limit or pair[1] > 100:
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


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('usage: window-memory-report.py <log> ...')
    failed = False
    for filename in sys.argv[1:]:
        try:
            summarize(Path(filename))
        except (ValueError, OSError, KeyError) as problem:
            print(Path(filename).name, problem, file=sys.stderr)
            failed = True
    sys.exit(int(failed))
