"""Freeze the split, trace two independent test references, then compare actual Core ML outputs."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess

import numpy as np
from scipy.ndimage import gaussian_filter

from extract import TEST, TRAIN, extract
from states import write

NETWORKS = ('direct', 'hybrid')
RAYS = ('8', '32', '64', '128', '256', '512', '1024')
DEVICES = ('cpu', 'gpu', 'ane', 'auto')
LUMA = np.array([.2126, .7152, .0722], dtype='f')


def run(*cmd, debug=False):
    print(' '.join(map(str, cmd)), flush=True)
    subprocess.run(list(map(str, cmd)), env=dict(os.environ, MTL_DEBUG_LAYER=str(int(debug))), check=True)


def frozen(root):
    hashes = {}
    for kind in NETWORKS:
        folder = root/'models'/kind
        data = json.loads((folder/'training.json').read_text())
        if (sorted(TRAIN) != data['train'] or data['validation'] or set(TEST).intersection(data['train'])
                or data['model'] != kind or data['history'][-1]['step'] != 4000):
            raise ValueError('evaluation requires the two full fits')
        hashes[kind] = sha256((folder/'weights.npz').read_bytes()).hexdigest()
        if hashes[kind] != data['weights_sha256']:
            raise ValueError('weights changed')
        package = folder/'Room.mlpackage'
        if not (package/'Manifest.json').is_file() or not (folder/'Room.mlmodelc').is_dir():
            raise ValueError('missing exported model')
        for f in sorted(package.rglob('*')):
            if f.is_file():
                hashes[str(f.relative_to(root))] = sha256(f.read_bytes()).hexdigest()
    return hashes


def prepare(root, resources):
    locked = frozen(root)
    with (root/'frozen.json').open('x') as f:
        json.dump(locked, f, indent=2)
    extract(resources, root/'test', 'test')
    write(root, 'test')
    trace_reference(root)


def trace_reference(root):
    if frozen(root) != json.loads((root/'frozen.json').read_text()):
        raise ValueError('unfrozen model')
    for name, rays, seed in [('reference', 16384, 15137), ('repeat', 8192, 52813)]:
        run(root/'bin/bake', root/'test', root/name, rays, seed, *TEST)


def predictions(root):
    if frozen(root) != json.loads((root/'frozen.json').read_text()):
        raise ValueError('unfrozen model')
    for room in TEST:
        out = root/'outputs'/room
        out.mkdir(parents=True)
        for mode in NETWORKS+RAYS:
            for dev in DEVICES if mode in NETWORKS else ('gpu',):
                tag = mode+'-'+dev if mode in NETWORKS else mode
                run(root/'bin/measure', root/'test'/room, root/'models', mode, dev, 'export', '1',
                    out/tag, debug=dev == 'ane')


def field(path, n):
    a = np.fromfile(path, '<f4').reshape(n, 6, 12, 32, 32)
    if not np.isfinite(a).all() or a[:, :3].min() < 0:
        raise ValueError(path)
    return a


def lum(x):
    return np.einsum('fc...,c->f...', x[:, :3], LUMA)


def metrics(est, ref):
    # Arrays have shape (frames, six channels, probes). No dark control in these averages.
    e = (est-ref).astype('d')
    rgb = e[:, :3]
    scale = np.abs(ref[:, :3]).astype('d')
    return dict(mae=float(np.abs(rgb).mean()), rmse=float(np.sqrt(np.mean(rgb**2))),
                relative_l1=float(np.abs(rgb).sum()/max(1.e-12, scale.sum())),
                relative_l2=float(np.linalg.norm(rgb)/max(1.e-12, np.linalg.norm(scale))),
                p95=float(np.percentile(abs(rgb), 95)), moment_rmse=float(np.sqrt(np.mean(e[:, 3:]**2))),
                mean=float(lum(est).mean()), target=float(lum(ref).mean()))


def check_layout(root, name, n):
    import torch
    from train import Field, decode, slabs
    torch.set_num_threads(4)
    out, x = {}, np.fromfile(root/'reference'/(name+'.f16'), '<f2').reshape(n, 24, 12, 32, 32)
    # Compare the frozen PyTorch and native pipelines over every state, not just the first.
    for kind, channels in [('direct', 16), ('hybrid', 24)]:
        model = Field(channels, 64)
        with np.load(root/'models'/kind/'weights.npz') as data:
            model.load_state_dict({k: torch.from_numpy(v) for k, v in data.items()})
        a, _ = slabs(x[:, :channels], np.zeros((n, 6, 12, 32, 32), 'f'))
        with torch.no_grad():
            code = torch.cat([model(t) for t in torch.from_numpy(a.astype('f')).split(48)])
        y = decode(code.numpy().reshape(n, 6, 6, 2, 32, 32).transpose(0, 2, 1, 3, 4, 5)
                   .reshape(n, 6, 12, 32, 32))
        for dev in DEVICES:
            key = kind+'-'+dev
            folder = root/'outputs'/name/key
            got = np.fromfile(folder/'input.f16', '<f2').reshape(a[:6].shape)
            if not np.array_equal(got, a[:6]):
                raise ValueError('batch packing mismatch: '+key)
            b = field(folder/'field.f32', n)
            error = np.linalg.norm(b-y)/max(1.e-12, np.linalg.norm(y))
            if error > .05:
                raise ValueError('conversion error: '+key+' '+str(error))
            out[key] = {'relative_l2': float(error), 'max_abs': float(np.max(np.abs(b-y)))}
    return out


def regions(corner):
    y, z, x = np.indices((12, 32, 32))
    x = corner[0]+(x+.5)*.3125
    z = corner[1]+(z+.5)*.3125
    return dict(whole=np.ones(x.shape, bool), low=y < 8,
                room=(y < 8) & (x >= -.6) & (x <= 3.6) & (z < -.2) & (z > -7.7),
                entry=(y < 8) & (np.abs(x) < 1.1) & (np.abs(z) < 1.25),
                outside=(y < 8) & (np.abs(x) < .65) & (z > .16) & (z < 1.3))


def refine(root):
    """Independent rotations, keeping both the initial references and predictions intact."""
    if frozen(root) != json.loads((root/'frozen.json').read_text()):
        raise ValueError('changed model')
    for folder, seed in [('highA', 123019), ('highB', 709031)]:
        if not (root/folder).exists():
            run(root/'bin/bake', root/'test', root/folder, 131072, seed, *TEST)
    dest = root/'refined'
    dest.mkdir()
    for name in TEST:
        n = len(json.loads((root/'test'/(name+'.json')).read_text()))
        x, y = [field(root/d/(name+'.f32'), n) for d in ('highA', 'highB')]
        if np.array_equal(x, y):
            raise ValueError('independent sequences required')
        for d in ('highA', 'highB'):
            if (root/d/(name+'.f16')).read_bytes() != (root/'reference'/(name+'.f16')).read_bytes():
                raise ValueError('changed input')
        ((x+y)*.5).tofile(dest/(name+'.f32'))
    score(root, refined=True)


def score(root, refined=False):
    if frozen(root) != json.loads((root/'frozen.json').read_text()):
        raise ValueError('changed model')
    doc = json.loads((root/'test/scenes.json').read_text())
    if set(doc['rooms']) != set(TEST) or any(r['source'] != 'waka52' for r in doc['rooms'].values()):
        raise ValueError('unexpected evaluation scene')
    if any(r['corner'] != [-3.5, -8] for r in doc['rooms'].values()):
        raise ValueError('pooled evaluation requires aligned door-relative volumes')
    masks = regions([-3.5, -8])
    result, parity, pooled = {}, {}, {}
    for name in TEST:
        rows = json.loads((root/'test'/(name+'.json')).read_text())
        n = len(rows)
        labels = np.array([r['label'] for r in rows])
        selected = labels == 'main'
        opening = np.array([r['opening'] for r in rows])
        np.testing.assert_allclose(opening[selected], np.linspace(0, 1, 9))
        ref = field(root/('refined' if refined else 'reference')/(name+'.f32'), n)
        parity[name] = check_layout(root, name, n)
        if ref[labels == 'off'].any() or np.any(lum(ref[selected]).max((1, 2, 3)) <= 0):
            raise ValueError('reference missing or failed dark control')
        methods = {'none': np.zeros_like(ref), 'repeat': field(root/'repeat'/(name+'.f32'), n)}
        if refined:
            methods['initial'] = field(root/'reference'/(name+'.f32'), n)
            methods['half'] = field(root/'highA'/(name+'.f32'), n)
        for key in (*RAYS, 'direct-ane', 'hybrid-ane'):
            methods[key] = field(root/'outputs'/name/key/'field.f32', n)
        # Two diagnostics, not claimed to run on the accelerator. Linear interpolation
        # explicitly needs two per-room reference fields per lighting configuration.
        methods['smooth8'] = gaussian_filter(methods['8'], (0, 0, .8, .8, .8), mode='nearest')
        lerp = np.zeros_like(ref)
        for label in np.unique(labels):
            pick = labels == label
            t = opening[pick, None, None, None, None]
            lerp[pick] = ref[pick][0]*(1-t)+ref[pick][-1]*t
        methods['two-keys'] = lerp
        data = result[name] = {}
        for key, v in methods.items():
            stats = data[key] = {}
            for label in np.unique(labels):
                pick = labels == label
                if label == 'off':
                    stats[label] = dict(max_abs=float(np.max(abs(v[pick]))), mean=float(lum(v[pick]).mean()))
                    continue
                est, target = v[pick], ref[pick]
                sub = stats[label] = {m: metrics(est[:, :, region], target[:, :, region])
                                      for m, region in masks.items()}
                sub['ajar'] = metrics(est[1:-1, :, masks['entry']], target[1:-1, :, masks['entry']])
                sub['change'] = metrics((est[-1:]-est[:1])[:, :, masks['entry']],
                                        (target[-1:]-target[:1])[:, :, masks['entry']])
                sub['balcony'] = [float(u) for u in lum(est[:, :, masks['outside']]).mean(1)]
                if label == 'main':
                    pooled.setdefault(key, []).append((est, target))
            if 'both' in stats:
                # Before display quantization, the reference should add linearly.
                linear = v[labels=='candle'] + v[selected]
                stats['additivity'] = metrics(v[labels=='both'], linear)
                if key == 'repeat' and stats['additivity']['rmse'] > .000001:
                    raise ValueError('nonadditive reference')
                if key == 'none':
                    np.testing.assert_allclose(ref[labels=='both'], ref[labels=='candle']+ref[selected],
                                               rtol=.00001, atol=.000001)
    total = {}
    for key, arrays in pooled.items():
        a, b = [np.concatenate(s) for s in zip(*arrays)]
        total[key] = {m: metrics(a[:, :, region], b[:, :, region]) for m, region in masks.items()}
        total[key]['change'] = metrics((a[8::9]-a[::9])[:, :, masks['entry']],
                                       (b[8::9]-b[::9])[:, :, masks['entry']])
        # Only intermediate slider positions, excluding both endpoint keys.
        mid = np.arange(len(a)) % 9
        mid = (mid > 0) & (mid < 8)
        total[key]['ajar'] = metrics(a[mid][:, :, masks['entry']], b[mid][:, :, masks['entry']])
        print(key, {m: round(v['relative_l1'], 4) for m, v in total[key].items()})
    for label, data in [('accuracy', dict(total=total, rooms=result)), ('parity', parity)]:
        with (root/('refined' if refined else '.')/(label+'.json')).open('x') as f:
            json.dump(data, f, indent=2, allow_nan=False)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('action', choices=['prepare', 'predictions', 'score', 'refine'])
    parser.add_argument('--resources', type=Path)
    args = parser.parse_args()
    if args.action == 'prepare':
        if not args.resources:
            parser.error('prepare requires --resources')
        prepare(args.root, args.resources)
    else:
        {'predictions': predictions, 'score': score, 'refine': refine}[args.action](args.root)
