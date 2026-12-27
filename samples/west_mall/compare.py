"""Run the external mall replay. Keep correctness readbacks out of performance runs."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
import statistics
import subprocess

# Ground-level detail, elevator, window, fast turns, moving shadows and adjacent views.
TIMES = (0, 12.71, 19.25, 23, 27.5, 41.8, 43, 48, 51.3, 81, 110, 138.8, 160.125,
         167.7, 167.7167, 186.2, 187.23611, 225, 225.0167, 227.05555, 231.29166,
         232.98611, 233.83333, 234.68055, 236.375, 260, 261.55, 274.2, 287, 300)
MODES = ('reference', 'cull', 'hiz', 'blocks')


def report(label, rows):
    def values(key):
        return sorted(float(row[key]) for row in rows)
    def distribution(key):
        series = values(key)
        if not all(math.isfinite(v) and v > 0 for v in series):
            raise ValueError(f'invalid timing in {label} {key}')
        def pct(p):
            return series[math.ceil(len(rows)*p)-1]
        result = [statistics.mean(series), statistics.median(series), pct(.95), pct(.99), series[-1]]
        return '/'.join(f'{x:.3f}' for x in result)
    print(label, 'frames', len(rows), 'mean draws/shadows',
          *(round(statistics.mean(values(k)), 1) for k in ('draws', 'shadows')))
    for key in ('submit_ms', 'encode_ms', 'gpu_ms', 'interval_ms'):
        print(' ', key, 'avg/p50/p95/p99/max', distribution(key),
              'over 120/60 Hz', *(sum(t > 1000/hz for t in values(key)) for hz in (120, 60)))


def compare(reference, rows, label, verify):
    if len(rows) != len(reference):
        raise ValueError(f'{label}: frame count changed')
    for a, b in zip(reference, rows):
        for key in ('frame', 'seconds', 'hour', 'lights'):
            if a[key] != b[key]:
                raise ValueError(f"{label}: {key} changed at frame {b['frame']}")
        if verify and (a['pixel_hash'] != b['pixel_hash'] or b['pixel_hash'] == '0'):
            raise ValueError(f"{label}: pixel mismatch at {b['seconds']}s, hour {b['hour']}")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('build', type=Path)
    p.add_argument('resources', type=Path)
    p.add_argument('output', type=Path)
    p.add_argument('--modes', nargs='+', choices=MODES, default=MODES[:3])
    p.add_argument('--verify', action='store_true', help='30 camera times at noon, dusk and night')
    p.add_argument('--frames', type=int, default=360, help='measured frames per run')
    args = p.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    env = dict(os.environ)
    env.pop('MTL_DEBUG_LAYER', None)
    cmd = [args.build/'alloy3d_west_mall_bench', args.build/'shaders/shaders.metallib',
           args.resources]
    order = list(args.modes)
    if args.verify:
        shots = args.output/'shots.json'
        shots.write_text(json.dumps([[t, 0, h] for h in range(3) for t in TIMES]))
        cmd += ['--shots', shots, '--warmup', '0', '--verify']
        count = 3*len(TIMES)
    else:
        order.extend(reversed(args.modes))
        cmd += ['--frames', str(args.frames)]
        count = args.frames
    reference = None
    for i, mode in enumerate(order, 1):
        label = f'{i}-{mode}'
        out = args.output/(label+'.csv')
        log = out.with_suffix('.log')
        with out.open('w') as csv_file, log.open('w') as errors:
            result = subprocess.run([*cmd, '--mode', mode], env=env, stdout=csv_file, stderr=errors)
        print(log.read_text().strip(), flush=True)
        if result.returncode:
            raise SystemExit(result.returncode)
        with out.open() as csv_file:
            rows = list(csv.DictReader(csv_file))
        if len(rows) != count:
            raise ValueError(f'{label}: expected {count} frames, got {len(rows)}')
        if reference is None:
            reference = rows
        compare(reference, rows, label, args.verify)
        if not args.verify:
            report(label, rows)
    if args.verify:
        print('matching pixel hashes:', count, 'frames in', len(order), 'runs')


if __name__ == '__main__':
    main()
