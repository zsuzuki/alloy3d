"""Optional full-tile River Town replay. Never edit the external dataset."""
import csv
import json
from pathlib import Path
import subprocess
import sys

exe, shaders, build = sys.argv[1:]
root = Path(build)
folders = ('building-lod', 'building-lod-shop_house_02', 'building-lod-shop_house_03',
           'building-lod-warehouse_01')
if not (root / 'building-distant/sizes.json').is_file() or any(
        not (root / folder / 'distant.glb').is_file() for folder in folders):
    print('Skipping the district replay, missing optional distant exteriors')
    sys.exit(77)

manifest = root / 'assets/town.json'
ids = [p['id'] for p in json.loads(manifest.read_text())['placements'] if p['enterable']]
stops = ['spindle', 'baker', 'lane', 'herbs', 'wharf', 'east_store']
order = ['baker', 'spindle', 'herbs', 'lane', 'wharf', 'east_store']
assert sorted(ids) == sorted(stops)


def replay(side, *args):
    result = subprocess.run([exe, shaders, manifest, '--district', str(side), '--verify', *args],
                            capture_output=True, text=True)
    if result.returncode == 77:
        sys.exit(77)
    assert result.returncode == 0, result.stderr
    rows = list(csv.DictReader(result.stdout.splitlines()))
    assert rows and all(r['pixel_hash'] for r in rows)
    for row in rows:
        assert int(row['blocks']) == int(row['asset_sets']) == side ** 2
        assert int(row['placements']) == 68 * side ** 2
        levels = row['building_levels']
        assert len(levels) == 6 * side ** 2 and set(levels) <= set('0123')
        mask = sum(1 << i for i in range(side ** 2) if levels[6*i:6*i+6] == '333333')
        assert int(row['hlod_mask']) == mask and int(row['hlod']) == mask.bit_count()
        cell, shop = int(row['visit_cell']), row['visit_shop']
        assert row['level'] == levels[6*cell + ids.index(shop)]
        doors, lamps = row['shop_doors'].split('|'), row['shop_lamps']
        assert len(doors) == len(lamps) == 12
        assert row['door_s'] == doors[6*cell + stops.index(shop)]
        for i, (door, lamp) in enumerate(zip(doors, lamps)):
            assert (float(door) > 0) == (lamp == '1')
            if lamp == '1':
                assert levels[6*(i//6) + ids.index(stops[i%6])] != '3'
    return rows


def check_visits(rows):
    visits = [(lap, cell, shop) for lap in ('1', '2') for cell in ('0', '1') for shop in order]
    for area in ('approach', 'entrance', 'exit'):
        assert [(r['visit'], r['visit_cell'], r['visit_shop']) for r in rows
                if r['area'] == area and r['passage'] == 'advance'] == visits
    for row in rows:
        if row['area'] in ('inside', 'exit') or (
                row['area'] == 'entrance' and row['passage'] == 'advance'):
            assert row['level'] == '0' and row['door_s'] == '0.899' and row['lamp'] == '1'
        if row['area'] == 'approach':
            half = row['visit_shop'] in ('baker', 'wharf')
            assert row['door_s'] == ('0' if row['visit'] == '1' else '0.45' if half else '0.899')
            assert row['door_target_open'] == str(int(row['visit'] == '2' and not half))
    overviews = [r for r in rows if r['area'] == 'overview' and r['passage'] == 'advance']
    assert [r['shop_lamps'] for r in overviews] == ['111111000000', '1'*12, '000000111111', '0'*12]
    assert rows[-1]['pixel_hash'] == rows[0]['pixel_hash']


def compare(rows, reference):
    assert len(rows) == len(reference)
    for row, ref in zip(rows, reference):
        for field in ('sample', 'time_s', 'visit_cell', 'visit_shop', 'area', 'shop_doors',
                      'shop_lamps', 'building_levels', 'hlod_mask', 'draws', 'pixel_hash'):
            assert row[field] == ref[field], (row['frame'], field, row[field], ref[field])
        if row['reused'] == '0':
            assert row['shadow_draws'] == ref['shadow_draws']


baseline = replay(8, '--world-shadows')
assert len(baseline) == 329 and all(r['passage'] == 'advance' for r in baseline)
check_visits(baseline)
compare(replay(8), baseline)
