"""Exercise the packaged checker, including its bundled shader library, on Metal."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


binary, assets = sys.argv[1:]


def run(file, *args, expected=0):
    result = subprocess.run([binary, "--check", Path(assets) / file, "--frames", "3", *args],
                            stdout=subprocess.PIPE, text=True)
    if result.returncode == 77:
        sys.exit(77)
    assert result.returncode == expected, (file, args, result.returncode)
    if not expected:
        report = json.loads(result.stdout)
        assert report["frames"] == 3 and report["triangles"] > 0 and report["color_draws"] > 0
        assert report["cpu_encode_ms"]["p95"] >= report["cpu_encode_ms"]["p50"] > 0
        assert report["buffer_bytes"] > 0
        return report


def pixels(png):
    # Use the macOS decoder so a missing, corrupt or clear-only frame fails the test.
    bmp = png.with_suffix(".bmp")
    subprocess.run(["sips", "-s", "format", "bmp", png, "--out", bmp], check=True)
    data = bmp.read_bytes()
    offset, = struct.unpack_from("<I", data, 10)
    width, height, _, bits = struct.unpack_from("<iiHH", data, 18)
    assert (width, abs(height)) == (1024, 1024) and bits in (24, 32)
    stride = bits // 8
    rgb = [data[i:i+3] for i in range(offset, offset + width*abs(height)*stride, 13*stride)]
    assert sum(p != rgb[0] for p in rgb) > 100
    return rgb


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    cube = "samples/models/cube_jump.glb"
    png = root / "ポーズ 1.png"
    report = run(cube, "--clip", "1", "--time", "0.4", "--shadows", "--png", png)
    assert report["clips"][1]["name"] == "BackJump" and report["clip"] == 1
    assert report["shadow_draws"] > 0
    pixels(png)
    skin = "tests/normals/skin.glb"
    frames = []
    for mode in ("normal", "uv", "wire", "base"):
        out = root / (mode + ".png")
        report = run(skin, "--view", "front", "--ortho", "--mode", mode, "--png", out)
        assert report["skins"] == report["normal_map_parts"] == 1
        assert report["texture_bytes"] > 0 and report["mode"] == mode
        frame = pixels(out)
        assert frame not in frames
        frames.append(frame)
    assert run("tests/materials/blend_parts.glb")["blend_parts"] > 0
    assert run("tests/pbr/emission_no_normals.glb")["warnings"]
    run(cube, "--time", "nan", expected=2)
    run(cube, "--frames", "0", expected=2)
    run(cube, "--clip", "99", expected=1)
    invalid = root / "bad.glb"
    invalid.write_bytes(b"glTF")
    run(invalid, expected=1)
    existing = root / "existing.png"
    existing.write_bytes(b"keep")
    run(cube, "--png", existing, expected=1)
    assert existing.read_bytes() == b"keep"
