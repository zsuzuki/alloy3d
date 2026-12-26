"""Check the synthetic grid against the unculled draw, without external assets."""
import csv
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

exe, shader, root, valley = sys.argv[1:]


def run(model, *args, invalid=False):
    path = model if isinstance(model, Path) else Path(root) / (model + '.glb')
    cmd = [exe, shader, path, '--frames', '5', *args]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode == 77:
        sys.exit(77)
    if invalid:
        message = invalid if isinstance(invalid, str) else 'invalid number'
        assert result.returncode == 1 and message in result.stderr, result.stderr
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
    # The indirect command buffer may grow beyond its initial capacity. Keep the
    # visible set, its order, the vertex pipeline and the index type identical.
    for extra in [['--inside', '0'], ['--inside', '1'], ['--inside', '100000'],
                  ['--batch', '100', '--moving', '1'], ['--shadows']]:
        args = ['--count', '100000', '--pan', *extra]
        direct = run('opaque_parts', '--world', *args)
        indirect = run('opaque_parts', '--indirect', *args)
        assert indirect['parts32'] == '0'
        assert indirect['pixel_hash'] == direct['pixel_hash']
        assert indirect['visible_ids'] == direct['visible_ids']
        assert indirect['indirect_draws'] == ('0' if '--shadows' in extra else direct['draws'])
        gpu = run('opaque_parts', '--gpu-cull', *args,
                  *([] if '--shadows' in extra else ['--verify']))
        assert gpu['pixel_hash'] == direct['pixel_hash']
        assert gpu['visible_ids'] == direct['visible_ids']
        assert gpu['verified_frames'] == ('0' if '--shadows' in extra else '11')
        assert gpu['gpu_culling'] == ('0' if '--shadows' in extra else '1')
    for batch in (31, 127, 129, 1025):
        args = ['--count', '4103', '--pan', '--perspective', '--batch', str(batch),
                '--moving', '100', '--visible', '10']
        cpu = run('normals', '--indirect', *args)
        gpu = run('normals', '--gpu-cull', '--verify', *args)
        assert gpu['pixel_hash'] == cpu['pixel_hash'] and gpu['visible_ids'] == '410'
    raw = run('normals', '--gpu-cull', '--serial')
    assert raw['in_flight'] == '1' and raw['visible_ids'] == '' and raw['verified_frames'] == '0'
    for args in [['--count', '4095'], ['--no-cull']]:
        assert run('normals', '--gpu-cull', *args)['gpu_culling'] == '0'
    # Only one dense grid reaches the view. 257**2 vertices need uint32 indices.
    generator = Path(__file__).resolve().parents[1] / 'samples/model_bench/run.py'
    grid = runpy.run_path(str(generator))['grid']
    path = grid(Path(temp) / 'wide.glb', 257)
    for mode in ['--world', '--indirect', '--gpu-cull']:
        wide = run(path, '--count', '4096', '--inside', '1', mode,
                   *(['--verify'] if mode == '--gpu-cull' else []))
        assert wide['parts32'] == wide['visible_ids'] == '1'
        if mode == '--world':
            expected = wide['pixel_hash']
        else:
            assert wide['indirect_draws'] == '1' and wide['pixel_hash'] == expected
    # Identical levels must reproduce the same image even during a dither fade.
    trees = ['--count', '1024', '--tree-low', str(Path(root) / 'normals.glb')]
    full = run('normals', *trees)
    hard = run('normals', *trees, '--tree-lod', '.008')
    fade = run('normals', *trees, '--tree-lod', '.008', '--tree-band', '.1')
    low = run('normals', *trees, '--tree-lod', '1')
    assert full['near_count'] == low['far_count'] == '512'
    assert full['far_count'] == low['near_count'] == hard['blend_count'] == '0'
    assert 0 < int(hard['near_count']) < 512 and int(fade['blend_count']) > 0
    for row in [full, hard, fade, low]:
        copies = int(row['near_count']) + int(row['far_count'])
        assert copies - int(row['blend_count']) == 512
        assert copies == int(row['draw_triangles'])
        assert row['pixel_hash'] == full['pixel_hash']
    # Real two-part trees (OPAQUE trunk and MASK leaves). Compare the GPU
    # selector to CPU lists rendered with the same world-space vertex shader.
    for name, extra in [('oak', []), ('pine', ['--perspective', '--pan'])]:
        high = Path(valley) / (name + '.glb')
        args = ['--tree-low', Path(valley) / (name + '_low.glb'), '--count', '4103', *extra]
        for size, inside in [('.0035', '2051'), ('1', '1'), ('.0001', '4103'), ('.0035', '0')]:
            opts = [*args, '--tree-lod', size, '--inside', inside]
            cpu = run(high, *opts, '--indirect')
            gpu = run(high, *opts, '--gpu-cull', '--verify')
            assert gpu['gpu_culling'] == '1' and gpu['verified_frames'] == '11'
            assert gpu['indirect_draws'] == '4' and int(gpu['visible_ids']) == int(inside) * 2
            assert gpu['reused_base'] == gpu['reused_world'] == '4103'
            assert cpu['pixel_hash'] == gpu['pixel_hash']
            assert int(gpu['near_count']) + int(gpu['far_count']) == int(inside)
            if inside == '2051':
                assert min(int(gpu[k]) for k in ('near_count', 'far_count')) > 0
                if not extra:
                    assert run(high, *opts)['pixel_hash'] == gpu['pixel_hash']
        run(high, *args, '--gpu-cull', '--tree-lod', '.01', '--tree-band', '.1',
            invalid='no dither')
    run('normals', '--inside', '2', '--count', '1', invalid=True)
    run('normals', '--visible', '101', invalid=True)
    run('normals', '--batch', '0', invalid=True)
