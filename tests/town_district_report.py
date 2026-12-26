"""Exercise the district acceptance rules without Metal, clocks or town assets."""
import sys

sys.path.insert(0, sys.argv[1])
from district import VISITS, summarize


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
paced = summarize((dict(r, pace_hz='120') for r in rows), True, True)
assert 'gpu_interval_ms' not in paced['times']['all'] and 'worst_p99_ms' not in paced

for i, changes in [(0, {'pixel_hash': '123'}), (120, {'gpu_ms': ''}), (200, {'gpu_ms': 'nan'}),
                   (0, {'init_ms': 'nan'}), (-1, {'peak_rss_bytes': '0'}),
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
