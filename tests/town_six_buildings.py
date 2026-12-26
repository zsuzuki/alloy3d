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
far_only = {a: json.loads((d / 'sizes.json').read_text())['components']['far.glb']['triangles']
            for a, d in folders.items()}
static_manifest = root / 'building-distant/sizes.json'
static_sizes = json.loads(static_manifest.read_text()) if static_manifest.is_file() else None


def replay(*args, overrides=None, error=None, manifest=root / 'assets/town.json'):
    sources = dict(folders, **(overrides or {}))
    cmd = [exe, shaders, manifest, '--building-lod', sources['shop_house_01']]
    for asset in extra:
        cmd.extend(['--add-lod', asset, sources[asset]])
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


def check_stream(rows, expected, distant=None, compact=False):
    # Never assume how many frames the worker needs, or that it displays
    # every intermediate level. The current display must be fully resident.
    blocks = int(rows[0].get('blocks', 1))
    sets = int(rows[0].get('asset_sets', 1))
    initial = 8 * sets if not distant else 4 * sets + (4 if distant == 'shared' else 0)
    assert rows[0]['loaded'] == str(initial)
    if compact:
        assert rows[0]['resident'] == '0'
        assert rows[0]['evicted'] == rows[0]['released'] == str(initial)
        assert rows[0]['resident_bytes'] == rows[0]['hlod_bytes']
        assert int(rows[0]['live_buffers']) == 2 * blocks
    else:
        assert rows[0]['resident'] == str(initial)
    triangles = {(a, str(k)): sizes[a][f'lod{k}']['triangles'] for a in folders for k in range(3)}
    if distant:
        for a in folders:
            if distant == 'static':
                triangles[a, '3'] = static_sizes[a]['distant']['triangles']
            else:
                triangles[a, '3'] = far_only[a] if distant == 'omit' else triangles[a, '2']
    assert list(dict.fromkeys(int(r['sample']) for r in rows)) == list(range(len(expected)))
    for i, row in enumerate(rows):
        active = row['building_levels']
        assert len(active) == 6 * blocks and set(active) <= set('0123' if distant else '012')
        assert row['requested_levels'] == expected[int(row['sample'])]['building_levels']
        assert row['level'] == active[ids.index(row.get('visit_shop', 'spindle'))]
        assert int(row['building_triangles']) == sum(
            triangles[a, k] for a, k in zip(assets * blocks, active))
        assert int(row['loaded']) - int(row['evicted']) == int(row['resident'])
        assert int(row['released']) <= int(row['evicted']) and int(row['pending']) <= 4
        if i:
            prev = rows[i - 1]
            limit = int(row.get('integration_limit', 1))
            assert 1 <= limit <= 4
            assert 0 <= int(row['loaded']) - int(prev['loaded']) <= limit
            assert sum(a != b for a, b in zip(prev['building_levels'], active)) == int(row['rebuilt'])


def compare(rows, refs):
    assert len(rows) == len(refs)
    for row, ref in zip(rows, refs):
        for key in ('sample', 'time_s', 'building_levels', 'building_triangles', 'door_s',
                    'lamp', 'draws', 'pixel_hash'):
            assert row[key] == ref[key], (row['frame'], key, row[key], ref[key])
        if 'visit' in row:
            for key in ('visit', 'area', 'visit_shop', 'door_target_open', 'shop_doors', 'shop_lamps'):
                assert row[key] == ref[key], (row['frame'], key)
        if row['reused'] == '0':
            assert row['shadow_draws'] == ref['shadow_draws']


def compare_observed(rows, trace, overrides=None, route=()):
    # Re-render the exact active levels from intact files with uncached shadows.
    trace.write_text(''.join(f"{r['sample']} {r['building_levels']}\n" for r in rows))
    flags = ['--visit'] if 'visit' in rows[0] else []
    if 'hlod' in rows[0]:
        flags.append('--hlod')
    compare(rows, replay(*route, *flags, '--world-shadows', '--lod-reference', trace, overrides=overrides))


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


# CSV equipment columns retain the original three-shop prefix. Placement order
# in building_levels comes from town.json and is intentionally different.
stops = ['spindle', 'baker', 'lane', 'herbs', 'wharf', 'east_store']
order = ['baker', 'spindle', 'herbs', 'lane', 'wharf', 'east_store'] * 2


def check_visits(rows, denied=()):
    expected = [s for s in order if s not in denied]
    for area in ('entrance', 'exit'):
        assert [r['visit_shop'] for r in rows
                if r['area'] == area and r['passage'] == 'advance'] == expected
    blocked = [r for r in rows if r['passage'] == 'blocked']
    assert [r['visit_shop'] for r in blocked] == [s for s in order if s in denied]
    assert all(r['area'] == 'entrance' and r['failed'] == '1' for r in blocked)
    for i, r in enumerate(rows):
        stop = r['visit_shop']
        k = stops.index(stop)
        doors = r['shop_doors'].split('|')
        assert doors[k] == r['door_s'] and r['shop_lamps'][k] == r['lamp']
        assert r['level'] == r['building_levels'][ids.index(stop)]
        if i:
            prev = rows[i-1]
            for j in range(len(stops)):
                if j != k:
                    assert doors[j] == prev['shop_doors'].split('|')[j]
                    assert r['shop_lamps'][j] == prev['shop_lamps'][j]
        if r['passage'] == 'wait':
            assert rows[i+1]['sample'] == r['sample'] and r['area'] in ('entrance', 'bank')
            if r['area'] == 'entrance':
                assert r['level'] != '0' and r['requested_level'] == '0'
        if r['area'] in ('inside', 'exit') or (r['area'] == 'entrance' and r['passage'] == 'advance'):
            assert stop not in denied and r['level'] == '0'
            assert r['door_s'] == '0.899' and r['lamp'] == r['door_target_open'] == '1'

    banks = [r for r in rows if r['area'] == 'bank' and r['passage'] == 'advance']
    assert [(r['shop_doors'], r['shop_lamps']) for r in banks] == [
        ('0.899|0.45|0.899|0.899|0.45|0.899', '111111'), ('0|0|0|0|0|0', '000000')]
    assert all(r['building_levels'] == '222222' and r['resident'] == '8' and
               r['pending'] == '0' and r['released'] == r['evicted'] and
               r['live_buffers'] == rows[0]['live_buffers'] and
               r['resident_bytes'] == rows[0]['resident_bytes'] for r in banks)
    assert int(banks[1]['released']) > int(banks[0]['released']) > 0
    assert rows[0]['pixel_hash'] == banks[-1]['pixel_hash']
    for stop in stops:
        arrival = next(r for r in rows if r['visit'] == '2' and r['visit_shop'] == stop)
        half = stop in ('baker', 'wharf')
        assert arrival['door_s'] == ('0.45' if half else '0.899')
        assert arrival['door_target_open'] == ('0' if half else '1') and arrival['lamp'] == '1'


visits = replay('--visit', '--world-shadows')
assert len(visits) == 157
limited_visits = replay('--visit', '--world-shadows', '--distance-limit')
assert [r['pixel_hash'] for r in limited_visits] == [r['pixel_hash'] for r in visits]
with tempfile.TemporaryDirectory() as tmp:
    directory = Path(tmp)
    trace = directory / 'trace.txt'
    for mode in [(), ('--prioritize',), ('--prioritize', '--adaptive'), ('--settle',),
                 ('--prioritize', '--adaptive', '--distance-limit')]:
        rows = replay('--visit', '--stream', *mode)
        check_stream(rows, limited_visits if '--distance-limit' in mode else visits)
        assert all(r['failed'] == '0' for r in rows)
        if '--settle' in mode:
            compare(settled(rows), visits)
        else:
            check_visits(rows)
            compare_observed(rows, trace)

    # Remove the interior only in a private copy. A shared warehouse failure
    # blocks both entrances but must not block a neighbouring store.
    for asset, denied in [('warehouse_01', {'wharf', 'east_store'}), ('shop_house_03', {'herbs'})]:
        broken = directory / asset
        broken.mkdir()
        source = folders[asset]
        for name in ['building-lod.json', 'sizes.json', 'equipment.glb', 'far.glb', 'shell.glb',
                     'visible.glb', *[p.name for p in source.glob('*.png')]]:
            shutil.copyfile(source / name, broken / name)
        overrides = {asset: broken}
        failed = replay('--visit', '--stream', '--settle', overrides=overrides)
        compare_observed(failed, trace)
        check_visits(settled(failed), denied)
        failed = replay('--visit', '--stream', '--prioritize', '--adaptive', overrides=overrides)
        compare_observed(failed, trace)
        check_visits(failed, denied)
        failed = replay('--visit', '--stream', '--prioritize', '--adaptive', '--distance-limit',
                        overrides=overrides)
        compare_observed(failed, trace)
        check_visits(failed, denied)
        if asset == 'warehouse_01':
            failed = replay('--stream', '--settle', overrides=overrides)
            check_stream(failed, reference)
            compare_observed(failed, trace)
            final = settled(failed)
            assert any(r['failed'] == '1' for r in final) and final[-1]['failed'] == '0'
            for r in final:
                for name, requested, active in zip(assets, r['requested_levels'], r['building_levels']):
                    if name == asset:
                        assert active != '0'
                    else:
                        assert active == requested


def check_block(rows, refs):
    for r in rows:
        ref = refs[int(r['sample'])]
        assert r['hlod_members'].split('|') == ids and r['hlod_parts'] == '13'
        assert int(r['hlod_bytes']) > 0
        assert int(r['hlod']) == (r['building_levels'] == '222222')
        if r['building_levels'] == ref['building_levels']:
            assert r['building_triangles'] == ref['building_triangles']
            if r['hlod'] == '0':
                assert r['draws'] == ref['draws'] and r['pixel_hash'] == ref['pixel_hash']
            else:
                assert int(r['draws']) < int(ref['draws'])


def image_difference(original, grouped):
    # World-space baking changes floating-point rounding at some shared edges.
    # Skip equal chunks to keep the readback test independent of NumPy.
    a, b = original.read_bytes(), grouped.read_bytes()
    assert len(a) == len(b) == 1440 * 900 * 4
    changed = total = maximum = 0
    for start in range(0, len(a), 4096):
        if a[start:start+4096] == b[start:start+4096]:
            continue
        for i in range(start, min(start+4096, len(a)), 4):
            if a[i:i+4] != b[i:i+4]:
                differences = [abs(x-y) for x, y in zip(a[i:i+4], b[i:i+4])]
                changed += 1
                total += sum(differences)
                maximum = max(maximum, max(differences))
    return changed, total, maximum


with tempfile.TemporaryDirectory() as tmp:
    directory = Path(tmp)
    trace = directory / 'trace.txt'
    plain = replay('--bank', '--capture', directory / 'plain')
    grouped = replay('--bank', '--hlod', '--capture', directory / 'grouped')
    compare(plain, far)
    check_block(grouped, plain)
    assert len(grouped) == len(plain)
    assert grouped[0]['shadow_draws'] == '192' and plain[0]['shadow_draws'] == '223'
    assert all(int(a['draws']) - int(b['draws']) == 31 and
               int(b['resident_bytes']) - int(a['resident_bytes']) == int(b['hlod_bytes'])
               for a, b in zip(plain, grouped))
    for i in range(len(plain)):
        name = f'{i}.bgra'
        changed, total, maximum = image_difference(directory / 'plain' / name,
                                                   directory / 'grouped' / name)
        # v1, 1440x900, 2x MSAA. At most 0.05% changed pixels per view.
        assert changed <= 648 and total <= 32400 and maximum <= 128, (i, changed, total, maximum)

    # Both passes must switch together, even during asynchronous transitions.
    for flags, refs in [((), reference), (('--visit',), visits)]:
        stable = replay(*flags, '--hlod')
        assert len(stable) == len(refs)
        check_block(stable, refs)
        rows = replay(*flags, '--hlod', '--stream')
        check_stream(rows, refs)
        check_block(rows, refs)
        compare_observed(rows, trace)
        assert {r['hlod'] for r in rows} == {'0', '1'}
        assert all(r['failed'] == '0' for r in rows)
        if flags:
            check_visits(rows)
            assert int(rows[-1]['live_buffers']) == int(bank[0]['live_buffers']) + 26
            assert int(rows[-1]['resident_bytes']) == int(bank[0]['resident_bytes']) + int(rows[-1]['hlod_bytes'])

    # Jump directly from the bank to the entrance, then retreat and repeat.
    # Free running may cancel requests. Settling forces both complete handoffs.
    spindle = directory / 'spindle'
    spindle.mkdir()
    source = folders['shop_house_01']
    for f in source.iterdir():
        if f.suffix in ('.glb', '.png', '.json') and f.name != 'walk.json':
            (spindle / f.name).symlink_to(f.resolve())
    walk = json.loads((source / 'walk.json').read_text())
    near = next(f for f in walk['frames'] if f.get('stop') == 'spindle.WalkOrigin')
    distant = dict(walk['frames'][0], eye=[-40, 1.755, 0])
    walk['frames'] = [dict(f, time_s=i, door_time_s=0) for i, f in
                      enumerate([distant, near, distant, near, distant])]
    (spindle / 'walk.json').write_text(json.dumps(walk))
    overrides = {'shop_house_01': spindle}
    abrupt = replay('--hlod', '--world-shadows', overrides=overrides)
    assert [r['hlod'] for r in abrupt] == list('10101')
    for mode in [(), ('--settle',)]:
        rows = replay('--hlod', '--stream', *mode, overrides=overrides)
        check_stream(rows, abrupt)
        assert all(int(r['hlod']) == (r['building_levels'] == '222222') for r in rows)
        compare_observed(rows, trace, overrides)
        if mode:
            compare(settled(rows), abrupt)
            assert rows[-1]['live_buffers'] == rows[0]['live_buffers']
            assert rows[-1]['resident_bytes'] == rows[0]['resident_bytes']

    # Different shadow policies cannot share a single caster. Use a private
    # manifest, leaving the production directory and its baseline untouched.
    assets_dir = directory / 'assets'
    assets_dir.mkdir()
    for f in (root / 'assets').iterdir():
        if f.name != 'town.json' and f.suffix in ('.glb', '.png'):
            (assets_dir / f.name).symlink_to(f.resolve())
    manifest = assets_dir / 'town.json'
    modified = json.loads((root / 'assets/town.json').read_text())
    next(p for p in modified['placements'] if p['id'] == 'wharf')['shadow'] = False
    manifest.write_text(json.dumps(modified))
    fallback = replay('--bank', '--hlod', manifest=manifest)
    assert all(r['hlod'] == r['hlod_parts'] == r['hlod_bytes'] == '0' for r in fallback)
    compare(fallback, replay('--bank', '--world-shadows', manifest=manifest))


# Repeated cells have independent LOD and equipment, even when the mesh
# prototype is shared. Verify the highest mask bit and a mixed near/far view.
def check_grid(rows, side, separate, static=False):
    blocks = side * side
    for r in rows:
        assert int(r['blocks']) == blocks and int(r['asset_sets']) == (blocks if separate else 1)
        levels = r['building_levels']
        assert len(levels) == blocks * 6 and r.get('failed', '0') == '0'
        eligible = {'3'} if static else {'2', '3'}
        mask = sum(1 << i for i in range(blocks) if set(levels[6*i:6*i+6]) <= eligible)
        if 'hlod' in r:
            assert int(r['hlod_mask']) == mask
            assert int(r['hlod']) == bin(mask).count('1')
            assert r['hlod_parts'] == ('1' if static else '13')
        else:
            assert r['hlod_mask'] == '0'


replay('--grid', '3', error='expected grid side')
replay('--distant', 'omit', error='distant equipment requires')
replay('--grid', '2', '--hlod', '--distant', 'shared', error='distant equipment requires')
replay('--prioritize', error='priority requires')
replay('--prefetch-far', error='far prefetch requires')
replay('--compact-hlod', error='compact HLOD requires')
replay('--adaptive', error='adaptive integration requires')
replay('--level', '0', '--distance-limit', error='distance limit requires automatic LOD')
with tempfile.TemporaryDirectory() as tmp:
    bad = Path(tmp)
    source = folders['shop_house_01']
    shutil.copyfile(source / 'building-lod.json', bad / 'building-lod.json')
    metadata = json.loads((source / 'sizes.json').read_text())
    metadata['displays']['lod0']['bounds_m'][1][0] += 5
    (bad / 'sizes.json').write_text(json.dumps(metadata))
    replay('--stream', '--distance-limit', overrides={'shop_house_01': bad},
           error='inconsistent distance bounds')
replay('--separate-assets', error='separate assets require a grid')
replay('--grid', '2', '--visit', error='grid requires')
replay('--grid', '2', '--stream', '--hz', '120', '--pace', error='paced grid requires')

# Sudden turns can expose a previously offscreen building. Compare the two
# fully ready scenes, then use the actual streamed levels as the reference.
with tempfile.TemporaryDirectory() as tmp:
    turn = Path(tmp) / 'turn'
    shutil.copytree(folders['shop_house_01'], turn)
    walk = json.loads((turn / 'walk.json').read_text())
    frames = []
    for x in (-33.5, -14, 0, 14, 35):
        for dx, dz in [(1, 0), (0, 1), (-1, 0), (0, -1), (1, 0), (-1, 0), (1, 0)]:
            frames.append(dict(time_s=len(frames)/60, eye=[x, 1.755, 0],
                               target=[x+dx, 1.755, dz], door_time_s=0))
    walk['frames'] = frames
    (turn / 'walk.json').write_text(json.dumps(walk))
    overrides = {'shop_house_01': turn}
    original = replay('--world-shadows', overrides=overrides)
    limited = replay('--world-shadows', '--distance-limit', overrides=overrides)
    assert [r['pixel_hash'] for r in original] == [r['pixel_hash'] for r in limited]
    rows = replay('--stream', '--adaptive', '--prioritize', '--distance-limit', overrides=overrides)
    check_stream(rows, limited)
    assert all(r['failed'] == '0' for r in rows)
    compare_observed(rows, Path(tmp) / 'trace.txt', overrides)

with tempfile.TemporaryDirectory() as tmp:
    trace = Path(tmp) / 'grid.txt'
    for side in (2, 8):
        route = ('--grid', str(side))
        base = replay(*route, '--world-shadows')
        grouped = replay(*route, '--hlod', '--world-shadows')
        assert len(base) == len(grouped) == 21
        for rows in (base, grouped):
            check_grid(rows, side, False)
            assert rows[0]['pixel_hash'] == rows[-1]['pixel_hash']
        assert int(grouped[0]['hlod_mask']) == (1 << (side*side)) - 1
        assert any(0 < int(r['hlod']) < side*side for r in grouped)
        assert int(base[0]['shadow_draws']) - int(grouped[0]['shadow_draws']) == 31 * side*side
        assert int(grouped[0]['draws']) < int(base[0]['draws'])
        for a, b in zip(base, grouped):
            assert a['building_levels'] == b['building_levels']
            assert a['building_triangles'] == b['building_triangles']
        limited = replay(*route, '--hlod', '--distance-limit', '--world-shadows')
        check_grid(limited, side, False)
        if side == 8:
            # At 5 s all eight bakeries in the first column have the same
            # view depth. Only the one ahead should request its interior.
            levels = limited[10]['building_levels']
            assert grouped[10]['building_levels'].count('0') == 8
            assert levels.count('0') == 1 and levels[32*6 + ids.index('baker')] == '0'
            assert levels[ids.index('baker')] == '2'
            assert int(limited[10]['shadow_draws']) < int(grouped[10]['shadow_draws'])
            assert [r['pixel_hash'] for r in limited] == [r['pixel_hash'] for r in grouped]
            # At 4.7 s the adjacent blocks are close to the screen edge.
            # This transition is absent from the 21 original waypoints.
            dense = replay(*route, '--hlod', '--hz', '10')
            capped = replay(*route, '--hlod', '--hz', '10', '--distance-limit')
            assert len(dense) == 101 and dense[47]['time_s'] == '4.7'
            assert [r['pixel_hash'] for r in dense] == [r['pixel_hash'] for r in capped]
            frozen = replay(*route, '--hlod', '--hz', '10', '--distance-limit', '--distant', 'shared')
            for key in ('pixel_hash', 'reused'):
                assert [r[key] for r in frozen] == [r[key] for r in capped]
            for mode in (['omit', 'shared', 'static'] if static_sizes is not None else ['omit', 'shared']):
                distant = (*route, '--distant', mode)
                options = (*distant, '--hlod', '--distance-limit')
                expected = replay(*options, '--world-shadows')
                check_grid(expected, side, False, mode == 'static')
                assert expected[0]['building_levels'] == expected[-1]['building_levels'] == '3'*384
                assert set(expected[10]['building_levels']) == set('0123')
                if mode == 'shared':
                    for key in ('pixel_hash', 'draws', 'shadow_draws', 'building_triangles'):
                        assert [r[key] for r in limited] == [r[key] for r in expected]
                else:
                    assert expected[0]['pixel_hash'] != limited[0]['pixel_hash']
                    assert int(expected[0]['draws']) < int(limited[0]['draws'])
                if mode == 'static':
                    assert expected[0]['draws'] == expected[0]['shadow_draws'] == '64'
                    assert int(expected[0]['building_triangles']) == 9593 * 64
                    assert expected[10]['pixel_hash'] == limited[10]['pixel_hash']
                    individual = replay(*distant, '--distance-limit', '--world-shadows')
                    assert individual[0]['shadow_draws'] == '384'
                    for a, b in zip(individual, expected):
                        assert a['building_triangles'] == b['building_triangles']
                        assert int(a['shadow_draws']) - int(b['shadow_draws']) == 5 * int(b['hlod'])
                flags = (*options, '--stream', '--prioritize', '--adaptive')
                rows = replay(*flags)
                check_grid(rows, side, False, mode == 'static')
                check_stream(rows, expected, mode)
                compare_observed(rows, trace, route=distant)
                rows = replay(*flags, '--separate-assets', '--settle')
                check_grid(rows, side, True, mode == 'static')
                check_stream(rows, expected, mode)
                compare(settled(rows), expected)
                assert int(rows[-1]['released']) == int(rows[-1]['evicted']) > 0
                for field in ('live_buffers', 'resident_bytes', 'resident'):
                    assert rows[-1][field] == rows[0][field]
                if mode == 'static':
                    early = replay(*flags, '--prefetch-far', '--separate-assets', '--settle')
                    check_grid(early, side, True, True)
                    check_stream(early, expected, mode)
                    compare(settled(early), expected)
                    # The 3.5 s camera predicts a crossing but must not draw it yet.
                    before = settled(early)[7]
                    assert before['building_levels'] == '3'*384 and int(before['loaded']) > 256
                    assert early[-1]['evicted'] == early[-1]['released']
                    for field in ('live_buffers', 'resident_bytes', 'resident'):
                        assert early[-1][field] == early[0][field]
                    compact_flags = (*flags, '--separate-assets', '--compact-hlod')
                    compact = replay(*compact_flags, '--prefetch-far', '--settle')
                    check_grid(compact, side, True, True)
                    check_stream(compact, expected, mode, compact=True)
                    compare(settled(compact), expected)
                    assert compact[0]['hlod_bytes'] == early[0]['hlod_bytes']
                    assert int(compact[0]['resident_bytes']) < int(early[0]['resident_bytes'])
                    assert compact[-1]['evicted'] == compact[-1]['released'] == compact[-1]['loaded']
                    for field in ('live_buffers', 'resident_bytes', 'resident'):
                        assert compact[-1][field] == compact[0][field]
                    # Re-render partial transitions with individual sources always available.
                    compare_observed(compact, trace, route=distant)
                    live = replay(*compact_flags)
                    check_stream(live, expected, mode, compact=True)
                    check_grid(live, side, True, True)
                    compare_observed(live, trace, route=distant)
        for separate in (False, True):
            inputs = (*route, '--separate-assets') if separate else route
            # Replaying the observed levels with one shared prototype also
            # checks the image against independently loaded per-cell models.
            for policy in [(), ('--prioritize',), ('--adaptive',), ('--prioritize', '--adaptive'),
                           ('--prioritize', '--adaptive', '--distance-limit')]:
                rows = replay(*inputs, '--stream', '--hlod', *policy)
                assert ('integration_limit' in rows[0]) == ('--adaptive' in policy)
                check_grid(rows, side, separate)
                check_stream(rows, limited if '--distance-limit' in policy else grouped)
                compare_observed(rows, trace, route=route)
            if side == 2:
                for flags, expected in [((), base), (('--hlod',), grouped),
                                        (('--hlod', '--prioritize', '--adaptive'), grouped)]:
                    rows = replay(*inputs, *flags, '--stream', '--settle')
                    check_grid(rows, side, separate)
                    check_stream(rows, expected)
                    compare(settled(rows), expected)
                    assert rows[-1]['pending'] == '0'
                    assert int(rows[-1]['released']) == int(rows[-1]['evicted']) > 0
                    for field in ('live_buffers', 'resident_bytes', 'resident'):
                        assert rows[-1][field] == rows[0][field]

    # Simulate both a missing file and a model with valid geometry but a broken
    # door clip. No equipment is needed for the first frame in omit mode.
    baker = 'shop_house_02'
    source = folders[baker]
    broken = Path(tmp) / baker
    broken.mkdir()
    for path in source.iterdir():
        if path.is_file() and path.name != 'equipment.glb':
            shutil.copyfile(path, broken / path.name)
    options = ('--grid', '2', '--hlod', '--distance-limit', '--stream', '--settle')
    replay(*options, '--distant', 'shared', overrides={baker: broken}, error='missing building GLB')
    if static_sizes is not None:
        flags = (*options, '--distant', 'static')
        failed = replay(*flags, overrides={baker: broken})
        compare_observed(failed, trace, route=('--grid', '2', '--distant', 'static'))
        assert any(r['failed'] == '1' for r in failed)
        assert failed[0]['failed'] == failed[-1]['failed'] == '0'
        assert all(level == '3' for r in failed
                   for asset, level in zip(assets * 4, r['building_levels']) if asset == baker)
        early = replay(*flags, '--prioritize', '--prefetch-far', overrides={baker: broken})
        compare(settled(early), settled(failed))
        assert any(r['failed'] == '1' and r['requested_levels'] == '3'*24 for r in early)
        compact = replay(*flags, '--separate-assets', '--compact-hlod', overrides={baker: broken})
        compare(settled(compact), settled(failed))
        assert compact[-1]['resident'] == compact[-1]['pending'] == compact[-1]['failed'] == '0'
        assert compact[-1]['resident_bytes'] == compact[0]['hlod_bytes']
        # A bad initial exterior must not be published as a valid HLOD input.
        shutil.copyfile(source / 'far.glb', broken / 'distant.glb')
        replay(*flags, overrides={baker: broken}, error='expected a single opaque distant exterior')
        (broken / 'distant.glb').unlink()
        replay(*flags, overrides={baker: broken}, error='missing building GLB')
    for missing in (True, False):
        if not missing:
            data = (source / 'equipment.glb').read_bytes()
            assert b'Door_01_Open' in data
            (broken / 'equipment.glb').write_bytes(data.replace(b'Door_01_Open', b'Door_01_Lost'))
        failed = replay(*options, '--distant', 'omit', overrides={baker: broken})
        compare_observed(failed, trace, route=('--grid', '2', '--distant', 'omit'))
        assert failed[0]['failed'] == failed[-1]['failed'] == '0'
        assert any(r['failed'] == '1' for r in failed)
        for row in settled(failed):
            for asset, active, wanted in zip(assets * 4, row['building_levels'], row['requested_levels']):
                assert active == ('3' if asset == baker else wanted)
