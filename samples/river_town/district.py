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

from district_variants import CASES, COMPONENTS, FOLDERS, verify_matrix, verify_pack
from measure import WARMUP, detail_wait, distribution, far_transitions


VISITS = [(str(lap), str(cell), shop) for lap in (1, 2) for cell in (0, 1)
          for shop in ('baker', 'spindle', 'herbs', 'lane', 'wharf', 'east_store')]
BUDGET = ('cpu_ms', 'gpu_ms', 'gpu_interval_ms')
STAGES = ('before_cpu_ms', 'cpu_to_commit_ms', 'previous_gpu_ms', 'to_driver_ms',
          'scheduling_ms', 'after_scheduling_ms', 'unresolved_ms', 'gpu_tail_ms')
AREAS = ('flight', 'street', 'inside')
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
    # Older 12-digit CSVs round timestamps to 0.00001 ms after 1,000 seconds.
    # Allow for conversion to float at both endpoints of the duration check.
    # Frame budgets below still use the original timestamps.
    duration_tol = 1e-5 + 2 * math.ulp(end)
    if not (0 <= cpu <= begin <= sent <= collect <= done < math.inf and
            begin <= gpu < end <= done and 0 <= previous_end <= end and 0 <= start <= end and
            math.isclose(end - gpu, float(row['gpu_ms']), rel_tol=1e-5, abs_tol=duration_tol)):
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


def largest_stage(spans):
    """Longest nonoverlapping span of one frame. This is not a causal attribution."""
    peak = max(spans.get(k, 0) for k in STAGES)
    matches = [k for k in STAGES if spans.get(k) == peak]
    return matches[0] if len(matches) == 1 else 'tie'


def stability_checks(timeline):
    """Evaluate one paced run after warmup. Never pool the two orders."""
    total = timeline['all']['target_to_end_ms']
    sections = timeline['by_area']
    areas = AREAS + (('sweep',) if 'sweep' in sections else ())
    # Use counts, not the rounded percentage or a rounded 8.33 ms.
    checks = dict(
        area_p99_120=all(area in sections and
                         sections[area]['target_to_end_ms']['p99'] <= 1000/120 for area in areas),
        at_least_99_9_percent=total['over_120'] * 1000 <= total['count'],
        no_consecutive_over_120=timeline['longest_over_120'] <= 1,
        minimum_60=total['over_60'] == 0)
    checks['target_120'] = all(checks.values())
    return checks


def load_summary(raw, stream, variants=None):
    """Actual reads, including work later cancelled. GLB time is not a frame interval."""
    data = {k: raw[k] for k in ('peak_textures', 'peak_texture_bytes', 'final_textures',
                                'final_texture_bytes', 'live_textures', 'live_texture_bytes',
                                'metal_before_bytes', 'metal_after_bytes')}
    if (not all(type(v) is int and v >= 0 for v in data.values()) or
            data['final_textures'] > data['peak_textures'] or
            data['final_texture_bytes'] > data['peak_texture_bytes'] or
            (stream and (data['final_textures'] or data['final_texture_bytes']))):
        raise ValueError('invalid building texture accounting')
    if 'texture_cache_limit_bytes' in raw or 'created_textures' in raw:
        limit, created = raw.get('texture_cache_limit_bytes'), raw.get('created_textures')
        if type(limit) is not int or limit <= 0 or type(created) is not int or created < 0:
            raise ValueError('invalid texture cache statistics')
        data.update(texture_cache_limit_bytes=limit, created_textures=created)
    for key in ('descriptions_ms', 'hlod_positions_ms'):
        if key in raw:
            ms = raw[key]
            if type(ms) not in (int, float) or not 0 <= ms < math.inf:
                raise ValueError(f'invalid {key}')
            data[key] = ms
    groups = {name: [] for name in COMPONENTS}
    slots = {name: set() for name in COMPONENTS}
    cells, near, shells = set(), set(), set()
    for slot, filename, ms in raw['events']:
        part = filename.removesuffix('.glb') if isinstance(filename, str) else None
        if (type(slot) is not int or not 0 <= slot < 64 * len(FOLDERS) or
                part not in groups or filename != part + '.glb' or
                type(ms) not in (int, float) or not 0 <= ms < math.inf):
            raise ValueError('invalid building read')
        groups[part].append(ms)
        slots[part].add(slot)
        if part != 'distant':
            cell, family = divmod(slot, len(FOLDERS))
            cells.add(cell)
            shape = cell % variants['sets'] if variants and variants['kind'] != 'textures' else 0
            near.add((shape, family))
            if part == 'shell':
                shells.add((shape, family))
    if len(slots['distant']) != 64 * len(FOLDERS) or not shells:
        raise ValueError('incomplete district load report')
    if not stream and any(len(slots[k]) != 64 * len(FOLDERS) or len(v) != len(slots[k])
                          for k, v in groups.items()):
        raise ValueError('expected every component once per slot in preload')
    if not stream and (data['peak_textures'] != data['final_textures'] or
                       data['final_textures'] != (variants['textures'] if variants else 5) or
                       data['peak_texture_bytes'] != data['final_texture_bytes']):
        raise ValueError('preload did not keep the expected distinct textures')

    def stats(values):
        count, mid, p95, p99, peak = distribution(values)
        return dict(count=count, total=sum(values), median=mid, p95=p95, p99=p99, maximum=peak)

    data['components_ms'] = {k: stats(v) for k, v in groups.items() if v}
    if 'start_ms' in raw:
        starts = raw['start_ms']
        if (len(starts) != len(raw['events']) or
                not all(type(t) in (int, float) and math.isfinite(t) for t in starts) or
                any(a > b for a, b in zip(starts, starts[1:]))):
            raise ValueError('invalid building load start times')
        runtime = [event[2] for start, event in zip(starts, raw['events']) if start >= 0]
        if bool(runtime) != stream:
            raise ValueError('unexpected runtime building loads')
        if stream:
            data['runtime_ms'] = timings(runtime)
    data['non_distant_ms'] = stats([ms for k, values in groups.items() if k != 'distant'
                                   for ms in values])
    data.update(non_distant_cells=len(cells), non_distant_types=len(near), shell_types=len(shells))
    return data


def active_cells(levels):
    """Each of the six buildings has left the static, distant exterior."""
    return {i // 6 for i in range(0, len(levels), 6) if '3' not in levels[i:i+6]}


def released(row, first, stream):
    return (row['building_levels'] == '3'*384 and row['resident_bytes'] == first['resident_bytes']
            and (not stream or (row['pending'] == row['resident'] == '0' and
                                row['loaded'] == row['evicted'] == row['released'])))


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
    largest_at_start = {}
    worst = None
    consecutive = longest = 0
    transitions, elapsed = [], 0.0
    submitted, color, shadow = [], [], []
    hidden, blocks, draws = [], [], []
    shared_draws = []
    occlusion_peak = 0
    overviews = []
    sweeps = []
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
        if r.get('variant_id') != first.get('variant_id'):
            raise ValueError(f'district variant changed at frame {i}')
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
        if 'shared_position_draws' in first:
            count = int(r['shared_position_draws'])
            sizes = ('scenery_position_bytes', 'hlod_position_bytes')
            if (not 0 <= count <= int(r['draws']) or
                    any(int(r[k]) < 0 or r[k] != first[k] for k in sizes) or
                    int(r['hlod_position_bytes']) > int(r['hlod_bytes'])):
                raise ValueError(f'invalid shared positions at frame {i}')
            if i >= WARMUP:
                shared_draws.append(count)
        area = r['area']
        if area == 'sweep':
            lap = len(overviews) - 4
            if (lap not in (0, 1) or lap > len(sweeps) or (lap and r.get('visit') != '2') or
                    r['shop_lamps'] != '0'*12 or r['passage'] != 'advance'):
                raise ValueError('invalid district sweep')
            if lap == len(sweeps):
                if prev['area'] != 'overview' or not released(prev, first, stream):
                    raise ValueError('sweep started before the previous route was released')
                sweeps.append((point, set(), lag))
                samples.setdefault('sweep', {})
            if r['building_levels'] != prev['building_levels']:
                sweeps[lap][1].update(active_cells(r['building_levels']))
        elif sweeps and area != 'overview':
            raise ValueError('ordinary visit after district sweep')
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
        if i < WARMUP and paced and 'cpu_begin_ms' in first:
            # The initial upload and first shadow pass can delay several
            # frames. Keep these visible without changing the steady-state test.
            spans = timeline_spans(r, float(prev['gpu_end_ms']) if prev else 0., True)
            warmup = timeline.setdefault('warmup', {})
            for key, value in spans.items():
                warmup.setdefault(key, []).append(value)
        if i >= WARMUP:
            if 'cpu_begin_ms' in first:
                spans = timeline_spans(r, float(prev['gpu_end_ms']), paced)
                budget = 'target_to_end_ms' if paced else 'gpu_interval_ms'
                late = spans[budget] > 1000/120
                consecutive = consecutive + 1 if late else 0
                longest = max(longest, consecutive)
                if consecutive == 1:
                    stage = largest_stage(spans)
                    largest_at_start[stage] = largest_at_start.get(stage, 0) + 1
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
            if area in AREAS or area == 'sweep':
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
    expected = ['111111000000', '1'*12, '000000111111', '0'*12]
    for _, sweep_cells, _ in sweeps:
        expected.append('0'*12)
        if len(sweep_cells) != 64:
            raise ValueError(f'sweep displayed all six individual buildings in {len(sweep_cells)}/64 '
                             'cells; check loading delays or use --pace for real-time loading')
    if (not prev or point - WARMUP < 1800 or prev['area'] != 'overview' or
            prev['passage'] != 'advance' or any(v != VISITS for v in passed.values()) or
            overviews != expected):
        raise ValueError('incomplete district route or insufficient samples')
    if not released(prev, first, stream):
        raise ValueError('district did not return to its initial state')
    stats = {g: {k: timings(v) for k, v in data.items()} for g, data in samples.items()}
    result = dict(frames=i+1, samples=point, visits=len(passed['exit']), waits=waits,
                  lag_frames=lag, init_ms=float(first['init_ms']),
                  scenery_cells=dict(color=median(color), shadow=median(shadow),
                                     submitted=median(submitted)),
                  first_frame_ms=float(first['first_frame_ms']),
                  initial_bytes=int(first['resident_bytes']), peak_bytes=peak,
                  peak_rss_bytes=int(prev['peak_rss_bytes']), times=stats)
    for index, (start, cells, initial_lag) in enumerate(sweeps):
        end = sweeps[index+1][0] if index+1 < len(sweeps) else point
        section = dict(first_sample=start, cells=len(cells), samples=end - start)
        if index:
            section['lag_frames'] = lag - initial_lag
        result['revisit' if index else 'sweep'] = section
    if draws:
        result['median_draws'] = median(draws)
    if 'variant_id' in first:
        if not re.fullmatch('[0-9a-f]{64}', first['variant_id']):
            raise ValueError('invalid district variant ID')
        result['variant_id'] = first['variant_id']
    if shared_draws:
        result['shared_positions'] = dict(scenery_bytes=int(first['scenery_position_bytes']),
                                          hlod_bytes=int(first['hlod_position_bytes']),
                                          median_draws=median(shared_draws),
                                          peak_draws=max(shared_draws))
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
        result['timeline'].update(worst=worst, longest_over_120=longest,
                                  largest_at_start=largest_at_start)
        if paced:
            elapsed = result['timeline']['all']['target_to_end_ms']
            n = elapsed['count']
            elapsed['p99_9'] = sorted(timeline['all']['target_to_end_ms'])[math.ceil(.999*n)-1]
            elapsed['within_120_percent'] = 100 * (n - elapsed['over_120']) / n
            result['stability'] = stability_checks(result['timeline'])
    return result


def report_latency(timeline):
    elapsed = timeline['all']['target_to_end_ms']
    waiting = timeline['all']['commit_to_gpu_ms']
    heads = timeline['largest_at_start']
    startup = timeline['warmup']['target_to_end_ms']
    print(f"  separate warmup ({startup['count']} frames) target to GPU end"
          f" max={startup['maximum']:.3f}ms,"
          f" over 8.33/16.67ms={startup['over_120']}/{startup['over_60']}")
    print(f"  target to GPU end p99.9={elapsed['p99_9']:.3f}ms,"
          f" within 120 Hz={elapsed['within_120_percent']:.4f}%,"
          f" over 16.67ms={elapsed['over_60']}")
    print(f"  commit to GPU p99={waiting['p99']:.3f}ms max={waiting['maximum']:.3f}ms,"
          f" late runs={sum(heads.values())}, longest span at start={heads}")
    for area in (*AREAS, 'sweep'):
        section = timeline['by_area'].get(area)
        if section:
            total = section['target_to_end_ms']
            print(f"  {area} target to GPU end p99={total['p99']:.3f}ms,"
                  f" over 8.33/16.67ms={total['over_120']}/{total['over_60']}"
                  f" of {total['count']}", flush=True)


def replay_order(args):
    """Keep one real-time run by default. Compare in both directions on request."""
    shared = ('--share-positions',) if args.share_positions else ()
    visibility = ('--occlusion',) if args.occlusion or args.compare_occlusion else ()
    variants = []
    if args.compare_culling:
        variants.append(('all-', ('--all-placements',) + shared))
    if args.compare_occlusion:
        variants.append(('frustum-', shared))
    if args.compare_positions:
        variants.append(('original-', visibility))
        shared = ('--share-positions',)
    variants.append(('', visibility + shared))
    if args.compare_variants:
        common = visibility + shared
        variants = [('baseline-', common)]
        for case in CASES:
            prefix = '' if case == 'both' else case + '-'
            variants.append((prefix, common + ('--variants', args.compare_variants / case)))
    elif args.variants:
        variants = [(key, flags + ('--variants', args.variants)) for key, flags in variants]
    loads = ('stream',) if args.pace else ('preload', 'stream')
    order = [(prefix + load, flags) for load in loads for prefix, flags in variants]
    return order + order[::-1] if len(order) > 1 else order


def paced_checks(runs):
    waits = [r['waits'] for group in runs.values() for r in group]
    checks = dict(no_door_waits=all(not w['approach'] for w in waits),
                  no_entrance_waits=all(not w['entrance'] for w in waits))
    # Score comparison runs separately. Only the selected configuration
    # must pass the timing goals, in every run.
    selected = [r['stability'] for r in runs['stream']]
    checks.update({key: all(run[key] for run in selected) for key in selected[0]})
    return checks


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
    positions = parser.add_mutually_exclusive_group()
    positions.add_argument('--share-positions', action='store_true',
                           help='share vertex positions on compatible static flat faces')
    positions.add_argument('--compare-positions', action='store_true',
                           help='compare static geometry with and without position sharing')
    packs = parser.add_mutually_exclusive_group()
    packs.add_argument('--variants', type=Path, help='one verified district_variants.py pack')
    packs.add_argument('--compare-variants', type=Path,
                       help='baseline, buildings, textures, both and reverse (~102 min with --pace)')
    parser.add_argument('--profile-loads', action='store_true',
                        help='measure GLB reads and textures (automatic with variants or sweep)')
    parser.add_argument('--texture-cache-mib', type=int,
                        help='set the process-wide model texture cache cost limit in MiB')
    parser.add_argument('--sweep', action='store_true',
                        help='append a low flight across all 64 cells (361 additional seconds, '
                             'use --pace to allow time for streaming)')
    parser.add_argument('--timeline', action='store_true',
                        help='align CPU, driver and GPU timestamps and report deadline misses')
    rate = parser.add_mutually_exclusive_group()
    rate.add_argument('--hz', type=int, help='samples per route second, 3..120 (default 3)')
    rate.add_argument('--pace', action='store_true',
                      help='120 Hz stream replay (~13 min per run, comparisons run both ways)')
    args = parser.parse_args()
    if args.hz is not None and not 3 <= args.hz <= 120:
        parser.error('--hz must be in 3..120')
    if args.texture_cache_mib is not None and args.texture_cache_mib <= 0:
        parser.error('--texture-cache-mib must be positive')
    if args.compare_variants and (args.compare_culling or args.compare_occlusion or
                                  args.compare_positions):
        parser.error('choose fixed rendering options for the district variant comparison')
    order = replay_order(args)
    profiles = {}
    if args.compare_variants:
        profiles = verify_matrix(args.town, args.compare_variants)
    elif args.variants:
        profiles[args.variants] = verify_pack(args.town, args.variants)
    timeline = args.timeline or args.pace
    hz = 120 if args.pace else args.hz or 3
    command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
               args.town / 'assets/town.json', '--district', '8', '--hz', str(hz)]
    if args.pace:
        command.append('--pace')
    if args.sweep:
        command.append('--sweep')
    if args.texture_cache_mib:
        command.extend(('--texture-cache-mib', str(args.texture_cache_mib)))
    if timeline:
        command.append('--timeline')
    args.out.mkdir(parents=True)
    runs = {}
    profile_loads = args.profile_loads or args.sweep or bool(profiles) or bool(args.texture_cache_mib)
    for i, (mode, options) in enumerate(order):
        path = args.out / f'{i+1}-{mode}.csv'
        stream = mode.endswith('stream')
        flags = (['--stream'] if stream else []) + list(options)
        profile = profiles[flags[flags.index('--variants')+1]] if '--variants' in flags else None
        log = path.with_suffix('.loads.json')
        if profile_loads:
            flags.extend(('--load-report', log))
        with path.open('x') as output:
            status = subprocess.run(command + flags, stdout=output,
                                    env=dict(os.environ, MTL_DEBUG_LAYER='0')).returncode
        if status:
            raise SystemExit(status)
        with path.open(newline='') as source:
            run = summarize(csv.DictReader(source), stream, args.pace)
        if timeline and 'timeline' not in run:
            raise ValueError('missing command timeline')
        if args.sweep != ('sweep' in run):
            raise ValueError('unexpected district route')
        if ('--occlusion' in flags) != ('occlusion' in run):
            raise ValueError('unexpected occlusion data')
        if ('--share-positions' in flags) != ('shared_positions' in run):
            raise ValueError('unexpected shared position data')
        if run.get('variant_id') != (profile and profile['id']):
            raise ValueError('unexpected district variant')
        if profile:
            run['variants'] = profile
        if profile_loads:
            load = run['loading'] = load_summary(json.loads(log.read_text()), stream, profile)
            if (args.texture_cache_mib and
                    load.get('texture_cache_limit_bytes') != args.texture_cache_mib << 20):
                raise ValueError('unexpected texture cache limit')
            if args.sweep and load['non_distant_cells'] != 64:
                raise ValueError('sweep did not load all 64 cells')
            timing = load['non_distant_ms']
            print(f"  {timing['count']} non-distant reads {timing['total']:.1f}ms"
                  f" p99={timing['p99']:.3f}ms, peak {load['peak_textures']} active textures,"
                  f" live at finish {load['live_textures']}", flush=True)
        runs.setdefault(mode, []).append(run)
        times = run['times']['all']
        p99 = ' '.join(f"{k}={times[k]['p99']:.3f}" for k in BUDGET if k in times)
        print(path.name, run['visits'], 'visits, waits', run['waits'],
              f"init={run['init_ms']:.1f}ms peak={run['peak_bytes']/1e6:.2f}MB",
              'p99', p99, flush=True)
        if timeline:
            key = 'target_to_end_ms' if args.pace else 'gpu_interval_ms'
            budget = run['timeline']['all'][key]
            print(f"  {key} p99={budget['p99']:.3f}ms late={budget['over_120']}/{budget['count']}"
                  f" consecutive={run['timeline']['longest_over_120']}", flush=True)
            if args.pace:
                report_latency(run['timeline'])
                print('  stability', run['stability'], flush=True)
    if len({r['samples'] for group in runs.values() for r in group}) != 1:
        raise ValueError('route sample counts differ')
    if args.pace:
        checks = paced_checks(runs)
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
            r['occlusion']['active_frames'] > 0 for group in runs.values()
            for r in group if 'occlusion' in r)
    if args.share_positions or args.compare_positions:
        checks['position_sharing_active'] = all(
            r['shared_positions']['peak_draws'] > 0 for group in runs.values()
            for r in group if 'shared_positions' in r)
    with (args.out / 'summary.json').open('x') as output:
        json.dump(dict(hz=hz, paced=args.pace, checks=checks, runs=runs), output,
                  indent=2, allow_nan=False)
    print(checks)
    if not all(checks.values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
