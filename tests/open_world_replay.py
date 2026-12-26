"""Repeat a moving camera path across a streaming change, including the last GPU slots."""
import csv
import math
from pathlib import Path
import subprocess
import sys
import tempfile


probe, shaders, assets = sys.argv[1:]


def run(prefix, count, verify):
    cmd = [probe, shaders, assets, str(prefix), '--replay', str(count)]
    result = subprocess.run(cmd + (['--verify'] if verify else []))
    if result.returncode == 77:
        sys.exit(77)
    result.check_returncode()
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
    a = run(root / 'a', 20, True)
    b = run(root / 'b', 20, True)
    for i, (first, second) in enumerate(zip(a, b)):
        assert first == second, (i, first, second)
    for key in ('x', 'loaded', 'placement_hash', 'pixel_hash'):
        assert len({row[key] for row in a}) > 1, key
    for i, row in enumerate(run(root / 'timing', 2, False)):
        assert all(v == a[i][k] for k, v in row.items() if not k.endswith('_hash'))
