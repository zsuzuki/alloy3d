"""Derive a near-only five-shoot trial from a frozen GRV1 quarter. Keep every other LOD."""
import argparse
from pathlib import Path
import shutil
import struct

import numpy as np
from alloymodel import Mesh, Node
from alloymodel.readback import decode, layout
from prepare import choose, fit, require, unit, write_model

FORKS = 54
TYPES = 16
TREES = 28
BUNDLE = 5
OUTER = .92


def matrices(angles):
    sx, sy, sz = np.sin(angles).T
    cx, cy, cz = np.cos(angles).T
    return np.array([[cy*cz, sx*sy*cz+cx*sz, -cx*sy*cz+sx*sz],
                     [-cy*sz, -sx*sy*sz+cx*cz, cx*sy*sz+sx*cz],
                     [sy, -sx*cy, cx*cy]]).transpose(2, 0, 1)


def read_branch(path):
    doc, data = decode(path.read_bytes())
    require([m['name'] for m in doc['meshes']] == ['twig', 'leaves'], 'unexpected shoot parts')
    result = []
    for mesh in doc['meshes']:
        p, = mesh['primitives']
        a = layout(doc, data, p['attributes']['POSITION'])
        i = layout(doc, data, p['indices'])
        require(a.stride == 32 and i.stride == 2 and i.component == 5123, 'unexpected shoot layout')
        v = np.frombuffer(data, '<f4', a.count * 8, a.offset).reshape(-1, 8).astype(float)
        ix = np.frombuffer(data, '<u2', i.count, i.offset).reshape(-1, 3)
        result.append((v, ix))
    return result


def read_grove(source):
    models = [read_branch(source / f'branch{i}.glb') for i in range(32)]
    spheres, placements = [], []
    with (source / 'trees.bin').open('rb') as f:
        require(struct.unpack('<4sIII', f.read(16)) == (b'GRV1', 32, TREES, FORKS * BUNDLE),
                'expected the original GRV1 shoot pack')
        for _ in range(TREES):
            spheres.append(struct.unpack('<4f', f.read(16)))
            placements.extend(struct.unpack('<I11f', f.read(48)) for _ in range(FORKS * BUNDLE))
        require(not f.read(1), 'trailing data')
    p = np.array(placements)
    kinds = p[:, 0].astype(int)
    require(kinds.max() < len(models) and np.isfinite(p).all() and np.all(p[:, 7:9] > 0),
            'invalid shoot record')
    basis = matrices(p[:, 4:7])
    scales = p[:, [7, 7, 8]]
    roots = p[:, 1:4]
    lower, upper = [], []
    for j, kind in enumerate(kinds):
        leaves = models[kind][1][0]
        points = (leaves[:, :3] * scales[j]) @ basis[j] + roots[j]
        lower.append(points.min(0))
        upper.append(points.max(0))
    lo = np.min(np.reshape(lower, (-1, BUNDLE, 3)), axis=1)
    hi = np.max(np.reshape(upper, (-1, BUNDLE, 3)), axis=1)
    return models, np.array(spheres), kinds, roots, basis, scales, p[:, 9:], lo, hi


def leaf_starts(ix):
    return np.r_[0, 1 + np.flatnonzero(np.diff(ix[:, 0].astype(int)))]


def match(shapes, examples, regions, sizes, roots, frame, tips, limits, bounds):
    # Choose by reconstructed shape *after* the clearance constraint. A similar direction
    # alone can still leave severe gaps where the original tree bends around a wall.
    ids = np.zeros(len(roots), int)
    best = np.full(len(roots), np.inf)
    selected = np.zeros_like(sizes)
    basis = frame.copy()
    for kind, ((wood, leaves, _), sample) in enumerate(zip(shapes, examples)):
        points = np.array(wood.vertices + leaves.vertices)[:, :3]
        for j in np.flatnonzero(regions == regions[sample]):
            width, span = sizes[j]
            span = min(span, 1.25 * width * sizes[sample, 1] / sizes[sample, 0])
            # A branch near a wall can grow sideways instead of shrinking all five shoots.
            for turn in (0, 1, -1, 2):
                a = turn * np.pi / 2
                roll = np.array([[np.cos(a), np.sin(a), 0], [-np.sin(a), np.cos(a), 0], [0, 0, 1]])
                axes = roll @ frame[j]
                scale = np.array([width, span])
                ratio = fit(points, axes, roots[j], scale, bounds[j // FORKS])
                scale *= ratio
                mapped = points @ (scale[[0, 0, 1], None] * axes) + roots[j]
                extent = np.array([mapped.min(0), mapped.max(0)])
                shape_error = np.mean(((extent - limits[j]) / width) ** 2)
                tip_error = np.mean((tips[sample] @ roll - tips[j]) ** 2)
                cost = shape_error + .16 * tip_error + .4 * (1 - ratio) ** 2
                if cost < best[j]:
                    ids[j], best[j], selected[j], basis[j] = kind, cost, scale, axes
                if turn == 0 and ratio >= .8:
                    break
    require(np.isfinite(best).all() and selected.min() > 0, 'missing branch prototype')
    return ids, selected, basis


def prune(vertices, faces, terminal, distances, seed):
    # An exposed placement of a shared prototype should keep its outline. Drop whole fans
    # (never individual triangles), biasing the selection toward consistently buried leaves.
    first = leaf_starts(faces)
    radius = np.quantile(distances, .8, axis=0)
    chance = np.clip((OUTER - radius) * 2.8, 0, .75)
    keep = np.random.default_rng(seed).random(len(first)) >= chance
    keep[distances.max(0) >= OUTER] = True
    keep[terminal] = True
    valid = np.repeat(keep, np.diff(np.r_[first, len(faces)]))
    indices, packed = np.unique(faces[valid].ravel(), return_inverse=True)
    return Mesh(vertices[indices].tolist(), packed.ravel().tolist()), keep


def templates(models, examples, sizes, kinds, basis, frame, scales):
    along = np.linspace(0, 1, BUNDLE)
    shapes = []
    for sample in examples:
        # Normalize each shoot in the parent frame, preserving its normals and leaf UVs.
        layers = [Mesh(), Mesh()]
        terminal = []
        scale = sizes[sample, [0, 0, 1]]
        for i, u in enumerate(along):
            j = sample * BUNDLE + i
            rotate = basis[j] @ frame[sample].T
            for mesh, (vertices, faces) in zip(layers, models[kinds[j]]):
                v = vertices.copy()
                v[:, :3] = (v[:, :3] * scales[j]) @ rotate / scale + [0, 0, u]
                v[:, 3:6] = unit((v[:, 3:6] / scales[j]) @ rotate * scale)
                mesh.indices.extend((faces.ravel() + len(mesh.vertices)).tolist())
                mesh.vertices.extend(v.tolist())
            terminal.append(len(layers[1].indices) // 3 - 1)
        wood, leaf = layers
        # A thin spine joins roots on the straight chord even at a compressed facade.
        offset = len(wood.vertices)
        for depth in (0, 1):
            for a in np.arange(3) * (2 * np.pi / 3):
                u, v = np.cos(a), np.sin(a)
                wood.vertices.append([u * .006, v * .006, depth, u, v, 0, 0, 0])
        wood.indices.extend(offset + i for i in (0, 1, 3, 1, 4, 3, 1, 2, 4, 2, 5, 4, 2, 0, 5, 0, 3, 5))
        shapes.append((wood, leaf, terminal))
    return shapes


def make_forks(source, out):
    models, spheres, kinds, roots, basis, scales, tint, lo, hi = read_grove(source)
    # The author emits five adjacent shoots along the same supporting limb. Fit its chord.
    grouped = roots.reshape(-1, BUNDLE, 3)
    start = grouped[:, 0]
    chord = grouped[:, -1] - start
    spacing = np.linalg.norm(chord, axis=1)
    along = np.linspace(0, 1, BUNDLE)
    error = np.linalg.norm(grouped - start[:, None] - chord[:, None]*along[:, None], axis=2)
    require(error.max() < .03, 'shoot order disagrees with parent limbs')
    z = unit(chord)
    x = unit(np.cross([0, 1, 0], z))
    frame = np.stack([x, np.cross(z, x), z], axis=1)
    # Measure depth in the original tree's fitted ellipsoid. Separate inner and outer
    # branches before grouping by relative shoot direction, scale and span.
    limits = np.stack([lo, hi], axis=1)
    lo = lo.reshape(TREES, FORKS, 3).min(1)
    hi = hi.reshape(TREES, FORKS, 3).max(1)
    center, radii = (hi + lo) / 2, (hi - lo) / 2
    tree = np.arange(len(start)) // FORKS
    tips = np.array([m[0][0][9:12, :3].mean(0) for m in models])
    offsets = np.einsum('ni,nij->nj', tips[kinds] * scales, basis).reshape(-1, BUNDLE, 3)
    width = np.linalg.norm(offsets, axis=2).mean(1)
    local = offsets @ frame.transpose(0, 2, 1) / width[:, None, None]
    depths = np.linalg.norm((grouped + offsets * .6 - center[tree, None]) / radii[tree, None], axis=2)
    features = np.column_stack([local.reshape(len(start), -1), np.log(width),
                                np.log(spacing / width), depths.mean(1)])
    regions = np.empty(len(start), int)
    examples = []
    for i, region in enumerate(np.array_split(np.argsort(depths.mean(1)), 2)):
        _, choices = choose(features[region], TYPES // 2)
        regions[region] = i
        examples.extend(region[choices])
    out.mkdir(parents=True)
    for path in source.iterdir():
        if path.suffix in ('.glb', '.png', '.ibl') and not path.name.startswith('branch'):
            shutil.copyfile(path, out / path.name)
    sizes = np.column_stack((width, spacing))
    totals = np.zeros(6, int)
    counts = np.array([[len(leaf_starts(m[1][1])), len(m[0][1])+len(m[1][1])] for m in models])
    print('baseline leaves / triangles', counts[kinds].sum(0))
    shapes = templates(models, examples, sizes, kinds, basis, frame, scales)
    bounds = np.stack((lo[:, ::2], hi[:, ::2]), axis=1)
    ids, sizes, frame = match(shapes, examples, regions, sizes, start, frame, local, limits, bounds)
    for variant, (wood, leaf, terminal) in enumerate(shapes):
        v = np.array(leaf.vertices)
        faces = np.array(leaf.indices).reshape(-1, 3)
        first = leaf_starts(faces)
        terminal = np.searchsorted(first, terminal, side='right') - 1
        starts = faces[first, 0]
        lengths = np.diff(np.r_[starts, len(v)])
        require(np.all(np.isin(lengths, [4, 6])), 'leaf fans changed')
        centroids = np.add.reduceat(v[:, :3], starts, axis=0) / lengths[:, None]
        all_points = np.array(wood.vertices + leaf.vertices)[:, :3]
        placements = np.flatnonzero(ids == variant)
        require(len(placements), 'unused fork prototype')
        distances = []
        for j in placements:
            t = tree[j]
            transform = sizes[j, [0, 0, 1], None] * frame[j]
            points = centroids @ transform + start[j]
            distances.append(np.linalg.norm((points - center[t]) / radii[t], axis=1))
            check = (all_points @ transform + start[j])[:, ::2]
            require(np.all(check >= bounds[t, 0] - 1e-6) and np.all(check <= bounds[t, 1] + 1e-6),
                    'fork outside original tree footprint')
        distances = np.array(distances)
        pruned, keep = prune(v, faces, terminal, distances, variant)
        inner = distances < OUTER
        require(np.all(inner[:, ~keep]), 'outer leaf discarded')
        totals += [distances.size, len(placements)*keep.sum(), inner.sum(),
                   inner[:, ~keep].sum(), (~inner[:, ~keep]).sum(),
                   len(placements)*(len(wood.indices)+len(pruned.indices))//3]
        write_model(out / f'branch{variant}.glb', [Node('twig', wood, 'twig'),
                    Node('leaves', pruned, 'leaves')], 'lamina.png')
    x, y, z = frame.transpose(1, 2, 0)
    angles = np.column_stack((np.arctan2(-z[1], z[2]), np.arcsin(z[0]), np.arctan2(-y[0], x[0])))
    require(np.allclose(matrices(angles), frame), 'invalid fork rotation')

    colors = tint.reshape(-1, BUNDLE, 3).mean(1)
    with (out / 'trees.bin').open('xb') as f:
        f.write(struct.pack('<4sIII', b'GRV2', TYPES, TREES, FORKS))
        for t, sphere in enumerate(spheres):
            f.write(struct.pack('<4f', *sphere))
            for j in range(t * FORKS, (t + 1) * FORKS):
                f.write(struct.pack('<I11f', ids[j], *start[j], *angles[j], *sizes[j], *colors[j]))
    print('grouped leaves / retained / interior / removed inside / outside / retained triangles', totals)
    print('scale ratio', np.percentile(sizes[:, 0] / width, [0, 1, 5, 50, 100]))
    print('bytes including IBL', sum(p.stat().st_size for p in out.iterdir()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    make_forks(args.source, args.out)
