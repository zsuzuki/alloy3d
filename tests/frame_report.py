import json
from pathlib import Path
import subprocess
import sys
import tempfile

tool = Path(__file__).resolve().parents[1] / 'tools/frame_report.py'
with tempfile.TemporaryDirectory() as directory:
    profile = Path(directory) / 'timing.csv'
    old = Path(directory) / 'legacy.csv'
    old.write_text('frame,rendered,completed,interval_ms,gpu_ms\n1,1,1,0,40\n2,1,1,12,3\n')
    profile.write_text(
        'frame,rendered,completed,interval_ms,preferred_fps,screen_max_fps,presented_ms,present_interval_ms,gpu_ms\n'
        '1,1,1,0,120,60,10,,40\n'
        '4,1,1,17,120,60,60,33.333,20\n'
        '2,1,1,16,120,60,26.667,16.667,1\n'
        '3,1,1,16,120,60,0,,9\n'
        '5,0,0,19,120,60,,,0\n'
        '6,1,1,16,120,60,,,2\n')
    data = json.loads(subprocess.check_output([sys.executable, tool, '--skip', '1', '--json', old, profile]))
    legacy = data[str(old)]
    assert legacy['present_fps'] is None and legacy['gpu_ms']['median'] == 3
    r = data[str(profile)]
    assert r['presentation_count'] == 2 and r['presentation_range'] == [2, 4]
    assert r['frames'] == 5 and r['rendered_completed'] == 4
    assert r['preferred_fps'] == [120] and r['screen_max_fps'] == [60]
    assert r['presentation_unknown'] == r['presentation_skips'] == r['gaps_over_25ms'] == 1
    assert r['present_fps'] == 40 and r['gpu_ms']['median'] == 5.5
    assert r['gpu_ms']['p99'] == 20 and r['gpu_ms']['over_120'] == 2 and r['gpu_ms']['over_60'] == 1
