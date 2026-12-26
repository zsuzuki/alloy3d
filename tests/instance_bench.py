"""Check the synthetic grid against the unculled draw, without external assets."""
import csv
from pathlib import Path
import subprocess
import sys
import tempfile

exe, shader, root = sys.argv[1:]


def run(model, *args, invalid=False):
    cmd = [exe, shader, Path(root) / (model + '.glb'), '--frames', '5', *args]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode == 77:
        sys.exit(77)
    if invalid:
        assert result.returncode == 1 and 'invalid number' in result.stderr
        return
    assert result.returncode == 0, result.stderr
    row, = csv.DictReader(result.stdout.splitlines())
    assert row['frames'] == '5' and int(row['gpu_samples']) <= 5
    return row


with tempfile.TemporaryDirectory() as temp:
    for n, model in enumerate(['normals', 'opaque_parts'], 1):
        for visible in [0, 10, 50, 100]:
            args = ['--count', '1000', '--visible', str(visible), '--pan', '--moving', '1']
            if n == 2:
                args.append('--shadows')
            first = Path(temp) / f'{n}-{visible}.bgra'
            second = first.with_suffix('.all')
            row = run(model, *args, '--batch', '103', '--capture', first)
            ref = run(model, *args, '--no-cull', '--capture', second)
            assert int(row['inside']) == visible * 10 and row['moving'] == '10'
            assert int(row['draws']) == (10*n if visible else 0)
            assert int(row['shadow_draws']) == (int(row['draws']) if n == 2 else 0)
            assert row['pixel_hash'] == ref['pixel_hash']
            assert first.stat().st_size == 1024**2 * 4 and first.read_bytes() == second.read_bytes()
            if not visible:
                empty = row['pixel_hash']
            else:
                assert row['pixel_hash'] != empty
    for name, parts in [('normals', 1), ('opaque_parts', 2)]:
        for extra in [[], ['--perspective', '--moving', '1'], ['--visible', '0'],
                      ['--visible', '100'], ['--shadows'], ['--count', '4095']]:
            args = ['--pan', '--batch', '103', *extra]
            direct = run(name, *args)
            world = run(name, '--world', *args)
            enabled = '--shadows' not in extra and '--count' not in extra
            assert int(world['world_space']) == enabled
            assert int(world['visible_ids']) == (parts * int(world['inside']) if enabled else 0)
            assert world['pixel_hash'] == direct['pixel_hash']
    run('normals', '--visible', '101', invalid=True)
    run('normals', '--batch', '0', invalid=True)
