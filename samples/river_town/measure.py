"""Measure the six v1 placements. Keep timing and GPU readback in separate runs."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess

MODES = {'detail': ['--level', '0'], 'preload': [], 'stream': ['--stream'],
         'priority': ['--stream', '--prioritize'],
         'priority-hlod': ['--stream', '--prioritize', '--hlod'],
         'adaptive': ['--stream', '--adaptive'],
         'adaptive-hlod': ['--stream', '--adaptive', '--hlod'],
         'both': ['--stream', '--prioritize', '--adaptive'],
         'both-hlod': ['--stream', '--prioritize', '--adaptive', '--hlod'],
         'limited': ['--stream', '--prioritize', '--adaptive', '--distance-limit'],
         'limited-hlod': ['--stream', '--prioritize', '--adaptive', '--distance-limit', '--hlod'],
         'preload-hlod': ['--hlod'], 'stream-hlod': ['--stream', '--hlod']}
MODES['static'] = MODES['limited'] + ['--distant', 'static']
for equipment in ('omit', 'shared', 'static'):
    MODES[equipment + '-hlod'] = MODES['limited-hlod'] + ['--distant', equipment]
for mode in ('limited-hlod', 'static', 'static-hlod'):
    MODES[mode + '-preload'] = [flag for flag in MODES[mode] if flag not in MODES['both']]
MODES['static-prefetch'] = MODES['static-hlod'] + ['--prefetch-far']
MODES['static-compact'] = MODES['static-hlod'] + ['--compact-hlod']
MODES['static-compact-prefetch'] = MODES['static-prefetch'] + ['--compact-hlod']
ROUTES = {'walk': [], 'bank': ['--bank']}
WARMUP = 60


def distribution(values):
    values = sorted(values)
    n = len(values)
    return n, median(values), values[math.ceil(.95*n)-1], values[math.ceil(.99*n)-1], values[-1]


def far_mask(levels, mode):
    if mode.startswith('static'):
        group = '333333'
    else:
        levels = levels.replace('3', '2')
        group = '222222'
    return sum(1 << i for i in range(len(levels)//6) if levels[6*i:6*i+6] == group)


def detail_wait(run):
    # Time from the first mismatching submission to the first complete one.
    # If a request is withdrawn first, report it separately as unfulfilled.
    starts = {}
    elapsed = longest = 0.0
    missed = 0
    for row in run:
        elapsed += float(row['commit_interval_ms'] or 0)
        wanted, active = row['requested_levels'], row['building_levels']
        for i in list(starts):
            if wanted[i] != '0' or active[i] == '0':
                since = starts.pop(i)
                if wanted[i] == '0':
                    longest = max(longest, elapsed - since)
                else:
                    missed += 1
        if wanted != active:
            for i, level in enumerate(wanted):
                if level == '0' and active[i] != '0':
                    starts.setdefault(i, elapsed)
    return longest, missed + len(starts)


def approach(run, index):
    start = next(i for i, r in enumerate(run) if r['requested_levels'][index] == '0')
    for i in range(start, len(run)):
        if run[i]['requested_levels'][index] != '0':
            break
        if run[i]['building_levels'][index] == '0':
            return i - start, sum(float(r['commit_interval_ms']) for r in run[start+1:i+1])
    # A fast unpaced renderer can leave the street before the worker
    # finishes. This is a missed request, not a zero-length wait.
    return None


def far_transitions(run):
    # Observe every inward 3->2 request, including hits on the first frame.
    # A later 1/0 request can supersede 2 before the worker catches up.
    pending, waits = {}, []
    elapsed = 0.
    missed = 0
    previous = run[0]['requested_levels']
    for frame, row in enumerate(run):
        elapsed += float(row['commit_interval_ms'] or 0)
        wanted, active = row['requested_levels'], row['building_levels']
        if previous != wanted:
            for i, (a, b) in enumerate(zip(previous, wanted)):
                if a == '3' and b == '2':
                    pending[i] = (frame, elapsed)
        for i in list(pending):
            if wanted[i] != '2':
                missed += 1
                del pending[i]
            elif active[i] == '2':
                start, since = pending.pop(i)
                waits.append((frame - start, elapsed - since))
        previous = wanted
    return waits, missed + len(pending)


def report(writer, route, mode, runs, target=None):
    rows = [row for run in runs for row in run[WARMUP:]]
    changes = [row for run in runs for prev, row in zip(run, run[1:])
               if row['building_levels'] != prev['building_levels']]
    first = [run[0] for run in runs]
    if 'first_far_ms' in first[0]:
        def metric(name, values):
            values = list(values)
            if values:
                writer.writerow([route, mode, name, *distribution(values)])

        for field in ('first_equipment_ms', 'first_far_ms'):
            metric(field, (float(run[-1][field]) for run in runs))
        results = [far_transitions(run) for run in runs]
        metric('missed_far_requests', (missed for _, missed in results))
        metric('far_wait_frames', (n for waits, _ in results for n, _ in waits))
        metric('far_wait_ms', (ms for waits, _ in results for _, ms in waits))
        metric('far_ready_immediately', (sum(n == 0 for n, _ in waits) for waits, _ in results))
        metric('peak_bytes', (max(int(r['resident_bytes']) for r in run) for run in runs))
        switches = [r for run in runs for prev, r in zip(run, run[1:])
                    if prev['building_levels'] != r['building_levels'] and
                    any(a == '3' and b == '2' for a, b in zip(prev['building_levels'], r['building_levels']))]
        metric('far_switch_stream_ms', (float(r['stream_ms']) for r in switches))
    if '--stream' in MODES[mode]:
        writer.writerow([route, mode, 'loads_after_start', *distribution(
            int(run[-1]['loaded']) - int(run[0]['loaded']) for run in runs)])
        for level in ('0123' if '--distant' in MODES[mode] else '012'):
            writer.writerow([route, mode, f'requested_lod{level}', *distribution(
                row['requested_levels'].count(level) for row in rows)])
    if target is not None:
        batches = []
        for run in runs:
            sizes = [int(r['loaded']) - int(prev['loaded']) for prev, r in zip(run, run[1:])]
            for size, row in zip(sizes, run[1:]):
                limit = int(row['integration_limit']) if '--adaptive' in MODES[mode] else 1
                if not (0 <= size <= limit <= 4 and limit >= 1 and int(row['pending']) <= 4):
                    raise ValueError('invalid integration count or pending queue')
            batches.append(sum(size > 1 for size in sizes))
        writer.writerow([route, mode, 'batch_frames', *distribution(batches)])
        approaches = [approach(run, target) for run in runs]
        writer.writerow([route, mode, 'missed_approaches', *distribution(
            int(result is None) for result in approaches)])
        completed = [result for result in approaches if result is not None]
        if completed:
            frames, delay = zip(*completed)
            writer.writerow([route, mode, 'approach_frames', *distribution(frames)])
            writer.writerow([route, mode, 'approach_ms', *distribution(delay)])
        if 'pace_hz' in first[0]:
            # Intentional sleeps must never enter throughput statistics.
            longest, missed = zip(*(detail_wait(run) for run in runs))
            writer.writerow([route, mode, 'longest_detail_wait_ms', *distribution(longest)])
            writer.writerow([route, mode, 'missed_detail_requests', *distribution(missed)])
            return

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
        counts = [sum(int(r['hlod']) > 0 for r in run) for run in runs]
        writer.writerow([route, mode, 'hlod_frames', *distribution(counts)])
        if 'blocks' in first[0]:
            record('hlod_blocks', rows, 'hlod')
    # Measure the same block boundaries with or without HLOD.
    boundary = [r for run in runs for prev, r in zip(run, run[1:])
                if far_mask(prev['building_levels'], mode) != far_mask(r['building_levels'], mode)]
    record('boundary_interval_ms', boundary, 'commit_interval_ms')
    if 'blocks' in first[0]:
        far = [r for r in rows if float(r['time_s']) < 3]
        for field in ('draws', 'encode_ms', 'gpu_ms', 'commit_interval_ms'):
            record('far_' + field, far, field)
        record('first_shadow_draws', first, 'shadow_draws')
        record('switch_gpu_ms', changes, 'gpu_ms')
        for budget in (120, 60):
            writer.writerow([route, mode, f'over_{budget}_budget_frames', *distribution(
                sum(float(r['commit_interval_ms']) > 1000/budget for r in run[WARMUP:])
                for run in runs)])
        if '--stream' in MODES[mode]:
            for field in ('resident', 'resident_bytes'):
                record('initial_' + field, first, field)
            longest, missed = zip(*(detail_wait(run) for run in runs))
            writer.writerow([route, mode, 'longest_detail_wait_ms', *distribution(longest)])
            writer.writerow([route, mode, 'missed_detail_requests', *distribution(missed)])
            for field in ('pending', 'loaded', 'released', 'discarded'):
                record(field, rows, field)
            # Delayed switches can lower draw counts. Track late placements separately.
            lag = [sum(a != b for a, b in zip(r['requested_levels'], r['building_levels']))
                   for r in rows]
            writer.writerow([route, mode, 'lag_buildings', *distribution(lag)])
            writer.writerow([route, mode, 'detail_lag_frames', *distribution(
                sum(any(a == '0' and b != '0' for a, b in
                        zip(r['requested_levels'], r['building_levels'])) for r in run)
                for run in runs)])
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
    parser.add_argument('--grid', type=int, choices=(2, 4, 8),
                        help='compare shared and per-block assets on a synthetic grid')
    parser.add_argument('--schedule', action='store_true',
                        help='compare streaming policies with per-block assets on the grid')
    parser.add_argument('--distance-limit', action='store_true',
                        help='compare projected LOD with and without the distance cap on --grid or --visit')
    parser.add_argument('--distant', action='store_true',
                        help='compare live, omitted and shared equipment on a distance-limited HLOD grid')
    parser.add_argument('--static', action='store_true',
                        help='include individual and grouped distant.glb in the --distant comparison')
    parser.add_argument('--preload', action='store_true',
                        help='isolate rendering in --distant --static with all levels preloaded')
    parser.add_argument('--transition', action='store_true',
                        help='compare static HLOD with predictive far prefetch on a per-block grid')
    parser.add_argument('--compact', action='store_true',
                        help='include eviction of individual distant exteriors in --transition')
    parser.add_argument('--pace', action='store_true',
                        help='measure only real-time grid approach delay at 120 Hz')
    args = parser.parse_args()
    if args.compact and not args.transition:
        parser.error('use --compact with --transition')
    if args.transition:
        if not args.grid or args.preload or args.distant or args.static:
            parser.error('use --transition with --grid alone or with --pace')
        args.static = args.distant = True
    if args.static and not args.distant:
        parser.error('use --static with --distant')
    if args.preload and (not args.static or args.pace):
        parser.error('use --preload with --distant --static without --pace')
    if args.grid and args.visit:
        parser.error('the grid uses its own route')
    if args.distance_limit and (args.schedule or not (args.grid or args.visit)):
        parser.error('use --distance-limit with --grid or --visit without --schedule')
    if args.schedule and not args.grid:
        parser.error('use --schedule with --grid')
    if args.distant and (not args.grid or args.schedule or args.distance_limit):
        parser.error('use --distant with --grid without --schedule or --distance-limit')
    if args.pace and not (args.grid and (args.schedule or args.distance_limit or args.distant)):
        parser.error('use --pace with --grid and --schedule, --distance-limit or --distant')
    routes = {'visit': ['--visit']} if args.visit else ROUTES
    orders = ([('preload', 'stream'), ('stream', 'preload')] if args.visit else
              [('detail', 'preload', 'stream'), ('preload', 'stream', 'detail')])
    blocks = args.grid**2 if args.grid else 1
    if args.grid:
        routes = {f'grid{args.grid}-shared': ['--grid', str(args.grid)],
                  f'grid{args.grid}-separate': ['--grid', str(args.grid), '--separate-assets']}
    if args.hlod or args.grid:
        orders = [('preload', 'preload-hlod', 'stream', 'stream-hlod'),
                  ('stream-hlod', 'stream', 'preload-hlod', 'preload')]
    target = None
    if args.grid and (args.schedule or args.distance_limit or args.distant):
        name = f'grid{args.grid}-separate'
        if not args.distant or args.pace or args.transition:
            routes = {name: routes[name]}
        town = json.loads((args.town / 'assets/town.json').read_text())
        ids = [p['id'] for p in town['placements'] if p['enterable']]
        target = blocks // 2 * 6 + ids.index('baker')
    if args.distant:
        order = ('limited-hlod', 'omit-hlod', 'shared-hlod')
        if args.transition:
            order = ('static-hlod', 'static-prefetch')
            if args.compact:
                order += ('static-compact', 'static-compact-prefetch')
        elif args.preload:
            order = ('limited-hlod-preload', 'static-preload', 'static-hlod-preload')
            target = None
        elif args.static:
            order += ('static', 'static-hlod')
        orders = [order] if args.pace else [order, order[::-1]]
    elif args.schedule or args.distance_limit:
        modes = ('both', 'limited') if args.distance_limit else ('stream', 'priority', 'adaptive', 'both')
        order = tuple(m + ('-hlod' if args.hlod else '') for m in modes)
        orders = [order] if args.pace else [order, order[::-1]]
    hz = 120 if args.pace else 60
    cmd = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
           args.town / 'assets/town.json', '--building-lod', args.town / 'building-lod',
           '--hz', str(hz), '--load-stats']
    if args.pace:
        cmd.append('--pace')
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
                            len(r['building_levels']) != 6*blocks for r in rows):
                        raise ValueError(f'invalid timing run: {path}')
                    far_level = '3' if '--distant' in MODES[mode] else '2'
                    if args.grid and (len(rows) != 10*hz + 1 or any(
                            (args.pace and r.get('pace_hz') != str(hz)) or
                            int(r['blocks']) != blocks or
                            int(r['asset_sets']) != (blocks if '--separate-assets' in flags else 1) or
                            (float(r['time_s']) < 3 and r['building_levels'] != far_level * (6*blocks))
                            for r in rows)):
                        raise ValueError(f'invalid grid: {path}')
                    if '--hlod' in MODES[mode] and any(
                            not int(r['hlod_parts']) or
                            int(r.get('hlod_mask', r['hlod'])) != far_mask(r['building_levels'], mode)
                            for r in rows):
                        raise ValueError(f'inactive or mistimed HLOD: {path}')
                    if route == 'bank' and mode != 'detail' and any(
                            r['building_levels'] != '222222' for r in rows):
                        raise ValueError(f'not all six buildings stayed at LOD 2: {path}')
                    runs.append(rows)
                report(writer, route, mode, runs, target)


if __name__ == '__main__':
    main()
