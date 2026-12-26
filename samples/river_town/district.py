"""Measure the 1 km River Town route. Run town_district separately for image checks."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess

from measure import WARMUP, distribution


VISITS = [(str(lap), str(cell), shop) for lap in (1, 2) for cell in (0, 1)
          for shop in ('baker', 'spindle', 'herbs', 'lane', 'wharf', 'east_store')]
BUDGET = ('cpu_ms', 'gpu_ms', 'gpu_interval_ms')


def timings(values):
    n, mid, p95, p99, peak = distribution(values)
    return dict(count=n, median=mid, p95=p95, p99=p99, maximum=peak,
                over_120=sum(v > 1000/120 for v in values),
                over_60=sum(v > 1000/60 for v in values))


def summarize(rows, stream, paced):
    """Keep per-run tails. Never combine a paced interval with throughput samples."""
    areas = ('approach', 'entrance', 'exit')
    passed = {a: [] for a in areas}
    waits = dict(approach=0, entrance=0, overview=0)
    samples = {name: {} for name in ('all', 'flight', 'inside', 'switch')}
    fields = ('cpu_ms', 'gpu_ms', 'update_ms', 'submit_ms', 'encode_ms')
    if not paced:
        fields += ('gpu_interval_ms', 'commit_interval_ms')
    if stream:
        fields += ('stream_ms',)
    first = prev = None
    point = peak = lag = 0
    submitted, color, shadow = [], [], []
    overviews = []
    for i, r in enumerate(rows):
        if (int(r['frame']) != i or int(r['sample']) != point or r['pixel_hash'] or
                r.get('failed', '0') != '0' or r['passage'] not in ('advance', 'wait') or
                r['placements'] != '4352' or r['blocks'] != '64' or r['asset_sets'] != '64' or
                len(r['building_levels']) != 384 or stream != ('requested_levels' in r) or
                (stream and len(r['requested_levels']) != 384) or
                r.get('pace_hz') != ('120' if paced else None)):
            raise ValueError(f'invalid district timing frame {i}')
        if first is None:
            first = r
        area = r['area']
        if r['passage'] == 'advance':
            point += 1
            if area in passed:
                passed[area].append((r['visit'], r['visit_cell'], r['visit_shop']))
            if area == 'overview':
                overviews.append(r['shop_lamps'])
        else:
            waits[area] += 1
        if (area in ('inside', 'exit') or (area == 'entrance' and r['passage'] == 'advance')) and (
                r['level'] != '0' or r['door_s'] != '0.899' or r['lamp'] != '1'):
            raise ValueError(f'unsafe crossing at frame {i}')
        peak = max(peak, int(r['resident_bytes']))
        lag += stream and r['requested_levels'] != r['building_levels']
        combined = int(r['scenery_submitted_cells'])
        visible = int(r['scenery_color_cells'])
        casters = int(r['scenery_shadow_cells'])
        if not (0 <= visible <= combined <= 64 and 0 <= casters <= combined <= visible + casters):
            raise ValueError(f'invalid scenery counts at frame {i}')
        if i >= WARMUP:
            submitted.append(combined)
            color.append(visible)
            shadow.append(casters)
            groups = ['all']
            if area in ('flight', 'inside'):
                groups.append(area)
            if r['building_levels'] != prev['building_levels']:
                groups.append('switch')
            for field in fields:
                value = float(r[field]) if r[field] else math.nan
                if not math.isfinite(value) or value < 0:
                    raise ValueError(f'invalid {field} at frame {i}')
                for group in groups:
                    samples[group].setdefault(field, []).append(value)
        prev = r
    if (not prev or point - WARMUP < 1800 or prev['area'] != 'overview' or
            prev['passage'] != 'advance' or any(v != VISITS for v in passed.values()) or
            overviews != ['111111000000', '1'*12, '000000111111', '0'*12]):
        raise ValueError('incomplete district route or insufficient samples')
    if (prev['building_levels'] != '3'*384 or
            prev['resident_bytes'] != first['resident_bytes'] or (stream and (
                prev['pending'] != '0' or prev['resident'] != '0' or
                prev['loaded'] != prev['evicted'] or prev['released'] != prev['evicted']))):
        raise ValueError('district did not return to its initial state')
    stats = {g: {k: timings(v) for k, v in data.items()} for g, data in samples.items()}
    result = dict(frames=i+1, samples=point, visits=len(passed['exit']), waits=waits,
                  lag_frames=lag, init_ms=float(first['init_ms']),
                  scenery_cells=dict(color=median(color), shadow=median(shadow),
                                     submitted=median(submitted)),
                  first_frame_ms=float(first['first_frame_ms']),
                  initial_bytes=int(first['resident_bytes']), peak_bytes=peak,
                  peak_rss_bytes=int(prev['peak_rss_bytes']), times=stats)
    if stream:
        result['loads'] = int(prev['loaded']) - int(first['loaded'])
    if not (0 < result['init_ms'] <= result['first_frame_ms'] < math.inf and
            result['peak_rss_bytes'] > 0 and result['initial_bytes'] > 0):
        raise ValueError('missing startup or memory statistics')
    if not paced:
        result['worst_p99_ms'] = max(stats['all'][f]['p99'] for f in BUDGET)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('town', type=Path)
    parser.add_argument('out', type=Path, help='new directory for raw CSVs and summary.json')
    parser.add_argument('--compare-culling', action='store_true',
                        help='also submit all static scenery as the reference')
    rate = parser.add_mutually_exclusive_group()
    rate.add_argument('--hz', type=int, help='samples per route second, 3..120 (default 3)')
    rate.add_argument('--pace', action='store_true', help='one real-time 120 Hz stream run (~13 min)')
    args = parser.parse_args()
    if args.hz is not None and not 3 <= args.hz <= 120:
        parser.error('--hz must be in 3..120')
    if args.pace and args.compare_culling:
        parser.error('compare culling without pacing')
    hz = 120 if args.pace else args.hz or 3
    command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
               args.town / 'assets/town.json', '--district', '8', '--hz', str(hz)]
    if args.pace:
        command.append('--pace')
    args.out.mkdir(parents=True)
    runs = {}
    modes = ('preload', 'stream')
    if args.compare_culling:
        modes = ('all-preload', 'preload', 'all-stream', 'stream')
    order = ('stream',) if args.pace else modes + modes[::-1]
    for i, mode in enumerate(order):
        path = args.out / f'{i+1}-{mode}.csv'
        stream = mode.endswith('stream')
        flags = ['--stream'] if stream else []
        if mode.startswith('all-'):
            flags.append('--all-placements')
        with path.open('x') as output:
            status = subprocess.run(command + flags, stdout=output,
                                    env=dict(os.environ, MTL_DEBUG_LAYER='0')).returncode
        if status:
            raise SystemExit(status)
        with path.open(newline='') as source:
            run = summarize(csv.DictReader(source), stream, args.pace)
        runs.setdefault(mode, []).append(run)
        times = run['times']['all']
        p99 = ' '.join(f"{k}={times[k]['p99']:.3f}" for k in BUDGET if k in times)
        print(path.name, run['visits'], 'visits, waits', run['waits'],
              f"init={run['init_ms']:.1f}ms peak={run['peak_bytes']/1e6:.2f}MB",
              'p99', p99, flush=True)
    if len({r['samples'] for group in runs.values() for r in group}) != 1:
        raise ValueError('route sample counts differ')
    if args.pace:
        waits = runs['stream'][0]['waits']
        checks = dict(no_door_waits=not waits['approach'], no_entrance_waits=not waits['entrance'])
    else:
        def mid(mode, field):
            return median(r[field] for r in runs[mode])

        worst = max(r['worst_p99_ms'] for r in runs['stream'])
        checks = dict(target_120=worst <= 1000/120, minimum_60=worst <= 1000/60,
                      faster_init=mid('stream', 'init_ms') < mid('preload', 'init_ms'),
                      less_memory=mid('stream', 'peak_bytes') < mid('preload', 'peak_bytes'))
        if args.compare_culling:
            checks['culling_active'] = all(
                (r['scenery_cells']['submitted'] == 64) == mode.startswith('all-')
                for mode, group in runs.items() for r in group)
    with (args.out / 'summary.json').open('x') as output:
        json.dump(dict(hz=hz, paced=args.pace, checks=checks, runs=runs), output,
                  indent=2, allow_nan=False)
    print(checks)
    if not all(checks.values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
