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


def fixture(path, lights, references, *, blocker=False, switch=False):
    # A white wall at z=0. All light nodes inherit z=1 from a meshless parent.
    ext = "KHR_lights_punctual"
    vertices = struct.pack("<18f", -1, -1, 0, 1, -1, 0, 0, 1, 0, *([0, 0, 1] * 3))
    children = [{"extensions": {ext: {"light": i}}} for i in references]
    doc = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1]}],
        "extensionsUsed": [ext], "extensionsRequired": [ext],
        "extensions": {ext: {"lights": lights}},
        "nodes": [{"mesh": 0}, {"translation": [0, 0, 1],
                                 "children": list(range(2, 2 + len(children)))}, *children],
        "buffers": [{"byteLength": len(vertices)}],
        "bufferViews": [{"buffer": 0, "byteLength": len(vertices)}],
        "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
                       "min": [-1, -1, 0], "max": [1, 1, 0]},
                      {"bufferView": 0, "byteOffset": 36, "componentType": 5126,
                       "count": 3, "type": "VEC3"}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1}}]}],
    }
    if blocker:
        # Floating triangle offset from the point light. Its shadow falls to the right.
        doc["scenes"][0]["nodes"].append(len(doc["nodes"]))
        doc["nodes"].append({"mesh": 0, "translation": [0.16, 0, 0.5], "scale": [0.1] * 3})
    if switch:
        doc["materials"] = [{"name": "Tube", "emissiveFactor": [1, 0, 0]}]
        doc["meshes"][0]["primitives"][0]["material"] = 0
        doc["nodes"][0]["extras"] = {"interaction": "toggle", "light": "Lamp", "emitter": "Tube"}
    data = json.dumps(doc).encode()
    data += b" " * (-len(data) % 4)
    path.write_bytes(struct.pack("<4sIII4s", b"glTF", 2, 28 + len(data) + len(vertices),
                                 len(data), b"JSON") + data +
                     struct.pack("<I4s", len(vertices), b"BIN\0") + vertices)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    fixture_path = root / "wall.glb"
    point = {"type": "point", "intensity": 500}
    args = ["--lighting", "glb", "--eye", "0,0,4", "--target", "0,0,0", "--hdr"]
    images = {}
    for name, light in {
        "off": dict(point, intensity=0),
        "point": point,
        "short": dict(point, range=0.5),
        "spot": dict(point, type="spot", spot={"innerConeAngle": 0.1, "outerConeAngle": 0.3}),
        "sun": dict(point, type="directional"),
    }.items():
        fixture(fixture_path, [light], [0])
        out = root / (name + ".png")
        report = run(fixture_path, *args, "--png", out)
        assert report["lighting"]["used_lights"] == int(name != "off")
        images[name] = pixels(out)
    assert images["short"] == images["off"]
    def brightness(name):
        return sum(sum(rgb) for rgb in images[name])
    assert brightness("off") < brightness("spot") < brightness("point") < brightness("sun")
    fixture(fixture_path, [point], [0] * 65)
    stats = run(fixture_path, *args, "--size", "320x180")["lighting"]
    assert stats["light_definitions"] == 1 and stats["light_instances"] == 65
    assert stats["submitted_lights"] == 64 and stats["budget_dropped"] == 1
    assert run(fixture_path, *args, "--lights", "8")["lighting"]["used_lights"] == 8
    assert run(fixture_path, *args, "--lights", "none")["lighting"]["used_lights"] == 0
    assert run(fixture_path)["lighting"]["used_lights"] == 0
    run(fixture_path, "--lighting", "glb", "--shadows", expected=2)
    run(fixture_path, "--eye", "0,0,0", expected=2)
    run(fixture_path, "--point-shadows", "1", expected=2)
    run(fixture_path, "--game-lights", "--point-shadows", "5", expected=2)
    run(fixture_path, "--game-lights", "--lights-per-cell", "0", expected=2)

    game = [*args, "--game-lights"]
    stats = run(fixture_path, *game)["lighting"]
    assert stats["submitted_lights"] == 65 and stats["budget_dropped"] == 0
    assert stats["max_lights_in_cell"] == stats["used_lights"] == 16
    assert stats["saturated_cells"] and stats["shadowed_lights"] == 4
    assert stats["initial_updated_cells"] == stats["grid_cells"] > 0
    assert stats["initial_shadow_faces"] == 24
    assert stats["measured_shadow_faces"] == stats["measured_updated_cells"] == 0
    stats = run(fixture_path, *game, "--lights", "none")["lighting"]
    assert stats["used_lights"] == stats["shadowed_lights"] == 0

    fixture(fixture_path, [point], [0], blocker=True)
    for name, flags in [("cached", []), ("full", ["--no-shadow-cache"]),
                        ("unshadowed", ["--point-shadows", "0"])]:
        out = root / (name + ".png")
        stats = run(fixture_path, *game, *flags, "--png", out)["lighting"]
        assert stats["measured_shadow_faces"] == (18 if name == "full" else 0)
        images[name] = pixels(out)
    assert images["cached"] == images["full"]
    assert brightness("cached") < brightness("unshadowed")

    # Light is at z=1 with an 8 m range. Fade starts at z=35 and ends at z=41.
    fixture(fixture_path, [point], [0])
    for z, count, fade in [(4, 1, 0), (38, 1, 1), (41, 0, 0)]:
        stats = run(fixture_path, "--open-world", "--eye", f"0,0,{z}", "--target", "0,0,0",
                    "--shadows", "--size", "256x256")["lighting"]
        assert stats["distance_culled_lights"] == 1 - count and stats["fading_lights"] == fade
        assert stats["submitted_lights"] == stats["shadowed_lights"] == count
        assert stats["distance_culled_casters"] == int(z > 18)
    fixture(fixture_path, [dict(point, type="directional")], [0])
    stats = run(fixture_path, "--open-world", "--eye", "0,0,40", "--target", "0,0,0")["lighting"]
    assert stats["used_lights"] == 1 and stats["distance_culled_lights"] == 0

    fixture(fixture_path, [dict(point, name="Lamp")], [0], switch=True)
    for name, flags in [("linked", ["--link-emitters"]), ("independent", [])]:
        out = root / (name + ".png")
        stats = run(fixture_path, *game, "--lights", "none", *flags, "--png", out)["lighting"]
        assert stats["switches"][0]["resolved"]
        images[name] = pixels(out)
    assert images["linked"] == images["off"]
    assert brightness("independent") > brightness("linked")
    run(fixture_path, "--size", "8000x1", expected=2)
