#!/usr/bin/env python3
"""Compare GLB, first cache fill, cache hit and A3M in separate processes."""
import argparse
import csv
import json
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
import time
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]


def grid(path, side, layout='regular'):
    # 256**2 is the last grid that can use 16-bit relative indices.
    # Leave normals out to exercise normal generation on the GLB path.
    parts = 2 if layout == 'interleaved' else 1
    count = side**2 * parts
    slots = list(range(count))
    if layout == 'scattered':
        random.Random(31).shuffle(slots)
    binary = bytearray(count * 12)
    for i, slot in enumerate(slots):
        point, part = divmod(i, parts)
        y, x = divmod(point, side)
        struct.pack_into('<3f', binary, slot * 12, x + part * side, y, 0)

    views = [dict(buffer=0, byteLength=len(binary))]
    accessors = [dict(bufferView=0, count=count, type='VEC3', componentType=5126,
                      min=[0, 0, 0], max=[side*parts-1, side-1, 0])]
    primitives = []
    for part in range(parts):
        offset = len(binary)
        indices = slots[part::parts]
        for y in range(side - 1):
            for x in range(side - 1):
                i = y * side + x
                a, b = indices[i], indices[i+1]
                c, d = indices[i+side], indices[i+side+1]
                binary += struct.pack('<6I', a, b, c, c, b, d)
        if layout == 'shuffled':
            faces = [binary[i:i+12] for i in range(offset, len(binary), 12)]
            random.Random(17).shuffle(faces)
            binary[offset:] = b''.join(faces)
        views.append(dict(buffer=0, byteOffset=offset, byteLength=len(binary)-offset))
        accessors.append(dict(bufferView=part+1, count=6*(side-1)**2,
                              type='SCALAR', componentType=5125))
        primitives.append(dict(attributes=dict(POSITION=0), indices=part+1))
    doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=[0])], nodes=[dict(mesh=0)],
               meshes=[dict(primitives=primitives)], accessors=accessors, bufferViews=views,
               buffers=[dict(byteLength=len(binary))])
    if parts == 2:
        doc['materials'] = [{}, dict(pbrMetallicRoughness=dict(baseColorFactor=[.25, .5, 1, 1]))]
        for i, primitive in enumerate(primitives):
            primitive['material'] = i
    meta = json.dumps(doc, separators=(',', ':')).encode()
    meta += b' ' * (-len(meta) % 4)
    path.write_bytes(struct.pack('<4sIII4s', b'glTF', 2, 28+len(meta)+len(binary), len(meta), b'JSON')
                     + meta + struct.pack('<I4s', len(binary), b'BIN\0') + binary)
    return path


def render(build, asset, image, layers, env):
    output = subprocess.check_output([build / 'alloy3d_model_bench', build / 'shaders/shaders.metallib',
                                      asset, image, *([str(layers)] if layers else [])], env=env)
    return json.loads(output), image.read_bytes()


def pixel_diff(a, b):
    if len(a) != len(b) or not a or len(a) % 4:
        raise RuntimeError('invalid comparison image')
    if a == b:
        return 0, 0
    changed = peak = 0
    for i in range(0, len(a), 4):
        if a[i:i+4] != b[i:i+4]:
            changed += 1
            peak = max(peak, *(abs(a[j] - b[j]) for j in range(i, i+4)))
    return changed, peak


def compare_vertices(build, src, folder, repeat, layers, fetch_only):
    variants = [('standard', [])]
    if not fetch_only:
        variants += [('shared', ['--share-vertices']),
                     ('ordered', ['--share-vertices', '--optimize-vertex-cache'])]
    variants.append(('fetched', variants[-1][1] + ['--optimize-vertex-fetch']))
    env = os.environ.copy()
    env.pop('ALLOY3D_MODEL_CACHE_DIR', None)
    images = {}
    differences = {}
    for run in range(repeat):
        # Alternate execution order but always report differences in conversion order.
        rows = {}
        for mode, flags in variants[::1 if run % 2 == 0 else -1]:
            packed = folder / (mode + '.a3m')
            start = time.perf_counter()
            subprocess.run([build / 'alloy3d-convert', *flags, src, packed], env=env,
                           check=True, stdout=subprocess.DEVNULL)
            elapsed = (time.perf_counter() - start) * 1000
            result, pixels = render(build, packed, folder / 'frame.bgra', layers, env)
            if images.setdefault(mode, pixels) != pixels:
                raise RuntimeError(f'{src}: unstable pixels for {mode} at run {run}')
            rows[mode] = dict(model=src.name, run=run, mode=mode, file_bytes=packed.stat().st_size,
                              convert_ms=elapsed, **result)
        previous = 'standard'
        for mode, _ in variants:
            if run == 0:
                differences[mode] = (pixel_diff(images['standard'], images[mode]),
                                     pixel_diff(images[previous], images[mode]))
            total, step = differences[mode]
            yield dict(**rows[mode], changed_pixels=total[0], max_delta=total[1],
                       step_changed_pixels=step[0], step_max_delta=step[1])
            previous = mode


def compare(build, src, folder, repeat, save, check, layers):
    packed = folder / 'model.a3m'
    subprocess.run([build / 'alloy3d-convert', src, packed], check=True, stdout=subprocess.DEVNULL)
    name = src.name + (f'.layers{layers}' if layers else '') + '.bgra'
    reference = (check / name).read_bytes() if check else None
    for run in range(repeat):
        cache = folder / f'cache-{run}'
        # Rotate pairs without allowing a warm read before the first fill.
        modes = ['glb', 'a3m', 'first', 'cached'] if run % 2 == 0 else ['first', 'cached', 'a3m', 'glb']
        for mode in modes:
            env = os.environ.copy()
            env.pop('ALLOY3D_MODEL_CACHE_DIR', None)
            env.pop('ALLOY3D_MODEL_CACHE_MAX_BYTES', None)
            env['ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES'] = '0'
            if mode in ('first', 'cached'):
                env['ALLOY3D_MODEL_CACHE_DIR'] = str(cache)
            asset = packed if mode == 'a3m' else src
            image = folder / 'frame.bgra'
            result, pixels = render(build, asset, image, layers, env)
            if bool(result['cache_hit']) != (mode == 'cached'):
                raise RuntimeError(f'{src}: unexpected cache status for {mode}')
            if reference is None:
                reference = pixels
                if save:
                    with (save / name).open('xb') as snapshot:
                        snapshot.write(pixels)
            if reference != pixels:
                raise RuntimeError(f'{src}: different pixels for {mode} at run {run}')
            yield dict(model=src.name, run=run, mode=mode, file_bytes=asset.stat().st_size,
                       cache_bytes=sum(p.stat().st_size for p in cache.glob('*.cache'))
                       if mode in ('first', 'cached') else 0, **result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('models', type=Path, nargs='*')
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--layers', type=int, help='overlapping instances, three frames in flight (1-256)')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--compare-vertices', action='store_true',
                       help='measure optional A3M vertex processing and report pixel differences')
    group.add_argument('--compare-fetch', action='store_true',
                       help='compare standard A3M with just vertex fetch optimization')
    group.add_argument('--save-reference', type=Path, help='write one new BGRA image per input')
    group.add_argument('--check-reference', type=Path, help='compare all paths against a previous build')
    args = parser.parse_args()
    if args.layers is not None and not 1 <= args.layers <= 256:
        parser.error('--layers must be between 1 and 256')
    if args.save_reference:
        args.save_reference.mkdir(parents=True, exist_ok=True)
    if args.repeat < 1:
        parser.error('--repeat must be positive')
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        if args.models:
            models = args.models
        elif args.compare_fetch:
            models = [grid(root / 'grid256.glb', 256), grid(root / 'grid257.glb', 257),
                      grid(root / 'scattered.glb', 256, 'scattered'),
                      grid(root / 'interleaved.glb', 256, 'interleaved')]
        else:
            models = [ROOT / 'assets/tests/animation/rig_200.glb',
                      ROOT / 'assets/samples/forest/leaves.glb',
                      ROOT / 'assets/samples/forest/ground.glb',
                      grid(root / 'grid256.glb', 256), grid(root / 'grid257.glb', 257)]
            if args.compare_vertices:
                models.append(grid(root / 'shuffled.glb', 256, 'shuffled'))
        writer = None
        for i, src in enumerate(models):
            folder = root / str(i)
            folder.mkdir()
            inputs = args.build.resolve(), src.resolve(), folder, args.repeat
            if args.compare_vertices or args.compare_fetch:
                rows = compare_vertices(*inputs, args.layers, args.compare_fetch)
            else:
                rows = compare(*inputs, args.save_reference, args.check_reference, args.layers)
            for row in rows:
                if writer is None:
                    writer = csv.DictWriter(sys.stdout, fieldnames=list(row))
                    writer.writeheader()
                writer.writerow(row)


if __name__ == '__main__':
    main()
