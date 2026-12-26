"""Exercise the district acceptance rules without Metal, clocks or town assets."""
import csv
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
from district import VISITS, summarize, timeline_spans
from district_images import replay, select_frames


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


check_frame_selection()


def check_occlusion_replay():
    original = dict(frame='7', sample='7', time_s='1', area='inside', visit_cell='0',
                    visit_shop='baker', shop_doors='1', shop_lamps='1', door_target_open='1',
                    building_levels='0', hlod_mask='3', reused='0', shadow_draws='3',
                    occlusion_ms='0.1', hidden_hlods='1', hidden_placements='23', draws='7')

    def run(args, stdout):
        row = dict(original, pixel_hash='123')
        if '--all-placements' in args:
            row['draws'] = '12'
        else:
            assert '--occlusion' in args
            row['hidden_placements'] = '23'
        writer = csv.DictWriter(stdout, fieldnames=list(row))
        writer.writeheader()
        writer.writerow(row)
        return subprocess.CompletedProcess(args, 0)

    def check(occlusion):
        with tempfile.TemporaryDirectory() as tmp, patch('district_images.subprocess.run', run):
            images = replay([], Path(tmp), [original], 'building_levels', occlusion=occlusion)
            assert list(images) == ['123']

    check(False)
    check(True)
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
    for changes in (dict(kernel_end_ms=13), dict(kernel_begin_ms='', kernel_end_ms='nan'),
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
assert report['all']['target_to_end_ms']['over_120'] == 3
assert report['over_120']['after_scheduling_ms']['median'] == 3
assert report['first_over_120']['target_to_end_ms']['count'] == 2
assert report['worst']['frame'] == 100 and report['longest_over_120'] == 2
areas = report['by_area']
assert areas['flight']['target_to_end_ms']['over_120'] == 3
assert areas['flight']['commit_to_gpu_ms']['maximum'] == 4
assert sum(s['driver_ms']['count'] for s in areas.values()) == len(timed) - 60
timed[100] = dict(timed[100], kernel_begin_ms='', kernel_end_ms='')
flight = summarize(timed, True, True)['timeline']['by_area']['flight']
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

for i, changes in [(0, {'pixel_hash': '123'}), (120, {'gpu_ms': ''}), (200, {'gpu_ms': 'nan'}),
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
