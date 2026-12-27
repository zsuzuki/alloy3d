"""Optional AlloyModel fixture. Bake wall quads alongside, never into, the display GLBs."""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import sys
from time import perf_counter


# Authoring selection, not a runtime GLB naming convention. These are the panels
# made with architecture.wall(). Exclude window panes even when currently opaque.
CLOCK = {"front.wall", "rear.wall", "left.wall", "right.wall"}
INN = {f"{floor}.{side}.wall" for floor in ("up", "down")
       for side in ("front", "east", "west")} | {
    "down.back.wall-1", "down.back.wall1", "up.back.wall",
    "up.hall-1.0", "up.hall-1.1", "up.hall1.0"}


def panels(triangles):
    """Maximal rectangles inside a triangulated wall cap, including around holes."""
    edges = Counter(tuple(sorted((p, q))) for t in triangles for p, q in zip(t, t[1:]+t[:1]))
    if not edges or max(edges.values()) > 2 or 1 not in edges.values():
        raise ValueError("missing or non-manifold cap")
    boundary = [e for e, count in edges.items() if count == 1]
    heights = sorted({y for e in boundary for _, y in e})
    # Between vertex heights all edges are linear. Use the tighter extent
    # at either end of each strip, also across arches and sloped gables.
    active = []
    rects = set()
    for low, high in zip(heights, heights[1:]):
        cuts = []
        for (a, y), (b, z) in boundary:
            if min(y, z) <= low and high <= max(y, z):
                cuts.append(tuple(a + (b-a)*(v-y)/(z-y) for v in (low, high)))
        cuts.sort(key=sum)
        if len(cuts) % 2:
            raise ValueError("unpaired wall boundary")
        runs = [(max(l), min(r)) for l, r in zip(cuts[::2], cuts[1::2])]
        # Also span strips vertically so an artificial seam at a window sill
        # does not prevent unrelated full-height wall areas from occluding.
        extended = []
        for left, right in runs:
            if right-left <= .10:
                continue
            extended.append((left, right, low))
            for a, b, base in active:
                x0, x1 = max(left, a), min(right, b)
                if x1-x0 > .10:
                    extended.append((x0, x1, base))
        active = extended
        rects.update((a, b, y, high) for a, b, y in active if high-y > .10)
    for a, b, y, z in sorted(rects):
        if not any(c <= a and b <= d and v <= y and z <= w and (a, b, y, z) != (c, d, v, w)
                   for c, d, v, w in rects):
            # Keep the rasterizer's own guard band as well.
            yield a+.002, b-.002, y+.002, z-.002


def wall_faces(points, indices):
    """Both actual faces, single sided. The camera may be inside the building."""
    axis = min((0, 2), key=lambda k: max(p[k] for p in points)-min(p[k] for p in points))
    u = 2-axis
    for side in (-1, 1):
        plane = max((p[axis] for p in points), key=lambda v: side*v)
        cap = []
        winding = side if axis == 2 else -side
        for i in range(0, len(indices), 3):
            tri = [points[j] for j in indices[i:i+3]]
            if all(p[axis] == plane for p in tri):
                flat = [(p[u], p[1]) for p in tri]
                (a, b), (c, d), (e, f) = flat
                if winding*((c-a)*(f-b)-(d-b)*(e-a)) <= 0:
                    raise ValueError("unexpected cap winding")
                cap.append(flat)
        for a, b, y, z in panels(cap):
            quad = [(a, y, plane), (b, y, plane), (b, z, plane), (a, z, plane)]
            if axis == 0:
                quad = [(z, y, x) for x, y, z in quad]
            yield quad if winding > 0 else quad[::-1]


def bake_walls(blob, names):
    from alloymodel.readback import decode, read
    doc, data = decode(blob)
    roots = set(doc['scenes'][doc['scene']]['nodes'])
    if doc.get('animations'):
        raise ValueError("requires static fixtures")
    result = {}
    for i, node in enumerate(doc['nodes']):
        name = node.get('name')
        if name not in names:
            continue
        if (name in result or i not in roots or
                node.keys() & {'rotation', 'scale', 'matrix', 'skin', 'weights'}):
            raise ValueError(f"unexpected wall transform or duplicate: {name}")
        primitive, = doc['meshes'][node['mesh']]['primitives']
        material = doc['materials'][primitive['material']]
        if (material.get('alphaMode', 'OPAQUE') != 'OPAQUE' or primitive.get('mode', 4) != 4
                or 'targets' in primitive):
            raise ValueError(f"unsupported wall: {name}")
        points = [tuple(x+t for x, t in zip(p, node['translation']))
                  for p in read(doc, data, primitive['attributes']['POSITION'])]
        indices = [k for k, in read(doc, data, primitive['indices'])]
        result[name] = list(wall_faces(points, indices))
    if result.keys() != names or not all(result.values()):
        raise ValueError("incomplete wall selection")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('alloymodel', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--detail', type=Path, help='optional finished inn.glb')
    args = parser.parse_args()
    sys.path.insert(0, str(args.alloymodel.resolve()))
    import clockshop
    import inn
    import furnishings
    import shop
    from alloymodel import box, export, Node
    from alloymodel.static import bake
    from reference.grain import texture

    args.out.mkdir(parents=True, exist_ok=False)
    records = {}

    def asset(key, blob, walls=None):
        (args.out / (key+'.glb')).write_bytes(blob)
        record = records[key] = dict(sha256=sha256(blob).hexdigest(), bytes=len(blob))
        if walls:
            start = perf_counter()
            faces = bake_walls(blob, walls)
            path = args.out / (key+'.walls')
            with path.open('x') as f:
                for group in faces.values():
                    for quad in group:
                        print(*(f'{v:.9g}' for p in quad for v in p), file=f)
            record.update(bake_ms=(perf_counter()-start)*1000,
                          counts={k: len(v) for k, v in faces.items()},
                          sidecar_bytes=path.stat().st_size,
                          sidecar_sha256=sha256(path.read_bytes()).hexdigest())
        print(key, record)

    asset('clock', clockshop.encode(clockshop.build()), CLOCK)
    asset('inn', inn.encode(inn.build()), INN)
    if args.detail:
        asset('detail', args.detail.read_bytes(), INN)
    exterior = bake(shop.shop().parts['far'], shop.PALETTE, [((0, 0, 0), 0., 1.)])
    asset('exterior', export(exterior, shop.PALETTE, texture(), **shop.OPTIONS))
    style = furnishings.Style()
    for key in ('chair', 'lamp'):
        parts = furnishings.build(furnishings.ITEMS[key], 'far', style)
        asset(key, furnishings.encode(parts, style, texture(384, 192), share_buffers=True))
    asset('ground', export([Node('ground', box((100, .1, 100)), 'stone', (0, -.05, 0))],
                           {'stone': (.43, .39, .31, 1)}, None, textured=set()))
    (args.out / 'inputs.json').write_text(json.dumps(records, indent=2)+'\n')


if __name__ == '__main__':
    main()
