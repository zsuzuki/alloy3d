"""Optional AlloyModel fixture. Bake wall quads alongside, never into, the display GLBs."""
import argparse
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('alloymodel', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--detail', type=Path, help='optional finished inn.glb')
    parser.add_argument('--towers', action='store_true', help='generate the dense city pair instead')
    args = parser.parse_args()
    if args.towers and args.detail:
        parser.error('--detail is for the inn only')
    sys.path.insert(0, str(args.alloymodel.resolve()))
    from skills.alloymodel.scripts.occlusion_walls import write_walls

    args.out.mkdir(parents=True, exist_ok=False)
    records = {}

    def asset(key, blob, walls=None):
        (args.out / (key+'.glb')).write_bytes(blob)
        record = records[key] = dict(sha256=sha256(blob).hexdigest(), bytes=len(blob))
        if walls:
            start = perf_counter()
            record.update(write_walls(args.out / (key+'.walls'), blob, walls))
            record['bake_ms'] = (perf_counter()-start)*1000
        print(key, record)

    if args.towers:
        from towers import generate
        generate(asset)
    else:
        buildings(asset, args.detail)
    (args.out / 'inputs.json').write_text(json.dumps(records, indent=2)+'\n')


def buildings(asset, detail):
    import clockshop
    import inn
    import furnishings
    import shop
    from alloymodel import box, export, Node
    from alloymodel.static import bake
    from reference.grain import texture

    asset('clock', clockshop.encode(clockshop.build()), CLOCK)
    asset('inn', inn.encode(inn.build()), INN)
    if detail:
        asset('detail', detail.read_bytes(), INN)
    exterior = bake(shop.shop().parts['far'], shop.PALETTE, [((0, 0, 0), 0., 1.)])
    asset('exterior', export(exterior, shop.PALETTE, texture(), **shop.OPTIONS))
    style = furnishings.Style()
    for key in ('chair', 'lamp'):
        parts = furnishings.build(furnishings.ITEMS[key], 'far', style)
        asset(key, furnishings.encode(parts, style, texture(384, 192), share_buffers=True))
    asset('ground', export([Node('ground', box((100, .1, 100)), 'stone', (0, -.05, 0))],
                           {'stone': (.43, .39, .31, 1)}, None, textured=set()))


if __name__ == '__main__':
    main()
