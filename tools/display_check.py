#!/usr/bin/env python3
"""Measure real presentation gaps on macOS, with an optional Cyberassets walk."""
import argparse
import csv
from datetime import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
import display_walk
from frame_report import distribution

ROOT = Path(__file__).resolve().parents[1]
BASE = ROOT/'build/display-check'
CASES = {'clear': '単色60 fps', 'usual': '散策120 fps希望', 'fixed': '散策60 fps固定',
         'direct': '単色60 fps・直接present', 'half': '単色30 fps'}
WALK = ('usual', 'fixed')
FIELDS = ('test frame visible begin_ms target_ms deadline_ms host_interval_ms first_drawable_ms '
          'host_ms gpu_ms presented_ms present_interval_ms').split()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read_csv(path):
    with path.open(newline='') as f:
        return list(csv.DictReader(f))


def save(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + '\n')


def chrome():
    status = subprocess.run(['pgrep', '-qx', 'Google Chrome'], stderr=subprocess.DEVNULL).returncode
    return {0: '起動中', 1: '停止中'}.get(status, '不明')


def metal_probe(work):
    source = Path(__file__).with_name('display_probe.mm')
    exe = work/'metal-probe'
    if not exe.exists() or exe.stat().st_mtime_ns < source.stat().st_mtime_ns:
        subprocess.run(['/usr/bin/c++', '-O3', '-std=c++20', '-fobjc-arc', source, '-framework',
                        'Metal', '-framework', 'QuartzCore', '-framework', 'Cocoa', '-o', exe],
                       check=True)
    return exe


def metal_rows(folder, name):
    raw = read_csv(folder/'metal.csv')
    require(len(raw) == (1110 if name == 'half' else 2220), '単色テストが途中で終了しました')
    for prev, r in zip(raw[59:], raw[60:]):
        r.update(host_interval_ms=float(r['begin_ms']) - float(prev['begin_ms']),
                 host_ms=float(r['end_ms']) - float(r['begin_ms']),
                 gpu_ms=float(r['finish_ms']) - float(r['start_ms']), presented_ms=r['shown_ms'])
    return raw[60:], raw[59]['shown_ms']


def walk_rows(folder):
    display_walk.validate_result(folder/'results.json')
    metal = {r['frame']: r for r in read_csv(folder/'alloy.csv')}
    rows = []
    for r in read_csv(folder/'alloy.csv.host.csv'):
        if not 1 <= int(r['op']) <= 16:
            continue
        r.update(metal[r['frame']])
        require(all(r[k] == '1' for k in ('window_visible', 'supplied', 'acquired', 'completed', 'rendered'))
                and all(r[k] == '0' for k in ('manual', 'menu', 'loading', 'captures', 'steps'))
                and (r['width'], r['height']) == ('1600', '900'), '散策の表示条件が変わりました')
        rows.append(r)
    require(len(rows) == 2126, '散策フレーム数が一致しません')
    return rows, metal[str(int(rows[0]['frame']) - 1)]['presented_ms']


def intervals(rows, previous):
    # 0 means the drawable was skipped. A missing timestamp is not a skip.
    last = float(previous)
    require(0 < last < math.inf, '準備区間の最後の表示時刻を確認できません')
    for number, r in enumerate(rows, int(rows[0]['frame'])):
        require(int(r['frame']) == number and int(r['visible']) == 1,
                f'フレーム欠落または非表示 ({number})')
        require(r['presented_ms'] not in ('', None), f'表示通知が未取得です ({number})')
        when = float(r['presented_ms'])
        require(math.isfinite(when) and (when == 0 or when > last), f'表示時刻が不正です ({number})')
        require(all(0 < float(r[k]) < math.inf for k in
                    ('target_ms', 'deadline_ms', 'begin_ms', 'host_interval_ms', 'host_ms', 'gpu_ms')),
                f'描画時間が不正です ({number})')
        r['present_interval_ms'] = when - last if when else 0
        if when:
            last = when
    require(any(r['present_interval_ms'] for r in rows), '有効な表示がありません')


def summarize(rows, threshold):
    gaps = [r for r in rows if r['present_interval_ms'] > threshold]
    stats = {}
    for k in ('present_interval_ms', 'host_interval_ms', 'host_ms', 'first_drawable_ms', 'gpu_ms'):
        d = distribution(float(r[k]) for r in rows if r.get(k) not in (None, '')
                         and (k != 'present_interval_ms' or r[k] > 0))
        if d:
            stats[k] = {key: round(d[key], 6) for key in ('median', 'p95', 'p99', 'maximum')}
    return dict(frames=len(rows), threshold_ms=threshold, late=len(gaps),
                late_frames=[int(r['frame']) for r in gaps],
                gap_spacing_frames=[int(y['frame']) - int(x['frame']) for x, y in zip(gaps, gaps[1:])],
                gap_spacing_s=[round((float(y['target_ms']) - float(x['target_ms']))/1000, 3)
                               for x, y in zip(gaps, gaps[1:])],
                skipped=[int(r['frame']) for r in rows if float(r['presented_ms']) == 0],
                timings=stats)


def measure(name, folder, exe, city):
    env = dict(os.environ, MTL_DEBUG_LAYER='0')
    for key in ('ALLOY3D_PREFERRED_FPS', 'WALK_FIXED_60'):
        env.pop(key, None)
    log = folder/'run.log'
    with log.open('w') as stderr:
        if name in WALK:
            save(folder/'check.json', display_walk.plan(city, folder))
            env['ALLOY3D_FRAME_PROFILE'] = str(folder/'alloy.csv')
            if name == 'fixed':
                env['WALK_FIXED_60'] = '1'
            subprocess.run([exe, '--probe', folder/'check.json'], env=env, stderr=stderr,
                           timeout=90, check=True)
        else:
            with (folder/'metal.csv').open('w') as stream:
                subprocess.run([exe, name], env=env, stdout=stream, stderr=stderr, timeout=65, check=True)
    text = log.read_text()
    match = re.search(r'sync=1 screen=(\d+) latency=\S+ size=1600x900', text)
    require(match, f'V-Syncまたは解像度を確認できません。{log}')
    screen = int(match[1])
    if name in WALK:
        rate = '60,60,60' if name == 'fixed' else '60,120,120'
        require('range=' + rate in text, f'希望fpsが異なります。{log}')
        rows, previous = walk_rows(folder)
    else:
        rows, previous = metal_rows(folder, name)
    intervals(rows, previous)
    return screen, rows


def report(out, results):
    valid = [s for s in results['cases'].values() if 'error' not in s]
    total = f"有効 {len(valid)}/{len(results['requested'])}条件　"
    if valid:
        total += (f"{sum(s['frames'] for s in valid):,}枚　遅れ {sum(s['late'] for s in valid)}回　"
                  f"未表示 {sum(len(s['skipped']) for s in valid)}枚")
    else:
        total += '集計不可'
    lines = ['# Metal 表示間隔の計測', '', f"{results['start']}　macOS {results['macOS']}",
             '', total,
             '', '[全フレーム](frames.csv) ／ [集計データ](summary.json)', '',
             '|条件|画面上限 Hz|Chrome 開始→終了|枚数|遅れ|未表示|表示間隔 最大 ms|描画先取得 最大 ms|GPU p99 ms|',
             '|---|---:|---|---:|---:|---:|---:|---:|---:|']
    events = []
    for name, s in results['cases'].items():
        if 'error' in s:
            events.append(f"- {CASES[name]} は集計対象外です。{s['error']}")
            continue
        t = s['timings']
        drawable = f"{t['first_drawable_ms']['maximum']:.4f}" if 'first_drawable_ms' in t else '—'
        lines.append(f"|{CASES[name]}|{s['screen']}|{'→'.join(s['chrome'])}|{s['frames']}|"
                     f"{s['late']}|{len(s['skipped'])}|{t['present_interval_ms']['maximum']:.4f}|"
                     f"{drawable}|{t['gpu_ms']['p99']:.4f}|")
        if s['late'] or s['skipped']:
            events.append(f"- {CASES[name]}　遅れたフレーム {s['late_frames']}、"
                          f"発生間隔（フレーム） {s['gap_spacing_frames']}、"
                          f"発生間隔（秒） {s['gap_spacing_s']}、未表示 {s['skipped']}")
    lines += ['', '60 Hzでの比較用に表示間隔25 ms超（単色30 fpsは41 ms超）を遅れとする。'
              '未表示はMetalの表示時刻が0だった枚数。同じ事象を含むため合算しない。', '', *events]
    save(out/'summary.json', results)
    (out/'report.md').write_text('\n'.join(lines) + '\n')
    return total


def run(names, walk, work, out):
    results = dict(start=datetime.now().astimezone().isoformat(timespec='seconds'),
                   macOS=platform.mac_ver()[0], requested=names, cases={})
    executables = {}
    failed = False
    with (out/'frames.csv').open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=FIELDS, extrasaction='ignore')
        writer.writeheader()
        for i, name in enumerate(names, 1):
            folder = out/name
            folder.mkdir()
            print(f'[{i}/{len(names)}] {CASES[name]}', flush=True)
            try:
                kind = 'walk' if name in WALK else 'metal'
                if kind not in executables:
                    executables[kind] = (display_walk.prepare(ROOT, work, walk, out/'build.log')
                                         if kind == 'walk' else metal_probe(work))
                exe = executables[kind]
                start = chrome()
                screen, rows = measure(name, folder, exe, walk/'City')
                end = chrome()
                s = summarize(rows, 41 if name == 'half' else 25)
                s.update(chrome=[start, end], screen=screen,
                         executable=hashlib.sha256(exe.read_bytes()).hexdigest())
                writer.writerows(dict(r, test=name) for r in rows)
                stream.flush()
                print(f"  Chrome {start}→{end}　遅れ {s['late']}回　未表示 {len(s['skipped'])}枚　"
                      f"最大 {s['timings']['present_interval_ms']['maximum']:.3f} ms", flush=True)
            except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
                failed = True
                s = dict(error=str(error))
                print(f'  集計対象外　{error}', file=sys.stderr)
            results['cases'][name] = s
            total = report(out, results)
    print(f"{total}\n{out/'report.md'}")
    return int(failed)


def main():
    parser = argparse.ArgumentParser(description='Metalの表示間隔を実測します。標準は5条件で約3分です。')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--quick', action='store_true', help='単色60 fpsだけを約37秒で計測')
    mode.add_argument('--case', nargs='+', choices=CASES, help='実行する条件を順番に指定')
    args = parser.parse_args()
    names = ['clear'] if args.quick else args.case or list(CASES)
    if len(names) != len(set(names)):
        parser.error('同じ条件を複数回指定できません')
    work = BASE/'bin'
    work.mkdir(parents=True, exist_ok=True)
    with (BASE/'run.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error('別の表示計測を実行中です')
        out = Path(tempfile.mkdtemp(prefix=datetime.now().strftime('%Y%m%d-%H%M%S-'), dir=BASE))
        print(f'計測中はウインドウを隠さないでください。\n{out}', flush=True)
        return run(names, ROOT.parent/'cyberassets/walk', work, out)


if __name__ == '__main__':
    sys.exit(main())
