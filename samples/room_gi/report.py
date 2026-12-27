"""Verify matched screenshots and generate a local HTML index alongside the captures."""
import argparse
from hashlib import sha256
import json
import mmap
from pathlib import Path
import runpy
import struct

import numpy as np
from PIL import Image

from assess import TEST, field, frozen, regions, lum
from extract import VERTEX
from timing import rows

METHODS = ('base', 'reference', 'direct', 'hybrid', '64', '512', 'keys', 'blur')


def read_rgb(path):
    with Image.open(path) as image:
        if image.size != (1280, 800):
            raise ValueError('wrong resolution')
        return np.asarray(image.convert('RGB'), np.int16)


def compare(root):
    shots = []
    total = {k: 0 for k in METHODS}
    frames, names = 0, set()
    for room in TEST:
        files = {k: root/('control' if k=='blur' else 'captures')/(room+'-'+k) for k in METHODS}
        groups = {k: rows(d/'frames.csv') for k, d in files.items()}
        labels = json.loads((root/'test'/(room+'.json')).read_text())
        if len(groups['base']) != (15 if room == 'court202' else 9):
            raise ValueError('incomplete captures')
        for frame in zip(*(groups[k] for k in METHODS), strict=True):
            if len({tuple(row[k] for k in ('frame', 'view', 'shift', 'mask', 'draws', 'lamps'))
                    for row in frame}) != 1:
                raise ValueError('mismatched captures')
            index, view = int(frame[0]['frame']), int(frame[0]['view'])
            meta = labels[index]
            shot = dict(room=room, view=view, state=meta['label'], opening=round(meta['opening']*100),
                        images={}, pixels={})
            for method, row in zip(METHODS, frame, strict=True):
                file = files[method]/row['image']
                if file.name in names:
                    raise ValueError('duplicate screenshot name')
                names.add(file.name)
                shot['images'][method] = str(file.relative_to(root))
            ref = read_rgb(root/shot['images']['reference'])
            for method in METHODS:
                img = read_rgb(root/shot['images'][method])
                diff = np.abs(img-ref)
                if ((method=='keys' and shot['opening'] in (0, 100)) or
                        shot['state']=='off') and diff.max():
                    raise ValueError(f'endpoint or dark control: {room}, {index}, {view}, {method}')
                shot['pixels'][method] = dict(mae=round(float(diff.mean()), 5),
                                              peak=int(diff.max()),
                                              changed=int((diff>0).any(axis=2).sum()))
                if shot['state'] == 'main':
                    total[method] += int(diff.sum())
            if shot['state'] == 'main':
                frames += 1
            shots.append(shot)
    if frames != 27 or len(names) != 264 or not total['base']:
        raise ValueError('incomplete or dark comparison')
    stats = {k: dict(mae=v/(frames*1280*800*3), relative=v/total['base']) for k, v in total.items()}
    result = dict(shots=shots, stats=stats)
    print('Compared', len(names), 'screenshots', stats)
    with (root/'comparison-data.json').open('x') as f:
        json.dump(result, f, indent=2)


def storage(root):
    # Compare the experimental expanded scene files, not the original GLB footprint.
    textures, sizes = {}, {}
    for name in TEST:
        with (root/'test'/(name+'.bin')).open('rb') as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as buf:
            magic, fixed, door, count, pixels = struct.unpack_from('<4s4I', buf)
            table = 32 + (fixed+door)*VERTEX.itemsize
            start = table + count*16
            if magic != b'RGI1' or start + pixels*8 != len(buf):
                raise ValueError('invalid scene')
            for i in range(count):
                offset, w, h = struct.unpack_from('<3I', buf, table+i*16)
                p = start + offset*8
                key = (w, h, sha256(memoryview(buf)[p:p+w*h*8]).digest())
                textures[key] = w*h*8
            sizes[name] = dict(bytes=len(buf), textures=pixels*8)
    package = root/'models/hybrid/Room.mlpackage'
    return dict(model=sum(p.stat().st_size for p in package.rglob('*') if p.is_file()),
                rooms=sizes, total=sum(v['textures'] for v in sizes.values()), unique=sum(textures.values()))


def report(root):
    def load(name):
        return json.loads((root/name).read_text())

    if load('frozen.json') != frozen(root):
        raise ValueError('model changed')
    balcony = {}
    for name in TEST:
        states = load('test/'+name+'.json')
        ref = field(root/'refined'/(name+'.f32'), len(states))
        outside = regions([-3.5, -8])['outside']
        main = ref[[r['label']=='main' for r in states]]
        balcony[name] = [float(x) for x in lum(main[:, :, outside]).mean(1)]
    traces = {}
    trace_files = {k: root/'traces'/(k+'-time-profile.xml') for k in ('direct', 'hybrid', 'cpu')}
    if all(f.is_file() for f in trace_files.values()):
        inspect = runpy.run_path(str(Path(__file__).resolve().parents[1]/'river_town/indirect/devices.py'))
        traces = {k: inspect['stacks'](f) for k, f in trace_files.items()}
    power = None
    if (root/'power/results.json').is_file():
        power = dict(version=(root/'power/version.txt').read_text().strip(), modes=load('power/results.json'))
        power['spread'] = {}
        for key, runs in power['modes'].items():
            paths = sorted((root/'power').glob('*-'+key+'/power.csv'))
            v = [float(row['ane_power']) for path in paths for row in rows(path)[-16:]]
            if len(v) != 32 or not np.isclose(np.mean(v), np.mean([s['ane_power']['mean'] for s in runs])):
                raise ValueError('missing or mismatched power data')
            power['spread'][key] = dict(median=float(np.median(v)), peak=max(v))
    plan = load('models/hybrid/plan.json')['ane']
    info = dict(images=load('comparison-data.json'), fields=load('refined/accuracy.json'), balcony=balcony,
                hardware=(root/'backends.log').read_text().splitlines()[1] if (root/'backends.log').exists() else 'Metal',
                storage=storage(root), traces=traces, power=power,
                ops=len(plan), preferred=sum(d['preferred']=='NeuralEngine' for d in plan),
                paced=load('paced/results.json'), paced30=load('paced30/results.json'),
                paced10=load('paced10/results.json'),
                backends=load('backends/results.json'), motion=load('motion/quality.json'),
                control=load('control/results.json'), blur=load('control/quality.json'),
                solo=load('solo/results.json'), every=load('every/results.json'),
                occasional=load('occasional/results.json'))
    template = Path(__file__).with_name('report.html').read_text()
    payload = json.dumps(info, separators=(',', ':'), allow_nan=False)
    if '<' in payload or template.count('__DATA__') != 1:
        raise ValueError('invalid data embedding')
    with (root/'comparison.html').open('x') as f:
        f.write(template.replace('__DATA__', payload))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('action', choices=('compare', 'report'))
    args = parser.parse_args()
    (compare if args.action=='compare' else report)(args.root)
