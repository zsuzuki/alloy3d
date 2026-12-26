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


def grid(path, side, shuffle=False):
    # 256**2 is the last grid that can use 16-bit relative indices.
    # Leave normals out to exercise normal generation on the GLB path.
    binary = bytearray()
    for y in range(side):
        for x in range(side):
            binary += struct.pack('<3f', x, y, 0)
    offset = len(binary)
    for y in range(side - 1):
        for x in range(side - 1):
            i = y * side + x
            binary += struct.pack('<6I', i, i+1, i+side, i+side, i+1, i+side+1)
    if shuffle:
        faces = [binary[i:i+12] for i in range(offset, len(binary), 12)]
        random.Random(17).shuffle(faces)
        binary[offset:] = b''.join(faces)
    doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=[0])], nodes=[dict(mesh=0)],
               meshes=[dict(primitives=[dict(attributes=dict(POSITION=0), indices=1)])],
               accessors=[dict(bufferView=0, count=side**2, type='VEC3', componentType=5126,
                               min=[0, 0, 0], max=[side-1, side-1, 0]),
                          dict(bufferView=1, count=6*(side-1)**2, type='SCALAR', componentType=5125)],
               bufferViews=[dict(buffer=0, byteLength=offset),
                            dict(buffer=0, byteOffset=offset, byteLength=len(binary)-offset)],
               buffers=[dict(byteLength=len(binary))])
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


def compare_vertices(build, src, folder, repeat, layers):
    variants = [('standard', []), ('shared', ['--share-vertices']),
                ('ordered', ['--share-vertices', '--optimize-vertex-cache'])]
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
        models = args.models or [ROOT / 'assets/tests/animation/rig_200.glb',
                                 ROOT / 'assets/samples/forest/leaves.glb',
                                 ROOT / 'assets/samples/forest/ground.glb',
                                 grid(root / 'grid256.glb', 256), grid(root / 'grid257.glb', 257)]
        if args.compare_vertices and not args.models:
            models.append(grid(root / 'shuffled.glb', 256, shuffle=True))
        writer = None
        for i, src in enumerate(models):
            folder = root / str(i)
            folder.mkdir()
            inputs = args.build.resolve(), src.resolve(), folder, args.repeat
            if args.compare_vertices:
                rows = compare_vertices(*inputs, args.layers)
            else:
                rows = compare(*inputs, args.save_reference, args.check_reference, args.layers)
            for row in rows:
                if writer is None:
                    writer = csv.DictWriter(sys.stdout, fieldnames=list(row))
                    writer.writeheader()
                writer.writerow(row)


if __name__ == '__main__':
    main()
