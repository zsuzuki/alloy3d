#!/usr/bin/env python3
"""Compare GLB, first cache fill, cache hit and A3M in separate processes."""
import argparse
import csv
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]


def grid(path, side):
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
            output = subprocess.check_output([build / 'alloy3d_model_bench', build / 'shaders/shaders.metallib',
                                              asset, image, *([str(layers)] if layers else [])], env=env)
            result = json.loads(output)
            if bool(result['cache_hit']) != (mode == 'cached'):
                raise RuntimeError(f'{src}: unexpected cache status for {mode}')
            pixels = image.read_bytes()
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
        writer = None
        for i, src in enumerate(models):
            folder = root / str(i)
            folder.mkdir()
            for row in compare(args.build.resolve(), src.resolve(), folder, args.repeat,
                               args.save_reference, args.check_reference, args.layers):
                if writer is None:
                    writer = csv.DictWriter(sys.stdout, fieldnames=list(row))
                    writer.writeheader()
                writer.writerow(row)


if __name__ == '__main__':
    main()
