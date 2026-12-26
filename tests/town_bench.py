"""Test the optional town reader without requiring a checkout of the external assets."""
import csv
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


exe, shader, fixture = sys.argv[1:]


def run(*args, failure=None):
    result = subprocess.run([exe, shader, str(manifest), '--frames', '2', *args],
                            capture_output=True, text=True)
    if result.returncode == 77:
        sys.exit(77)
    if failure:
        assert result.returncode == 1 and failure in result.stderr, result
        return
    assert result.returncode == 0, result.stderr
    rows = list(csv.DictReader(io.StringIO(result.stdout)))
    assert [r['view'] for r in rows] == ['front', 'side']
    return rows


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    manifest = root / 'town.json'
    shutil.copyfile(fixture, root / 'panel.glb')
    panel = dict(file='panel.glb', position=[0, 0, 0], yaw_deg=0, lod=0, shadow=True)
    scene = dict(version=1, unit='m', up='+Y', north='-Z', placements=[
        panel, dict(panel, position=[100, 0, 0], yaw_deg=90, shadow=False)],
        views={'side': [[1, 0, 4], [0, 0, 0]], 'front': [[0, 0, 4], [0, 0, 0]]})
    manifest.write_text(json.dumps(scene))
    captures = str(root / 'images')
    split = run('--capture', captures)
    full = run('--no-cull')
    merged = run('--merged', fixture)
    shadow = run('--shadows')
    world = run('--world-shadows')
    cached = run('--cache-shadows')
    for i, row in enumerate(split):
        assert row['placements'] == '2' and row['draws'] == '1' and full[i]['draws'] == '2'
        assert row['pixel_hash'] == full[i]['pixel_hash'] == merged[i]['pixel_hash']
        assert row['shadow_draws'] == '0' and shadow[i]['shadow_draws'] == '1'
        assert world[i]['pixel_hash'] == cached[i]['pixel_hash']
        assert world[i]['shadow_draws'] == '1' and cached[i]['shadow_draws'] == '0'
        assert cached[i]['shadow_reused_frames'] == '2' and world[i]['shadow_reused_frames'] == '0'
        assert int(cached[i]['shadow_bytes']) == 2048 ** 2 * 4 + 4
        assert (root / 'images' / (row['view'] + '.bgra')).stat().st_size == 1440 * 900 * 4
    run('--capture', captures, failure='already exists')
    run('--merged', fixture, '--shadows', failure='split export')
    run('--frames', '0', failure='invalid frame count')
    def reject_equipment(message):
        manifest.write_text(json.dumps(scene))
        result = subprocess.run([exe, shader, str(manifest), '--equipment-replay'],
                                capture_output=True, text=True)
        assert result.returncode == 1 and message in result.stderr, result.stderr

    reject_equipment('missing town equipment')
    scene['equipment'] = {'shop': {'door': dict(clip='open', moving_node='leaf', initial=False)}}
    for p in scene['placements']:
        p.update(id='shop', asset='shop')
    reject_equipment('duplicate town placement ID')
    scene['placements'][1]['id'] = 'other'
    reject_equipment('missing or shared door binding')
    scene['equipment']['shop']['door']['initial'] = 'false'
    reject_equipment('expected initial switch state')
    panel['file'] = '../panel.glb'
    manifest.write_text(json.dumps(scene))
    run(failure='local GLB filename')
