"""Six-building v1 baseline with optional external River Town assets."""
import csv
from itertools import groupby
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

exe, shaders, build = sys.argv[1:]
root = Path(build)
extra = ('shop_house_02', 'shop_house_03', 'warehouse_01')
folders = {'shop_house_01': root / 'building-lod',
           **{asset: root / f'building-lod-{asset}' for asset in extra}}
for directory in folders.values():
    if not directory.is_dir():
        print(f'Skipping six-building test, missing {directory}')
        sys.exit(77)

town = json.loads((root / 'assets/town.json').read_text())
places = [p for p in town['placements'] if p['enterable']]
ids = [p['id'] for p in places]
assert set(ids) == {'spindle', 'baker', 'lane', 'herbs', 'wharf', 'east_store'} and len(ids) == 6
assets = [p['asset'] for p in places]
levels = {a: json.loads((d / 'building-lod.json').read_text())['levels'] for a, d in folders.items()}
sizes = {a: json.loads((d / 'sizes.json').read_text())['displays'] for a, d in folders.items()}


def replay(*args, warehouse=folders['warehouse_01'], error=None):
    cmd = [exe, shaders, root / 'assets/town.json', '--building-lod', folders['shop_house_01']]
    for asset in extra:
        cmd.extend(['--add-lod', asset, warehouse if asset == 'warehouse_01' else folders[asset]])
    result = subprocess.run([*cmd, '--verify', *args], capture_output=True, text=True)
    if result.returncode == 77:
        sys.exit(77)
    if error:
        assert result.returncode == 1 and error in result.stderr, result.stderr
        return
    assert result.returncode == 0, result.stderr
    rows = list(csv.DictReader(result.stdout.splitlines()))
    assert rows and all(r['pixel_hash'] for r in rows)
    return rows


def check_stream(rows, expected):
    # Never assume how many frames the worker needs, or that it displays
    # every intermediate level. The current display must be fully resident.
    assert rows[0]['loaded'] == rows[0]['resident'] == '8'
    assert list(dict.fromkeys(int(r['sample']) for r in rows)) == list(range(len(expected)))
    for i, row in enumerate(rows):
        active = row['building_levels']
        assert len(active) == 6 and set(active) <= set('012')
        assert row['requested_levels'] == expected[int(row['sample'])]['building_levels']
        assert row['level'] == active[ids.index('spindle')]
        assert int(row['building_triangles']) == sum(
            sizes[a][f'lod{k}']['triangles'] for a, k in zip(assets, active))
        assert int(row['loaded']) - int(row['evicted']) == int(row['resident'])
        assert int(row['released']) <= int(row['evicted']) and int(row['pending']) <= 4
        if i:
            prev = rows[i - 1]
            assert 0 <= int(row['loaded']) - int(prev['loaded']) <= 1
            assert sum(a != b for a, b in zip(prev['building_levels'], active)) == int(row['rebuilt'])


def compare(rows, refs):
    assert len(rows) == len(refs)
    for row, ref in zip(rows, refs):
        for key in ('sample', 'time_s', 'building_levels', 'building_triangles', 'door_s',
                    'lamp', 'draws', 'pixel_hash'):
            assert row[key] == ref[key], (row['frame'], key, row[key], ref[key])
        if row['reused'] == '0':
            assert row['shadow_draws'] == ref['shadow_draws']


def compare_observed(rows, trace):
    # Re-render the exact active levels from intact files with uncached shadows.
    trace.write_text(''.join(f"{r['sample']} {r['building_levels']}\n" for r in rows))
    compare(rows, replay('--world-shadows', '--lod-reference', trace))


def settled(rows):
    return [list(group)[-1] for _, group in groupby(rows, lambda r: r['sample'])]


reference = replay('--world-shadows')
assert len(reference) == 85
for mode in [(), ('--settle',)]:
    stream = replay('--stream', *mode)
    check_stream(stream, reference)
    assert all(r['failed'] == '0' for r in stream)
    if mode:
        final = settled(stream)
        compare(final, reference)
        for row in final:
            keys = {(a, f) for a, k in zip(assets, row['building_levels']) for f in levels[a][int(k)]}
            assert int(row['resident']) == len(keys)
            assert row['pending'] == '0' and row['released'] == row['evicted']
        for left, right in [('wharf', 'east_store'), ('baker', 'lane')]:
            assert any(r['building_levels'][ids.index(left)] != r['building_levels'][ids.index(right)]
                       for r in final)
        assert int(final[-1]['released']) > 0
    else:
        assert len(stream) == len(reference)
        with tempfile.TemporaryDirectory() as tmp:
            compare_observed(stream, Path(tmp) / 'trace.txt')

bank = replay('--bank', '--stream')
far = replay('--bank', '--level', '2', '--world-shadows')
check_stream(bank, far)
compare(bank, far)
assert len(bank) == 27 and bank[0]['pixel_hash'] == bank[-1]['pixel_hash']
assert len({r['pixel_hash'] for r in bank}) > 1
assert all(r['building_levels'] == '222222' and r['resident'] == '8' and
           r['pending'] == r['failed'] == r['rebuilt'] == r['evicted'] == '0' and
           r['resident_bytes'] == bank[0]['resident_bytes'] for r in bank)

with tempfile.TemporaryDirectory() as tmp:
    directory = Path(tmp)
    trace = directory / 'trace.txt'
    trace.write_text('0 222\n')
    replay('--world-shadows', '--lod-reference', trace, error='invalid sample or building LOD')
    # Only the warehouse interior is missing. Its two placements retain their
    # exteriors, even when one needs detail before the other.
    source = folders['warehouse_01']
    for name in ['building-lod.json', 'sizes.json', 'equipment.glb', 'far.glb', 'shell.glb',
                 'visible.glb', *[p.name for p in source.glob('*.png')]]:
        shutil.copyfile(source / name, directory / name)
    failed = replay('--stream', '--settle', warehouse=directory)
    check_stream(failed, reference)
    compare_observed(failed, trace)
    final = settled(failed)
    assert any(r['failed'] == '1' for r in final) and final[-1]['failed'] == '0'
    for r in final:
        for asset, requested, active in zip(assets, r['requested_levels'], r['building_levels']):
            if asset == 'warehouse_01':
                assert active != '0'
            else:
                assert active == requested
