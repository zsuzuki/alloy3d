"""Compare model texture budgets with fixed GLB reads or asynchronous Metal rendering."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
import subprocess

from district import load_summary, summarize, timings
from district_variants import FOLDERS, digest, verify_pack


def workload(events, starts, sweep_ms):
    """Preserve the original order, including speculative and cancelled reads."""
    startup, local, sweep = [], [], []
    if len(starts) != len(events) or not math.isfinite(sweep_ms):
        raise ValueError('invalid load times')
    for (slot, name, _), start in zip(events, starts):
        phase = startup if start < 0 else local if start < sweep_ms else sweep
        phase.append((slot, name))
    families = len(FOLDERS)
    shells = [slot for slot, name in sweep if name == 'shell.glb']
    if (not startup or not local or set(shells) != set(range(64 * families)) or
            any(name != 'distant.glb' for _, name in startup)):
        raise ValueError('expected startup, local visits and a full sweep with all 256 shells')
    # Each scenario starts in a new process. The first three passes of the full
    # scenario exactly reproduce the source, then repeat without cache resets.
    scenarios = {'full': dict(startup=startup, local=local, sweep=sweep, loop64=sweep,
                              return_home=local, repeat_home=local)}
    cells = list(dict.fromkeys(slot // families for slot in shells))
    for count in (8, 16, 32):
        region = set(cells[:count])
        reads = [(slot, name) for slot, name in sweep if slot // families in region]
        scenarios[f'cells{count}'] = dict(first=reads, repeat=reads)
    return scenarios


def read_trace(folder, profile):
    summary = json.loads((folder / 'summary.json').read_text())
    run = summary['runs']['stream'][0]
    raw = json.loads((folder / '1-stream.loads.json').read_text())
    if (not summary['paced'] or 'revisit' in run or run.get('sweep', {}).get('cells') != 64 or
            run['variant_id'] != profile['id'] or run['loading'] != load_summary(raw, True, profile)):
        raise ValueError('expected a matching single-pack --pace --sweep recording')
    with (folder / '1-stream.csv').open(newline='') as f:
        first = next((r for r in csv.DictReader(f) if r['area'] == 'sweep'), None)
    if (not first or first['variant_id'] != profile['id'] or
            int(first['sample']) != run['sweep']['first_sample']):
        raise ValueError('sweep recording disagrees with summary')
    return workload(raw['events'], raw['start_ms'], float(first['target_ms']))


def report_passes(passes, results, budget):
    report = {}
    if len(passes) != len(results):
        raise ValueError('incomplete cache replay')
    for (name, reads), result in zip(passes.items(), results):
        ms = result['ms']
        if (result['texture_cache_limit_bytes'] != budget << 20 or len(ms) != len(reads) or
                not all(type(t) in (int, float) and 0 <= t < math.inf for t in ms) or
                any(type(result[k]) is not int or result[k] < 0 for k in
                    ('created_textures', 'live_textures', 'live_texture_bytes', 'metal_bytes'))):
            raise ValueError(f'invalid cache replay pass: {name}')
        report[name] = dict(result, ms=dict(timings(ms), total=sum(ms)))
    return report


def revisit_summary(raw):
    start, created = raw['revisit_start_ms'], raw['revisit_created_textures']
    if (type(start) not in (int, float) or not 0 < start < math.inf or type(created) is not int or
            not 0 <= created <= raw['created_textures']):
        raise ValueError('invalid second sweep counters')
    reads = [e for t, e in zip(raw['start_ms'], raw['events']) if t >= start]
    if {slot for slot, name, _ in reads if name == 'shell.glb'} != set(range(64 * len(FOLDERS))):
        raise ValueError('second sweep did not reload all 256 shells')
    ms = [e[2] for e in reads]
    return dict(created_textures=created, ms=dict(timings(ms), total=sum(ms)))


def draw_report(path, profile, budget, double=False):
    with path.open(newline='') as f:
        result = summarize(csv.DictReader(f), True, False)
    raw = json.loads(path.with_suffix('.loads.json').read_text())
    info = result['loading'] = load_summary(raw, True, profile)
    if (result.get('variant_id') != profile['id'] or result.get('sweep', {}).get('cells') != 64 or
            info['shell_types'] != profile['buildings'] or double != ('revisit' in result) or
            info.get('texture_cache_limit_bytes') != budget << 20 or
            not result.get('occlusion', {}).get('active_frames') or
            not result.get('shared_positions', {}).get('peak_draws')):
        raise ValueError('incomplete sweep or unexpected configuration')
    if double:
        if result['sweep']['samples'] != result['revisit']['samples']:
            raise ValueError('sweep lengths differ')
        result['revisit']['loading'] = revisit_summary(raw)
    return result


def run(command, output):
    with output.open('x') as f:
        status = subprocess.run(command, stdout=f, env=dict(os.environ, MTL_DEBUG_LAYER='0'))
    if status.returncode:
        raise SystemExit(status.returncode)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('town', type=Path)
    parser.add_argument('out', type=Path, help='new output directory')
    parser.add_argument('--variants', required=True, type=Path)
    parser.add_argument('--budgets', nargs='+', type=int, required=True,
                        help='MiB, run in the supplied order and then in reverse')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--trace', type=Path, help='directory from district.py --pace --sweep')
    mode.add_argument('--draw-hz', type=int, choices=range(3, 121), metavar='3..120',
                      help='render the full sweep at maximum speed with this sampling frequency')
    parser.add_argument('--double-sweep', action='store_true',
                        help='render the sweep twice in the same process and measure the revisit')
    args = parser.parse_args()
    if args.double_sweep and not args.draw_hz:
        parser.error('--double-sweep requires --draw-hz')
    if min(args.budgets) <= 0 or len(set(args.budgets)) != len(args.budgets):
        parser.error('specify distinct positive budgets')
    profile = verify_pack(args.town, args.variants)
    scenarios = read_trace(args.trace, profile) if args.trace else {}
    args.out.mkdir(parents=True)
    runs = []
    summary = dict(variants=profile, draw_hz=args.draw_hz, double_sweep=args.double_sweep, runs=runs)
    if args.trace:
        summary['trace_sha256'] = digest(args.trace / '1-stream.loads.json')
    for key, passes in scenarios.items():
        plan = dict(variant_id=profile['id'], passes=list(passes.values()))
        (args.out / f'{key}.json').write_text(json.dumps(plan))
    for index, budget in enumerate(args.budgets + args.budgets[::-1], 1):
        case = f'{index}-{budget}'
        command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
                   args.town / 'assets/town.json', '--district', '8', '--variants', args.variants,
                   '--texture-cache-mib', str(budget)]
        result = dict(budget_mib=budget)
        if args.trace:
            for key, passes in scenarios.items():
                path = args.out / f'{case}-{key}.jsonl'
                run(command + ['--replay-loads', args.out / f'{key}.json'], path)
                results = [json.loads(line) for line in path.read_text().splitlines()]
                result[key] = report_passes(passes, results, budget)
            info = result['full']['loop64']
            print(case, 'loop64', round(info['ms']['total'], 1), 'ms, created',
                  info['created_textures'], 'textures, live', info['live_textures'], flush=True)
        else:
            path = args.out / f'{case}.csv'
            log = path.with_suffix('.loads.json')
            sweep = '--double-sweep' if args.double_sweep else '--sweep'
            run(command + ['--stream', sweep, '--hz', str(args.draw_hz), '--occlusion',
                           '--share-positions', '--load-report', log], path)
            result.update(draw_report(path, profile, budget, args.double_sweep))
            print(case, 'peak RSS', round(result['peak_rss_bytes']/1e6, 2), 'MB, live',
                  result['loading']['live_textures'], 'textures, waits', result['waits'], flush=True)
            if args.double_sweep:
                revisit = result['revisit']['loading']
                print('  revisit', round(revisit['ms']['total'], 1), 'ms, created',
                      revisit['created_textures'], 'textures, lag',
                      result['revisit']['lag_frames'], 'frames', flush=True)
        runs.append(result)
    (args.out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')


if __name__ == '__main__':
    main()
