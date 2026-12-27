"""Exercise the district acceptance rules without Metal, clocks or town assets."""
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
from district import (VISITS, largest_stage, load_summary, paced_checks, replay_order, stability_checks,
                      summarize, timeline_spans)
from district_cache import report_passes, revisit_summary, workload
from district_images import replay, select_frames
from district_variants import (CASES, COMPONENTS, FOLDERS, MAPS, inventory, verify_matrix,
                               verify_pack)


def check_comparisons():
    def order(**changes):
        args = dict(pace=False, share_positions=False, occlusion=False, variants=None,
                    compare_variants=None,
                    compare_positions=False, compare_culling=False, compare_occlusion=False)
        args.update(changes)
        return replay_order(SimpleNamespace(**args))

    assert order(pace=True) == [('stream', ())]
    assert order() == [('preload', ()), ('stream', ()), ('stream', ()), ('preload', ())]
    assert order(compare_culling=True, share_positions=True)[:2] == [
        ('all-preload', ('--all-placements', '--share-positions')),
        ('preload', ('--share-positions',))]
    assert order(compare_occlusion=True, share_positions=True)[2:4] == [
        ('frustum-stream', ('--share-positions',)),
        ('stream', ('--occlusion', '--share-positions'))]
    pair = [('original-stream', ('--occlusion',)),
            ('stream', ('--occlusion', '--share-positions'))]
    assert order(pace=True, occlusion=True, compare_positions=True) == pair + pair[::-1]
    trio = [('frustum-stream', ())] + pair
    assert order(pace=True, compare_occlusion=True, compare_positions=True) == trio + trio[::-1]
    assert order(pace=True, variants=Path('pack')) == [('stream', ('--variants', Path('pack')))]
    opts = ('--occlusion', '--share-positions')
    packs = [('baseline-stream', opts), ('buildings-stream', opts + ('--variants', Path('v/buildings'))),
             ('textures-stream', opts + ('--variants', Path('v/textures'))),
             ('stream', opts + ('--variants', Path('v/both')))]
    assert order(pace=True, occlusion=True, share_positions=True,
                 compare_variants=Path('v')) == packs + packs[::-1]
    assert [k for k, _ in order(compare_variants=Path('v'))][3:6] == [
        'preload', 'baseline-stream', 'buildings-stream']


def check_loads():
    raw = dict(peak_textures=10, peak_texture_bytes=14254080, final_textures=0,
               final_texture_bytes=0, live_textures=15, live_texture_bytes=21381120,
               metal_before_bytes=100, metal_after_bytes=300)
    distant = [(i, 'distant.glb', 1) for i in range(256)]
    reads = [(0, 'shell.glb', 5), (4, 'shell.glb', 1), (8, 'shell.glb', 3), (5, 'far.glb', 1)]
    events = distant + reads
    profile = dict(kind='both', sets=2, textures=10)
    starts = list(range(-len(distant), len(reads)))
    report = load_summary(dict(raw, events=events, start_ms=starts, descriptions_ms=2), True, profile)
    assert report['descriptions_ms'] == 2 and report['runtime_ms']['count'] == len(reads)
    assert report['components_ms']['shell'] == dict(count=3, total=9, median=3, p95=5,
                                                    p99=5, maximum=5)
    assert report['non_distant_ms']['total'] == 10 and report['non_distant_cells'] == 3
    assert report['non_distant_types'] == 3 and report['shell_types'] == 2
    budgeted = dict(raw, events=events, texture_cache_limit_bytes=64 << 20, created_textures=12)
    assert load_summary(budgeted, True, profile)['created_textures'] == 12
    for pack in (None, dict(kind='textures', sets=2)):
        report = load_summary(dict(raw, events=events), True, pack)
        assert report['shell_types'] == 1 and report['non_distant_types'] == 2
    full = [(i, k + '.glb', 1) for k in COMPONENTS for i in range(256)]
    loaded = dict(raw, events=full, final_textures=10, final_texture_bytes=14254080)
    assert load_summary(loaded, False, profile)['shell_types'] == 8
    for broken in [dict(loaded, events=full[1:]), dict(loaded, final_textures=9)]:
        try:
            load_summary(broken, False, profile)
        except ValueError:
            continue
        raise AssertionError('accepted an incomplete preload')
    for broken in [dict(events=events, final_textures=1), dict(events=events, peak_textures=-1),
                   dict(budgeted, created_textures=-1), dict(budgeted, texture_cache_limit_bytes=0),
                   dict(events=distant), dict(events=events[1:]+[distant[-1]]),
                   dict(events=events, start_ms=starts[::-1]), dict(events=events, start_ms=[]),
                   dict(events=events, descriptions_ms=-1),
                   *(dict(events=events+[e]) for e in [(256, 'far.glb', 2), (0, 'missing.glb', 0),
                                                      (4, 'far.glb', float('nan'))])]:
        try:
            load_summary(dict(raw, **broken), True, profile)
        except ValueError:
            continue
        raise AssertionError('accepted a corrupt load report')


def check_cache():
    local = [(0, 'far.glb', 1), (0, 'far.glb', 3)]
    sweep = [(slot, 'shell.glb', 1) for slot in reversed(range(256))]
    events = [(5, 'distant.glb', 1)] + local + sweep
    starts = list(range(-1, len(events)-1))
    plans = workload(events, starts, 2)
    full = plans['full']
    assert full['startup'] + full['local'] + full['sweep'] == [e[:2] for e in events]
    assert full['sweep'] == full['loop64']
    assert full['local'] == full['return_home'] == full['repeat_home']
    raw = dict(start_ms=starts, events=events, created_textures=7, revisit_start_ms=2,
               revisit_created_textures=4)
    revisit = revisit_summary(raw)
    assert revisit['created_textures'] == 4 and revisit['ms']['total'] == 256
    for bad in (dict(raw, revisit_start_ms=3), dict(raw, revisit_created_textures=8)):
        try:
            revisit_summary(bad)
        except ValueError:
            continue
        raise AssertionError('accepted an incomplete or inconsistent revisit')
    for n in (8, 16, 32):
        passes = plans[f'cells{n}']
        assert passes['first'] == passes['repeat'] == full['sweep'][:4*n]
    try:
        workload(events[:-1], starts[:-1], 2)
    except ValueError:
        pass
    else:
        raise AssertionError('accepted a sweep missing a building')
    passes = dict(revisit=full['return_home'])
    measured = dict(ms=[5, 1], texture_cache_limit_bytes=64 << 20, created_textures=0,
                    live_textures=2, live_texture_bytes=10, metal_bytes=50)
    result = report_passes(passes, [measured], 64)['revisit']
    assert result['ms']['total'] == 6 and result['ms']['median'] == 3 and result['ms']['p99'] == 5
    for bad in [[], [dict(measured, ms=[5])], [dict(measured, texture_cache_limit_bytes=1)],
                [dict(measured, ms=[float('nan'), 1])], [dict(measured, live_textures=-1)]]:
        try:
            report_passes(passes, bad, 64)
        except ValueError:
            continue
        raise AssertionError('accepted invalid replay statistics')


def check_variants():
    def write_cell(cell, kind):
        folders = [cell / name for name in FOLDERS]
        for folder in folders:
            folder.mkdir(parents=True)
            for name in ['building-lod.json', 'sizes.json'] + [k + '.glb' for k in COMPONENTS]:
                shape = kind in ('buildings', 'both') and name == 'shell.glb'
                (folder / name).write_text(f'{folder.name} {name} {shape}')
            for name in MAPS:
                (folder / (name + '.png')).write_text(f"{name} {kind in ('textures', 'both')}")
        (cell / 'building-distant').mkdir()
        (cell / 'building-distant/sizes.json').write_text('{}')
        return inventory(cell, folders)[0]

    def manifest(pack, files):
        content = json.dumps([base, files]).encode()
        (pack / 'files.json').write_bytes(content)
        desc = dict(version=1, kind=pack.name, id=hashlib.sha256(content).hexdigest(), sets=2,
                    buildings=4 if pack.name == 'textures' else 8,
                    textures=5 if pack.name == 'buildings' else 10)
        (pack / 'variants.json').write_text(json.dumps(desc))

    def reject(reason):
        try:
            verify_matrix(town, packs)
        except ValueError as e:
            assert reason in str(e), e
            return
        raise AssertionError(f'accepted invalid packs: {reason}')

    with tempfile.TemporaryDirectory() as tmp:
        town, packs = Path(tmp) / 'town', Path(tmp) / 'packs'
        base = write_cell(town, 'base')
        for kind in CASES:
            manifest(packs / kind, write_cell(packs / kind / '1', kind))
        assert len(verify_matrix(town, packs)) == 3
        # Change one image across all four families. The local count stays
        # correct, but the combined case no longer isolates the two inputs.
        combined = packs / 'both'
        cell = combined / '1'
        for name in FOLDERS:
            (cell / name / 'tiles.png').write_text('different')
        reject('changed district variant inputs')
        manifest(combined, inventory(cell, [cell / name for name in FOLDERS])[0])
        assert verify_pack(town, combined)['textures'] == 10
        reject('combined pack differs from textures')
        (cell / FOLDERS[0] / 'equipment.glb').write_text('changed')
        manifest(combined, inventory(cell, [cell / name for name in FOLDERS])[0])
        reject('control input changed')


def check_stability():
    def result(*, count=91181, late=91, slow=0, longest=1, bad=None, omit=None, entrance=0):
        total = dict(count=count, over_120=late, over_60=slow, p99=5)
        sections = {k: dict(target_to_end_ms=dict(p99=9 if k == bad else 1000/120))
                    for k in ('flight', 'street', 'inside') if k != omit}
        if bad == 'sweep':
            sections['sweep'] = dict(target_to_end_ms=dict(p99=9))
        timeline = dict(all=dict(target_to_end_ms=total), by_area=sections,
                        longest_over_120=longest)
        return dict(waits=dict(approach=0, entrance=entrance), stability=stability_checks(timeline))

    # Passing the old overall p99 test is not sufficient. Check each order
    # separately, including the exact 99.9% boundary.
    runs = {'frustum-stream': [result(slow=1)], 'stream': [result(late=0, longest=0),
                                                          result(count=91000)]}
    assert all(paced_checks(runs).values())
    for key, changes in [('at_least_99_9_percent', dict(late=92)),
                         ('at_least_99_9_percent', dict(count=90999)),
                         ('no_consecutive_over_120', dict(longest=2)),
                         ('minimum_60', dict(slow=1)),
                         ('area_p99_120', dict(omit='street')),
                         *(('area_p99_120', dict(bad=k))
                           for k in ('flight', 'street', 'inside', 'sweep'))]:
        runs['stream'][1] = result(**changes)
        assert {k for k, ok in paced_checks(runs).items() if not ok} == {key, 'target_120'}
    runs['stream'][1] = result()
    runs['frustum-stream'][0] = result(entrance=1)
    assert not paced_checks(runs)['no_entrance_waits']


check_comparisons()
check_stability()
check_loads()
check_cache()
check_variants()


def check_frame_selection():
    # Open, reverse to half-open, then observe the same door on a later visit.
    poses = ('0', '.2', '.899', '.6', '.45', '.45', '.45', '.45', '.45')
    timeline = [dict(frame=i, sample=i - int(i >= 7), shop_doors=t, visit_shop='baker',
                     door_target_open=int(0 < i <= 2), building_levels='1',
                     requested_levels='0' if i in (1, 6, 7) else '1')
                for i, t in enumerate(poses)]
    selected = select_frames(iter(timeline))
    assert [r['frame'] for r in selected] == [0, 1, 2, 4, 6, 7, 8]
    assert selected[4]['sample'] == selected[5]['sample']

    # Frame 59 is warmup. Count both late frames, keeping a coincident LOD
    # change only once. Paced targets differ from the previous GPU end time.
    timed = [dict(timeline[0], frame=i, sample=i, gpu_end_ms=i * 10 + 7,
                  target_ms=i * 10 - (3 if i in (59, 60, 61) else 0),
                  requested_levels='0' if i == 61 else '1') for i in range(64)]
    selected = select_frames(iter(timed), include_late=True)
    assert [(r['frame'], r['over_120']) for r in selected] == [(0, 0), (60, 1), (61, 1), (63, 0)]
    assert [r['frame'] for r in select_frames(iter(timed))] == [0, 61, 63]
    for row in timed:
        del row['target_ms']
    selected = select_frames(iter(timed), include_late=True)
    assert [r['frame'] for r in selected if r['over_120']] == [60, 61, 62, 63]


check_frame_selection()


def check_occlusion_replay():
    original = dict(frame='7', sample='7', time_s='1', area='inside', visit_cell='0',
                    visit_shop='baker', shop_doors='1', shop_lamps='1', door_target_open='1',
                    building_levels='0', hlod_mask='3', reused='0', shadow_draws='3',
                    occlusion_ms='0.1', hidden_hlods='1', hidden_placements='23', draws='7')

    def run(args, stdout):
        row = dict(original, pixel_hash='123')
        if '--share-positions' in args:
            row['shared_position_draws'] = '5'
        if '--all-placements' in args:
            assert '--share-positions' not in args and '--occlusion' not in args
            row['draws'] = '12'
        elif '--occlusion' in args:
            row['hidden_placements'] = '23'
        else:
            row['draws'] = '10'
        writer = csv.DictWriter(stdout, fieldnames=list(row))
        writer.writeheader()
        writer.writerow(row)
        return subprocess.CompletedProcess(args, 0)

    def check(occlusion, share=False, reference=False):
        with tempfile.TemporaryDirectory() as tmp, patch('district_images.subprocess.run', run):
            images = replay([], Path(tmp), [original], 'building_levels',
                            reference=reference, occlusion=occlusion, share_positions=share)
            assert list(images) == ['123']

    check(False, reference=True)
    check(True)
    original['shared_position_draws'] = '5'
    check(True, True)
    del original['occlusion_ms']
    original['draws'] = '10'
    check(False)
    check(False, True)
    original.update(occlusion_ms='0.1', draws='7')
    original['hidden_placements'] = '24'
    try:
        check(True)
    except ValueError:
        return
    raise AssertionError('accepted different occlusion decisions on replay')


check_occlusion_replay()


def check_timeline():
    # CPU work starts 1 ms after the target. The previous buffer still runs
    # while this one is sent. Driver and GPU timestamps need not serialize.
    row = dict(frame=7, target_ms=10, cpu_begin_ms=11, commit_begin_ms=12, commit_end_ms=13,
               kernel_begin_ms=14, kernel_end_ms=16, gpu_begin_ms=18, gpu_end_ms=20,
               collect_begin_ms=19, collect_end_ms=21, gpu_ms=2)
    spans = timeline_spans(row, 15, True)
    assert largest_stage(spans) == 'previous_gpu_ms'
    assert largest_stage(dict(spans, gpu_tail_ms=3)) == 'tie'
    assert spans == dict(target_to_end_ms=10, commit_call_ms=1, commit_to_gpu_ms=5,
                         post_commit_gap_ms=3, driver_ms=2, slot_wait_ms=2,
                         before_cpu_ms=1, cpu_to_commit_ms=1,
                         previous_gpu_ms=3, to_driver_ms=0, scheduling_ms=1,
                         after_scheduling_ms=2, gpu_tail_ms=2)
    # A return from commit after GPU start is legal. Keep the actual interval
    # when the GPU overlaps the previous buffer and driver work.
    spans = timeline_spans(dict(row, kernel_end_ms=19, commit_end_ms=19), 19, False)
    assert spans['commit_to_gpu_ms'] == spans['after_scheduling_ms'] == 0
    assert spans['gpu_tail_ms'] == spans['gpu_interval_ms'] == 1
    spans = timeline_spans(dict(row, kernel_end_ms=''), 11, False)
    assert spans['unresolved_ms'] == 6 and 'scheduling_ms' not in spans
    assert largest_stage(spans) == 'unresolved_ms'
    # Two rounded CSV timestamps after the clock has passed 1,000 seconds.
    long_run = dict(row, target_ms=1000283.32519531, cpu_begin_ms=1000283.39288,
                    commit_begin_ms=1000284.12383, commit_end_ms=1000284.13562,
                    kernel_begin_ms=1000284.1595, kernel_end_ms=1000284.32667,
                    gpu_begin_ms=1000284.53087, gpu_end_ms=1000284.78263,
                    collect_begin_ms=1000300.47058, collect_end_ms=1000300.47067,
                    gpu_ms=0.25175)
    spans = timeline_spans(long_run, 1000277.64842, True)
    assert spans['target_to_end_ms'] == long_run['gpu_end_ms'] - long_run['target_ms']
    for changes in (dict(kernel_end_ms=13), dict(kernel_begin_ms='', kernel_end_ms='nan'),
                    dict(long_run, gpu_ms=0.25174),
                    dict(gpu_ms=3), dict(gpu_begin_ms='nan'),
                    dict(cpu_begin_ms=14), dict(commit_end_ms=11), dict(collect_end_ms=19)):
        try:
            timeline_spans(dict(row, **changes), 15, False)
        except ValueError:
            continue
        raise AssertionError(f'accepted invalid timestamps {changes}')


check_timeline()


def route():
    def frame(area, **changes):
        nonlocal index, sample
        row = dict(frame=index, sample=sample, placements='4352', blocks='64', asset_sets='64',
                   pixel_hash='', failed='0', passage='advance', area=area,
                   level='0', door_s='0.899', lamp='1', building_levels='3'*384,
                   requested_levels='3'*384, shop_lamps='0'*12,
                   resident_bytes='10', peak_rss_bytes='30', resident='0', pending='0',
                   scenery_submitted_cells='30', scenery_color_cells='24', scenery_shadow_cells='16',
                   loaded='1', evicted='1', released='1', init_ms='10', first_frame_ms='11',
                   cpu_ms='1', gpu_ms='2', gpu_interval_ms='3', commit_interval_ms='4',
                   stream_ms='0.2', update_ms='0.3', submit_ms='0.2', encode_ms='0.5')
        row.update(changes)
        index += 1
        sample += row['passage'] != 'wait'
        return row

    index = sample = 0
    for i in range(1800):
        yield frame('flight', cpu_ms='50' if i < 60 else '1')
    for i, (lap, cell, shop) in enumerate(VISITS):
        for area in ('approach', 'entrance', 'inside', 'exit'):
            if i == 0 and area == 'entrance':
                yield frame(area, passage='wait', level='2', gpu_interval_ms='20')
            yield frame(area, visit=lap, visit_cell=cell, visit_shop=shop,
                        building_levels='0'+'3'*383, resident_bytes='20')
        if i % 6 == 5:
            lamps = ('111111000000', '1'*12, '000000111111', '0'*12)[i//6]
            yield frame('overview', shop_lamps=lamps)


rows = list(route())


def check_sweep():
    extra = []
    for cell in range(64):
        levels = '3'*(6*cell) + '222222' + '3'*(6*(63-cell))
        extra.append(dict(rows[-1], frame=len(rows)+cell, sample=rows[-1]['sample']+cell+1,
                          area='sweep', building_levels=levels, requested_levels=levels))
    extra.append(dict(rows[-1], frame=len(rows)+64, sample=rows[-1]['sample']+65))
    result = summarize(rows + extra, True, False)
    assert result['sweep'] == dict(cells=64, first_sample=rows[-1]['sample']+1, samples=65)
    assert result['times']['sweep']['gpu_ms']['count'] == 64
    images = select_frames(dict(r, shop_doors='0') for r in [rows[-1]]+extra)
    assert len(images) == 66
    again = [dict(r, frame=r['frame']+65, sample=r['sample']+65, visit='2') for r in extra]
    twice = summarize(rows + extra + again, True, False)
    assert twice['sweep'] == result['sweep']
    assert twice['revisit'] == dict(cells=64, first_sample=extra[-1]['sample']+1, samples=65,
                                    lag_frames=0)
    images = select_frames(dict(r, shop_doors='0') for r in [rows[-1]]+extra+again)
    assert len(images) == 130
    for bad in (extra[:-1]+[dict(extra[-1], pending='1')]+again,
                extra+[dict(again[0], building_levels='3'*384)]+again[1:]):
        try:
            summarize(rows + bad, True, False)
        except ValueError:
            continue
        raise AssertionError('accepted an incomplete second sweep')
    for changes in (dict(building_levels='3'*384), dict(shop_lamps='1'*12), dict(area='street')):
        try:
            summarize(rows + extra[:2]+[dict(extra[2], **changes)]+extra[3:], True, False)
        except ValueError:
            continue
        raise AssertionError(f'accepted incomplete sweep {changes}')


check_sweep()
assert summarize((dict(r, variant_id='c'*64) for r in rows), True, False)['variant_id'] == 'c'*64
run = summarize(rows, True, False)
assert run['visits'] == 24 and run['waits']['entrance'] == 1 and run['peak_bytes'] == 20
assert run['scenery_cells'] == dict(color=24, shadow=16, submitted=30)
assert run['worst_p99_ms'] == 3 and run['times']['all']['cpu_ms']['maximum'] == 1
assert run['times']['all']['gpu_interval_ms']['over_60'] == 1
assert run['times']['switch']['gpu_interval_ms']['maximum'] == 20
assert run['longest_completion_interval'] == dict(
    frame=1801, sample=1801, area='entrance', cpu_ms=1, gpu_ms=2, gpu_interval_ms=20,
    commit_interval_ms=4, start_after_previous_end_ms=18, commit_interval_3_later_ms=4)
slow = run['completion_overruns']
assert slow['count'] == 1 and slow['switch_frames'] == 1
assert slow['start_after_previous_end_ms']['median'] == 18
assert slow['post_commit_gap_lower_bound_ms']['median'] == 13
assert slow['commit_interval_3_later_ms']['median'] == 4
assert run['lod']['far_requests'] == 0 and run['lod']['max_far_wait_ms'] is None
paced = summarize((dict(r, pace_hz='120') for r in rows), True, True)
assert 'gpu_interval_ms' not in paced['times']['all'] and 'worst_p99_ms' not in paced
assert 'longest_completion_interval' not in paced and 'completion_overruns' not in paced
assert 'timeline' not in paced and 'timeline' not in run
assert 'occlusion' not in run and 'occlusion_ms' not in run['times']['all']
culled = [dict(r, occlusion_ms='0.1', hidden_placements='140', hidden_hlods='5',
               hlod='20', draws='46', occlusion_bytes='240000') for r in rows]
culled[0].update(occlusion_bytes='400000', occlusion_ms='10')
culled[75].update(hidden_placements='0', hidden_hlods='0')
trial = summarize(culled, True, False)
assert trial['occlusion'] == dict(peak_bytes=400000, median_placements=140,
                                  median_hlods=5, active_frames=len(culled)-61)
assert trial['median_draws'] == 46 and trial['times']['all']['occlusion_ms']['maximum'] == .1
shared = [dict(r, shared_position_draws='40', scenery_position_bytes='3',
               hlod_position_bytes='4', hlod_bytes='10') for r in culled]
shared[62]['shared_position_draws'] = '46'
shared[65]['shared_position_draws'] = '0'
assert summarize(shared, True, False)['shared_positions'] == dict(
    scenery_bytes=3, hlod_bytes=4, median_draws=40, peak_draws=46)
for changes in ({'shared_position_draws': '47'}, {'scenery_position_bytes': '4'},
                {'hlod_position_bytes': '-1'}, {'hlod_bytes': '3'}):
    bad = shared.copy()
    bad[100] = dict(bad[100], **changes)
    try:
        summarize(bad, True, False)
    except ValueError:
        continue
    raise AssertionError(f'accepted {changes}')
for changes in ({'hidden_placements': '3969'}, {'hidden_hlods': '21'}, {'occlusion_ms': 'nan'},
                {'occlusion_bytes': '-1'}):
    bad = culled.copy()
    bad[100] = dict(bad[100], **changes)
    try:
        summarize(bad, True, False)
    except ValueError:
        continue
    raise AssertionError(f'accepted {changes}')


def timed_route():
    for i, row in enumerate(rows):
        now = i * 10
        yield dict(row, pace_hz='120', target_ms=now, cpu_begin_ms=now+1, commit_begin_ms=now+2,
                   commit_end_ms=now+3, kernel_begin_ms=now+3, kernel_end_ms=now+4,
                   gpu_begin_ms=now+5, gpu_end_ms=now+7, collect_begin_ms=now+20,
                   collect_end_ms=now+21, gpu_ms=2)


timed = list(timed_route())
for i in (1, 100, 101, 150):
    timed[i] = dict(timed[i], gpu_begin_ms=i*10+7, gpu_end_ms=i*10+9)
report = summarize(iter(timed), True, True)['timeline']
assert report['warmup']['target_to_end_ms']['count'] == 60
assert report['warmup']['target_to_end_ms']['over_120'] == 1
assert report['warmup']['target_to_end_ms']['over_60'] == 0
assert report['warmup']['commit_to_gpu_ms']['maximum'] == 4
assert report['all']['target_to_end_ms']['over_120'] == 3
assert report['all']['target_to_end_ms']['p99'] == 7
assert report['all']['target_to_end_ms']['p99_9'] == 9
assert report['all']['target_to_end_ms']['within_120_percent'] == (
    100 * (len(timed) - 60 - 3) / (len(timed) - 60))
single = list(timed_route())
single[150] = timed[150]
assert summarize(single, True, True)['timeline']['all']['target_to_end_ms']['p99_9'] == 7
assert report['over_120']['after_scheduling_ms']['median'] == 3
assert report['first_over_120']['target_to_end_ms']['count'] == 2
assert report['largest_at_start'] == {'after_scheduling_ms': 2}
assert report['worst']['frame'] == 100 and report['longest_over_120'] == 2
areas = report['by_area']
assert areas['flight']['target_to_end_ms']['over_120'] == 3
assert areas['flight']['commit_to_gpu_ms']['maximum'] == 4
assert sum(s['driver_ms']['count'] for s in areas.values()) == len(timed) - 60
timed[100] = dict(timed[100], kernel_begin_ms='', kernel_end_ms='')
partial = summarize(timed, True, True)['timeline']
assert partial['largest_at_start'] == {'unresolved_ms': 1, 'after_scheduling_ms': 1}
flight = partial['by_area']['flight']
assert flight['driver_ms']['count'] == flight['target_to_end_ms']['count'] - 1

# Exclude warmup, keep consecutive late frames separate and never wrap the last slot.
steady = rows.copy()
steady[0] = dict(rows[0], gpu_interval_ms='20')
steady[1801] = dict(rows[1801], gpu_interval_ms='3')
assert summarize(steady, True, False)['completion_overruns'] == dict(count=0, switch_frames=0)
steady[-1] = dict(steady[-1], gpu_interval_ms='9', gpu_ms='10')
tail = summarize(steady, True, False)['completion_overruns']
assert tail['start_after_previous_end_ms']['median'] == -1
assert tail['post_commit_gap_lower_bound_ms']['median'] == 0
assert tail['commit_interval_3_later_ms'] is None
steady[60] = dict(steady[60], gpu_interval_ms='9', commit_interval_ms='1')
steady[61] = dict(steady[61], gpu_interval_ms='10', commit_interval_ms='2')
steady[63] = dict(steady[63], commit_interval_ms='8')
steady[64] = dict(steady[64], commit_interval_ms='18')
mixed = summarize(steady, True, False)['completion_overruns']
assert mixed['count'] == 3 and mixed['switch_frames'] == 1  # Last exit to overview.
assert mixed['gpu_ms']['over_120'] == 1 and mixed['commit_interval_ms']['median'] == 2
lower = mixed['post_commit_gap_lower_bound_ms']
assert lower['count'] == 2 and lower['maximum'] == 5  # Exclude the first measured frame.
later = mixed['commit_interval_3_later_ms']
assert later['count'] == 2 and later['median'] == 13 and later['over_60'] == 1

# A request can finish after several unchanged samples, or be withdrawn.
delayed = rows.copy()
for i, (wanted, shown) in enumerate(('23', '22', '02', '02', '00', '33', '23', '33', '03'), 10):
    delayed[i] = dict(rows[i], requested_levels=wanted+'3'*383, building_levels=shown+'3'*383)
delayed[24] = dict(rows[24], requested_levels='13'+'3'*382, building_levels='21'+'3'*382)
for paced in (False, True):
    result = summarize((dict(r, pace_hz='120') if paced else r for r in delayed), True, paced)
    assert result['lod'] == dict(coarser_frames=6, finer_frames=run['lag_frames'] + 1,
                                 max_detail_wait_ms=8, missed_detail_requests=1, far_requests=2,
                                 missed_far_requests=1, delayed_far_requests=1, max_far_wait_ms=4)

last = rows[:-1] + [dict(rows[-1], gpu_interval_ms='30')]
assert summarize(last, True, False)['longest_completion_interval']['commit_interval_3_later_ms'] is None

for i, changes in [(0, {'pixel_hash': '123'}), (5, {'variant_id': 'd'*64}),
                   (120, {'gpu_ms': ''}), (200, {'gpu_ms': 'nan'}),
                   (0, {'init_ms': 'nan'}), (-1, {'peak_rss_bytes': '0'}),
                   (12, {'commit_interval_ms': 'nan'}), (1800, {'building_levels': '4'*384}),
                   (1800, {'requested_levels': '-'*384}),
                   (120, {'scenery_submitted_cells': '5'}), (12, {'scenery_color_cells': '65'}),
                   (10, {'scenery_shadow_cells': '3'}),
                   (1800, {'visit_cell': '1'}), (1802, {'level': '2'}), (-1, {'pending': '1'}),
                   (-1, {'released': '0'}), (-1, {'resident_bytes': '20'}), (-1, {'area': 'inside'})]:
    broken = rows.copy()
    broken[i] = dict(rows[i], **changes)
    try:
        summarize(broken, True, False)
    except ValueError:
        continue
    raise AssertionError(f'accepted {i}, {changes}')
