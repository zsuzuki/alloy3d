"""Measure the 1 km River Town route. Run town_district separately for image checks."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import subprocess

from measure import WARMUP, detail_wait, distribution, far_transitions


VISITS = [(str(lap), str(cell), shop) for lap in (1, 2) for cell in (0, 1)
          for shop in ('baker', 'spindle', 'herbs', 'lane', 'wharf', 'east_store')]
BUDGET = ('cpu_ms', 'gpu_ms', 'gpu_interval_ms')
LEVELS = re.compile(r'[0-3]{384}')


def timings(values):
    n, mid, p95, p99, peak = distribution(values)
    return dict(count=n, median=mid, p95=p95, p99=p99, maximum=peak,
                over_120=sum(v > 1000/120 for v in values),
                over_60=sum(v > 1000/60 for v in values))


def completion_overruns(samples):
    """Compare each late completion with its submission and the next use of its slot."""
    data = samples['all']
    intervals = data['gpu_interval_ms']
    slow = [i for i, t in enumerate(intervals) if t > 1000/120]
    switches = samples['switch'].get('gpu_interval_ms', ())
    result = dict(count=len(slow), switch_frames=sum(t > 1000/120 for t in switches))
    if slow:
        for field in ('cpu_ms', 'gpu_ms', 'commit_interval_ms'):
            result[field] = timings([data[field][i] for i in slow])
        # Keep signed gaps. Overlapping GPU execution can give a negative value.
        gaps = [intervals[i] - data['gpu_ms'][i] for i in slow]
        result['start_after_previous_end_ms'] = timings(gaps)
        # The previous CPU frame began before its GPU work completed. Subtract
        # even the time from that CPU start to this commit to avoid assuming
        # synchronized CPU/GPU clock origins. Do not cross the warmup boundary.
        lower = [max(0., gap - data['cpu_ms'][i-1] - data['commit_interval_ms'][i])
                 for i, gap in zip(slow, gaps) if i > 0]
        result['post_commit_gap_lower_bound_ms'] = timings(lower) if lower else None
        later = [data['commit_interval_ms'][i+3] for i in slow if i+3 < len(intervals)]
        result['commit_interval_3_later_ms'] = timings(later) if later else None
    return result


def timeline_spans(row, previous_end, paced):
    """Durations in ms from one host clock. Scheduling can overlap commit and GPU work."""
    cpu, begin, sent, gpu, end, collect, done = (
        float(row[k + '_ms']) for k in ('cpu_begin', 'commit_begin', 'commit_end', 'gpu_begin',
                                        'gpu_end', 'collect_begin', 'collect_end'))
    start = float(row['target_ms']) if paced else previous_end
    if not (0 <= cpu <= begin <= sent <= collect <= done < math.inf and
            begin <= gpu < end <= done and 0 <= previous_end <= end and 0 <= start <= end and
            math.isclose(end - gpu, float(row['gpu_ms']), rel_tol=1e-5, abs_tol=1e-5)):
        raise ValueError(f"invalid command timeline at frame {row['frame']}")
    budget = 'target_to_end_ms' if paced else 'gpu_interval_ms'
    result = {budget: end - start, 'commit_call_ms': sent - begin,
              'commit_to_gpu_ms': max(0., gpu - sent),
              'post_commit_gap_ms': max(0., gpu - max(previous_end, sent)),
              'slot_wait_ms': done - collect}

    # Partition the budget interval once. Charge only the part of each stage
    # left after earlier milestones and before this GPU buffer starts.
    cursor = start

    def until(stamp):
        nonlocal cursor
        limit = max(cursor, min(gpu, stamp))
        elapsed = limit - cursor
        cursor = limit
        return elapsed

    result['before_cpu_ms'] = until(cpu)
    result['cpu_to_commit_ms'] = until(begin)
    result['previous_gpu_ms'] = until(previous_end)
    driver = [float(row[k]) for k in ('kernel_begin_ms', 'kernel_end_ms') if row[k] != '']
    if not all(begin <= t <= done for t in driver) or driver != sorted(driver):
        raise ValueError(f"invalid driver timeline at frame {row['frame']}")
    if len(driver) == 2:
        k0, k1 = driver
        result['driver_ms'] = k1 - k0
        result['to_driver_ms'] = until(k0)
        result['scheduling_ms'] = until(k1)
        result['after_scheduling_ms'] = until(gpu)
    else:
        result['unresolved_ms'] = until(gpu)
    result['gpu_tail_ms'] = end - cursor
    return result


def summarize(rows, stream, paced):
    """Keep per-run tails. Never combine a paced interval with throughput samples."""
    areas = ('approach', 'entrance', 'exit')
    passed = {a: [] for a in areas}
    waits = dict(approach=0, entrance=0, overview=0)
    samples = {name: {} for name in ('all', 'flight', 'street', 'inside', 'switch')}
    fields = ('cpu_ms', 'gpu_ms', 'update_ms', 'submit_ms', 'encode_ms')
    if not paced:
        fields += ('gpu_interval_ms', 'commit_interval_ms')
    if stream:
        fields += ('stream_ms',)
    first = prev = None
    point = peak = lag = 0
    coarser = finer = 0
    slowest = None
    timeline = {'all': {}, 'over_120': {}, 'first_over_120': {}}
    by_area = {}
    worst = None
    consecutive = longest = 0
    transitions, elapsed = [], 0.0
    submitted, color, shadow = [], [], []
    hidden, blocks, draws = [], [], []
    occlusion_peak = 0
    overviews = []
    for i, r in enumerate(rows):
        if (int(r['frame']) != i or int(r['sample']) != point or r['pixel_hash'] or
                r.get('failed', '0') != '0' or r['passage'] not in ('advance', 'wait') or
                r['placements'] != '4352' or r['blocks'] != '64' or r['asset_sets'] != '64' or
                not LEVELS.fullmatch(r['building_levels']) or stream != ('requested_levels' in r) or
                (stream and not LEVELS.fullmatch(r['requested_levels'])) or
                r.get('pace_hz') != ('120' if paced else None)):
            raise ValueError(f'invalid district timing frame {i}')
        if first is None:
            first = r
            if 'occlusion_ms' in r:
                fields += ('occlusion_ms',)
        if 'occlusion_ms' in first:
            skipped = int(r['hidden_placements'])
            removed = int(r['hidden_hlods'])
            size = int(r['occlusion_bytes'])
            if not (0 <= skipped <= 64 * 62 and 0 <= removed <= int(r['hlod']) and size >= 0):
                raise ValueError(f'invalid occlusion counters at frame {i}')
            occlusion_peak = max(occlusion_peak, size)
            if i >= WARMUP:
                hidden.append(skipped)
                blocks.append(removed)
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
        if stream:
            wanted, shown = r['requested_levels'], r['building_levels']
            if wanted != shown:
                lag += 1
                # A single flight frame can have buildings in both directions.
                coarser += any(a > w for a, w in zip(shown, wanted))
                finer += any(a < w for a, w in zip(shown, wanted))
            # Only changes can start or finish a request. Keep elapsed CPU
            # submission time across identical frames, including paced waits.
            interval = float(r['commit_interval_ms']) if i else 0
            if not math.isfinite(interval) or interval < 0:
                raise ValueError(f'invalid submission interval at frame {i}')
            elapsed += interval
            if not prev or wanted != prev['requested_levels'] or shown != prev['building_levels']:
                transitions.append(dict(requested_levels=wanted, building_levels=shown,
                                        commit_interval_ms=elapsed))
                elapsed = 0.0
        combined = int(r['scenery_submitted_cells'])
        visible = int(r['scenery_color_cells'])
        casters = int(r['scenery_shadow_cells'])
        if not (0 <= visible <= combined <= 64 and 0 <= casters <= combined <= visible + casters):
            raise ValueError(f'invalid scenery counts at frame {i}')
        if i >= WARMUP:
            if 'cpu_begin_ms' in first:
                spans = timeline_spans(r, float(prev['gpu_end_ms']), paced)
                budget = 'target_to_end_ms' if paced else 'gpu_interval_ms'
                late = spans[budget] > 1000/120
                consecutive = consecutive + 1 if late else 0
                longest = max(longest, consecutive)
                if not worst or spans[budget] > worst[budget]:
                    worst = dict(frame=i, sample=int(r['sample']), area=area, **spans)
                section = by_area.setdefault(area, {})
                for key in (budget, 'commit_to_gpu_ms', 'driver_ms'):
                    if key in spans:
                        section.setdefault(key, []).append(spans[key])
                for key, value in spans.items():
                    timeline['all'].setdefault(key, []).append(value)
                    if late:
                        timeline['over_120'].setdefault(key, []).append(value)
                    if consecutive == 1:
                        timeline['first_over_120'].setdefault(key, []).append(value)
            submitted.append(combined)
            color.append(visible)
            shadow.append(casters)
            if 'draws' in r:
                draws.append(int(r['draws']))
            groups = ['all']
            if area in ('flight', 'street', 'inside'):
                groups.append(area)
            if r['building_levels'] != prev['building_levels']:
                groups.append('switch')
            for field in fields:
                value = float(r[field]) if r[field] else math.nan
                if not math.isfinite(value) or value < 0:
                    raise ValueError(f'invalid {field} at frame {i}')
                for group in groups:
                    samples[group].setdefault(field, []).append(value)
            if not paced:
                interval = float(r['gpu_interval_ms'])
                if not slowest or interval > slowest['gpu_interval_ms']:
                    slowest = dict(frame=i, sample=int(r['sample']), area=area,
                                   cpu_ms=float(r['cpu_ms']), gpu_ms=float(r['gpu_ms']),
                                   gpu_interval_ms=interval,
                                   commit_interval_ms=float(r['commit_interval_ms']),
                                   start_after_previous_end_ms=interval - float(r['gpu_ms']),
                                   commit_interval_3_later_ms=None)
                elif i == slowest['frame'] + 3:
                    # Reuse of the same in-flight slot waits for GPU completion.
                    slowest['commit_interval_3_later_ms'] = float(r['commit_interval_ms'])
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
    if draws:
        result['median_draws'] = median(draws)
    if hidden:
        result['occlusion'] = dict(peak_bytes=occlusion_peak, median_placements=median(hidden),
                                   median_hlods=median(blocks), active_frames=sum(
                                       a + b > 0 for a, b in zip(hidden, blocks)))
    if stream:
        result['loads'] = int(prev['loaded']) - int(first['loaded'])
        detail_ms, missed_detail = detail_wait(transitions)
        far, missed_far = far_transitions(transitions)
        # The compact trace preserves durations, not the original frame counts.
        result['lod'] = dict(coarser_frames=coarser, finer_frames=finer,
                             max_detail_wait_ms=detail_ms, missed_detail_requests=missed_detail,
                             far_requests=len(far) + missed_far, missed_far_requests=missed_far,
                             delayed_far_requests=sum(n > 0 for n, _ in far),
                             max_far_wait_ms=max((ms for _, ms in far), default=None))
    if not (0 < result['init_ms'] <= result['first_frame_ms'] < math.inf and
            result['peak_rss_bytes'] > 0 and result['initial_bytes'] > 0):
        raise ValueError('missing startup or memory statistics')
    if not paced:
        result['worst_p99_ms'] = max(stats['all'][f]['p99'] for f in BUDGET)
        result['longest_completion_interval'] = slowest
        result['completion_overruns'] = completion_overruns(samples)
    if worst:
        result['timeline'] = {group: {k: timings(v) for k, v in data.items()}
                              for group, data in timeline.items()}
        result['timeline']['by_area'] = {
            area: {key: timings(values) for key, values in section.items()}
            for area, section in by_area.items()}
        result['timeline'].update(worst=worst, longest_over_120=longest)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('town', type=Path)
    parser.add_argument('out', type=Path, help='new directory for raw CSVs and summary.json')
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument('--compare-culling', action='store_true',
                           help='also submit all static scenery as the reference')
    selection.add_argument('--occlusion', action='store_true',
                           help='use current-camera CPU occlusion in addition to frustum culling')
    selection.add_argument('--compare-occlusion', action='store_true',
                           help='compare frustum culling with and without CPU occlusion')
    parser.add_argument('--timeline', action='store_true',
                        help='align CPU, driver and GPU timestamps and report deadline misses')
    rate = parser.add_mutually_exclusive_group()
    rate.add_argument('--hz', type=int, help='samples per route second, 3..120 (default 3)')
    rate.add_argument('--pace', action='store_true', help='one real-time 120 Hz stream run (~13 min)')
    args = parser.parse_args()
    if args.hz is not None and not 3 <= args.hz <= 120:
        parser.error('--hz must be in 3..120')
    if args.pace and (args.compare_culling or args.compare_occlusion):
        parser.error('compare culling without pacing')
    hz = 120 if args.pace else args.hz or 3
    command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
               args.town / 'assets/town.json', '--district', '8', '--hz', str(hz)]
    if args.pace:
        command.append('--pace')
    if args.timeline:
        command.append('--timeline')
    args.out.mkdir(parents=True)
    runs = {}
    modes = ('preload', 'stream')
    if args.compare_culling:
        modes = ('all-preload', 'preload', 'all-stream', 'stream')
    if args.compare_occlusion:
        modes = ('frustum-preload', 'preload', 'frustum-stream', 'stream')
    order = ('stream',) if args.pace else modes + modes[::-1]
    for i, mode in enumerate(order):
        path = args.out / f'{i+1}-{mode}.csv'
        stream = mode.endswith('stream')
        flags = ['--stream'] if stream else []
        if mode.startswith('all-'):
            flags.append('--all-placements')
        if args.occlusion or (args.compare_occlusion and not mode.startswith('frustum-')):
            flags.append('--occlusion')
        with path.open('x') as output:
            status = subprocess.run(command + flags, stdout=output,
                                    env=dict(os.environ, MTL_DEBUG_LAYER='0')).returncode
        if status:
            raise SystemExit(status)
        with path.open(newline='') as source:
            run = summarize(csv.DictReader(source), stream, args.pace)
        if args.timeline and 'timeline' not in run:
            raise ValueError('missing command timeline')
        if '--occlusion' in flags and 'occlusion' not in run:
            raise ValueError('missing occlusion data')
        runs.setdefault(mode, []).append(run)
        times = run['times']['all']
        p99 = ' '.join(f"{k}={times[k]['p99']:.3f}" for k in BUDGET if k in times)
        print(path.name, run['visits'], 'visits, waits', run['waits'],
              f"init={run['init_ms']:.1f}ms peak={run['peak_bytes']/1e6:.2f}MB",
              'p99', p99, flush=True)
        if args.timeline:
            key = 'target_to_end_ms' if args.pace else 'gpu_interval_ms'
            budget = run['timeline']['all'][key]
            print(f"  {key} p99={budget['p99']:.3f}ms late={budget['over_120']}/{budget['count']}"
                  f" consecutive={run['timeline']['longest_over_120']}", flush=True)
    if len({r['samples'] for group in runs.values() for r in group}) != 1:
        raise ValueError('route sample counts differ')
    if args.pace:
        waits = runs['stream'][0]['waits']
        checks = dict(no_door_waits=not waits['approach'], no_entrance_waits=not waits['entrance'])
        if args.timeline:
            elapsed = runs['stream'][0]['timeline']['all']['target_to_end_ms']
            checks['target_120'] = elapsed['p99'] <= 1000/120
            checks['minimum_60'] = elapsed['p99'] <= 1000/60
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
    if args.occlusion or args.compare_occlusion:
        checks['occlusion_active'] = all(
            r['occlusion']['active_frames'] > 0 for mode, group in runs.items()
            if not mode.startswith('frustum-') for r in group)
    with (args.out / 'summary.json').open('x') as output:
        json.dump(dict(hz=hz, paced=args.pace, checks=checks, runs=runs), output,
                  indent=2, allow_nan=False)
    print(checks)
    if not all(checks.values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
