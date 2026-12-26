#!/usr/bin/env python3
"""Generate optional far-cell comparisons for the fixed valley replay."""
import argparse
from pathlib import Path
import shutil
import sys

sys.dont_write_bytecode = True
import generate_open_world as valley


def bucket(cx, cz, x, z, grid):
    def index(value, origin):
        return max(0, min(grid - 1, int((value / valley.CELL - origin) * grid)))
    return index(z, cz) * grid + index(x, cx)


def split_ground(ground, cx, cz, grid):
    # Keep all original triangles, including the perimeter skirts. Never add
    # internal skirts. Actual part bounds also include overhanging tree crowns.
    groups = [valley.Mesh() for _ in range(grid * grid)]
    for i in range(0, len(ground.p), 3):
        x, _, z = (sum(v) / 3 for v in zip(*ground.p[i:i + 3]))
        target = groups[bucket(cx, cz, x, z, grid)]
        for attr in ('p', 'n', 'c', 'uv'):
            getattr(target, attr).extend(getattr(ground, attr)[i:i + 3])
    return groups


def generate(out, grids):
    out.mkdir(parents=True, exist_ok=False)
    for grid in grids:
        folder = out / str(grid)
        folder.mkdir()
        if grid:
            shutil.copyfile(valley.ROOT / valley.FOLIAGE, folder / valley.FOLIAGE)
    heights, zones = valley.field()
    objects = 0
    for cz in range(valley.CELLS):
        for cx in range(valley.CELLS):
            key = cz * valley.CELLS + cx
            ground = valley.terrain(cx, cz, 8, heights, zones)[0]
            rows = [r for r in valley.placements(cx, cz, heights) if valley.far_object(r)]
            objects += len(rows)
            for grid in grids:
                folder = out / str(grid)
                if grid == 0:
                    # Only the ground stays aggregated. Use the same population
                    # as the proxies, not all placements from the detailed cell.
                    lines = ['ALLOY3D_CELL_V2', str(len(rows))]
                    lines.extend(' '.join(map(str, row)) for row in rows)
                    (folder / f'{key}.cell').write_text('\n'.join(lines) + '\n')
                    parts = [(ground, None, False)]
                else:
                    solid = split_ground(ground, cx, cz, grid)
                    leaves = [valley.Mesh() for _ in solid]
                    for row in rows:
                        i = bucket(cx, cz, row[1], row[3], grid)
                        valley.add_far_object(solid[i], leaves[i], row)
                    parts = [(mesh, None, False) for mesh in solid]
                    parts.extend((mesh, valley.FOLIAGE, True) for mesh in leaves)
                valley.save(folder / f'{key}_far.glb', parts)
    # A partial generation must never be selected by the probe.
    for grid in grids:
        (out / str(grid) / 'hlod.txt').write_text(f'ALLOY3D_HLOD_V1 {grid} {objects}\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--grids', nargs='+', type=int, choices=(0, 1, 2, 4), default=[0, 2, 4])
    args = parser.parse_args()
    generate(args.output, sorted(set(args.grids)))
