"""Exercise the optional valley HLOD variants without retaining extra assets."""
import csv
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

probe, shaders, assets = sys.argv[1:]
generator = Path(__file__).resolve().parents[1] / 'tools/open_world_hlod.py'


def triangles(path):
    # The valley writer produces non-indexed triangles with tightly packed
    # attribute streams. Compare complete records, including winding and UVs.
    data = path.read_bytes()
    length, = struct.unpack_from('<I', data, 12)
    doc = json.loads(data[20:20 + length])
    start = 28 + length
    result = []
    for part in doc['meshes'][0]['primitives']:
        material = doc['materials'][part['material']]['alphaMode']
        streams = []
        for key in sorted(part['attributes']):
            acc = doc['accessors'][part['attributes'][key]]
            view = doc['bufferViews'][acc['bufferView']]
            size = view['byteLength'] * 3 // acc['count']
            offset = start + view['byteOffset']
            streams.append([data[i:i + size] for i in range(offset, offset + view['byteLength'], size)])
        result.extend((material, *record) for record in zip(*streams))
    return sorted(result)


def replay(root, grid):
    name = root / f'run{grid}'
    cmd = [probe, shaders, assets, name, '--replay', '20', '--verify']
    if grid != 1:
        cmd.extend(['--far-dir', root / 'variants' / str(grid)])
    result = subprocess.run(cmd)
    if result.returncode == 77:
        sys.exit(77)
    result.check_returncode()
    with name.with_suffix('.csv').open() as source:
        rows = list(csv.DictReader(source))
    assert len(rows) == 20 and all(int(row['far_grid']) == grid for row in rows)
    return rows


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    base = replay(root, 1)
    out = root / 'variants'
    subprocess.run([sys.executable, generator, out, '--grids', '0', '2'], check=True)
    for key in range(400):
        name = f'{key}_far.glb'
        assert triangles(Path(assets) / name) == triangles(out / '2' / name), key
    split = replay(root, 2)
    individual = replay(root, 0)
    for a, b, c in zip(base, split, individual):
        for key in ('detail_cells', 'far_cells', 'placements', 'shadow_draws', 'resident'):
            assert a[key] == b[key] == c[key]
        assert a['placement_hash'] == b['placement_hash']
        assert int(b['far_parts']) > int(a['far_parts'])
        assert int(b['far_triangles']) <= int(a['far_triangles'])
        assert int(c['far_instances']) == int(c['instances']) - int(a['instances']) > 0
        assert int(c['far_placement_bytes']) > 0 and c['pixel_hash'] != a['pixel_hash']
    assert any(a['pixel_hash'] == b['pixel_hash'] for a, b in zip(base, split))
    # The manifest is the completion marker; missing metadata must not
    # silently select a ground-only representation.
    (out / '0' / 'hlod.txt').unlink()
    failed = subprocess.run([probe, shaders, assets, root / 'invalid', '--replay', '1',
                             '--far-dir', out / '0'], capture_output=True)
    assert failed.returncode == 1 and b'invalid HLOD manifest' in failed.stderr
