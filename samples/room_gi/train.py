"""Fit two room-independent, height-shared convolutions. No test input is read here."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from time import perf_counter

import numpy as np
import torch
from torch import nn

from extract import TRAIN
from states import VALIDATION

# Six pairs of height slices share one filter. Supply one extra slice on either side.
LEVELS = 12
BLOCK = 2
BANDS = LEVELS//BLOCK
PLANES = {'direct': 16, 'hybrid': 24}
WEIGHTS = [.2126, .7152, .0722]


def encode(raw):
    lum = np.einsum('bc...,c->b...', raw[:, :3], np.array(WEIGHTS, 'f'))[:, None]
    return np.concatenate((8*np.sqrt(raw[:, :3]), 8*raw[:, 3:]/np.sqrt(lum+1.e-6)), 1)


def decode(code):
    rgb = (np.maximum(code[:, :3], 0)/8)**2
    lum = np.einsum('bc...,c->b...', rgb, np.array(WEIGHTS, 'f'))[:, None]
    return np.concatenate((rgb, code[:, 3:]*np.sqrt(lum+1.e-6)/8), 1)


def load(root, rooms):
    if not set(rooms).issubset(TRAIN):
        raise ValueError('only training houses allowed')
    features, targets = [], []
    for room in rooms:
        d = root/'supervision'
        x = np.fromfile(d/(room+'.f16'), '<f2').reshape(-1, 24, 12, 32, 32)
        y = np.fromfile(d/(room+'.f32'), '<f4').reshape(-1, 6, 12, 32, 32)
        rows = json.loads((root/'train'/(room+'.json')).read_text())
        if len(x) != len(y) or len(rows) != len(x) or len(rows) != 32:
            raise ValueError(room)
        off = [r['label'] == 'off' for r in rows]
        if not np.isfinite(x).all() or not np.isfinite(y).all() or y[off].any() or x[off, 9:].any():
            raise ValueError('invalid data in '+room)
        features.append(x)
        targets.append(y)
    return np.concatenate(features), np.concatenate(targets)


def slabs(x, y):
    # Shape [frame, channel, Y, Z, X]. The network operates on the Z,X plane.
    groups = np.arange(BANDS)[:, None]*BLOCK + np.arange(-1, BLOCK+1)
    a = x[:, :, groups.clip(0, LEVELS-1)].transpose(0, 2, 1, 3, 4, 5)
    b = encode(y).reshape(len(y), 6, BANDS, BLOCK, 32, 32).transpose(0, 2, 1, 3, 4, 5)
    return (np.ascontiguousarray(a.reshape(-1, x.shape[1]*(BLOCK+2), 32, 32)),
            np.ascontiguousarray(b.reshape(-1, 6*BLOCK, 32, 32)))


def transforms(channels, output, code):
    # D4 in the horizontal plane. Reorder the six ray distances AND rotate
    # both the direct-light vector and the first moment of bounced light.
    indices, signs = list(range(channels)), [1.]*channels
    vectors = [3] if output else ([12, 19] if channels == 24 else [12])
    if code & 1:
        if not output:
            indices[:2], indices[4:6] = indices[4:6], indices[:2]
        for i in vectors:
            indices[i], indices[i+2] = indices[i+2], indices[i]
    for axis, flag in [(0, 2), (2, 4)]:
        if code & flag:
            if not output:
                indices[axis*2:axis*2+2] = indices[axis*2:axis*2+2][::-1]
            for i in vectors:
                signs[i+axis] = -1.
    depth = BLOCK if output else BLOCK+2
    index = (np.array(indices)[:, None]*depth + np.arange(depth)).ravel()
    sign = np.repeat(np.array(signs, 'f'), depth).reshape(1, -1, 1, 1)
    return index, sign


def augment(x, code, params):
    index, sign = params
    x = x.index_select(1, index) * sign
    if code & 1:
        x = x.transpose(2, 3)
    dims = [axis for axis, bit in ((3, 2), (2, 4)) if code & bit]
    return x.flip(dims) if dims else x


class Field(nn.Module):
    def __init__(self, channels, width):
        super().__init__()
        layers = [nn.Conv2d(channels*(BLOCK+2), width, 1), nn.SiLU()]
        for _ in range(4):
            layers += [nn.Conv2d(width, width, 3, padding=1), nn.SiLU()]
        layers.append(nn.Conv2d(width, 6*BLOCK, 1))
        self.layers = nn.Sequential(*layers)

    def forward(self, data):
        return self.layers(data)


def validate(model, x, target, device):
    with torch.no_grad():
        output = torch.cat([model(u.to(device).float()).cpu() for u in torch.from_numpy(x).split(64)])
    code = output.numpy().reshape(-1, BANDS, 6, BLOCK, 32, 32).transpose(0, 2, 1, 3, 4, 5)
    raw = decode(code.reshape(target.shape))
    error = raw[:, :3, :8]-target[:, :3, :8]
    return dict(rmse=float(np.sqrt(np.mean(error**2))), mae=float(np.mean(np.abs(error))),
                compressed_mae=float(np.abs(encode(target)-code.reshape(target.shape)).mean()))


def fit(args, kind, x, raw, validation):
    start = perf_counter()
    torch.manual_seed(1203)
    rng = np.random.default_rng(1203)
    channels = PLANES[kind]
    device = torch.device(args.device)
    model = Field(channels, args.width).to(device, memory_format=torch.channels_last)
    optimizer = torch.optim.AdamW(model.parameters(), lr=.002, weight_decay=.0001)
    scheduler = torch.optim.lr_scheduler.OneCycleLR(optimizer, max_lr=.002, pct_start=.07,
                                                     total_steps=args.steps, cycle_momentum=False)
    def tensor(v):
        return torch.as_tensor(v, device=device)

    features, targets = [tensor(a).float() for a in slabs(x[:, :channels], raw)]
    d4 = [[tuple(tensor(v) for v in transforms(k, out, i)) for i in range(8)]
          for k, out in [(channels, False), (6, True)]]
    if validation:
        val_x = slabs(validation[0][:, :channels], validation[1])[0]
    history = []
    running = torch.zeros((), device=device)
    tick = 0
    for step in range(1, args.steps+1):
        choice = tensor(rng.integers(0, len(features), args.batch))
        t = int(rng.integers(8))
        inp = augment(features.index_select(0, choice), t, d4[0][t])
        labels = augment(targets.index_select(0, choice), t, d4[1][t])
        optimizer.zero_grad(set_to_none=True)
        pred = model(inp.contiguous(memory_format=torch.channels_last))
        err = pred-labels
        loss = (err.abs()+.30*err.square()).mean()
        loss.backward()
        optimizer.step()
        scheduler.step()
        running += loss.detach()
        if step in (1, args.steps) or step % args.interval == 0:
            record = dict(step=step, loss=float(running)/(step-tick), seconds=round(perf_counter()-start, 2))
            if not np.isfinite(record['loss']):
                raise ValueError('training diverged')
            tick = step
            running.zero_()
            if validation:
                record.update(validate(model, val_x, validation[1], device))
            print(kind, record, flush=True)
            history.append(record)
    out = args.out/kind
    out.mkdir()
    weights = out/'weights.npz'
    np.savez(weights, **{k: v.detach().cpu().numpy() for k, v in model.state_dict().items()})
    record = dict(model=kind, channels=channels, block=BLOCK, width=args.width, batch=args.batch,
                  parameters=sum(p.numel() for p in model.parameters()),
                  train=sorted(set(TRAIN)-set(VALIDATION if validation else ())),
                  validation=VALIDATION if validation else [], seed=1203, history=history,
                  weights_sha256=sha256(weights.read_bytes()).hexdigest())
    (out/'training.json').write_text(json.dumps(record, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--validate', action='store_true', help='reserve rain204 and B303 for tuning')
    parser.add_argument('--steps', type=int, default=3000)
    parser.add_argument('--width', type=int, default=64)
    parser.add_argument('--batch', type=int, default=48)
    parser.add_argument('--interval', type=int, default=500)
    parser.add_argument('--device', default='mps')
    args = parser.parse_args()
    args.out.mkdir()
    meta = json.loads((args.root/'train/scenes.json').read_text())
    if meta['split'] != 'train' or set(meta['rooms']) != set(TRAIN):
        raise ValueError('wrong training manifest')
    validation = load(args.root, VALIDATION) if args.validate else None
    x, raw = load(args.root, [k for k in TRAIN if not args.validate or k not in VALIDATION])
    for kind in PLANES:
        fit(args, kind, x, raw, validation)


if __name__ == '__main__':
    main()
