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
    if expected in (0, 4):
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
    assert report["lighting"]["mode"] == "standard" and not report["lighting"]["ibl"]
    assert not report["detail"] and not report["lighting"]["hdr"]
    pixels(png)
    # The first view retains its strict checks. The others share the same loaded pose.
    fixed = ["--eye", "1,2,4", "--target", "0,0,0"]
    first, second, repeat = [root / f"batch-{n}.png" for n in range(3)]
    run(cube, *fixed, "--png", first, "--also-view", "0,1,0", "0,0,0", second, expected=2)
    run(cube, *fixed, "--png", first, "--also-view", "1,1,2", "0,0,0", first, expected=2)
    assert not first.exists()
    batch = run(cube, *fixed, "--png", first, "--strict",
                "--also-view", "-3,1,2", "0,0,0", second,
                "--also-view", "1,2,4", "0,0,0", repeat)
    side, again = batch["additional_views"]
    assert side["eye"] == [-3, 1, 2] and again["eye"] == batch["eye"]
    assert not batch["strict_failures"] and "flicker" not in side
    single = root / "single.png"
    run(cube, "--eye", "-3,1,2", "--target", "0,0,0", "--png", single)
    assert first.read_bytes() == repeat.read_bytes() != second.read_bytes() == single.read_bytes()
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


def write_glb(path, doc, vertices):
    data = json.dumps(doc).encode()
    data += b" " * (-len(data) % 4)
    path.write_bytes(struct.pack("<4sIII4s", b"glTF", 2, 28 + len(data) + len(vertices),
                                 len(data), b"JSON") + data +
                     struct.pack("<I4s", len(vertices), b"BIN\0") + vertices)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    studio = ["--lighting", "studio", "--view", "front", "--ortho"]
    for flag in (["--ambient", ".3"], ["--game-lights"], ["--open-world"]):
        run(cube, *studio, *flag, expected=2)

    # Same sphere and base color. A dark dielectric must reflect the softboxes
    # even without metallic direct highlights. Roughness should blur them.
    sphere = (Path(assets) / "tests/highlights/sphere.glb").read_bytes()
    length, = struct.unpack_from("<I", sphere, 12)
    doc = json.loads(sphere[20:20+length])
    material = doc["materials"][0]["pbrMetallicRoughness"]
    for metal in (0, 1):
        counts = []
        for roughness in (.09, .85):
            material.update(baseColorFactor=[.08, .08, .08, 1], metallicFactor=metal,
                            roughnessFactor=roughness)
            path = root / f"sphere-{metal}-{roughness}.glb"
            write_glb(path, doc, sphere[28+length:])
            out = path.with_suffix(".png")
            report = run(path, *studio, "--png", out)
            light = report["lighting"]
            assert light["mode"] == "studio" and light["ibl"] and light["hdr"] and report["detail"]
            counts.append(sum(min(pixel) > 115 for pixel in pixels(out)))
        assert counts[0] > counts[1] + 100, (metal, counts)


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
    write_glb(path, doc, vertices)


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
    assert run(fixture_path, *studio)["lighting"]["submitted_lights"] == 0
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


def overlap_fixture(path):
    # Tilt the whole assembly, including the non-uniform parent scale. In local XY
    # the overlap is a right triangle of side .75. Only COLOR_0 differs.
    positions = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
    edge = [(1, 0, 0), (1, 1, 0), (0, 1, 0)]
    vectors = positions + edge + positions[::-1] + [(0, 1, 1)] * 3
    data = b"".join(struct.pack("<3f", *v) for v in vectors)
    nodes = [
        {"children": list(range(1, 9)), "scale": [2, 1, 1],
         "rotation": [0.258819045, 0, 0, 0.965925826]},
        {"name": "base", "mesh": 0},
        {"name": "partial", "mesh": 1, "translation": [-.25, 0, 0]},
        {"name": "shared edge", "mesh": 2},
        {"name": "opposite", "mesh": 3},
        {"name": "1 mm gap", "mesh": 0, "translation": [0, 0, -.001]},
        {"name": "shared point", "mesh": 0, "translation": [0, 1, 0]},
        {"name": "blocker", "mesh": 0, "translation": [.05, .05, .05], "scale": [.5]*3},
        {"name": "duplicate", "mesh": 4, "translation": [2, 0, 0]},
        {"name": "other scene", "mesh": 0},
    ]
    plain = {"attributes": {"POSITION": 0}}
    doc = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}, {"nodes": [9]}],
        "nodes": nodes, "buffers": [{"byteLength": len(data)}],
        "bufferViews": [{"buffer": 0, "byteLength": len(data)}],
        "accessors": [{"bufferView": 0, "byteOffset": i*36, "componentType": 5126, "count": 3,
                       "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, int(i == 3)]}
                      for i in range(4)],
        "meshes": [{"primitives": p} for p in (
            [plain], [{"attributes": {"POSITION": 0, "COLOR_0": 3}}],
            [{"attributes": {"POSITION": 1}}], [{"attributes": {"POSITION": 2}}],
            [plain, plain])],
    }
    write_glb(path, doc, data)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    mesh = root / "overlap.glb"
    overlap_fixture(mesh)
    report = run(mesh)
    scan = report["overlaps"]
    assert scan["triangles"] == 9 and not scan["truncated"] and scan["triangle_pairs"] == 2
    assert any("面の重なり" in warning for warning in report["warnings"])
    priority, same = scan["groups"]
    assert priority["names"] == ["base", "partial"] and priority["contrast_pairs"] == 1
    assert same["nodes"] == [8, 8] and same["contrast_pairs"] == 0
    assert abs(priority["area_m2"] - .5625) < 1e-6 and abs(same["area_m2"] - 1) < 1e-6
    assert "highlight" not in report and "hits" not in priority

    counts = []
    for name, flags in (("visible", []), ("xray", ["--overlap-xray"])):
        out = root / (name + ".png")
        result = run(mesh, "--highlight-overlap", "0", "--overlap-hit", "0",
                     "--view", "front", "--ortho", "--png", out, *flags)
        assert result["highlight"] == {"group": 0, "hit": 0, "xray": bool(flags)}
        hit, = result["overlaps"]["groups"][0]["hits"]
        assert hit["primitives"] == hit["triangles"] == [0, 0]
        assert hit["contrast"] and abs(hit["point"][0] - .5) < 1e-6
        # sips writes BGR in the BMP. The blocker hides only part of the overlap.
        counts.append(sum(r > 180 and r > 2*max(b, g) for b, g, r in pixels(out)))
    assert 1000 < counts[0] < counts[1], counts
    result = run(mesh, "--highlight-overlap", "1", "--hdr")
    assert result["view"] == "overlap" and result["highlight"]["hit"] is None
    assert result["overlaps"]["groups"][1]["hits"][0]["primitives"] == [0, 1]
    run(mesh, "--highlight-overlap", "2", expected=2)
    run(mesh, "--highlight-overlap", "0", "--overlap-hit", "1", expected=2)
    run(mesh, "--overlap-hit", "0", expected=2)

    # A dense stack would otherwise generate a quadratic number of warnings.
    # 257 coincident triangles yield 32,896 pairs, just above the pair budget.
    vertices = struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0) * 257
    doc = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}], "buffers": [{"byteLength": len(vertices)}],
        "bufferViews": [{"buffer": 0, "byteLength": len(vertices)}],
        "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3*257,
                       "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}],
    }
    write_glb(mesh, doc, vertices)
    limited = run(mesh)["overlaps"]
    assert limited["truncated"] and limited["triangle_pairs"] == 32768
    assert limited["stop_reason"] == "pair_budget"
    incomplete = run(mesh, "--strict", "--size", "128x128", expected=4)
    assert {"incomplete", "overlap"} <= set(incomplete["strict_failures"])

    # The final triangle duplicates the first one, past the former 500k cut-off.
    row = struct.Struct("<9f")
    vertices = bytearray()
    for y in range(500):
        for x in range(1000):
            vertices.extend(row.pack(x, y, 0, x + .5, y, 0, x, y + .5, 0))
    vertices.extend(vertices[:36])
    doc["buffers"][0]["byteLength"] = doc["bufferViews"][0]["byteLength"] = len(vertices)
    doc["accessors"][0].update(count=3*500001, max=[999.5, 499.5, 0])
    write_glb(mesh, doc, vertices)
    large = run(mesh, "--size", "128x128")["overlaps"]
    assert large["triangles"] == 500001 and large["triangle_pairs"] == 1
    assert not large["truncated"] and large["stop_reason"] is None


def layers(path, gap, *, mask=False):
    vertices = struct.pack("<18f", 0, 0, 0, 1, 0, 0, 0, 1, 0, *([0, 0, 1] * 3))
    doc = {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1]}],
        "nodes": [{"mesh": i, "scale": [10, 10, 1], "translation": [-3, -3, gap*i]}
                  for i in range(2)],
        "buffers": [{"byteLength": len(vertices)}],
        "bufferViews": [{"buffer": 0, "byteLength": len(vertices)}],
        "accessors": [{"bufferView": 0, "byteOffset": i*36, "componentType": 5126, "count": 3,
                       "type": "VEC3", "min": [0, 0, i], "max": [1-i, 1-i, i]} for i in range(2)],
        "materials": [{}, {"alphaMode": "MASK" if mask else "OPAQUE",
                           "pbrMetallicRoughness": {"baseColorFactor": [1, 0, 0, 1]}}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1}, "material": i}]}
                   for i in range(2)],
    }
    write_glb(path, doc, vertices)


with tempfile.TemporaryDirectory() as directory:
    mesh = Path(directory) / "layers.glb"
    layers(mesh, .0001)
    assert "near_faces" not in run(mesh)
    near = run(mesh, "--near-mm", "2", "--highlight-overlap", "0")
    assert not near["overlaps"]["triangle_pairs"] and near["near_faces"]["triangle_pairs"] == 1
    assert abs(near["near_faces"]["groups"][0]["hits"][0]["gap_mm"] - .1) < 1e-6
    assert any("近接面" in w for w in near["warnings"])
    assert not run(mesh, "--near-mm", "0.05")["near_faces"]["groups"]
    run(mesh, "--near-mm", "nan", expected=2)
    layers(mesh, 0, mask=True)
    masked = run(mesh)
    assert masked["overlaps"]["skipped_primitives"] == 1
    assert any("面の検査対象外" in w for w in masked["warnings"])
    assert "uninspected" in run(mesh, "--strict", expected=4)["strict_failures"]
    overlap_fixture(mesh)
    mixed = run(mesh, "--near-mm", "2")
    assert mixed["overlaps"]["triangle_pairs"] == 2
    assert mixed["near_faces"]["groups"][0]["index"] == 2
    assert all(abs(g["gap_mm"] - 1) < .001 for g in mixed["near_faces"]["groups"])

    camera = ("--eye", "3,1,8", "--target", "0,0,0", "--mode", "base", "--size", "512x512")
    layers(mesh, .0001)
    still = mesh.with_name("still.png")
    checked = mesh.with_name("checked.png")
    run(mesh, *camera, "--png", still)
    result = run(mesh, *camera, "--strict", "--png", checked, expected=4)
    assert "near_faces" in result["strict_failures"] and result["near_faces"]["max_gap_mm"] == 2
    assert checked.read_bytes() == still.read_bytes()
    flicker = result["flicker"]
    assert len(flicker["samples"]) == 2
    assert flicker["suspect"] == ("flicker" in result["strict_failures"])
    # Depth tie patterns depend on the GPU. A wide separation should remain stable.
    layers(mesh, .02)
    control = run(mesh, *camera, "--strict")
    assert control["strict_failures"] == [] and not control["flicker"]["suspect"]
    assert not run(mesh, *camera, "--flicker")["flicker"]["suspect"]
    run(mesh, "--strict", "--near-mm", "0", expected=2)
    run(mesh, "--flicker", "--highlight-overlap", "0", expected=2)


def animated_layers(path, variant=""):
    # Skin 0 moves through a fixed triangle. Only primitive 1, triangle 1
    # coincides. The parent and inverse bind cancel; mesh TRS must be ignored.
    data, views, accessors = bytearray(), [], []

    def add(kind, rows, code="f", **extras):
        data.extend(bytes(-len(data) % 4))
        start = len(data)
        for row in rows:
            data.extend(struct.pack("<" + code*len(row), *row))
        views.append(dict(buffer=0, byteOffset=start, byteLength=len(data)-start))
        accessors.append(dict(bufferView=len(views)-1, type=kind, count=len(rows),
                              componentType={"f": 5126, "B": 5121, "H": 5123}[code], **extras))
        return len(accessors)-1

    points = []
    for x in (4, 2, 0):
        points.extend([(x, 0, 0), (x+1, 0, 0), (x, 1, 0)])
    positions = add("VEC3", points, min=[0, 0, 0], max=[5, 1, 0])
    joints = add("VEC4", [(0, 1, 0, 0)]*9, "H")
    w = [(85, 170, 0, 0)]*9
    if variant == "zero":
        w[-1] = (0, 0, 0, 0)
    weights = add("VEC4", w, "B", normalized=True)
    attrs = dict(POSITION=positions, JOINTS_0=joints, WEIGHTS_0=weights)
    parts = [dict(attributes=attrs.copy(), indices=add("SCALAR", [(i,) for i in indices], "H"))
             for indices in (range(3), range(3, 9))]
    if variant == "extra":
        parts[1]["attributes"].update(JOINTS_1=joints, WEIGHTS_1=weights)
    if variant == "morph":
        parts[1]["targets"] = [dict(POSITION=positions)]
        parts[0]["targets"] = [dict(POSITION=positions)]
    if variant == "mask":
        parts[1]["material"] = 0
    target = dict(POSITION=add("VEC3", points[-3:], min=[0, 0, 0], max=[1, 1, 0]))
    nodes = [dict(children=[1, 3, 4], translation=[2, 0, 0]),
             dict(mesh=0, skin=0, translation=[0, 0, 10]), dict(mesh=1), {}, {},
             dict(scale=[-1, 1, 1])]
    ibm = (1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -2, 0, 0, 1)
    skins = [dict(joints=[3, 4], inverseBindMatrices=add("MAT4", [ibm]*2))]
    if variant == "mirrored":
        # Mirror the target through a second palette. The front still faces +Z.
        nodes[2]["skin"] = 1
        skins.append(dict(joints=[5]))
        target.update(POSITION=add("VEC3", [(0, 0, 0), (0, 1, 0), (-1, 0, 0)],
                                   min=[-1, 0, 0], max=[0, 1, 0]),
                      JOINTS_0=add("VEC4", [(0, 0, 0, 0)]*3, "B"),
                      WEIGHTS_0=add("VEC4", [(1, 0, 0, 0)]*3))
    times = add("SCALAR", [(0,), (2,)], min=[0], max=[2])
    animations = []
    for end in (.006, -.006):
        keys = add("VEC3", [(0, 0, .006), (0, 0, end)])
        animations.append(dict(samplers=[dict(input=times, output=keys)],
                               channels=[dict(sampler=0, target=dict(node=4, path="translation"))]))
    doc = dict(asset=dict(version="2.0"), scene=0, scenes=[dict(nodes=[0, 2, 5])],
               nodes=nodes, meshes=[dict(primitives=parts), dict(primitives=[dict(attributes=target)])],
               materials=[dict(alphaMode="MASK")], skins=skins, animations=animations,
               buffers=[dict(byteLength=len(data))], bufferViews=views, accessors=accessors)
    write_glb(path, doc, data)


with tempfile.TemporaryDirectory() as directory:
    mesh = Path(directory) / "skinned.glb"
    animated_layers(mesh)
    camera = ("--view", "front", "--ortho", "--size", "256x256")
    for clip, t in ((0, 1), (1, 0), (1, 1.75)):
        r = run(mesh, *camera, "--clip", str(clip), "--time", str(t), "--strict")
        for scan in (r["overlaps"], r["near_faces"]):
            assert scan["triangles"] == 4 and scan["skinned_triangles"] == 3
            assert not scan["skipped_primitives"] and not scan["triangle_pairs"]
    for t, key, gap, failure in ((".75", "near_faces", 1, "near_faces"), ("1", "overlaps", 0, "overlap")):
        pose = ("--clip", "1", "--time", t)
        r = run(mesh, *camera, *pose, "--strict", expected=4)
        assert failure in r["strict_failures"] and "uninspected" not in r["strict_failures"]
        r = run(mesh, *pose, "--near-mm", "2", "--highlight-overlap", "0")
        group, = r[key]["groups"]
        hit, = group["hits"]
        assert group["nodes"] == [1, 2] and group["triangle_pairs"] == 1
        assert hit["primitives"] == [1, 0] and hit["triangles"] == [1, 0]
        assert abs(hit["gap_mm"] - gap) < 1e-5 and abs(hit["area_m2"] - .5) < 1e-5
    animated_layers(mesh, "mirrored")
    r = run(mesh, *camera, "--clip", "1", "--time", "1", "--strict", expected=4)
    assert r["overlaps"]["skinned_triangles"] == 4 and r["overlaps"]["triangle_pairs"] == 1
    for variant in ("extra", "mask", "zero", "morph"):
        animated_layers(mesh, variant)
        r = run(mesh, *camera, "--clip", "1", "--time", "1", "--strict", expected=4)
        assert "uninspected" in r["strict_failures"] and not r["overlaps"]["triangle_pairs"]
        assert r["overlaps"]["skipped_primitives"] == (2 if variant == "morph" else 1)
        assert r["overlaps"]["skinned_triangles"] == (0 if variant == "morph" else 1)
