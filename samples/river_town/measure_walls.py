"""Run image checks or the paired performance experiment. No assets downloaded."""
import argparse
import csv
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import subprocess
from statistics import mean
from measure import distribution

MODES = ('off', 'current', 'authored', 'both')
AREAS = ('street', 'entry', 'inside', 'upper', 'high')
CITY_AREAS = ('street', 'corner', 'lookup', 'elevated', 'high')
FIELDS = ('selection_ms', 'cpu_ms', 'gpu_ms', 'interval_ms')


def summarize(rows):
    result = {k: sum(int(row[k]) for row in rows) for k in ('candidates', 'hidden', 'draws')}
    result['skipped'] = sum(int(row.get('skipped', 0)) for row in rows)
    for field in FIELDS:
        values = [float(row[field]) for row in rows]
        if any(not math.isfinite(v) or v < 0 for v in values):
            raise ValueError(f'invalid {field}')
        n, mid, p95, p99, peak = distribution(values)
        result[field] = dict(count=n, mean=mean(values), median=mid, p95=p95, p99=p99, maximum=peak)
    return result


def check(rows, mode, expected, city=False):
    areas, segment, limit = (CITY_AREAS, 160, 1600) if city else (AREAS, 360, 216)
    if len(rows) != segment*len(areas):
        raise ValueError("incomplete route")
    signature = []
    for i, row in enumerate(rows):
        if int(row['frame']) != i or row['area'] != areas[i//segment] or int(row['shadows']):
            raise ValueError(f'unexpected frame or shadow redraw at {i}')
        candidates, hidden, draws = (int(row[k]) for k in ('candidates', 'hidden', 'draws'))
        if not 0 <= hidden <= candidates <= limit or draws <= 0:
            raise ValueError(f'invalid counts at {i}')
        if hidden and (mode == 'off' or row['area'] == 'high'):
            raise ValueError(f'unexpected occlusion at {i}')
        skip = mode == 'adaptive' and row['area'] == 'lookup'
        if int(row.get('skipped', 0)) != skip or (skip and hidden):
            raise ValueError(f'unexpected Hi-Z decision at {i}')
        signature.append((candidates, hidden, draws))
    if expected.setdefault(mode, signature) != signature:
        raise ValueError(f'non-repeatable visibility: {mode}')
    if mode != 'off' and not any(h for _, h, _ in signature):
        raise ValueError(f'no occlusion: {mode}')


def compare(expected, city=False):
    high = 640 if city else 1440
    for i, rows in enumerate(zip(*expected.values())):
        base, old, new = (expected[m][i] for m in MODES[:3])
        if (len({c for c, _, _ in rows}) != 1 or max(old[2], new[2]) > base[2]
                or (i >= high and len(set(rows)) != 1)):
            raise ValueError(f'visibility mismatch at frame {i}')
        if 'adaptive' in expected:
            if expected['adaptive'][i] != (base if city and 320 <= i < 480 else new):
                raise ValueError(f'adaptive visibility mismatch at frame {i}')
        else:
            both = expected['both'][i]
            if both[1] < max(old[1], new[1]) or both[2] > min(old[2], new[2]):
                raise ValueError(f'combined visibility mismatch at frame {i}')


def scenes(records):
    if 'plain0' in records:
        for i in range(8):
            pair = [records[f'{k}{i}'] for k in ('plain', 'tiled')]
            if pair[0]['sidecar_sha256'] != pair[1]['sidecar_sha256']:
                raise ValueError(f'different authored walls for tower {i}')
        return ('plain', 'tiled'), CITY_AREAS
    if not {'clock', 'inn'} <= records.keys():
        raise ValueError('missing building fixtures')
    return tuple(k for k in ('clock', 'inn', 'detail') if k in records), AREAS


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('inputs', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--verify', action='store_true')
    parser.add_argument('--adaptive', action='store_true',
                        help='time automatic skipping in place of the combined control')
    args = parser.parse_args()
    conditions = (*MODES[:3], 'adaptive') if args.adaptive else MODES
    records = json.loads((args.inputs/'inputs.json').read_text())
    models, areas = scenes(records)
    city = areas == CITY_AREAS
    for key, record in records.items():
        for suffix, field in (('.glb', 'sha256'), ('.walls', 'sidecar_sha256')):
            if field in record and sha256((args.inputs/(key+suffix)).read_bytes()).hexdigest() != record[field]:
                raise ValueError(f'changed fixture: {key+suffix}')
    args.out.mkdir(parents=True, exist_ok=False)
    env = dict(os.environ, MTL_DEBUG_LAYER='1' if args.verify else '0')
    exe = [args.build/'alloy3d_wall_bench', args.build/'shaders/shaders.metallib', args.inputs]
    report = {}
    controls = {}
    for key in models:
        folder = args.out/key
        folder.mkdir()
        if args.verify:
            subprocess.run([*exe, key, 'verify', folder], env=env, check=True)
            continue
        runs = report[key] = {mode: [] for mode in conditions}
        expected = {}
        # Each condition occurs once in each position. Reverse each pair.
        rotated = conditions[2:]+conditions[:2]
        for order, modes in enumerate((conditions, conditions[::-1], rotated, rotated[::-1]), 1):
            for mode in modes:
                path = folder/f'{order}-{mode}.csv'
                with path.open('x') as out:
                    subprocess.run([*exe, key, 'time', mode], env=env, stdout=out, check=True)
                with path.open() as source:
                    rows = list(csv.DictReader(source))
                check(rows, mode, expected, city)
                run = {'all': summarize(rows)}
                for area in areas:
                    run[area] = summarize([r for r in rows if r['area'] == area])
                runs[mode].append(run)
                print(key, order, mode, run['all']['draws'], 'draws, mean GPU interval',
                      round(run['all']['interval_ms']['mean'], 4), 'ms', flush=True)
            compare(expected, city)
        if city:
            for mode in ('off', 'authored'):
                if controls.setdefault(mode, expected[mode]) != expected[mode]:
                    raise ValueError(f'topology changed the control counts: {mode}')
        (folder/'summary.json').write_text(json.dumps(runs, indent=2)+'\n')
    if not args.verify:
        (args.out/'summary.json').write_text(json.dumps(report, indent=2)+'\n')


if __name__ == '__main__':
    main()
