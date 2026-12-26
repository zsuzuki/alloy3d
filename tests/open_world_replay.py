"""Repeat a moving camera path across a streaming change, including the last GPU slots."""
import csv
import math
from pathlib import Path
import subprocess
import sys
import tempfile


probe, shaders, assets = sys.argv[1:]


def run(prefix, count, verify, passes=False, extra=()):
    cmd = [probe, shaders, assets, str(prefix), '--replay', str(count), *extra]
    if passes:
        cmd.append('--passes')
    result = subprocess.run(cmd + (['--verify'] if verify else []))
    if result.returncode == 77:
        sys.exit(77)
    result.check_returncode()
    sidecar = prefix.with_name(prefix.name + '-passes.csv')
    assert sidecar.exists() == passes
    if passes:
        with sidecar.open(newline='') as source:
            samples = list(csv.DictReader(source))
        expected = ['directional', 'reflection', 'scene', 'transparent', 'composite']
        assert len(samples) == count * len(expected)
        for index, sample in enumerate(samples):
            frame, kind = divmod(index, len(expected))
            assert int(sample['frame']) == frame and sample['pass'] == expected[kind]
            status = sample['status']
            if sample['pass'] in ('directional', 'scene'):
                assert status in ('ok', 'unsupported', 'unavailable')
            else:
                assert status == 'unused'
            values = [sample[k] for k in ('span_ms', 'vertex_ms', 'fragment_ms')]
            if status == 'ok':
                span, vertex, fragment = map(float, values)
                assert 0 <= min(vertex, fragment) <= max(vertex, fragment) <= span < math.inf
            else:
                assert not any(values)
    with prefix.with_suffix('.csv').open(newline='') as source:
        rows = list(csv.DictReader(source))
    assert len(rows) == count
    for i, row in enumerate(rows):
        assert int(row['frame']) == i and abs(float(row['seconds']) - i / 60) < 1e-6
        assert int(row['resident']) == int(row['loaded']) - int(row['evicted']) > 0
        assert int(row['draws']) > 0 and int(row['shadow_draws']) > 0
        assert int(row['instances']) >= int(row['placements']) >= int(row['shadow_only'])
        for name in ('update_ms', 'settle_ms', 'gather_ms', 'submit_ms', 'encode_ms', 'gpu_ms'):
            if name == 'gpu_ms' and not row[name]:
                continue  # Metal may not report a valid interval.
            assert 0 <= float(row[name]) < math.inf, (i, name, row[name])
        for name in ('placement_hash', 'pixel_hash'):
            assert bool(row[name]) == verify
    return [{k: v for k, v in row.items() if not k.endswith('_ms')} for row in rows]


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for invalid in ('0', '-1', '1x', '1000001'):
        result = subprocess.run([probe, shaders, assets, str(root / 'invalid'), '--replay', invalid],
                                capture_output=True)
        assert result.returncode == 1 and b'invalid replay length' in result.stderr
    for flags in [('--tree-lod', 'nan'), ('--tree-band', '.1'), ('--tree-shadow', '-1'),
                  ('--tree-lod', '.1', '--tree-band', '1'), ('--fovy', '0'),
                  ('--verify', '--capture-frame', '2'), ('--capture-frame', '0')]:
        result = subprocess.run([probe, shaders, assets, str(root / 'invalid'), '--replay', '2',
                                 *flags], capture_output=True)
        assert result.returncode == 1 and not (root / 'invalid.csv').exists()
    a = run(root / 'a', 20, True)
    b = run(root / 'b', 20, True, passes=True)
    for i, (first, second) in enumerate(zip(a, b)):
        assert first == second, (i, first, second)
    for key in ('x', 'loaded', 'placement_hash', 'pixel_hash'):
        assert len({row[key] for row in a}) > 1, key
    for i, row in enumerate(run(root / 'timing', 2, False)):
        assert not row['far_parts'] and not row['far_triangles']
        assert all(v == a[i][k] for k, v in row.items()
                   if not k.endswith('_hash') and k not in ('far_parts', 'far_triangles'))

    assert all(row['far_grid'] == '1' and int(row['far_triangles']) > int(row['far_parts']) > 0
               and int(row['far_resource_bytes']) > 0 and row['far_placement_bytes'] == '0'
               for row in a)
    lod = ['--tree-lod', '.14']
    fade = lod + ['--tree-band', '.1']
    hard = run(root / 'hard', 8, True, extra=lod)
    mixed = run(root / 'mixed', 8, True, extra=fade + ['--capture-frame', '7'])
    assert (root / 'mixed-7.bgra').stat().st_size == 2560 * 1600 * 4
    assert mixed == run(root / 'repeat', 8, True, extra=fade)
    low = run(root / 'low', 8, True, extra=fade + ['--tree-shadow', '0'])
    assert any(int(row['tree_blend']) for row in mixed)
    for base, h, m, s in zip(a, hard, mixed, low):
        assert h['tree_blend'] == base['tree_blend'] == '0'
        for row in [h, m, s]:
            assert row['placements'] == base['placements']
            assert (int(row['tree_near']) + int(row['tree_far']) - int(row['tree_blend'])
                    == int(base['tree_near']) + int(base['tree_far']))
        for key in ['tree_shadow_near', 'tree_shadow_far']:
            assert h[key] == m[key] == base[key]
        for key in ['tree_near', 'tree_far', 'tree_blend']:
            assert s[key] == m[key]
        assert s['tree_shadow_near'] == '0'
        assert int(s['tree_shadow_far']) == int(m['tree_shadow_near']) + int(m['tree_shadow_far'])
    zoom = run(root / 'zoom', 4, False, extra=lod + ['--fovy', '.5'])
    wide = run(root / 'wide', 4, False, extra=lod + ['--fovy', '1.25'])
    assert any(z['tree_near'] != w['tree_near'] for z, w in zip(zoom, wide))
    for z, w in zip(zoom, wide):
        for key in ['tree_shadow_near', 'tree_shadow_far']:
            assert z[key] == w[key]
