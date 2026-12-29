"""Optional KazamidaiWalk 0.3.1/0.16 adapter for display_check.py. Only write under build/."""
import json
import os
import shutil
import subprocess


LAP = [('first', 105, ['w'], 10.3), ('idle', 122, [], 10.3),
       ('restart', 105, ['s'], 6.1), ('run', 85, ['w', 'fast'], 19.7),
       ('back', 85, ['s', 'fast'], 6.1)]


def plan(city, output):
    lap = [dict(event=name, frames=count, hold=keys) for name, count, keys, _ in LAP]
    return dict(city=str(city), output=str(output), pixels=1600, width=1280,
                foreground=True, nativeTiming=True, audio=False,
                steps=[dict(frames=60), dict(frames=620, hold=[]), *lap * 3, dict(frames=20)])


def instrument(name, text):
    # Match the measured host explicitly. Never silently label an unmodified run as fixed.
    edits = {
        'main.mm': [
            ('float(request);', 'getenv("WALK_FIXED_60") ? 60.f : float(request);'),
            ('row->supplied = true;', 'row->supplied = true; row->deadline = _view.update.targetTimestamp;'),
            ('_view.update = update;', '''static bool logged = false;
    if (!logged) {
      auto layer = (CAMetalLayer *)_view.layer;
      auto rate = link.preferredFrameRateRange;
      fprintf(stderr, "sync=%d screen=%ld latency=%g size=%lux%lu range=%g,%g,%g\\n",
              layer.displaySyncEnabled, (long)_window.screen.maximumFramesPerSecond,
              link.preferredFrameLatency, update.drawable.texture.width, update.drawable.texture.height,
              rate.minimum, rate.maximum, rate.preferred);
      logged = true;
    }
    _view.update = update;''')],
        'FrameTrace.hpp': [
            ('target = 0;', 'target = 0, deadline = 0;'),
            ('floor,models,animated', 'floor,models,animated,deadline_ms'),
            ('<< r.animated <<', "<< r.animated << ',' << r.deadline * 1000 <<")],
    }
    # Recent hosts already record both display-link timestamps.
    if name == 'FrameTrace.hpp' and 'deadline_ms' in text:
        return text
    for old, new in edits.get(name, []):
        if old == 'row->supplied = true;' and '_view.update.targetTimestamp' in text:
            continue
        if text.count(old) != 1:
            raise ValueError(f'散策の計測箇所が変わっています。{name} の {old} を確認してください')
        text = text.replace(old, new)
    return text


def prepare(root, work, walk, log):
    """Use the walk project's own CMake targets, without touching its build or signed app."""
    model = walk.parent.parent / 'alloymodel'
    for path in [walk/'City/catalog.json', walk/'art/title.png', model/'native/auto_loop.hpp']:
        if not path.is_file():
            raise ValueError(f'{path} がありません。単色描画だけなら --quick で実行できます')
    # xcrun metal also reads the environment. Keep the new build separate
    # from cached metallibs compiled for the local SDK's default target.
    source, build = work/'walk', work/'native-27.0'
    env = dict(os.environ, MACOSX_DEPLOYMENT_TARGET='27.0')
    metal_hud = (walk/'src/Hud.metal').is_file()
    (source/'src').mkdir(parents=True, exist_ok=True)
    (source/'tests').mkdir(exist_ok=True)
    for path in [walk/'CMakeLists.txt', walk/'tests/audio.mm', walk/'tests/core.cpp', *(walk/'src').glob('*')]:
        if path.is_file() and not path.name.startswith('.'):
            dest = source/path.relative_to(walk)
            text = instrument(path.name, path.read_text())
            if not dest.exists() or dest.read_text() != text:
                dest.write_text(text)
    contents = work/'Timing.app/Contents'
    exe = contents/'MacOS/KazamidaiWalk'
    resources = contents/'Resources'
    exe.parent.mkdir(parents=True, exist_ok=True)
    (resources/'shaders').mkdir(parents=True, exist_ok=True)
    with log.open('w') as stream:
        def run(*args):
            subprocess.run(args, stdout=stream, stderr=subprocess.STDOUT, check=True, env=env)
        run('cmake', '-S', source, '-B', build, '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_DEPLOYMENT_TARGET=27.0', f'-DALLOY3D_ROOT={root}', f'-DALLOYMODEL_ROOT={model}',
            *(['-DWALK_METAL_HUD=ON'] if metal_hud else []))
        run('cmake', '--build', build, '--target', 'KazamidaiWalk', '-j', '8')
        shutil.copy(walk/'Info.plist', contents)
        shutil.copy(walk/'art/title.png', resources)
        shutil.copy(build/'engine/shaders/shaders.metallib', resources/'shaders')
        if metal_hud:
            shutil.copy(build/'hud.metallib', resources/'shaders')
        shutil.copy(build/'KazamidaiWalk', exe)
        run('codesign', '--force', '--sign', '-', contents.parent)
    return exe


def validate_result(path):
    result = json.loads(path.read_text())
    start, = result['starts']
    if (start['manual'] or not start['presented'] or start['pixels'] != [1600, 900]
            or result['suspensions'] or len(result['events']) != len(LAP)*3):
        raise ValueError('散策が中断されたか、表示条件が異なります')
    for event, (name, _, _, z) in zip(result['events'], LAP*3):
        p = event['position']
        if (event['id'] != name or event['warnings'] or not event['hud'] or event['phase'] != 1
                or not event['lights'] or event['shadows'] or not event['distance']
                or p['floor'] != 'roof' or abs(p['x']) > .001 or abs(p['z'] - z) > .001
                or p['yaw'] != 180 or p['pitch'] != 2 or event['stepsPlayed']):
            raise ValueError(f'屋上の歩行条件が一致しません ({name})')
