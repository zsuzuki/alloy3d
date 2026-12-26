"""Measure the six v1 placements. Keep timing and GPU readback in separate runs."""
import argparse
import csv
import math
import os
from pathlib import Path
from statistics import median
import subprocess

MODES = {'detail': ['--level', '0'], 'preload': [], 'stream': ['--stream'],
         'preload-hlod': ['--hlod'], 'stream-hlod': ['--stream', '--hlod']}
ROUTES = {'walk': [], 'bank': ['--bank']}
WARMUP = 60


def distribution(values):
    values = sorted(values)
    n = len(values)
    return n, median(values), values[math.ceil(.95*n)-1], values[math.ceil(.99*n)-1], values[-1]


def report(writer, route, mode, runs):
    rows = [row for run in runs for row in run[WARMUP:]]
    changes = [row for run in runs for prev, row in zip(run, run[1:])
               if row['building_levels'] != prev['building_levels']]
    first = [run[0] for run in runs]

    def record(label, source, field):
        if source:
            writer.writerow([route, mode, label, *distribution(float(r[field]) for r in source)])

    # Include the initial shadow pass and all invalidations in per-run totals.
    for label, count in [('total_draws', lambda r: int(r['draws'])),
                         ('total_shadow_draws', lambda r: int(r['shadow_draws'])),
                         ('shadow_updates', lambda r: r['reused'] == '0')]:
        writer.writerow([route, mode, label, *distribution(sum(map(count, run)) for run in runs)])
    if '--stream' in MODES[mode]:
        lag = [sum(r['requested_levels'] != r['building_levels'] for r in run) for run in runs]
        writer.writerow([route, mode, 'lag_frames', *distribution(lag)])
    if '--hlod' in MODES[mode]:
        record('hlod_bytes', first, 'hlod_bytes')
        counts = [sum(r['hlod'] == '1' for r in run) for run in runs]
        writer.writerow([route, mode, 'hlod_frames', *distribution(counts)])
    # Compare entry/exit cost against the same all-far boundary without HLOD.
    boundary = [r for run in runs for prev, r in zip(run, run[1:])
                if (prev['building_levels'] == '222222') != (r['building_levels'] == '222222')]
    record('boundary_interval_ms', boundary, 'commit_interval_ms')
    if route == 'visit':
        for area in ('entrance', 'bank'):
            waits = [sum(r['area'] == area and r['passage'] == 'wait' for r in run) for run in runs]
            writer.writerow([route, mode, area + '_wait_frames', *distribution(waits)])
    for field in ('init_ms', 'first_frame_ms'):
        record(field, first, field)
    for field in ('update_ms', 'submit_ms', 'encode_ms', 'gpu_ms', 'commit_interval_ms',
                  'draws', 'shadow_draws', 'building_triangles', 'resident_bytes'):
        record(field, rows, field)
    record('switch_interval_ms', changes, 'commit_interval_ms')
    if '--stream' in MODES[mode]:
        record('stream_ms', rows, 'stream_ms')
        record('switch_stream_ms', changes, 'stream_ms')
        record('resident', rows, 'resident')
    print(route, mode, len(rows), 'frames after warmup,', len(changes), 'switch frames,',
          sum(float(r['commit_interval_ms']) > 1000/120 for r in rows), 'intervals over 8.33 ms')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path, help='Release build directory')
    parser.add_argument('town', type=Path, help='River Town build directory with all four LOD sets')
    parser.add_argument('out', type=Path, help='new directory for raw measurements and summary.csv')
    parser.add_argument('--visit', action='store_true', help='compare two laps through all six buildings')
    parser.add_argument('--hlod', action='store_true', help='compare individual and grouped far exteriors')
    args = parser.parse_args()
    routes = {'visit': ['--visit']} if args.visit else ROUTES
    orders = ([('preload', 'stream'), ('stream', 'preload')] if args.visit else
              [('detail', 'preload', 'stream'), ('preload', 'stream', 'detail')])
    if args.hlod:
        orders = [('preload', 'preload-hlod', 'stream', 'stream-hlod'),
                  ('stream-hlod', 'stream', 'preload-hlod', 'preload')]
    cmd = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
           args.town / 'assets/town.json', '--building-lod', args.town / 'building-lod',
           '--hz', '60', '--load-stats']
    for asset in ('shop_house_02', 'shop_house_03', 'warehouse_01'):
        cmd.extend(['--add-lod', asset, args.town / f'building-lod-{asset}'])
    args.out.mkdir(parents=True)
    with (args.out / 'summary.csv').open('x', newline='') as summary:
        writer = csv.writer(summary)
        writer.writerow(['route', 'mode', 'metric', 'count', 'median', 'p95', 'p99', 'max'])
        for route, flags in routes.items():
            paths = {mode: [] for mode in orders[0]}
            # Run each order and its reverse. Parse after timing, outside the measured processes.
            for order in orders:
                for mode in (*order, *reversed(order)):
                    path = args.out / f'{route}-{mode}-{len(paths[mode])+1}.csv'
                    paths[mode].append(path)
                    with path.open('x') as f:
                        result = subprocess.run([*cmd, *flags, *MODES[mode]], stdout=f,
                                                env=dict(os.environ, MTL_DEBUG_LAYER='0'))
                    if result.returncode:
                        raise SystemExit(result.returncode)
            cameras = None
            for mode, files in paths.items():
                runs = []
                for path in files:
                    with path.open(newline='') as f:
                        rows = list(csv.DictReader(f))
                    # Waits repeat a camera sample. Keep their cost in the
                    # distributions, compare route progress on advances only.
                    times = [(r['time_s'], r['door_s']) for r in rows if r.get('passage') != 'wait']
                    if args.visit and (sum(r['area'] == 'exit' for r in rows) != 12 or
                                       any(r['passage'] == 'blocked' for r in rows) or
                                       rows[-1]['area'] != 'bank' or rows[-1]['passage'] != 'advance'):
                        raise ValueError(f'incomplete visits: {path}')
                    if cameras is None:
                        cameras = times
                    if len(rows) <= WARMUP or cameras != times or any(
                            r['pixel_hash'] or r.get('failed', '0') != '0' or
                            len(r['building_levels']) != 6 for r in rows):
                        raise ValueError(f'invalid timing run: {path}')
                    if '--hlod' in MODES[mode] and any(
                            not int(r['hlod_parts']) or
                            int(r['hlod']) != (r['building_levels'] == '222222') for r in rows):
                        raise ValueError(f'inactive or mistimed HLOD: {path}')
                    if route == 'bank' and mode != 'detail' and any(
                            r['building_levels'] != '222222' for r in rows):
                        raise ValueError(f'not all six buildings stayed at LOD 2: {path}')
                    runs.append(rows)
                report(writer, route, mode, runs)


if __name__ == '__main__':
    main()
