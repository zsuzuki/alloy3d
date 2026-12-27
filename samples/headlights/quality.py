"""Compare unquantized fields, displayed grids, and the local crossing pulse separately."""
import argparse
import json
from pathlib import Path

import numpy as np

from metrics import summarize, table
from prepare import TICKS
from run import AUDIT, LEAD, SYNC, tag

Y = np.array([.2126, .7152, .0722], 'f')
GAIN = .0625


def raw(p):
    return np.memmap(p, dtype='<f4', mode='r', shape=(TICKS, 6, 12, 32, 32))


def grid(path, n=TICKS):
    # Z, Y, X storage; return RGB in the same channel, Y, Z, X order as the ray tracer.
    if path.stat().st_size != n*32*32*12*8:
        raise ValueError('wrong grid size')
    v = np.memmap(path, 'u1', 'r', shape=(n, 2, 32, 12, 32, 4))
    return v[:, 0, ..., :3].transpose(0, 4, 2, 1, 3).astype('f')*(GAIN/255)


def pack(data, gain=GAIN):
    rgb = data[:, :3]*(255/gain)
    moment = data[:, 3:]*(127/gain)+128
    d = np.stack((rgb, moment), axis=1).transpose(0, 1, 4, 3, 5, 2)
    ans = np.zeros((*d.shape[:-1], 4), 'u1')
    ans[..., :3] = np.clip(d+.5, 0, 255)
    return ans


def l1(pred, target):
    if pred.shape!=target.shape or not np.isfinite(pred).all():
        raise ValueError('invalid comparison')
    return float(np.abs(pred-target).sum(dtype='d')/np.abs(target).sum(dtype='d'))


def pulse(rgb):
    # 96 cells covering the painted crossing and the path of the headlamps.
    # X [-31.875,-28.125], Y [0,2], Z [3.125,5.625] m. Average probe luminance.
    return rgb[:, :, :4, 9:13, 13:19].mean((2, 3, 4)) @ Y


def score(rgb, target):
    s = pulse(rgb)
    return dict(l1=l1(rgb, target), energy=float(rgb.sum(dtype='d')/target.sum(dtype='d')),
                pulse=s.round(8).astype('d').tolist(), peak=int(s.argmax()),
                peak_ratio=float(s.max()/pulse(target).max()))


def reference(root):
    a, b = (raw(root/f'ref-{c}/van.f32') for c in 'ab')
    if not np.isfinite(a).all() or not np.isfinite(b).all():
        raise ValueError('nonfinite reference')
    ref = (a+b)*.5
    return ref, l1(a[:, :3], b[:, :3])


def bake_keys(root):
    ref, _ = reference(root)
    dest = root/'reference'
    dest.mkdir()
    with (dest/'grid.bin').open('xb') as f:
        for batch in np.array_split(ref, 12):
            pack(batch).tofile(f)
    with (dest/'keys.bin').open('xb') as f:
        pack(ref[np.r_[np.arange(0, TICKS, 12), TICKS-1]]).tofile(f)


def verify_replay(root, mode, folder):
    """Independently identify which grid reached the renderer, including repeated frames."""
    def buffers(path):
        return np.memmap(path, 'u1', 'r').reshape(-1, 32*32*12*8)

    recorded = buffers(folder/'grid.bin')
    if mode[-1]=='hold':
        sync = buffers(root/'audit'/('van-'+tag(SYNC))/'grid.bin')
        data = table(folder/'frames.csv')
        ticks = np.maximum(0, data['hi'][data['tick']>=0].astype(int))
        if not np.array_equal(recorded, sync[ticks]):
            raise ValueError('stale or corrupted grid')
    if mode[0]=='keys':
        keys = buffers(root/'reference/keys.bin').astype('u2')
        for t, actual in enumerate(recorded):
            j = min(29, t//12)
            w = round((t-12*j)*256/(12 if j<29 else 11))
            if not np.array_equal(actual, (keys[j]*(256-w)+keys[j+1]*w+128)>>8):
                raise ValueError('bad key interpolation')


def evaluate(root):
    exported = root/'export'
    audit = root/'audit'
    if (exported/'weights.sha256').read_bytes() != (audit/'weights.sha256').read_bytes():
        raise ValueError('model changed between runs')
    sync = audit/('van-'+tag(SYNC))/'grid.bin'
    predictions = raw(exported/'hybrid-ane/field.f32')
    with sync.open('rb') as f:
        for batch in np.array_split(predictions, 12):
            buf = pack(batch).tobytes()
            if f.read(len(buf))!=buf:
                raise ValueError('sync and standalone inference disagree')
    full, noise = reference(root)
    ref = full[:, :3]
    out = dict(disagreement=noise, field={}, packed={}, audit={})
    for name in ['8-ane', 'direct-ane', 'hybrid-cpu', 'hybrid-ane', '256-ane', 'blur-ane']:
        rgb = raw(exported/name/'field.f32')[:, :3]
        out['field'][name] = r = score(rgb, ref)
        print('field', name, round(r['l1'], 5), r['peak'], round(r['peak_ratio'], 3))
    # Predict the linear-interpolation alternative for this fixed straight route only.
    # Last frame is stored explicitly. This is not a timed run.
    pos = np.arange(TICKS)
    lo = pos//12*12
    hi = np.minimum(lo+12, TICKS-1)
    w = ((pos-lo)/(hi-lo)).astype('f').reshape(-1,1,1,1,1)
    out['keys'] = dict(count=len(np.unique(hi))+1, l1=l1((1-w)*ref[lo]+w*ref[hi], ref))
    packed = grid(root/'reference/grid.bin')
    out['quantization'] = l1(packed, ref)
    out['clipped'] = float((ref>GAIN).mean())
    out['room_range_error'] = l1(np.round(ref*(255/.25))*(.25/255), ref)
    out['packed']['reference'] = score(packed, packed)
    baseline = grid(sync)
    for mode in AUDIT:
        name = tag(mode)
        folder = audit/('van-'+name)
        out['audit'][name] = summarize([folder], mode)
        verify_replay(root, mode, folder)
        rgb = grid(folder/'grid.bin')
        r = out['packed'][name] = score(rgb, packed)
        r['vs_sync'] = l1(rgb, baseline)
        r['vs_float'] = l1(rgb, ref)
        print('grid', name, round(r['l1'], 5), round(r['vs_sync'], 5), r['peak'], round(r['peak_ratio'], 3))
    for mode in LEAD:
        name = 'stop-'+tag(mode)
        out['audit'][name] = summarize([audit/name], mode, stopped=True)
    print('seeds, quantization, keys', noise, out['quantization'], out['keys'])
    with (root/'reference/quality.json').open('x') as f:
        json.dump(out, f, allow_nan=False, indent=2)


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root', type=Path)
    cli.add_argument('--pack', action='store_true')
    args = cli.parse_args()
    (bake_keys if args.pack else evaluate)(args.root)
