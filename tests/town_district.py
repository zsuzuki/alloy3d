"""Optional full-tile River Town replay. Never edit the external dataset."""
import csv
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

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


def replay(side, *args, data=root):
    result = subprocess.run([exe, shaders, data / 'assets/town.json', '--district', str(side),
                             '--verify', *args],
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
        assert int(row['hlod_mask']) == mask and int(row['hlod']) == bin(mask).count('1')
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


def check_visits(rows, missing=None):
    visits = [(lap, cell, shop) for lap in ('1', '2') for cell in ('0', '1') for shop in order]
    denied = missing in ('interior', 'equipment')
    for area in ('approach', 'entrance', 'exit'):
        expected = [v for v in visits if v[2] != 'herbs' or not denied or
                    (missing == 'interior' and area == 'approach')]
        assert [(r['visit'], r['visit_cell'], r['visit_shop']) for r in rows
                if r['area'] == area and r['passage'] == 'advance'] == expected, (area, missing)
    blocked = [r for r in rows if r['passage'] == 'blocked']
    assert len(blocked) == (4 if denied else 0)
    for r in blocked:
        assert r['visit_shop'] == 'herbs' and int(r['failed']) > 0
        assert r['area'] == ('approach' if missing == 'equipment' else 'entrance')
    for row in rows:
        if row['area'] in ('inside', 'exit') or (
                row['area'] == 'entrance' and row['passage'] == 'advance'):
            assert row['level'] == '0' and row['door_s'] == '0.899' and row['lamp'] == '1'
        if row['area'] == 'approach':
            half = row['visit_shop'] in ('baker', 'wharf')
            closed = row['visit'] == '1' or (missing == 'equipment' and row['visit_shop'] == 'herbs')
            assert row['door_s'] == ('0' if closed else '0.45' if half else '0.899')
            assert row['door_target_open'] == str(int(not closed and not half))
    overviews = [r for r in rows if r['area'] == 'overview' and r['passage'] == 'advance']
    on, off = '111011' if missing == 'equipment' else '111111', '000000'
    expected = [on + off, on + on, off + on, off + off]
    if any(r['area'] == 'sweep' for r in rows):
        expected.append(off + off)
    assert [r['shop_lamps'] for r in overviews] == expected
    if missing == 'far':
        for r in overviews[:2]:
            assert int(r['failed']) and r['building_levels'][ids.index('herbs')] in '01'
    assert rows[-1]['pixel_hash'] == rows[0]['pixel_hash']


def compare(rows, reference):
    assert len(rows) == len(reference)
    for row, ref in zip(rows, reference):
        for field in ('sample', 'time_s', 'visit_cell', 'visit_shop', 'area', 'shop_doors',
                      'shop_lamps', 'building_levels', 'hlod_mask', 'pixel_hash'):
            assert row[field] == ref[field], (row['frame'], field, row[field], ref[field])
        if 'occlusion_ms' in row:
            assert int(row['draws']) <= int(ref['draws'])
            if not int(row['hidden_placements']) and not int(row['hidden_hlods']):
                assert row['draws'] == ref['draws']
        else:
            assert row['draws'] == ref['draws']
        if row['reused'] == '0':
            assert row['shadow_draws'] == ref['shadow_draws']


baseline = replay(8, '--world-shadows', '--all-placements')
assert len(baseline) == 329 and all(r['passage'] == 'advance' for r in baseline)
check_visits(baseline)
filtered = replay(8)
assert all(r['scenery_submitted_cells'] == '64' for r in baseline)
assert any(int(r['scenery_submitted_cells']) < 64 for r in filtered)
assert any(int(r['scenery_submitted_cells']) > int(r['scenery_color_cells']) for r in filtered)
assert len({int(r['scenery_shadow_cells']) for r in filtered}) == 1
compare(filtered, baseline)
assert 'occlusion_ms' not in filtered[0]
occluded = replay(8, '--occlusion')
compare(occluded, baseline)
check_visits(occluded)
assert any(int(r['hidden_hlods']) for r in occluded)
assert any(int(r['draws']) < int(ref['draws']) and int(r['hidden_placements'])
           for r, ref in zip(occluded, filtered) if r['area'] == 'inside')
for r, ref in zip(occluded, filtered):
    assert r['reused'] == ref['reused'] and r['shadow_draws'] == ref['shadow_draws']
    assert float(r['occlusion_ms']) >= 0 and int(r['occlusion_bytes']) > 0
    if r['area'] == 'overview':
        assert r['draws'] == ref['draws'] and r['hidden_placements'] == r['hidden_hlods'] == '0'
conflict = subprocess.run([exe, shaders, manifest, '--district', '8',
                           '--occlusion', '--all-placements'], capture_output=True, text=True)
assert conflict.returncode == 1 and 'occlusion requires' in conflict.stderr


def check_timeline():
    assert 'cpu_begin_ms' not in filtered[0]
    args = [exe, shaders, manifest, '--district', '2', '--stream', '--timeline', '--sweep', '--hz', '1']
    refused = subprocess.run([*args, '--verify'], capture_output=True, text=True)
    assert refused.returncode == 1 and 'excludes readback' in refused.stderr
    result = subprocess.run(args, capture_output=True, text=True, check=True)
    timed = list(csv.DictReader(result.stdout.splitlines()))
    assert timed and timed[0]['origin_s'] and not any(r['origin_s'] for r in timed[1:])
    check_visits(timed)
    sweep = [r for r in timed if r['area'] == 'sweep']
    assert len(sweep) == 16 + 3 * 5 + 30 - 1 and all(r['shop_lamps'] == '0'*12 for r in sweep)
    assert timed[-1]['area'] == 'overview' and timed[-1]['resident_bytes'] == timed[0]['resident_bytes']
    for i, row in enumerate(timed):
        assert not row['pixel_hash'] and 'target_ms' not in row
        cpu, begin, sent, gpu, end, collect, done = (
            float(row[k + '_ms']) for k in ('cpu_begin', 'commit_begin', 'commit_end',
                                            'gpu_begin', 'gpu_end', 'collect_begin', 'collect_end'))
        assert 0 <= cpu <= begin <= sent <= collect <= done
        assert begin <= gpu < end <= done
        if row['kernel_begin_ms'] and row['kernel_end_ms']:
            assert begin <= float(row['kernel_begin_ms']) <= float(row['kernel_end_ms']) <= done
        if i >= 3:
            assert float(timed[i-3]['collect_end_ms']) <= cpu


check_timeline()


def check_streamed(side, work, missing=None, data=root, optimized=False):
    report = work / 'stream.loads.json'
    flags = ['--occlusion', '--share-positions', '--load-report', report] if optimized else []
    rows = replay(side, '--stream', *flags, data=data)
    if optimized:
        usage = json.loads(report.read_text())
        assert usage['texture_cache_limit_bytes'] == 512 << 20
        assert usage['created_textures'] >= 1
        assert 0 < usage['descriptions_ms'] < float(rows[0]['init_ms'])
        assert 0 < usage['hlod_positions_ms'] < float(rows[0]['init_ms'])
        assert len(usage['start_ms']) == len(usage['events'])
        assert usage['start_ms'][0] < 0 < usage['start_ms'][-1]
        assert usage['final_textures'] == usage['final_texture_bytes'] == 0
        assert usage['peak_textures'] == 5 and usage['peak_texture_bytes'] > 0
        assert usage['metal_before_bytes'] > 0 and usage['metal_after_bytes'] > 0
        assert {slot for slot, name, ms in usage['events'] if name == 'distant.glb'} == set(
            range(4 * side * side))
        assert any(name == 'interior.glb' for _, name, _ in usage['events'])
        assert all(ms >= 0 for _, _, ms in usage['events'])
        assert any(int(r['hidden_placements']) for r in rows)
        assert 0 < int(rows[0]['shared_position_draws']) <= int(rows[0]['draws'])
        assert int(rows[0]['scenery_position_bytes']) > 0
        assert int(rows[0]['hlod_position_bytes']) > 0
    check_visits(rows, missing)
    for prev, row in zip(rows, rows[1:]):
        assert int(row['pending']) <= 4
        assert 0 <= int(row['loaded']) - int(prev['loaded']) <= int(row['integration_limit']) <= 4
        assert int(row['loaded']) - int(row['evicted']) == int(row['resident'])
        if not missing:
            assert row['failed'] == '0'
            assert row['requested_levels'] == baseline[int(row['sample'])]['building_levels']
        if prev['passage'] == 'wait':
            assert row['sample'] == prev['sample'] and prev['area'] in ('approach', 'entrance', 'overview')
    for r in (rows[0], rows[-1]):
        assert r['resident'] == r['pending'] == r['failed'] == '0'
        assert r['loaded'] == r['released'] == r['evicted']
        # The repeated v1 HLODs can all use one additional index buffer.
        assert int(r['live_buffers']) == 2 * side ** 2 + int(optimized)
        assert r['resident_bytes'] == r['hlod_bytes']
    assert int(rows[-1]['released']) > int(rows[0]['released'])
    trace = work / 'levels.txt'
    trace.write_text(''.join(f"{r['sample']} {r['building_levels']}\n" for r in rows))
    # Even the missing-file case must match the same displayed LOD with intact files.
    compare(rows, replay(side, '--world-shadows', '--all-placements', '--lod-reference', trace))


with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    # Inspect two exact instants on the interpolated path without saving the
    # complete 120 Hz route. No door actions occur between these flight samples.
    trace = work / 'flight.txt'
    pictures = work / 'flight'
    poses = ''.join(f"{i} {'3'*24}\n" for i in (0, 120))
    trace.write_text(poses)
    flags = ['--world-shadows', '--hz', '120', '--lod-reference', trace, '--capture', pictures]
    flight = replay(2, *flags)
    assert [r['time_s'] for r in flight] == ['0', '1']
    assert flight[0]['pixel_hash'] != flight[1]['pixel_hash']
    shared = replay(2, '--share-positions', *flags[:-2])
    compare(shared, flight)
    assert all(int(r['shared_position_draws']) > 0 for r in shared)
    assert 'shared_position_draws' not in flight[0]
    # Reuse the v1 files as a second input directory to exercise the native
    # pack dispatch without an optional producer or new images. Content
    # validation, including distinct counts, belongs to the Python preflight.
    pack = work / 'variants'
    cell = pack / '1'
    for name in ('assets', 'building-distant', *folders):
        shutil.copytree(root / name, cell / name)
    (pack / 'variants.json').write_text(json.dumps(dict(version=1, kind='both', sets=2, id='b'*64)))
    report = work / 'preload.loads.json'
    variant = replay(2, '--variants', pack, '--load-report', report, '--texture-cache-mib', '1',
                     *flags[:-2])
    compare(variant, flight)
    assert all(r['variant_id'] == 'b'*64 for r in variant)
    usage = json.loads(report.read_text())
    assert usage['texture_cache_limit_bytes'] == 1 << 20
    # Four images are already owned by the static scenery. Even a budget
    # smaller than one image must not duplicate a live texture on preload.
    assert usage['created_textures'] == 1
    assert 0 < usage['descriptions_ms'] < float(variant[0]['init_ms'])
    assert usage['hlod_positions_ms'] == 0
    assert max(usage['start_ms']) < 0
    assert usage['peak_textures'] == usage['final_textures'] == 5
    assert usage['peak_texture_bytes'] == usage['final_texture_bytes'] > 0
    assert len(usage['events']) == 4 * 4 * 6
    original = report.read_bytes()
    conflict = subprocess.run([exe, shaders, manifest, '--district', '2', '--load-report', report],
                              capture_output=True, text=True)
    assert conflict.returncode == 1 and 'new district load report' in conflict.stderr
    assert report.read_bytes() == original
    double = work / 'double.loads.json'
    twice = replay(2, '--stream', '--double-sweep', '--load-report', double)
    usage = json.loads(double.read_text())
    assert 0 < usage['revisit_start_ms'] < usage['start_ms'][-1]
    assert 0 <= usage['revisit_created_textures'] <= usage['created_textures']
    assert {r['visit'] for r in twice if r['area'] == 'sweep'} == {'1', '2'}
    assert all(r['pending'] == r['resident'] == '0' and r['loaded'] == r['released']
               for r in twice if r['area'] == 'overview' and r['passage'] == 'advance'
               and r['shop_lamps'] == '0'*12)
    plan = work / 'plan.json'
    reads = [[slot, 'shell.glb'] for slot in (0, 4, 8, 12)]
    plan.write_text(json.dumps(dict(variant_id='b'*64, passes=[reads, reads])))
    command = [exe, shaders, manifest, '--district', '2', '--variants', pack, '--replay-loads', plan]
    recorded = subprocess.run(command + ['--texture-cache-mib', '64'], capture_output=True,
                              text=True, check=True)
    first, second = map(json.loads, recorded.stdout.splitlines())
    for batch in (first, second):
        assert batch['texture_cache_limit_bytes'] == 64 << 20
        assert len(batch['ms']) == 4 and all(t > 0 for t in batch['ms'])
        assert batch['live_textures'] > 0 and batch['live_texture_bytes'] > 0
    for args in (['--stream'], ['--texture-cache-mib', '0'], ['--texture-cache-mib', '-1']):
        assert subprocess.run(command + args, capture_output=True).returncode == 1
    for bad in (dict(variant_id='a'*64, passes=[reads]),
                dict(variant_id='b'*64, passes=[[[16, 'far.glb']]]),
                dict(variant_id='b'*64, passes=[[[0, '../shell.glb']]])):
        plan.write_text(json.dumps(bad))
        assert subprocess.run(command, capture_output=True).returncode == 1
    # Sharing validated JSON must not share preloaded GLBs across cells.
    # Subtract the block mesh, which grows even with shared source geometry.
    def individual_bytes(row):
        return int(row['resident_bytes']) - int(row['hlod_bytes'])

    assert individual_bytes(baseline[0]) > individual_bytes(flight[0]) > 0
    assert sorted((p.name, p.stat().st_size) for p in pictures.iterdir()) == [
        (f"{i}.bgra", 2560 * 1600 * 4) for i in (0, 1)]
    trace.write_text(f"0 {'3'*24}\n" * 330)
    flags[-1] = work / 'too-many'
    too_many = subprocess.run([exe, shaders, manifest, '--district', '2', '--verify', *flags],
                              capture_output=True, text=True)
    assert too_many.returncode == 1 and 'select fewer district snapshots' in too_many.stderr
    assert not flags[-1].exists()
    check_streamed(8, work)
    check_streamed(8, work, optimized=True)
    for missing in ('interior', 'equipment', 'far'):
        part = cell / 'building-lod-shop_house_03' / f'{missing}.glb'
        part.unlink()
        check_streamed(2, work, missing, cell)
        shutil.copyfile(root / 'building-lod-shop_house_03' / part.name, part)

    # Rotate one triangle's corner order in the temporary copy. This preserves
    # the face but requires a different remap in cells 1 and 3 of the 2x2 grid.
    part = cell / 'building-lod/distant.glb'
    data = bytearray(part.read_bytes())
    size = int.from_bytes(data[12:16], 'little')
    model = json.loads(data[20:20+size])
    indices = model['accessors'][model['meshes'][0]['primitives'][0]['indices']]
    view = model['bufferViews'][indices['bufferView']]
    width = {5121: 1, 5123: 2, 5125: 4}[indices['componentType']]
    start = 28 + size + view.get('byteOffset', 0) + indices.get('byteOffset', 0)
    face = data[start:start+3*width]
    data[start:start+3*width] = face[width:] + face[:width]
    part.write_bytes(data)
    trace.write_text(poses)
    two = replay(2, '--variants', pack, '--share-positions', *flags[:-2])
    compare(two, flight)
    assert int(two[0]['hlod_position_bytes']) == 2 * int(shared[0]['hlod_position_bytes']) > 0
