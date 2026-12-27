"""Build separate geometry, material and combined River Town v1 test packs.

Only this optional preparation step needs the matching producer scripts and
Pillow. Use a local, trusted source snapshot. Never write into that snapshot
or the supplied baseline. The replay itself only needs GLBs, PNGs and JSON.
"""
import argparse
import hashlib
import json
from pathlib import Path
from random import Random
import shutil
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch


CASES = ('buildings', 'textures', 'both')
FOLDERS = ('building-lod', 'building-lod-shop_house_02', 'building-lod-shop_house_03',
           'building-lod-warehouse_01')
MAPS = ('boards', 'lime', 'paving', 'stone', 'tiles')
COMPONENTS = ('shell', 'visible', 'interior', 'equipment', 'far', 'distant')


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_sources(folder):
    for line in (folder / 'assets.sha256').read_text().splitlines():
        expected, name = line.split()
        if digest(folder / name) != expected:
            raise ValueError(f'changed input: {folder / name}')


def style(spec, index, family):
    """Vary the roof pitch and finish. Keep the entry, floor plan and rig."""
    if not index:
        return spec
    # A permutation of the 63 nonzero offsets, in metres. The same prefix
    # works for a small smoke test and the complete 8 x 8 district.
    n = (index * (13 + 2 * family)) % 64
    offset = (n - 32 if n > 32 else -n) * .015
    rng = Random(f'town/{family}/{index}')
    result = dict(spec, ridge=round(spec['ridge'] + offset, 3))
    for key in ('roof', 'awning', 'plaster'):
        if key in spec:
            color = bytes.fromhex(spec[key])
            result[key] = bytes(max(0, min(255, v + rng.randint(-28, 28))) for v in color).hex()
    return result


def geometry(src, folder, asset, spec, brightness):
    import buildings
    import building_lod as lod
    import distant
    import far_shop
    from lod_mesh import load, measure, write

    # Use the producer's round trip through GLB, including the authored
    # equipment split, window checks and opaque, closed distant exterior.
    with TemporaryDirectory(dir=folder) as tmp:
        model = Path(tmp) / 'full.glb'
        write(model, buildings.building(asset, spec))
        original = load(model)
        panes, clearance = lod.check_openings(original, spec)
        for name, node in lod.separate(original).items():
            write(folder / (name + '.glb'), node)
    if digest(folder / 'equipment.glb') != digest(src / 'equipment.glb'):
        raise ValueError(f'equipment changed in {folder}')
    write(folder / 'far.glb', far_shop.far_building(spec, spindle_reference=asset == lod.ASSET))
    distant.write_distant(folder / 'distant.glb', spec, brightness)
    far = distant.validate(folder / 'distant.glb', folder, spec)['distant']
    for level in range(3):
        windows, height = lod.check_openings(lod.assemble(folder, level), spec)
        if windows != panes or height < clearance - 1e-5:
            raise ValueError(f'openings changed at LOD {level} in {folder}')
    components = {f.name: measure([f]) for f in sorted(folder.glob('*.glb'))
                  if f.name != 'distant.glb'}
    if components['far.glb']['bounds_m'] != far['bounds_m']:
        raise ValueError(f'inconsistent distant bounds in {folder}')
    detail = measure([folder / name for name in lod.manifest(asset)['levels'][0]])
    sizes = dict(components=components, displays=dict(lod0=detail))
    return sizes, dict(distant=far)


def inventory(root, folders):
    """Index actual file content, not the number of directories or the slot count."""
    hashes = {}
    shell, textures = set(), set()
    files = (['building-lod.json', 'sizes.json'] + [k + '.glb' for k in COMPONENTS] +
             [k + '.png' for k in MAPS])
    for folder in folders:
        for name in files:
            f = folder / name
            value = digest(f)
            hashes[f.relative_to(root).as_posix()] = value
            if f.name == 'shell.glb':
                shell.add(value)
            elif f.suffix == '.png':
                textures.add(value)
    info = root / 'building-distant/sizes.json'
    hashes[info.relative_to(root).as_posix()] = digest(info)
    return hashes, shell, textures


def _check_files(town, root):
    """Preflight each distinct pack once, outside the timed benchmark."""
    desc = json.loads((root / 'variants.json').read_text())
    raw = (root / 'files.json').read_bytes()
    records = json.loads(raw)
    kind, sets = desc['kind'], desc['sets']
    if (desc['version'] != 1 or kind not in CASES or type(sets) is not int or
            sets not in (2, 4, 8, 16, 32, 64) or
            len(records) != sets or hashlib.sha256(raw).hexdigest() != desc['id']):
        raise ValueError(f'invalid variants manifest: {root}')
    shapes, images = set(), set()
    for i in range(sets):
        folder = root / str(i) if i else town
        files, models, tiles = inventory(folder, [folder / name for name in FOLDERS])
        if files != records[i]:
            raise ValueError(f'changed district variant inputs: {folder}')
        for name, value in files.items():
            fixed = (name.endswith(('equipment.glb', 'building-lod.json')) or
                     (kind == 'textures' and not name.endswith('.png')) or
                     (kind == 'buildings' and name.endswith('.png')))
            if fixed and records[0][name] != value:
                raise ValueError(f'control input changed: {folder / name}')
        shapes.update(models)
        images.update(tiles)
    if (len(shapes) != desc['buildings'] or len(images) != desc['textures'] or
            len(shapes) != (4 if kind == 'textures' else 4 * sets) or
            len(images) != (5 if kind == 'buildings' else 5 * sets)):
        raise ValueError(f'inconsistent district variant counts: {root}')
    return desc, records


def verify_pack(town, root):
    return _check_files(town, root)[0]


def verify_matrix(town, root):
    """Require identical factors between the single-change and combined packs."""
    profiles, inventories = {}, {}
    for kind in CASES:
        folder = root / kind
        desc, inventories[kind] = _check_files(town, folder)
        if desc['kind'] != kind:
            raise ValueError(f'wrong variant pack in {folder}')
        profiles[folder] = desc
    if len({p['sets'] for p in profiles.values()}) != 1:
        raise ValueError('variant packs must have the same number of sets')
    for i, files in enumerate(inventories['both']):
        for name, digest_value in files.items():
            factor = 'textures' if name.endswith('.png') else 'buildings'
            if digest_value != inventories[factor][i][name]:
                raise ValueError(f'combined pack differs from {factor} at {i}/{name}')
    return profiles


def generate(source, town, out, sets):
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(source / 'scripts'))
    import build
    import building_lod as lod
    import distant
    import surfaces
    from PIL import Image

    specs = build.definitions()
    families = list(lod.PLACEMENTS)
    folders = [lod.output_dir(town, a) for a in families]
    for folder in folders:
        verify_sources(folder)
    for line in (town / 'building-distant/assets.sha256').read_text().splitlines():
        expected, name = line.split()
        if digest(town / name) != expected:
            raise ValueError(f'changed distant input: {name}')
    # Reuse the original baked far colors in both texture conditions so
    # swapping tile patterns never changes a GLB or HLOD.
    brightness = {k: distant.map_brightness(folders[0] / (k + '.png'))
                  for k in MAPS if k != 'boards'}
    base, base_shapes, base_maps = inventory(town, folders)
    if len(base_shapes) != 4 or len(base_maps) != 5:
        raise ValueError('expected four buildings and five shared v1 images')
    out.mkdir(parents=True)
    records = {case: [base] for case in CASES}
    shapes, maps = base_shapes.copy(), base_maps.copy()
    for i in range(1, sets):
        # The v1 tile generator seeds its own local RNG with the map name.
        # Change that seed only for this call. Keep resolution and encoding.
        with patch.object(surfaces, 'Random', lambda kind: Random(f'{kind}/{i}')):
            tiles = {k + '.png': surfaces.tile(k) for k in MAPS}
        roots = {case: out / case / str(i) for case in CASES}
        distances = {}
        for family, (asset, src) in enumerate(zip(families, folders)):
            g, t, both = (lod.output_dir(roots[k], asset) for k in CASES)
            for path in (g, t, both):
                path.mkdir(parents=True)
                shutil.copyfile(src / 'building-lod.json', path / 'building-lod.json')
            for name, data in tiles.items():
                shutil.copyfile(src / name, g / name)
                (t / name).write_bytes(data)
                (both / name).write_bytes(data)
                if family == 0:
                    with Image.open(t / name) as image:
                        if image.size != (512, 512) or image.mode != 'RGB':
                            raise ValueError(f'bad tile format: {name}')
                        image.load()
            sizes, distances[asset] = geometry(src, g, asset, style(specs[asset], i, family),
                                                brightness)
            for model in g.glob('*.glb'):
                shutil.copyfile(src / model.name, t / model.name)
                shutil.copyfile(model, both / model.name)
            # Export only the metadata consumed by the renderer. Texture
            # byte counts here would depend on which tile set is selected.
            for name, row in sizes['components'].items():
                sizes['components'][name] = {k: row[k] for k in ('bounds_m', 'parts', 'triangles')}
            sizes['displays']['lod0'] = {'bounds_m': sizes['displays']['lod0']['bounds_m']}
            for folder in (g, both):
                (folder / 'sizes.json').write_text(json.dumps(sizes))
            shutil.copyfile(src / 'sizes.json', t / 'sizes.json')
        for case, root in roots.items():
            info = root / 'building-distant/sizes.json'
            info.parent.mkdir()
            if case == 'textures':
                shutil.copyfile(town / 'building-distant/sizes.json', info)
            else:
                info.write_text(json.dumps(distances, sort_keys=True))
            files, models, images = inventory(root, [lod.output_dir(root, a) for a in families])
            records[case].append(files)
            if case == 'both':
                shapes.update(models)
                maps.update(images)
        if len(shapes) != 4 * (i + 1) or len(maps) != 5 * (i + 1):
            raise ValueError(f'duplicate content in set {i}')
        print(f'{i + 1}/{sets} sets, {len(shapes)} shells, {len(maps)} images', flush=True)
    for case, records_for_case in records.items():
        # The descriptor is published last, after all files have been checked.
        inventory_bytes = json.dumps(records_for_case, sort_keys=True).encode()
        (out / case / 'files.json').write_bytes(inventory_bytes)
        desc = dict(version=1, kind=case, sets=sets, id=hashlib.sha256(inventory_bytes).hexdigest(),
                    buildings=4 if case == 'textures' else len(shapes),
                    textures=5 if case == 'buildings' else len(maps))
        (out / case / 'variants.json').write_text(json.dumps(desc, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='trusted River Town v1 producer source snapshot')
    parser.add_argument('town', type=Path, help='verified baseline build directory')
    parser.add_argument('out', type=Path, help='new directory outside both inputs')
    parser.add_argument('--sets', type=int, choices=(2, 4, 8, 16, 32, 64), default=64)
    args = parser.parse_args()
    if any(root.resolve() in args.out.resolve().parents for root in (args.source, args.town)):
        parser.error('write outside the source and baseline directories')
    generate(args.source.resolve(), args.town.resolve(), args.out.resolve(), args.sets)


if __name__ == '__main__':
    main()
