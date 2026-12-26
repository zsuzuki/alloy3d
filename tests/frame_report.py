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
        'frame,rendered,completed,interval_ms,preferred_fps,screen_max_fps,presented_ms,'
        'present_interval_ms,gpu_ms,commit_to_gpu_ms,frame_to_gpu_end_ms,gpu_interval_ms\n'
        '1,1,1,0,120,60,10,,40,99,100,\n'
        '4,1,1,17,120,60,60,33.333,20,10,31,22\n'
        '2,1,1,16,120,60,26.667,16.667,1,0,6,12\n'
        '3,1,1,16,120,60,0,,9,3,14,17\n'
        '5,0,0,19,120,60,,,0,99,99,99\n'
        '6,1,1,16,120,60,,,2,,5,\n')
    data = json.loads(subprocess.check_output([sys.executable, tool, '--skip', '1', '--json', old, profile]))
    legacy = data[str(old)]
    assert legacy['present_fps'] is None and legacy['gpu_ms']['median'] == 3
    assert legacy['commit_to_gpu_ms'] is None and legacy['frame_to_gpu_end_ms'] is None
    r = data[str(profile)]
    assert r['presentation_count'] == 2 and r['presentation_range'] == [2, 4]
    assert r['frames'] == 5 and r['rendered_completed'] == 4
    assert r['preferred_fps'] == [120] and r['screen_max_fps'] == [60]
    assert r['presentation_unknown'] == r['presentation_skips'] == r['gaps_over_25ms'] == 1
    assert r['present_fps'] == 40 and r['gpu_ms']['median'] == 5.5
    assert r['gpu_ms']['p99'] == 20 and r['gpu_ms']['over_120'] == 2 and r['gpu_ms']['over_60'] == 1
    assert r['commit_to_gpu_ms']['count'] == 3 and r['commit_to_gpu_ms']['median'] == 3
    assert r['frame_to_gpu_end_ms']['over_120'] == 2 and r['gpu_interval_ms']['median'] == 17
