"""Reproduce the GRV2 batch comparison. Run each stage separately, with Metal available."""
import argparse
import csv
import filecmp
import json
import os
from pathlib import Path
import statistics
import subprocess

ORDER = ('forks', 'split', 'split', 'forks')
WARMUP = 60
TICKS = 4080
SCENE = ('area', 'lights', 'near', 'mid', 'far', 'billboard', 'instances', 'fading', 'cached', 'shadows')


def read(path):
    with path.open() as f:
        return list(csv.DictReader(f))


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(root, stage):
    app = root / 'CrescentSplit.app/Contents/MacOS/CrescentSplit'
    bench = [root / 'native/bench', root / 'release/shaders/shaders.metallib', root / 'forks']
    env = dict(os.environ, MTL_DEBUG_LAYER='1' if stage == 'check' else '0')
    if stage == 'check':
        resources = root / 'CrescentSplit.app/Contents/Resources'
        for item in (root / 'forks').iterdir():
            if item.suffix in ('.glb', '.png', '.ibl', '.bin'):
                require(filecmp.cmp(item, resources / item.name, shallow=False),
                        f'different app resource: {item}')
        subprocess.run([root / 'native/visit', root / 'forks/quarter.glb'], check=True)
        subprocess.run([app, '--smoke'], env=env, check=True, timeout=15)
        for mode in ('check', 'walk-check'):
            for variant in ORDER[:2]:
                subprocess.run([*bench, variant, mode, root / f'{mode}-{variant}'], env=env, check=True)
        compare_pixels(root)
    elif stage == 'bench':
        for mode in ('walk', 'close', 'walk-pace'):
            for i, variant in enumerate(ORDER):
                subprocess.run([*bench, variant, mode, root / f'{mode}-{i}-{variant}'],
                               env=env, check=True)
    else:
        for i, variant in enumerate(ORDER):
            profile = root / f'{stage}-{i}-{variant}.csv'
            require(not profile.exists(), f'choose a new output directory for {profile}')
            flags = ['--walk-mixed' if variant == 'forks' else '--walk']
            subprocess.run([app, *flags], check=True, timeout=65,
                           env=dict(env, ALLOY3D_PREFERRED_FPS='60', ALLOY3D_FRAME_PROFILE=str(profile)))
            window_rows(profile)


def check_split(mixed, split, mode):
    # Matching pixels alone would not catch both paths using the same batches.
    changed = 0
    for a, b in zip(mixed, split, strict=True):
        require(all(a[k] == b[k] for k in SCENE), f'changed scene in {mode} frame {a["frame"]}')
        if a['draws'] != b['draws']:
            require(0 < int(a['fading']) < int(a['near']), 'draw count changed without overlap')
            changed += 1
    require(changed, f'no batch split in {mode}')
    return changed


def compare_pixels(root):
    for mode, count, size in [('check', 14, 1600), ('walk-check', TICKS // 60, 2560)]:
        a, b = [root / f'{mode}-{v}' for v in ORDER[:2]]
        rows, other = read(a / 'frames.csv'), read(b / 'frames.csv')
        require(len(rows) == count, f'incomplete {mode}')
        changed = check_split(rows, other, mode)
        for x, y in zip(rows, other, strict=True):
            f, g = a / x['file'], b / y['file']
            require(f.stat().st_size == size * (size * 5 // 8) * 4
                    and filecmp.cmp(f, g, shallow=False), f'pixel mismatch {f} vs {g}')
        print(f'{mode}: {count} matching BGRA frames, {changed} with different draw counts')


def window_rows(path):
    rows = read(path)[WARMUP:WARMUP + TICKS // 2]
    require(len(rows) == TICKS // 2 and all(
        int(r['frame']) == WARMUP + i + 1 and r['msaa'] == '2' and r['completed'] == '1'
        and r['rendered'] == '1' and float(r['gpu_ms']) > 0 for i, r in enumerate(rows)),
        f'incomplete window profile {path}')
    require(all(r['window_visible'] == '1' for r in rows)
            and any(float(r['presented_ms'] or 0) > 0 for r in rows),
            f'need a visible window and presentation times in {path}')
    return rows


def stats(rows, fields):
    result = {'frames': len(rows)}
    for key in fields:
        values = [float(r[key]) for r in rows if r[key] != '']
        if not values:
            continue
        q = statistics.quantiles(values, n=100, method='inclusive') if len(values) > 1 else values * 99
        result[key] = dict(mean=statistics.fmean(values), p50=q[49], p95=q[94], p99=q[98],
                           maximum=max(values))
    for key in ('latency', 'frame_to_gpu_end_ms', 'present_interval_ms'):
        if key in result:
            times = [float(r[key]) for r in rows if r[key]]
            result[key]['samples'] = len(times)
            if key == 'present_interval_ms':
                result[key]['over_25ms'] = sum(v > 25 for v in times)
                result[key]['fps'] = 1000 / result[key]['mean']
            else:
                for hz in (120, 60):
                    result[key][f'over_{hz}hz'] = sum(v > 1000 / hz for v in times)
    return result


def summary(root, display):
    result = {}
    inputs = {}
    for mode in ['walk', 'close', 'walk-pace'] + (['display'] if display else []):
        groups = {}
        fields = ['cpu', 'encode', 'gpu', 'interval', 'draws']
        if mode == 'walk-pace':
            fields.extend(['latency', 'wake'])
        if mode == 'display':
            fields = ['game_ms', 'encode_ms', 'gpu_ms', 'drawable_wait_ms', 'frame_to_gpu_end_ms',
                      'interval_ms', 'color_draws', 'present_interval_ms']
        runs = []
        for i, v in enumerate(ORDER):
            if mode == 'display':
                rows = window_rows(root / f'display-{i}-{v}.csv')
                sizes = {(r['width'], r['height'], r['screen_max_fps']) for r in rows}
                require(len(sizes) == 1, 'screen changed while profiling')
                size = list(sizes.pop())
                require(size == result.setdefault('screen', size), 'different screen or size')
                # Each app frame contains two steps of the same collision-checked route.
                reference = read(root / f'walk-{i}-{v}/frames.csv')
                for r, ref in zip(rows, reference[1::2], strict=True):
                    r['area'] = ref['area']
                    if size[:2] == ['2560', '1600']:
                        require(r['color_draws'] == ref['draws'], f'walk diverged at {r["frame"]}')
            else:
                path = root / f'{mode}-{i}-{v}'
                rows = read(path / 'frames.csv')
                run_info, = read(path / 'run.csv')
                require(run_info['variant'] == v and run_info['mode'] == mode, f'wrong run {path}')
                require(len(rows) == (1920 if mode == 'close' else TICKS), f'incomplete {path}')
                reference = inputs.setdefault('close' if mode == 'close' else 'walk', rows)
                for x, y in zip(reference, rows, strict=True):
                    require(all(x[k] == y[k] for k in SCENE) and int(y['near']) * 54 == int(y['instances']),
                            f'changed scene {path} frame {y["frame"]}')
            groups.setdefault(v, []).extend(rows)
            run = dict(variant=v, **stats(rows, fields))
            if mode != 'display':
                run.update(run_info)
            runs.append(run)
        if mode != 'display':
            check_split(groups['forks'], groups['split'], mode)
        totals = {}
        for v, rows in groups.items():
            totals[v] = {'all': stats(rows, fields)}
            for area in dict.fromkeys(r['area'] for r in rows):
                totals[v][area] = stats([r for r in rows if r['area'] == area], fields)
            if mode != 'display':
                mixed = [r for r in rows if 0 < int(r['fading']) < int(r['near'])]
                require(mixed, 'no simultaneous fading and fully visible trees')
                totals[v]['mixed'] = stats(mixed, fields)
            else:
                totals[v]['shown'] = sum(float(r['presented_ms'] or 0) > 0 for r in rows)
                totals[v]['visible'] = sum(r['window_visible'] == '1' for r in rows)
        result[mode] = dict(runs=runs, **totals)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('stage', choices=('check', 'bench', 'display', 'summary'))
    parser.add_argument('--display', action='store_true', help='include the app profiles in summary')
    args = parser.parse_args()
    root = args.root.resolve()
    if args.stage == 'summary':
        compare_pixels(root)
        result = summary(root, args.display)
        with (root / ('summary-display.json' if args.display else 'summary-metal.json')).open('x') as f:
            json.dump(result, f, indent=2)
    else:
        run(root, args.stage)
