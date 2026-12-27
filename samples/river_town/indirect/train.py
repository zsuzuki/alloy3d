"""Train the shop's time-conditioned probe decoder from even-numbered reference fields."""
import argparse
from pathlib import Path
from time import perf_counter

import numpy as np
import torch
from torch import nn

PROBES, RANK, WIDTH = 48 * 24 * 48, 32, 128


def basis(fields):
    # A row is one probe's 65 RGB and direction measurements. Project only the training rows.
    count = len(fields)
    data = fields.transpose(1, 0, 2).reshape(PROBES, count * 6).astype(np.float64)
    values, vectors = np.linalg.eigh(data.T @ data / PROBES)
    order = np.arange(-1, -RANK - 1, -1)
    if values[order[-1]] <= 0:
        raise ValueError('insufficient variation in the training fields')
    sigma = np.sqrt(values[order])
    features = data @ (vectors[:, order] / sigma)
    # E^T E / N = I. Least squares on the projected coefficients has the same
    # optimum as fitting every voxel. The projection residual is independent of the network.
    coefficients = (vectors[:, order] * sigma).reshape(count, 6, RANK)
    if not np.allclose(features.T @ features / PROBES, np.eye(RANK), atol=1e-6):
        raise ValueError('non-orthogonal features')
    print('basis RMSE', np.sqrt(np.maximum(0, values[:-RANK].sum()) / (count * 6)))
    return features.astype('<f2'), coefficients.astype('f')


class Decoder(nn.Module):
    def __init__(self):
        super().__init__()
        self.time = nn.Sequential(nn.Linear(16, 64), nn.SiLU(), nn.Linear(64, WIDTH))
        self.spatial = nn.Linear(RANK, WIDTH, bias=False)
        self.out = nn.Linear(WIDTH, 6, bias=False)

    def forward(self, t):
        # Six outputs per probe. For training, factor out the fixed orthogonal input.
        return (self.out.weight * self.time(t)[:, None, :]) @ self.spatial.weight


def train(src, out, steps):
    begin = perf_counter()
    torch.manual_seed(73)
    torch.set_num_threads(1)
    raw = np.fromfile(src, '<f4').reshape(129, PROBES, 6)
    features, target = basis(raw[::2])
    scale = 100.
    phase = torch.linspace(0, 1, len(target))
    t = torch.cos(phase[:, None] * torch.arange(1, 17) * torch.pi)
    net = Decoder()
    opt = torch.optim.Adam(net.parameters(), lr=.005)
    decay = torch.optim.lr_scheduler.CosineAnnealingLR(opt, steps, eta_min=.00005)
    ref = torch.from_numpy(target) * scale
    for i in range(steps):
        opt.zero_grad(set_to_none=True)
        loss = (net(t) - ref).square().mean()
        loss.backward()
        opt.step()
        decay.step()
        if i % 1000 == 0 or i + 1 == steps:
            print(f'step {i + 1} projected RMSE {float(loss.detach() * RANK) ** .5 / scale:.7f}')
    weights = {name: param.detach().numpy().astype('f') for name, param in net.named_parameters()}
    weights['out.weight'] /= scale
    # Use the same FP16 inputs in Core ML on each device. The temporal input is independent of the scene.
    out.mkdir()
    features.T.copy().tofile(out / 'probes.f16')
    np.savez(out / 'weights.npz', **weights)
    print(f'trained in {perf_counter() - begin:.2f}s, {sum(x.size for x in weights.values())} parameters')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--steps', type=int, default=6000)
    args = parser.parse_args()
    train(args.reference, args.out, args.steps)
