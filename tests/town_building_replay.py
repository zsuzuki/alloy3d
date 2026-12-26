"""Verify transitions against independent, forced-level renders with uncached shadows."""
import csv
from itertools import groupby
from pathlib import Path
import subprocess
import sys

exe, shaders, build = sys.argv[1:]
root = Path(build)


def replay(*args):
    result = subprocess.run([exe, shaders, root / 'assets/town.json', '--building-lod',
                             root / 'building-lod', '--verify', *args],
                            text=True, capture_output=True)
    if result.returncode == 77:
        sys.exit(77)
    assert result.returncode == 0, result.stderr
    return list(csv.DictReader(result.stdout.splitlines()))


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
