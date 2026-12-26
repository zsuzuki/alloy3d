"""Verify transitions against independent, forced-level renders with uncached shadows."""
import csv
from itertools import groupby
import json
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile

exe, shaders, build = sys.argv[1:]
root = Path(build)


def replay(*args, folder=root / 'building-lod', error=None):
    result = subprocess.run([exe, shaders, root / 'assets/town.json', '--building-lod',
                             folder, '--verify', *args],
                            text=True, capture_output=True)
    if result.returncode == 77:
        sys.exit(77)
    if error:
        assert result.returncode == 1 and error in result.stderr, result.stderr
        return
    assert result.returncode == 0, result.stderr
    return list(csv.DictReader(result.stdout.splitlines()))


def check_stream(mode, selected, fixed):
    # Unpaced runs may skip any intermediate level. Only compare the level
    # actually displayed and the invariants that hold for all worker schedules.
    indices = {r['time_s']: i for i, r in enumerate(selected)}

    def compare(rows):
        assert list(dict.fromkeys(r['time_s'] for r in rows)) == list(indices)
        for i, r in enumerate(rows):
            j = indices[r['time_s']]
            assert r['requested_level'] == selected[j]['level']
            assert int(r['loaded']) - int(r['evicted']) == int(r['resident'])
            assert int(r['released']) <= int(r['evicted'])
            assert int(r['level_bytes']) <= int(r['resident_bytes'])
            if i:
                assert 0 <= int(r['loaded']) - int(rows[i-1]['loaded']) <= 1
            ref = fixed[int(r['level'])][j]
            for key in ('door_s', 'lamp', 'draws', 'triangles', 'level_bytes', 'pixel_hash'):
                assert r[key] == ref[key], (mode, i, key)
            if r['reused'] == '0':
                assert r['shadow_draws'] == ref['shadow_draws']

    rows = replay(*mode, '--stream')
    assert len(rows) == len(selected) and all(r['failed'] == '0' for r in rows)
    compare(rows)

    # Separate progress test. Hold each point until the cache has settled,
    # including the frame pins. No arbitrary count of extra camera samples.
    rows = replay(*mode, '--stream', '--settle')
    compare(rows)
    assert all(r['failed'] == '0' for r in rows)
    for _, group in groupby(rows, lambda r: r['time_s']):
        last = list(group)[-1]
        assert last['level'] == last['requested_level'] and last['pending'] == '0'
        assert last['evicted'] == last['released']
        assert last['resident_bytes'] == last['level_bytes']
    first, end = rows[0], rows[-1]
    assert 0 < float(first['init_ms']) <= float(first['first_frame_ms'])
    assert first['loaded'] == first['resident'] == end['resident'] == '2'
    assert int(end['released']) > 0 and end['released'] == end['evicted']
    assert end['resident_bytes'] == first['resident_bytes'] == first['level_bytes']
    assert int(first['live_buffers']) > 0 and end['live_buffers'] == first['live_buffers']
    assert max(int(r['live_buffers']) for r in rows) > int(first['live_buffers'])
    assert any(r['released'] != r['evicted'] for r in rows)
    assert any(int(r['pending']) and r['requested_level'] != r['level'] for r in rows)

    if mode:
        return
    # Copy the GLBs too: texture paths resolve relative to the canonical GLB.
    source = root / 'building-lod'
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        for name in ['building-lod.json', 'sizes.json', 'walk.json', 'equipment.glb',
                     'shell.glb', 'visible.glb', 'far.glb', *[p.name for p in source.glob('*.png')]]:
            shutil.copyfile(source / name, folder / name)
        interior = folder / 'interior.glb'
        for replacement in [None, 'equipment.glb', 'visible.glb', 'interior.glb']:
            if replacement:
                shutil.copyfile(source / replacement, interior)
            if replacement == 'interior.glb':
                # Only the late request fails. The far model still uses boards.png.
                data = interior.read_bytes()
                assert b'boards.png' in data
                interior.write_bytes(data.replace(b'boards.png', b'absent.png'))
            failed = replay('--stream', '--settle', folder=folder)
            compare(failed)
            assert any(r['failed'] == '1' for r in failed)
            assert all(r['level'] == '1' for r in failed if r['requested_level'] == '0')
            assert failed[-1]['failed'] == '0'
        (folder / 'boards.png').unlink()
        replay('--stream', folder=folder, error='missing or invalid building texture')
        (folder / 'boards.png').write_bytes(b'not a PNG')
        replay('--stream', folder=folder, error='missing or invalid building texture')
        (folder / 'far.glb').unlink()
        replay('--stream', folder=folder, error='missing building GLB')


def check_visits(selected):
    source = root / 'building-lod'
    walk = json.loads((source / 'walk.json').read_text())
    frames = walk['frames']
    indices = {p['time_s']: i for i, p in enumerate(selected)}
    assert len(indices) == len(frames)
    # Render independent references for the three poses at every source camera.
    poses = [0, .45, .899]
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        for name in ['building-lod.json', 'sizes.json', 'equipment.glb', 'shell.glb',
                     'visible.glb', 'far.glb', 'interior.glb', *[p.name for p in source.glob('*.png')]]:
            shutil.copyfile(source / name, folder / name)
        walk['frames'] = [dict(point, time_s=k * len(frames) + j, door_time_s=pose)
                          for k, pose in enumerate(poses) for j, point in enumerate(frames)]
        (folder / 'walk.json').write_text(json.dumps(walk))
        refs = [replay('--level', str(level), '--world-shadows', folder=folder)
                for level in range(3)]
        (folder / 'interior.glb').unlink()
        shutil.copyfile(source / 'walk.json', folder / 'walk.json')
        blocked = replay('--stream', '--visit', folder=folder)
        assert blocked[-1]['area'] == 'entrance' and blocked[-1]['passage'] == 'blocked'
        assert blocked[-1]['failed'] == '1' and blocked[-1]['level'] != '0'
        assert not any(r['area'] in ('inside', 'exit') for r in blocked)

    def compare(rows):
        for r in rows:
            j = indices[r['time_s']]
            pose = poses.index(float(r['door_s']))
            ref = refs[int(r['level'])][pose * len(frames) + j]
            for key in ('lamp', 'draws', 'triangles', 'level_bytes', 'pixel_hash'):
                assert r[key] == ref[key], (r['frame'], j, pose, key)
            if r['reused'] == '0':
                assert r['shadow_draws'] == ref['shadow_draws']

    compare(blocked)
    for args in [('--stream',), ('--part-delay', '20')]:
        rows = replay('--visit', *args)
        compare(rows)
        assert not any(r['passage'] == 'blocked' for r in rows)
        banks = [r for r in rows if r['area'] == 'bank' and r['passage'] == 'advance']
        assert [(r['door_s'], r['door_target_open'], r['lamp']) for r in banks] == [
            ('0.45', '1', '1'), ('0.899', '1', '1'), ('0.45', '0', '1'), ('0', '0', '0')]
        assert all(r['level'] == '2' for r in banks)
        if '--stream' in args:
            assert all(r['resident'] == '2' and r['evicted'] == r['released'] and
                       r['live_buffers'] == rows[0]['live_buffers'] for r in banks)
            assert int(banks[-1]['released']) > int(banks[1]['released']) > 0
        for visit in ('1', '2'):
            trip = [r for r in rows if r['visit'] == visit]
            entry = [r for r in trip if r['area'] == 'entrance']
            assert entry[-1]['passage'] == 'advance' and entry[-1]['level'] == '0'
            assert all(r['passage'] == 'wait' and r['time_s'] == entry[-1]['time_s']
                       and r['door_s'] == '0.899' and r['level'] != '0' for r in entry[:-1])
            if '--part-delay' in args:
                assert len(entry) > 1
            indoor = [r for r in trip if r['area'] in ('inside', 'exit')]
            assert [r['area'] for r in indoor] == ['inside'] * 3 + ['exit']
            assert all(r['level'] == '0' and r['door_s'] == '0.899' and r['lamp'] == '1'
                       for r in indoor)
        assert rows[0]['pixel_hash'] == rows[-1]['pixel_hash']


def check_shop_visits(other):
    args = ('--add-lod', 'shop_house_02', other, '--visit')
    order = ['baker', 'spindle', 'lane'] * 2
    shops = ('spindle', 'baker', 'lane')

    def check_frames(rows, reference_args):
        # Render what the worker actually delivered, including repeated waits.
        # A reference uses intact GLBs even when the test removed an interior.
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / 'observed.txt'
            trace.write_text(''.join(f"{r['sample']} {r['building_levels']}\n" for r in rows))
            refs = replay(*reference_args, '--world-shadows', '--visit-reference', trace)
        assert len(rows) == len(refs)
        for i, (r, ref) in enumerate(zip(rows, refs)):
            for key in ('time_s', 'visit_shop', 'area', 'level', 'door_s', 'lamp',
                        'shop_doors', 'shop_lamps', 'draws', 'pixel_hash'):
                assert r[key] == ref[key], (i, key)
            if r['reused'] == '0':
                assert r['shadow_draws'] == ref['shadow_draws']
            k = shops.index(r['visit_shop'])
            assert r['level'] == r['building_levels'][k]
            assert r['lamp'] == r['shop_lamps'][k]
            assert r['door_s'] == r['shop_doors'].split('|')[k]
            if i:
                prev = rows[i-1]
                assert 0 <= int(r['loaded']) - int(prev['loaded']) <= 1
                for j in range(3):
                    if j != k:
                        assert r['shop_lamps'][j] == prev['shop_lamps'][j]
                        assert r['shop_doors'].split('|')[j] == prev['shop_doors'].split('|')[j]
            if r['passage'] == 'wait':
                assert r['area'] in ('entrance', 'bank')
                assert rows[i+1]['sample'] == r['sample']
                if r['area'] == 'entrance':
                    assert r['level'] != '0' and r['requested_level'] == '0'
            if r['area'] in ('inside', 'exit') or (
                    r['area'] == 'entrance' and r['passage'] == 'advance'):
                assert r['level'] == '0' and r['lamp'] == r['door_target_open'] == '1'
                assert r['door_s'] == '0.899'

    ref = replay(*args, '--world-shadows')
    settled = replay(*args, '--stream', '--settle')
    last = {r['sample']: r for r in settled}
    assert len(last) == len(ref)
    for row in ref:
        for key in ('draws', 'pixel_hash', 'building_levels', 'shop_lamps', 'shop_doors'):
            assert last[row['sample']][key] == row[key]

    rows = replay(*args, '--stream')
    check_frames(rows, args)
    assert all(r['failed'] == '0' and r['passage'] != 'blocked' for r in rows)
    for area in ('entrance', 'exit'):
        assert [r['visit_shop'] for r in rows
                if r['area'] == area and r['passage'] == 'advance'] == order
    assert sum(r['area'] == 'inside' for r in rows) == 18
    banks = [r for r in rows if r['area'] == 'bank' and r['passage'] == 'advance']
    assert [(r['shop_doors'], r['shop_lamps']) for r in banks] == [
        ('0.899|0.45|0.899', '111'), ('0|0|0', '000')]
    assert all(r['building_levels'] == '222' and r['resident'] == '4' and
               r['pending'] == '0' and r['released'] == r['evicted'] and
               r['live_buffers'] == rows[0]['live_buffers'] for r in banks)
    assert int(banks[1]['released']) > int(banks[0]['released']) > 0
    assert rows[0]['pixel_hash'] == banks[-1]['pixel_hash']
    # The first shop is still half closed when we return. The two other
    # doors remain open until we have walked back out of those shops.
    arrival = next(r for r in rows if r['visit'] == '2' and r['visit_shop'] == 'baker')
    assert arrival['door_s'] == '0.45' and arrival['door_target_open'] == '0'
    exits = [r['shop_lamps'] for r in rows if r['area'] == 'exit']
    assert exits == ['010', '110', '111', '111', '101', '001']

    # A failed request for spindle can overlap a successful bakery entrance.
    # A failed shared interior instead blocks both bakeries, not spindle.
    for broken, blocked in [(root / 'building-lod', {'spindle'}), (other, {'baker', 'lane'})]:
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / 'incomplete'
            folder.mkdir()
            for name in ['building-lod.json', 'sizes.json', 'equipment.glb', 'shell.glb',
                         'visible.glb', 'far.glb', *[p.name for p in broken.glob('*.png')]]:
                shutil.copyfile(broken / name, folder / name)
            if broken != other:
                shutil.copyfile(broken / 'walk.json', folder / 'walk.json')
            failed = replay('--visit', '--stream', '--settle', '--add-lod', 'shop_house_02',
                            folder if broken == other else other,
                            folder=folder if broken != other else root / 'building-lod')
        check_frames(failed, args)
        denied = [r for r in failed if r['passage'] == 'blocked']
        assert [r['visit_shop'] for r in denied] == [s for s in order if s in blocked]
        assert all(r['area'] == 'entrance' and r['failed'] == '1' for r in denied)
        assert all(r['visit_shop'] not in blocked for r in failed if r['area'] in ('inside', 'exit'))
        assert [r['visit_shop'] for r in failed if r['area'] == 'exit'] == [
            s for s in order if s not in blocked]
        assert any(r['area'] == 'inside' and r['failed'] == '1' for r in failed)
        assert failed[-1]['area'] == 'bank' and failed[-1]['passage'] == 'advance'


def check_block():
    # Use spindle geometry at the baker/lane transforms. The two asset IDs
    # have the same v1 equipment contract. Never touch the production package.
    source = root / 'building-lod'
    with tempfile.TemporaryDirectory() as tmp:
        other = Path(tmp)
        for name in ['sizes.json', 'equipment.glb', 'shell.glb', 'visible.glb', 'far.glb',
                     'interior.glb', *[p.name for p in source.glob('*.png')]]:
            shutil.copyfile(source / name, other / name)
        spec = json.loads((source / 'building-lod.json').read_text())
        spec.update(asset='shop_house_02', placement='baker')
        (other / 'building-lod.json').write_text(json.dumps(spec))
        args = ('--add-lod', 'shop_house_02', other)
        replay('--add-lod', 'warehouse_01', other, error='unexpected building asset')
        reference = replay(*args, '--world-shadows')
        rows = replay(*args, '--stream', '--settle')
        assert rows[0]['loaded'] == rows[0]['resident'] == '4'
        assert all(r['failed'] == '0' for r in rows)
        levels = {r['building_levels'] for r in rows}
        assert {'222', '000'} <= levels and any(s[1] != s[2] for s in levels)
        for prev, row in zip(rows, rows[1:]):
            assert 0 <= int(row['loaded']) - int(prev['loaded']) <= 1
            changes = sum(a != b for a, b in zip(prev['building_levels'], row['building_levels']))
            assert changes == int(row['rebuilt'])
        parts = [{'equipment', 'shell', 'visible', 'interior'},
                 {'equipment', 'shell', 'visible'}, {'equipment', 'far'}]
        last = {r['time_s']: r for r in rows}
        assert len(last) == len(reference) == 85
        for ref in reference:
            row = last[ref['time_s']]
            for key in ('building_levels', 'draws', 'pixel_hash', 'lamp'):
                assert row[key] == ref[key], (row['time_s'], key)
            spindle, baker, lane = map(int, row['building_levels'])
            assert int(row['resident']) == len(parts[spindle]) + len(parts[baker] | parts[lane])
            assert row['released'] == row['evicted'] and row['pending'] == '0'
        check_shop_visits(other)
        # Same filename, different asset. Only the two additional placements
        # must keep their previous level when this interior is unavailable.
        (other / 'interior.glb').unlink()
        failed = replay(*args, '--stream', '--settle')
        assert any(r['failed'] == '1' and r['level'] == '0' for r in failed)
        assert all('0' not in r['building_levels'][1:] for r in failed)
        assert failed[-1]['failed'] == '0'


check_block()
bakery = root / 'building-lod-shop_house_02'
if (bakery / 'building-lod.json').is_file():
    check_shop_visits(bakery)

for mode in [[], ['--hold-half']]:
    selected = replay(*mode)
    split = replay(*mode, '--split-shadows')
    assert len(split) == len(selected)
    for i, (full, overlay) in enumerate(zip(selected, split)):
        assert full['pixel_hash'] == overlay['pixel_hash'], (mode, i)
        assert full['reused'] == overlay['reused']
        assert int(overlay['shadow_bytes']) - int(full['shadow_bytes']) == 2048**2 * 4
        if i and selected[i-1]['door_s'] != full['door_s']:
            assert int(overlay['shadow_draws']) == 9 < int(full['shadow_draws'])
        else:
            assert full['shadow_draws'] == overlay['shadow_draws']
    fixed = [replay(*mode, '--level', str(level), '--world-shadows') for level in range(3)]
    assert len(selected) == 85 and all(len(rows) == len(selected) for rows in fixed)
    check_stream(mode, selected, fixed)
    delayed = replay(*mode, '--part-delay', '1')
    assert len(delayed) == len(selected)
    assert [r['requested_level'] for r in delayed] == [r['level'] for r in selected]
    # Shell and visible take two frames, interior and far one each. Dropping
    # interior on the way out needs no load.
    waits = [(i, r['level'], r['sim_ready_parts']) for i, r in enumerate(delayed)
             if r['requested_level'] != r['level']]
    assert waits == [(2, '2', '2'), (3, '2', '3'), (11, '1', '3'), (83, '1', '3')], waits
    for i, row in enumerate(delayed):
        level = int(row['level'])
        ref = fixed[level][i]
        for key in ('time_s', 'door_s', 'lamp', 'draws', 'triangles', 'level_bytes', 'pixel_hash'):
            assert row[key] == ref[key], (mode, i, level, key)
        if row['level'] == row['requested_level']:
            assert int(row['sim_ready_parts']) == 4 - level
        if row['reused'] == '0':
            assert row['shadow_draws'] == ref['shadow_draws']
    assert [int(k) for k, _ in groupby(row['level'] for row in selected)] == [2, 1, 0, 1, 2]
    assert sum(row['reused'] == '0' for row in selected) == (5 if mode else 7)
    for i, row in enumerate(selected):
        level = int(row['level'])
        ref = fixed[level][i]
        for key in ('time_s', 'door_s', 'lamp', 'draws', 'pixel_hash'):
            assert row[key] == ref[key], (i, level, key)
        assert row['pixel_hash'] and int(row['triangles']) == [11405, 10169, 3879][level]
        assert 0 < int(row['level_bytes']) <= int(row['resident_bytes'])
        assert int(ref['shadow_draws']) > 0 and ref['reused'] == '0'
        if mode:
            assert row['lamp'] == '1' and abs(float(row['door_s']) - .45) < 1e-5
        elif float(row['door_s']) > 0:
            assert row['lamp'] == '1'
    if mode:
        assert selected[0]['pixel_hash'] == selected[-1]['pixel_hash']
    else:
        assert selected[0]['lamp'] == '0' and selected[-1]['lamp'] == '1'
        assert selected[39]['level'] == selected[43]['level'] == '0'
        assert len({selected[i]['pixel_hash'] for i in [39, 40, 41]}) == 3
        check_visits(selected)
