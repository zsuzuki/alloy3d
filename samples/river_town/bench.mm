// Optional, external River Town v1 dataset. Never rewrite the source assets.
#include "render_harness.h"
#include "equipment_binding.h"
#include "building_stream.h"
#include "building_visit.h"
#include "block_hlod.h"
#include "building_grid.h"
#include "district.h"
#include "occluding_walls.h"
#include <alloy3d/shadow_camera.h>
#include <bit>
#include <atomic>
#include <cerrno>
#include <charconv>
#include <iostream>
#include <fstream>
#include <map>
#include <numbers>
#include <optional>
#include <set>
#include <sys/event.h>
#include <sys/resource.h>
#include <thread>
#include <time.h>
#include <unistd.h>

namespace
{
using Clock = std::chrono::steady_clock;
using Path  = std::filesystem::path;
using Model = std::shared_ptr<MetalModel>;
constexpr alloy3d::DirectionalLight3D TownSun{{-.5f, -1, .3f}, {1, .96f, .86f}, .44f, .8f};

// Metal command-buffer timestamps use host Mach time, which excludes sleep.
double HostSeconds() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }

// Only for --pace. Coalescing ordinary sleeps can consume several ms of a
// frame. Block on one timer per deadline, without polling or spinning.
class ReplayTimer
{
  int queue_;

public:
  explicit ReplayTimer(bool enabled) : queue_(enabled ? kqueue() : -1) {}
  ReplayTimer(const ReplayTimer &)            = delete;
  ReplayTimer &operator=(const ReplayTimer &) = delete;
  ~ReplayTimer()
  {
    if (queue_ >= 0)
      close(queue_);
  }

  void waitUntil(Clock::time_point deadline)
  {
    while (queue_ >= 0)
    {
      const auto remaining =
          std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - Clock::now()).count();
      if (remaining <= 0)
        return;
      struct kevent timer{}, event{};
      EV_SET(&timer,
             1,
             EVFILT_TIMER,
             EV_ADD | EV_ONESHOT,
             NOTE_NSECONDS | NOTE_CRITICAL,
             remaining,
             nullptr);
      const int result = kevent(queue_, &timer, 1, &event, 1, nullptr);
      if (result == 1 && !(event.flags & EV_ERROR))
        return;
      if (result < 0 && errno == EINTR)
        continue;
      close(queue_);
      queue_ = -1;
    }
    std::this_thread::sleep_until(deadline);
  }
};

struct Placement
{
  Model    model;
  Instance transform;
  bool     shadow;
};

enum class DistantEquipment
{
  Live,
  Omit,
  Shared,
  Static
};

struct BuildingRun
{
  DistantEquipment            distant  = DistantEquipment::Live;
  unsigned                    grid     = 0;
  bool                        district = false, allPlacements = false;
  bool                        timeline = false, occlusion = false;
  bool                        sharePositions = false;
  unsigned                    sweeps = 0;
  unsigned                    textureCacheMiB = 0;
  bool                        separate = false, pace = false;
  bool                        prioritize = false, adaptive = false;
  bool                        distanceLimit = false;
  bool                        prefetch      = false;
  bool                        compact       = false;
  river_town::BuildingLod     initialLod() const
  {
    using Lod = river_town::BuildingLod;
    if (distant == DistantEquipment::Live)
      return {};
    return {Lod::distant, Lod::distant, distant == DistantEquipment::Static};
  }
  size_t                      cells() const { return grid ? grid * grid : 1; }
  simd_float3                 offset(size_t cell) const
  {
    return district ? river_town::DistrictOffset(cell, grid) : river_town::GridOffset(cell, grid);
  }
  Path                        folder, reference, capture, variants, loadReport, replayLoads;
  std::map<std::string, Path> additions;
  int                         level     = -1;
  unsigned                    hz        = 0;
  unsigned                    partDelay = 0;
  bool                        bank = false, hlod = false;
  bool                        stream = false, loadStats = false, settle = false, visit = false;
  bool                        verify = false, redraw = false, holdHalf = false, split = false;
};

BuildingRun ParseBuilding(int argc, char **argv)
{
  auto number = [](std::string_view text)
  {
    unsigned    value = 0;
    const auto *end   = text.data() + text.size();
    auto        parsed = std::from_chars(text.data(), end, value);
    Check(parsed.ec == std::errc{} && parsed.ptr == end, "invalid building option value");
    return value;
  };
  auto side = [&](std::string_view text)
  {
    const auto value = number(text);
    Check(value == 2 || value == 4 || value == 8, "expected grid side 2, 4 or 8");
    return value;
  };
  BuildingRun run;
  run.district = std::string_view(argv[3]) == "--district";
  if (run.district)
  {
    run.grid        = side(argv[4]);
    const auto root = std::filesystem::absolute(argv[2]).parent_path().parent_path();
    run.folder      = root / "building-lod";
    for (std::string asset : {"shop_house_02", "shop_house_03", "warehouse_01"})
      run.additions.emplace(asset, root / ("building-lod-" + asset));
  }
  else
    run.folder = argv[4];
  Check(!run.folder.empty(), "empty building LOD directory");
  for (int i = 5; i < argc; ++i)
  {
    std::string_view flag(argv[i]);
    if (run.district)
      Check(flag == "--hz" || flag == "--verify" || flag == "--world-shadows" ||
                flag == "--lod-reference" || flag == "--capture" || flag == "--stream" ||
                flag == "--pace" || flag == "--settle" || flag == "--all-placements" ||
                flag == "--timeline" || flag == "--occlusion" || flag == "--share-positions" ||
                flag == "--variants" || flag == "--load-report" || flag == "--sweep" ||
                flag == "--double-sweep" || flag == "--texture-cache-mib" ||
                flag == "--replay-loads",
            "unexpected district option");
    if (flag == "--verify" && !run.verify)
      run.verify = true;
    else if (run.district && flag == "--all-placements" && !run.allPlacements)
      run.allPlacements = true;
    else if (run.district && flag == "--occlusion" && !run.occlusion)
      run.occlusion = true;
    else if (run.district && flag == "--share-positions" && !run.sharePositions)
      run.sharePositions = true;
    else if (run.district && flag == "--timeline" && !run.timeline)
      run.timeline = true;
    else if (run.district && !run.sweeps && (flag == "--sweep" || flag == "--double-sweep"))
      run.sweeps = flag == "--sweep" ? 1 : 2;
    else if (run.district && flag == "--texture-cache-mib" && !run.textureCacheMiB && i + 1 < argc)
    {
      run.textureCacheMiB = number(argv[++i]);
      Check(run.textureCacheMiB > 0, "expected a positive texture cache budget in MiB");
    }
    else if (run.district && flag == "--replay-loads" && run.replayLoads.empty() && i + 1 < argc)
    {
      run.replayLoads = argv[++i];
      Check(!run.replayLoads.empty(), "expected a load replay plan");
    }
    else if (run.district && flag == "--variants" && run.variants.empty() && i + 1 < argc)
    {
      run.variants = argv[++i];
      Check(!run.variants.empty(), "expected district variants directory");
    }
    else if (run.district && flag == "--load-report" && run.loadReport.empty() && i + 1 < argc)
    {
      run.loadReport = argv[++i];
      Check(!run.loadReport.empty() && !std::filesystem::exists(run.loadReport),
            "expected a new district load report");
    }
    else if (flag == "--add-lod" && i + 2 < argc)
    {
      std::string asset = argv[++i];
      Path        root  = argv[++i];
      Check(!asset.empty() && !root.empty() && run.additions.emplace(asset, root).second,
            "expected unique additional asset and directory");
    }
    else if (flag == "--separate-assets" && !run.separate)
      run.separate = true;
    else if (flag == "--pace" && !run.pace)
      run.pace = true;
    else if (flag == "--prioritize" && !run.prioritize)
      run.prioritize = true;
    else if (flag == "--adaptive" && !run.adaptive)
      run.adaptive = true;
    else if (flag == "--prefetch-far" && !run.prefetch)
      run.prefetch = true;
    else if (flag == "--compact-hlod" && !run.compact)
      run.compact = true;
    else if (flag == "--distance-limit" && !run.distanceLimit)
      run.distanceLimit = true;
    else if (flag == "--distant" && i + 1 < argc && run.distant == DistantEquipment::Live)
    {
      std::string_view mode(argv[++i]);
      if (mode == "static")
        run.distant = DistantEquipment::Static;
      else
      {
        Check(mode == "omit" || mode == "shared",
              "expected distant equipment omit, shared or static");
        run.distant = mode == "omit" ? DistantEquipment::Omit : DistantEquipment::Shared;
      }
    }
    else if (flag == "--hlod" && !run.hlod)
      run.hlod = true;
    else if (flag == "--capture" && run.capture.empty() && i + 1 < argc)
    {
      run.capture = argv[++i];
      Check(!run.capture.empty(), "empty capture directory");
    }
    else if (flag == "--bank" && !run.bank)
      run.bank = true;
    else if ((flag == "--lod-reference" || flag == "--visit-reference") && run.reference.empty() &&
             i + 1 < argc)
    {
      run.reference = argv[++i];
      Check(!run.reference.empty(), "empty reference path");
    }
    else if (flag == "--stream" && !run.stream)
      run.stream = true;
    else if (flag == "--visit" && !run.visit)
      run.visit = true;
    else if (flag == "--settle" && !run.settle)
      run.settle = true;
    else if (flag == "--load-stats" && !run.loadStats)
      run.loadStats = true;
    else if (flag == "--hold-half" && !run.holdHalf)
      run.holdHalf = true;
    else if (flag == "--split-shadows" && !run.split && !run.redraw)
      run.split = true;
    else if (flag == "--world-shadows" && !run.redraw && !run.split)
      run.redraw = true;
    else if (flag == "--grid" && !run.grid && i + 1 < argc)
      run.grid = side(argv[++i]);
    else if ((flag == "--level" || flag == "--hz" || flag == "--part-delay") &&
             i + 1 < argc)
    {
      const auto value = number(argv[++i]);
      if (flag == "--level")
      {
        Check(run.level < 0 && value <= 2, "expected level 0..2");
        run.level = int(value);
      }
      else if (flag == "--part-delay")
      {
        Check(!run.partDelay && value && value <= 72000, "expected part delay 1..72000 frames");
        run.partDelay = value;
      }
      else
      {
        Check(!run.hz && value && value <= 120, "expected walk frequency 1..120");
        run.hz = value;
      }
    }
    else
      throw std::invalid_argument("invalid building option");
  }
  const bool fullBlock = run.additions.size() == 3 && run.additions.contains("shop_house_02") &&
                         run.additions.contains("shop_house_03") &&
                         run.additions.contains("warehouse_01");
  if (run.district)
  {
    Check(run.replayLoads.empty() ||
              (!run.variants.empty() && !run.stream && !run.hz && !run.sweeps && !run.timeline &&
               !run.verify && !run.redraw && !run.occlusion && !run.allPlacements &&
               !run.sharePositions && run.loadReport.empty()),
          "load replay requires --variants and excludes rendering options");
    run.hlod = run.separate = run.visit = run.loadStats = true;
    run.prioritize = run.adaptive = run.prefetch = run.compact = run.stream;
    run.distanceLimit = run.reference.empty();
    run.distant       = DistantEquipment::Static;
  }
  Check(!run.grid || (fullBlock && (run.district || !run.visit) && !run.bank && !run.holdHalf &&
                      run.level < 0),
        "grid requires all four assets and its own automatic walk");
  Check(!run.separate || run.grid, "separate assets require a grid");
  Check(!run.prioritize || run.stream, "priority requires --stream");
  Check(!run.adaptive || run.stream, "adaptive integration requires --stream");
  Check(!run.prefetch || (run.prioritize && run.distant == DistantEquipment::Static),
        "far prefetch requires --prioritize and --distant static");
  Check(!run.compact ||
            (run.stream && run.separate && run.hlod && run.distant == DistantEquipment::Static),
        "compact HLOD requires --stream --separate-assets --hlod --distant static");
  Check(run.distant == DistantEquipment::Live ||
            (run.grid && (run.hlod || run.distant == DistantEquipment::Static) &&
             (run.distanceLimit || !run.reference.empty())),
        "distant equipment requires grid and distance limit, plus HLOD for omit/shared");
  Check(!run.distanceLimit || (run.level < 0 && run.reference.empty()),
        "distance limit requires automatic LOD");
  Check(!run.pace || (run.grid && run.stream && run.hz && !run.verify),
        "paced grid requires --stream --hz without readback");
  Check(!run.occlusion || !run.allPlacements, "occlusion requires district culling");
  Check(!run.timeline || !run.verify, "district timeline excludes readback");
  Check(!run.hlod || fullBlock, "block HLOD requires all four v1 building assets");
  Check(run.capture.empty() ||
            (run.verify && !run.settle && !run.stream &&
             (!run.hz || (run.district && !run.reference.empty()))),
        "building captures require --verify and unresampled preload or a district LOD trace");
  Check(!run.bank || (!run.visit && !run.holdHalf),
        "bank walk requires closed doors without visits");
  Check(!run.partDelay || run.level < 0, "part delay requires automatic LOD");
  Check(!run.stream || (run.level < 0 && !run.partDelay),
        "stream requires automatic LOD without simulated delay");
  Check(!run.settle || (run.verify && run.stream), "settle requires --stream --verify");
  Check(!run.visit || (run.level < 0 && !run.holdHalf && (!run.settle || !run.additions.empty())),
        "visit requires automatic LOD and door motion, settle only on multi-building visits");
  Check(!run.visit || run.additions.empty() || fullBlock ||
            (run.additions.size() == 1 && run.additions.contains("shop_house_02")),
        "expected the three-shop or six-building visit route");
  Check(run.additions.empty() || (!run.split && !run.partDelay),
        "additional buildings cannot use split shadows or simulated delay");
  Check(
      run.reference.empty() ||
          (!run.additions.empty() && run.redraw && run.verify && !run.stream && run.level < 0),
      "LOD reference requires multiple buildings, --verify --world-shadows and automatic preload");
  return run;
}

struct Options
{
  BuildingRun                      building;
  unsigned                         frames = 60;
  bool                             cull = true, shadows = false, replay = false, equipment = false;
  alloy3d::DirectionalShadowMode3D shadowMode = alloy3d::DirectionalShadowMode3D::Standard;
  Path                             merged, capture;
};

float Number(id value)
{
  Check([value isKindOfClass:[NSNumber class]] && std::isfinite([value floatValue]),
        "expected finite number");
  return [value floatValue];
}

simd_float3 Vector(id value)
{
  Check([value isKindOfClass:[NSArray class]] && [value count] == 3, "expected xyz");
  NSArray *v = value;
  return {Number(v[0]), Number(v[1]), Number(v[2])};
}

Model Load(Harness &h, const Path &file)
{
  Check(std::filesystem::is_regular_file(file), "missing town GLB");
  Model model(h.Load(file), [](MetalModel *m) { [m release]; });
  auto  m = model.get();
  Check(m.parts.count > 0, "empty town GLB");
  // Compare the same closed, unlit state in the packed and split exports.
  for (size_t i = 0; i < [m lightSwitches].size(); ++i)
    Check([m setLightSwitch:i enabled:false], "cannot disable lamp");
  return model;
}

std::vector<Placement> LoadScene(Harness &h, NSArray *placements, const Path &root,
                                 const Options &opt)
{
  if (!opt.merged.empty())
    return {{Load(h, opt.merged), {}, true}};
  Check([placements isKindOfClass:[NSArray class]] && placements.count, "no placements");
  std::map<Path, Model>  assets;
  std::vector<Placement> scene;
  for (NSDictionary *p in placements)
  {
    Check([p isKindOfClass:[NSDictionary class]] && [p[@"file"] isKindOfClass:[NSString class]] &&
              Number(p[@"lod"]) == 0,
          "expected LOD 0 placement");
    Path file([p[@"file"] UTF8String]);
    Check(file == file.filename() && file.extension() == ".glb", "expected local GLB filename");
    Model      asset;
    const auto &run = opt.building;
    const bool replace = run.grid ? [p[@"enterable"] boolValue]
                                  : !run.folder.empty() &&
                                        ([p[@"id"] isEqual:@"spindle"] ||
                                         run.additions.contains(river_town::Name(p[@"asset"])));
    if (!replace)
    {
      auto &shared = assets[file];
      if (!shared)
        shared = Load(h, root / file);
      asset = shared;
    }
    Instance instance;
    instance.position   = Vector(p[@"position"]);
    instance.rotation.y = Number(p[@"yaw_deg"]) * (std::numbers::pi_v<float> / 180);
    scene.push_back({asset, instance, Number(p[@"shadow"]) != 0});
  }
  return scene;
}

NSDictionary *ReadObject(const Path &manifest)
{
  NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:manifest.c_str()]];
  Check(data != nil, "cannot read JSON file");
  NSDictionary *town = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
  Check([town isKindOfClass:[NSDictionary class]], "expected JSON object");
  return town;
}

NSDictionary *ReadTown(const Path &manifest)
{
  NSDictionary *town = ReadObject(manifest);
  Check(Number(town[@"version"]) == 1 && [town[@"unit"] isEqual:@"m"] &&
            [town[@"up"] isEqual:@"+Y"] && [town[@"north"] isEqual:@"-Z"],
        "expected river town v1 (metres, +Y up, -Z north)");
  NSDictionary *views = town[@"views"];
  Check([views isKindOfClass:[NSDictionary class]] && views.count, "missing town views");
  return town;
}

// The original stress test copies buildings only. Districts preserve the
// entire manifest order, including the ground, water and shared props.
NSDictionary *GridTown(NSDictionary *town, const BuildingRun &run)
{
  auto templates = [NSMutableArray array];
  size_t buildings = 0;
  for (NSDictionary *p in town[@"placements"])
  {
    buildings += [p[@"enterable"] boolValue];
    if (run.district || [p[@"enterable"] boolValue])
      [templates addObject:p];
  }
  Check(buildings == river_town::Shops.size(), "expected the six v1 buildings");
  if (run.district)
    Check(Number(town[@"size_m"]) == river_town::DistrictPitch &&
              templates.count == river_town::DistrictPlacements,
          "expected the 125 m v1 harbour");
  auto placements = [NSMutableArray array];
  for (size_t cell = 0; cell < run.cells(); ++cell)
    for (NSDictionary *source in templates)
    {
      auto p = [NSMutableDictionary dictionaryWithDictionary:source];
      if (cell)
        p[@"id"] = [NSString stringWithFormat:@"%zu.%@", cell, source[@"id"]];
      auto v         = Vector(source[@"position"]) + run.offset(cell);
      p[@"position"] = @[ @(v.x), @(v.y), @(v.z) ];
      [placements addObject:p];
    }
  auto result           = [NSMutableDictionary dictionaryWithDictionary:town];
  result[@"placements"] = placements;
  return result;
}

void Submit(Harness &h, std::span<const Placement> scene, bool visible = true, bool casts = true,
            uint64_t hidden = 0)
{
  for (const auto &p : scene)
  {
    const bool color = visible && !(hidden & 1);
    hidden >>= 1;
    if (!color && !(casts && p.shadow))
      continue;
    [h.draw setModelVisibility:(alloy3d::ModelVisibility3D{color, casts && p.shadow})];
    const auto &i = p.transform;
    [h.draw drawModel:p.model.get()
             position:i.position
             rotation:i.rotation
                scale:i.scale
                color:i.color];
  }
}

// Only immutable scenery belongs to these ranges. Buildings, their lights
// and the current LOD remain independent of the camera's visibility mask.
struct Scenery
{
  std::vector<alloy3d::Bounds3D> bounds;
  uint64_t                       casters = 0;

  static alloy3d::Bounds3D extent(std::span<const Placement> scene)
  {
    alloy3d::Bounds3D result;
    for (const auto &p : scene)
    {
      const auto &t = p.transform;
      // The v1 loader applies just yaw and translation. Fail open if this
      // changes, or if even one part lacks reliable render bounds.
      if (!p.model || !p.model.get().parts.count || [p.model.get() animationCount] ||
          t.rotation.x || t.rotation.z || simd_any(t.scale != 1))
        return {};
      auto matrix       = simd_matrix4x4(simd_quaternion(t.rotation.y, simd_float3{0, 1, 0}));
      matrix.columns[3] = simd_make_float4(t.position, 1);
      for (ModelPart *part in p.model.get().parts)
      {
        auto box = part.renderBounds;
        if (!box.isValid())
          return {};
        result.include(box.transformed(matrix));
      }
    }
    // Conservative padding for placement rotation and clip plane rounding.
    result.min -= .01f;
    result.max += .01f;
    return result;
  }

  void prepare(std::span<const Placement> base, const alloy3d::DirectionalShadow3D &shadow)
  {
    using namespace river_town;
    auto light = alloy3d::BuildDirectionalShadowCamera3D(shadow, TownSun.direction);
    const alloy3d::Frustum3D frustum(light);
    constexpr auto           count = DistrictPlacements - Shops.size();
    for (size_t i = 0; i < base.size(); i += DistrictPlacements)
    {
      auto scene = base.subspan(i, count);
      // Other manifests may interleave static and interactive placements.
      if (std::ranges::any_of(scene, [](const Placement &p) { return !p.model; }))
      {
        bounds.clear();
        casters = 0;
        return;
      }
      const auto box = extent(scene);
      if (frustum.intersects(box))
        casters |= uint64_t{1} << bounds.size();
      bounds.push_back(box);
    }
  }

  uint64_t visible(const alloy3d::CameraData &camera) const
  {
    const alloy3d::Frustum3D frustum(camera);
    uint64_t                 mask = 0;
    for (size_t i = 0; i < bounds.size(); ++i)
      if (frustum.intersects(bounds[i]))
        mask |= uint64_t{1} << i;
    return mask;
  }
};

alloy3d::CameraData MakeCamera(simd_float3 eye, simd_float3 target, float farPlane = 350)
{
  Check(simd_length_squared(simd_cross(target - eye, simd_float3{0, 1, 0})) > 1e-8f,
        "invalid view");
  alloy3d::CameraData camera;
  camera.buildPerspective(.95f, 1.6f, .05f, farPlane);
  camera.buildModelView(eye, target, {0, 1, 0});
  return camera;
}

alloy3d::CameraData Camera(NSArray *view)
{
  Check([view isKindOfClass:[NSArray class]] && view.count == 2, "expected eye and target");
  return MakeCamera(Vector(view[0]), Vector(view[1]));
}

struct BuildingAsset
{
  using Lod = river_town::BuildingLod;
  std::string                             id, equipmentFile;
  std::array<std::vector<std::string>, 4> names;
  std::map<std::string, Model>            models;
  alloy3d::Bounds3D                       bounds;

  // The projected-size path only needs height. The distance cap also needs
  // the horizontal footprint of all LOD 0 parts.
  void checkDistanceBounds(const alloy3d::Bounds3D &combined, bool distanceLimit) const
  {
    if (distanceLimit)
      Check(simd_all(simd_abs(combined.min - bounds.min) < 1e-4f) &&
                simd_all(simd_abs(combined.max - bounds.max) < 1e-4f),
            "inconsistent distance bounds");
  }

  BuildingAsset(NSArray *items, const BuildingRun &run, const Path &root,
                NSDictionary *distantSizes, const std::string &expected,
                river_town::BuildingStream::Source &source)
  {
    source.root          = root;
    NSDictionary *spec   = ReadObject(root / "building-lod.json");
    NSArray      *levels = spec[@"levels"];
    id                   = river_town::Name(spec[@"asset"]);
    Check(Number(spec[@"version"]) == 1 && [levels isKindOfClass:[NSArray class]] &&
              levels.count == 3,
          "invalid building LOD manifest");
    Check(expected.empty() ? [spec[@"placement"] isEqual:@"spindle"] : expected == id,
          "unexpected building asset or placement");
    bool matched = false;
    for (NSDictionary *p in items)
      if ([p[@"id"] isEqual:spec[@"placement"]] && [p[@"asset"] isEqual:spec[@"asset"]])
      {
        matched = true;
        break;
      }
    Check(matched, "missing representative building placement");
    equipmentFile = river_town::Name(spec[@"equipment_file"]);
    std::set<std::string>                files;
    std::array<std::set<std::string>, 3> members;
    for (unsigned level = 0; level < 3; ++level)
    {
      NSArray *list = levels[level];
      Check([list isKindOfClass:[NSArray class]] && list.count == 4 - level,
            "unexpected building component count");
      for (NSString *name in list)
      {
        auto key = river_town::Name(name);
        Path file(key);
        Check(file == file.filename() && file.extension() == ".glb" &&
                  members[level].insert(key).second,
              "expected unique local building GLB");
        files.insert(key);
        names[level].push_back(key);
      }
      Check(members[level].contains(equipmentFile), "missing shared building equipment");
    }
    Check(files.size() == 5 &&
              std::includes(
                  members[0].begin(), members[0].end(), members[1].begin(), members[1].end()),
          "expected LOD 1 subset of LOD 0 and separate far exterior");
    auto &specs = source.specs;
    NSDictionary *distantAsset = distantSizes[spec[@"asset"]];
    if (distantSizes)
    {
      Check([distantAsset isKindOfClass:[NSDictionary class]], "missing distant asset");
      names[Lod::distant].emplace_back(Lod::files[Lod::Distant]);
    }
    else
      names[Lod::distant] = names[2];
    if (run.partDelay || run.stream || distantSizes)
    {
      Check(equipmentFile == Lod::files[Lod::Equipment], "unexpected building equipment");
      for (unsigned level = 0; level < 3; ++level)
        for (size_t key = 0; key < Lod::Count; ++key)
          Check(members[level].contains(std::string(Lod::files[key])) == Lod::parts(level)[key],
                "building components disagree with residency policy");
      NSDictionary *sizes    = ReadObject(root / "sizes.json");
      NSDictionary *displays = sizes[@"displays"];
      Check([displays isKindOfClass:[NSDictionary class]], "missing building displays");
      NSDictionary *detail = displays[@"lod0"];
      Check([detail isKindOfClass:[NSDictionary class]], "missing detailed building");
      NSArray *box = detail[@"bounds_m"];
      Check([box isKindOfClass:[NSArray class]] && box.count == 2, "missing detailed bounds");
      bounds.min = Vector(box[0]);
      bounds.max = Vector(box[1]);
      Check(bounds.isValid(), "invalid detailed bounds");
      if (run.stream || distantSizes)
      {
        NSDictionary *components = sizes[@"components"];
        Check([components isKindOfClass:[NSDictionary class]], "missing component specs");
        alloy3d::Bounds3D combined;
        for (size_t key = 0; key < Lod::Count; ++key)
        {
          if (key == Lod::Distant && !distantSizes)
            continue;
          NSDictionary *entry =
              key == Lod::Distant
                  ? distantAsset[@"distant"]
                  : components[[NSString stringWithUTF8String:Lod::files[key].data()]];
          Check([entry isKindOfClass:[NSDictionary class]], "missing building component");
          NSArray *extent = entry[@"bounds_m"];
          Check([extent isKindOfClass:[NSArray class]] && extent.count == 2,
                "missing component bounds");
          auto &part        = specs[key];
          part.bounds       = {Vector(extent[0]), Vector(extent[1])};
          const float count = Number(entry[@"parts"]), triangles = Number(entry[@"triangles"]);
          Check(part.bounds.isValid() && count >= 1 && count == std::floor(count) &&
                    count < 0x1p32f && triangles >= 1 && triangles == std::floor(triangles) &&
                    triangles < 0x1p32f,
                "invalid building component spec");
          part.parts     = size_t(count);
          part.triangles = size_t(triangles);
          if (Lod::parts(0)[key])
            combined.include(part.bounds);
        }
        if (distantSizes)
        {
          const auto &far = specs[Lod::Far].bounds;
          const auto &d   = specs[Lod::Distant].bounds;
          Check(simd_all(simd_abs(far.min - d.min) < 1e-4f) &&
                    simd_all(simd_abs(far.max - d.max) < 1e-4f),
                "inconsistent distant exterior bounds");
        }
        checkDistanceBounds(combined, run.distanceLimit);
        Check(std::abs(combined.min.y - bounds.min.y) < 1e-4f &&
                  std::abs(combined.max.y - bounds.max.y) < 1e-4f,
              "inconsistent LOD 0 bounds");
      }
    }
  }

  void prepare(Harness &h, const BuildingRun &run, const river_town::BuildingStream::Source &source,
               std::set<void *> &resident, size_t &residentBytes, river_town::BuildingLoads *loads,
               size_t slot)
  {
    if (!run.stream)
    {
      alloy3d::Bounds3D actual;
      const unsigned    levels = run.distant == DistantEquipment::Static ? 4 : 3;
      for (unsigned level = 0; level < levels; ++level)
        for (const auto &name : names[level])
        {
          auto &part = models[name];
          if (part)
            continue;
          const auto started = loads ? Clock::now() : Clock::time_point{};
          part               = Load(h, source.root / name);
          if (loads)
            loads->loaded(slot, name, started, part.get());
          if (level == Lod::distant)
            if (auto error = river_town::BuildingStream::validate(
                    part.get(), Lod::Distant, source.specs[Lod::Distant]))
              throw std::runtime_error(error);
          Check(!part.get().textureLoadFailed, "missing or invalid building texture");
          if (name != equipmentFile)
            Check([part.get() lightSwitches].empty() && ![part.get() animationCount],
                  "unexpected equipment in static component");
          for (ModelPart *mesh in part.get().parts)
            for (auto resource : [mesh resourceFootprints])
              if (resident.insert(resource.identity).second)
              {
                residentBytes += resource.bytes;
                if (loads && resource.texture)
                  loads->retainTexture(resource.bytes);
              }
          if (level == 0)
          {
            alloy3d::Bounds3D box;
            Check([part.get() getBounds:&box] && box.isValid(), "invalid LOD bounds");
            actual.include(box);
          }
        }
      if (bounds.isValid())
      {
        checkDistanceBounds(actual, run.distanceLimit);
        Check(std::abs(actual.min.y - bounds.min.y) < 1e-4f &&
                  std::abs(actual.max.y - bounds.max.y) < 1e-4f,
              "building height disagrees with LOD 0");
      }
      else
        bounds = actual;
    }
    Check(bounds.max.y > bounds.min.y, "empty building height");
  }
};

struct Building
{
  using Lod   = river_town::BuildingLod;
  using Scene = std::vector<Placement>;
  const BuildingAsset         &asset;
  const Placement             &placement;
  size_t                       index, slot;
  Lod                          lod;
  alloy3d::Bounds3D            worldBounds;
  std::array<Scene, 4>                        scenes;
  std::array<size_t, 4>                       triangles{}, levelBytes{};
  Model                                       equipment, frozen;
  float                        centerY, radius;
  river_town::BuildingState   &state;
  std::optional<river_town::EquipmentBinding> binding;
  NSDictionary                *definitions; // Borrowed from the manifest for the replay.
  float                        doorTime = 0;

  // Keep manifest order for both the color and shadow passes. The cache's
  // priority order must never determine the order of transparent surfaces.
  template <class Lookup> void assemble(unsigned level, Lookup lookup)
  {
    auto &scene = scenes[level];
    const auto &names = asset.names[level];
    scene.reserve(names.size());
    std::set<void *> active;
    triangles[level] = levelBytes[level] = 0;
    for (const auto &name : names)
    {
      if (name == asset.equipmentFile && level == Lod::distant && !frozen)
        continue;
      auto p  = placement;
      p.model =
          name == asset.equipmentFile ? (level == Lod::distant ? frozen : equipment) : lookup(name);
      Check(bool(p.model), "missing resident building component");
      for (ModelPart *mesh in p.model.get().parts)
      {
        triangles[level] += mesh.indexCount / 3;
        for (auto resource : [mesh resourceFootprints])
          if (active.insert(resource.identity).second)
            levelBytes[level] += resource.bytes;
      }
      scene.push_back(std::move(p));
    }
  }

  void assembleStreamed(const river_town::BuildingStream &stream)
  {
    assemble(lod.active,
             [&](const std::string &name)
             {
               const auto key = std::ranges::find(Lod::files, name) - Lod::files.begin();
               return stream.find(slot, Lod::Part(key));
             });
  }

  Model makeEquipment(const river_town::BuildingStream *stream, bool reuse) const
  {
    // Mesh buffers and textures are shared. Poses and switches belong to a placement.
    auto prototype =
        stream ? stream->find(slot, Lod::Equipment) : asset.models.at(asset.equipmentFile);
    if (!reuse)
      return prototype;
    // Keep the cache generation alive while a retired instance is still in flight.
    auto copy = [prototype.get() newInstance];
    return Model(copy, [prototype](MetalModel *m) { [m release]; });
  }

  void restoreEquipment(const river_town::BuildingStream &stream)
  {
    equipment = makeEquipment(&stream, true);
    Check(bool(equipment), "cannot instantiate equipment");
    binding.emplace(equipment, definitions, state);
    binding->sync(state);
  }

  Building(const BuildingAsset &source, const Placement &p, size_t i, size_t assetIndex,
           const river_town::BuildingStream *stream, bool reuse, river_town::BuildingState &initial,
           NSDictionary *items, const BuildingRun &run, Model shared)
      : asset(source), placement(p), index(i), slot(assetIndex), frozen(std::move(shared)),
        state(initial), definitions(items)
  {
    const auto mode = run.distant;
    if (stream && mode != DistantEquipment::Live)
      lod = run.initialLod();
    else
    {
      equipment = makeEquipment(stream, reuse);
      binding.emplace(equipment, definitions, state);
      if (mode == DistantEquipment::Shared)
        frozen = equipment; // Preloaded reference uses the placement's own closed pose.
    }
    const auto &bounds = asset.bounds;
    const auto &t      = placement.transform;
    auto        matrix = simd_matrix4x4(simd_quaternion(t.rotation.y, simd_float3{0, 1, 0}));
    matrix.columns[3]  = simd_make_float4(t.position, 1);
    worldBounds        = bounds.transformed(matrix);
    centerY            = (bounds.min.y + bounds.max.y) * .5f;
    radius             = (bounds.max.y - bounds.min.y) * .5f;
    if (run.compact)
      return; // prepareBlocks loads and bakes one cell at a time.
    if (stream)
      assembleStreamed(*stream);
    else
      for (unsigned level = 0; level < (mode == DistantEquipment::Live ? 3u : 4u); ++level)
        assemble(level, [&](const std::string &name) { return asset.models.at(name); });
  }

  bool &mainLamp() const
  {
    return state.lamps.at(state.asset == "warehouse_01" ? "store_lamp" : "shop_lamp");
  }

  bool applyDoor(float time, bool visit, float duration, size_t &lights)
  {
    // An unkeyed point observes the state left by the previous visit.
    if (time < 0 || time == doorTime)
      return false;
    Check(binding && lod.active != Lod::distant, "door operated without resident equipment");
    auto      &door    = state.doors.at("Door_01");
    auto      &lamp    = mainLamp();
    const bool closing = visit && time < doorTime;
    door               = river_town::Door{closing};
    door.request(!closing && time > 0);
    door.advance(closing ? duration - time : time, duration);
    doorTime = time;
    lights -= lamp;
    lamp = time > 0;
    lights += lamp;
    binding->sync(state);
    return true;
  }

  simd_float3 center() const
  {
    auto point = placement.transform.position;
    point.y += centerY;
    return point;
  }

  float request(const alloy3d::CameraData &camera, simd_float3 eye, bool inPassage,
                const BuildingRun &run)
  {
    const float height = alloy3d::ProjectedHeight3D(camera, center(), radius);
    const auto  offset = eye - placement.transform.position;
    const float distanceSquared =
        run.distanceLimit && !inPassage ? river_town::DistanceSquared(eye, worldBounds) : 0.f;
    lod.request(height,
                inPassage || std::hypot(offset.x, offset.z) < 9.f,
                distanceSquared,
                run.distant != DistantEquipment::Live);
    if (run.district && lod.requested == Lod::distant && !state.canUseStaticExterior())
      lod.requested = 2;
    return height;
  }
};

// Probe a repeated asset before the walk. Restore the authored state before
// the first submission so verification and timing render the same scene.
void VerifyEquipmentIsolation(MetalModel *first, MetalModel *copy, NSDictionary *items,
                              river_town::EquipmentBinding    &binding,
                              const river_town::BuildingState &initial)
{
  Check(first != copy, "shared mutable equipment model");
  auto changed = initial;
  for (auto &[name, on] : changed.lamps)
    on = !on;
  for (auto &[name, door] : changed.doors)
    door = river_town::Door(!door.targetOpen());
  binding.sync(changed);
  for (const auto &light : [copy lightSwitches])
    Check([copy lightMultipliers][light.lightIndex] == float(changed.lamps.at(light.name)) &&
              [first lightMultipliers][light.lightIndex] == float(initial.lamps.at(light.name)),
          "shared lamp control");
  auto pose = [](MetalModel *model, NSString *name)
  {
    simd_float4x4 result;
    auto          node = [model rigIndexForName:name];
    Check(node >= 0 && [model rigTransformAtIndex:node transform:&result], "missing door pose");
    return result;
  };
  for (const auto &[name, door] : changed.doors)
  {
    NSString *node = items[[NSString stringWithUTF8String:name.c_str()]][@"moving_node"];
    Check(!simd_equal(pose(first, node), pose(copy, node)), "shared door control");
  }
  binding.sync(initial);
}

// Build a fresh depth map for this camera. Cache only CPU positions from
// active opaque building meshes, never the streamed MetalModel or its pose.
struct DistrictOcclusion
{
  using Bounds                   = alloy3d::Bounds3D;
  static constexpr size_t stride = river_town::DistrictPlacements;
  static constexpr size_t count  = stride - river_town::Shops.size();
  static_assert(count <= 64);
  struct Source
  {
    unsigned                      level = river_town::BuildingLod::distant;
    std::vector<river_town::Wall> faces;
  };

  river_town::SceneryDepth depth;
  std::vector<Source>      sources;
  std::vector<Bounds>      objects, blocks;
  std::array<uint64_t, 64> hidden{};
  uint64_t                 hiddenBlocks = 0;

  DistrictOcclusion(std::span<const Placement> base, std::span<const Placement> hlods)
      : sources(base.size() / stride * river_town::Shops.size())
  {
    objects.reserve(base.size() / stride * count);
    for (size_t i = 0; i < base.size(); i += stride)
      for (const auto &p : base.subspan(i, count))
        objects.push_back(Scenery::extent({&p, 1}));
    for (const auto &p : hlods)
      blocks.push_back(Scenery::extent({&p, 1}));
  }

  size_t bytes() const
  {
    size_t size = sizeof(*this) + sources.capacity() * sizeof(Source) +
                  (objects.capacity() + blocks.capacity()) * sizeof(Bounds);
    for (const auto &s : sources)
      size += s.faces.capacity() * sizeof(river_town::Wall);
    return size;
  }

  size_t update(std::span<const Building> buildings, const Scenery &scenery,
                const alloy3d::CameraData &camera, uint64_t grouped, uint64_t &visible)
  {
    const auto               eye = camera.getEyePosition();
    const alloy3d::Frustum3D frustum(camera);
    hidden.fill(0);
    hiddenBlocks = 0;
    bool started = false;
    for (size_t i = 0; i < buildings.size(); ++i)
    {
      const auto &b      = buildings[i];
      auto       &source = sources[i];
      if (source.level != b.lod.active)
        source = {};
      // Ignore distant HLOD cells, small or offscreen occluders and all
      // interactive equipment. The original color and shadow order is intact.
      if (b.lod.active == river_town::BuildingLod::distant ||
          river_town::DistanceSquared(eye, b.worldBounds) > 32 * 32 ||
          !frustum.intersects(b.worldBounds))
        continue;
      if (source.level != b.lod.active)
      {
        source.level = b.lod.active;
        for (const auto &p : b.scenes[b.lod.active])
        {
          const auto &t = p.transform;
          if (p.model == b.equipment || t.rotation.x || t.rotation.z || simd_any(t.scale != 1))
            continue;
          auto m       = simd_matrix4x4(simd_quaternion(t.rotation.y, simd_float3{0, 1, 0}));
          m.columns[3] = simd_make_float4(t.position, 1);
          river_town::AppendWalls(source.faces, p.model.get(), m);
        }
      }
      if (!started)
      {
        depth.begin(camera);
        started = true;
      }
      for (const auto &face : source.faces)
        depth.add(face);
    }
    if (!started || !depth.finish())
      return 0;

    size_t skipped = 0;
    for (auto cells = visible; cells; cells &= cells - 1)
    {
      const size_t cell = std::countr_zero(cells);
      if (depth.hidden(scenery.bounds[cell]))
      {
        visible &= ~(uint64_t{1} << cell);
        skipped += count;
        continue;
      }
      for (size_t j = 0; j < count; ++j)
        if (depth.hidden(objects[cell * count + j]))
          hidden[cell] |= uint64_t{1} << j;
      skipped += std::popcount(hidden[cell]);
    }
    for (auto cells = grouped; cells; cells &= cells - 1)
      if (depth.hidden(blocks[std::countr_zero(cells)]))
        hiddenBlocks |= cells & -cells;
    return skipped;
  }
};

// Prepare only fixed scenery and permanent block models. No work on the
// streaming thread and no references to the dynamic building components.
size_t PreparePositions(std::span<const Placement> scene, size_t repeat = 0)
{
  std::set<MetalModel *> unique;
  std::set<void *>       buffers;
  size_t                 bytes = 0;
  for (size_t cell = 0; cell < scene.size(); ++cell)
  {
    auto model = scene[cell].model.get();
    if (!model || !unique.insert(model).second || [model animationCount])
      continue;
    auto parts = model.parts;
    // Try the first occurrence of this geometry set, falling back to cell
    // zero on the first pass. Each part still checks every remapped position.
    const auto candidate = repeat && cell >= repeat ? cell % repeat : 0;
    auto       other     = repeat && cell ? scene[candidate].model.get().parts : nil;
    for (size_t i = 0; i < parts.count; ++i)
    {
      auto part = parts[i];
      if ([part preparePositionIndicesLike:i < other.count ? other[i] : nil] &&
          buffers.insert((void *)part.positionIndices).second)
        bytes += part.positionIndices.allocatedSize;
    }
  }
  return bytes;
}

// The base scene remains in placement order. Each replacement owns only its
// 2-4 components. No full-scene vector or per-building worker is needed.
struct BuildingBlock
{
  using Stream = river_town::BuildingStream;
  std::vector<BuildingAsset>                  assets;
  std::unique_ptr<Stream>                     stream;
  std::vector<Building>                       buildings;
  std::array<std::vector<Building::Scene>, 3> retired;
  size_t                                      spindle = SIZE_MAX, residentBytes = 0, lights = 0;

  static constexpr size_t cellSize = river_town::Shops.size();
  std::vector<Placement>  hlods;
  std::string members;
  size_t      hlodBytes = 0;
  size_t      blockPositionBytes = 0;
  bool                    staticExterior = false;
  bool                    compact        = false;
  Scenery                 scenery;
  std::unique_ptr<DistrictOcclusion> occlusion;
  std::string                        variantID;

  BuildingBlock(Harness &h, NSDictionary *town, const Building::Scene &base, const BuildingRun &run,
                river_town::EquipmentState &state, river_town::BuildingLoads *loads)
  {
    const auto                    started = loads ? Clock::now() : Clock::time_point{};
    NSArray                      *items = town[@"placements"];
    std::set<void *>              resident;
    const size_t                  types = 1 + run.additions.size();
    const size_t                  sets  = run.separate ? run.cells() : 1;
    staticExterior                      = run.distant == DistantEquipment::Static;
    compact                             = run.compact;
    NSDictionary *distantSizes =
        staticExterior ? ReadObject(run.folder / "../building-distant/sizes.json") : nil;
    std::vector<Stream::Source>   sources(types * sets);
    std::map<std::string, size_t> slots;
    assets.reserve(sources.size());
    // Cell zero always uses the measured v1 inputs. The other cells can
    // choose a different exterior or texture set without changing shop IDs.
    size_t variants     = 1;
    bool   varyGeometry = false;
    if (!run.variants.empty())
    {
      auto desc        = ReadObject(run.variants / "variants.json");
      auto kind        = river_town::Name(desc[@"kind"]);
      variantID        = river_town::Name(desc[@"id"]);
      const auto count = Number(desc[@"sets"]);
      varyGeometry     = kind == "buildings" || kind == "both";
      Check(Number(desc[@"version"]) == 1 && count >= 2 && count <= sets &&
                count == std::floor(count) && sets % size_t(count) == 0 &&
                (varyGeometry || kind == "textures") && variantID.size() == 64 &&
                variantID.find_first_not_of("0123456789abcdef") == std::string::npos,
            "invalid district variants");
      variants = size_t(count);
    }
    auto add = [&](const std::string &expected, const Path &root)
    {
      const auto  slot = assets.size();
      const auto &asset =
          assets.emplace_back(items, run, root, distantSizes, expected, sources[slot]);
      Check(slots.emplace(asset.id, slot).second, "duplicate building asset");
      if (run.stream && run.distant != DistantEquipment::Live)
      {
        // Validate on first load, even mid-walk. Never read live state on the worker.
        auto it = std::ranges::find_if(
            state, [&](const auto &entry) { return entry.second.asset == asset.id; });
        Check(it != state.end(), "missing equipment state");
        NSDictionary *itemsForAsset =
            town[@"equipment"][[NSString stringWithUTF8String:asset.id.c_str()]];
        sources[slot].validateEquipment =
            [itemsForAsset, initial = it->second, district = run.district](const Model &m)
        {
          for (ModelPart *part in m.get().parts)
            Check(part.alphaMode != 2, "transparent equipment incompatible with HLOD");
          if (district)
            Check([m.get() setAnimationName:itemsForAsset[@"Door_01"][@"clip"]] &&
                      std::abs([m.get() currentAnimationDuration] - river_town::DoorDuration) <
                          1e-5f,
                  "unexpected district door duration");
          river_town::EquipmentBinding probe(m, itemsForAsset, initial);
          probe.sync(initial);
        };
      }
    };
    add({}, run.folder);
    for (const auto &[id, root] : run.additions)
      add(id, root);
    for (size_t cell = 1; cell < sets; ++cell)
      @autoreleasepool
      {
        const bool distinct = cell < variants;
        const Path root     = distinct ? run.variants / std::to_string(cell) : Path{};
        auto       sizes =
            distinct && varyGeometry ? ReadObject(root / "building-distant/sizes.json") : nil;
        for (size_t type = 0; type < types; ++type)
        {
          const auto original = cell % variants * types + type;
          auto      &source   = sources[cell * types + type];
          if (sizes)
          {
            const auto &id = assets[type].id;
            assets.emplace_back(
                items, run, root / sources[type].root.filename(), sizes, id, source);
            source.validateEquipment = sources[type].validateEquipment;
          }
          else
          {
            // The texture-only pack has byte-identical GLBs. Keep the
            // validated geometry description, redirect only its local root.
            const auto from = distinct ? type : original;
            source          = sources[from];
            assets.push_back(assets[from]);
            if (distinct)
              source.root = root / source.root.filename();
          }
        }
      }
    if (loads)
      loads->descriptionsMs =
          std::chrono::duration<double, std::milli>(Clock::now() - started).count();
    // Each slot still has its own model map or independent streaming keys.
    for (size_t slot = 0; slot < assets.size(); ++slot)
      assets[slot].prepare(h, run, sources[slot], resident, residentBytes, loads, slot);
    auto buffers = run.verify && run.stream ? [NSHashTable weakObjectsHashTable] : nil;
    @autoreleasepool
    {
      const bool distant = run.distant != DistantEquipment::Live;
      const bool shared  = run.distant == DistantEquipment::Shared && run.stream;
      if (run.stream)
      {
        stream = std::make_unique<Stream>(
            h.device, sources, buffers, shared ? types : 0, run.loadStats && staticExterior, loads);
        if (!compact)
          stream->prime(run.initialLod(), 0, sources.size());
      }
      std::vector<MetalModel *> first(assets.size());
      std::vector<Model>        frozen(types);
      for (size_t i = 0; i < base.size(); ++i)
      {
        if (base[i].model)
          continue;
        const auto    id          = river_town::Name(items[i][@"id"]);
        auto         &initial     = state.at(id);
        const auto    slot =
            slots.at(initial.asset) + (run.separate ? buildings.size() / cellSize * types : 0);
        NSDictionary *definitions = town[@"equipment"][items[i][@"asset"]];
        if (distant)
          Check(initial.canUseStaticExterior(),
                "distant equipment requires closed doors and unlit lamps");
        auto &proxy = frozen[slot % types];
        if (shared && !proxy)
        {
          proxy = stream->find(slot % types, river_town::BuildingLod::Equipment);
          river_town::EquipmentBinding binding(proxy, definitions, initial);
          binding.sync(initial);
        }
        auto &building = buildings.emplace_back(assets[slot],
                                                base[i],
                                                i,
                                                slot,
                                                stream.get(),
                                                first[slot] != nullptr,
                                                initial,
                                                definitions,
                                                run,
                                                proxy);
        for (const auto &[name, on] : initial.lamps)
          lights += on;
        if (id == "spindle")
        {
          Check(slot == 0 && base[i].transform.rotation.y == 0,
                "expected original spindle placement");
          spindle = buildings.size() - 1;
        }
        // The grid repeats spindle too. Restore the prototype's authored
        // switches before probing the isolation of any later instance.
        if (building.binding && (id != "spindle" || run.grid))
        {
          building.binding->sync(initial);
          if (run.verify && first[slot])
            VerifyEquipmentIsolation(
                first[slot], building.equipment.get(), definitions, *building.binding, initial);
        }
        if (!first[slot])
          first[slot] = building.equipment.get();
      }
    }
    Check(spindle < buildings.size(), "missing spindle");
    if (run.hlod)
      @autoreleasepool
      {
        prepareBlocks(items, resident, run, loads, varyGeometry ? variants : 1);
        Check(run.distant == DistantEquipment::Live || !hlods.empty(),
              "distant experiment requires compatible HLOD");
      }
  }

  void prepareBlocks(NSArray *items, std::set<void *> &resident, const BuildingRun &run,
                     river_town::BuildingLoads *loads, size_t geometrySets)
  {
    if (buildings.size() != cellSize * run.cells())
      return;
    std::vector<Placement> result;
    std::string            ids;
    for (size_t cell = 0; cell < run.cells(); ++cell)
      @autoreleasepool
      {
        const auto offset = run.offset(cell);
        Model      model;
        if (cell && !run.separate)
          model = result.front().model;
        else
        {
          auto placements = std::span(buildings).subspan(cell * cellSize, cellSize);
          if (compact)
          {
            const size_t types = run.additions.size() + 1;
            stream->prime(run.initialLod(), cell * types, types);
            for (auto &b : placements)
              b.assembleStreamed(*stream);
          }
          std::vector<river_town::Exterior> inputs;
          for (size_t i = 0; i < cellSize; ++i)
          {
            const auto &b     = placements[i];
            const auto  level = staticExterior ? river_town::BuildingLod::distant : b.lod.active;
            const auto &scene = b.scenes[level];
            if (!cell)
            {
              auto id = river_town::Name(items[b.index][@"id"]);
              if (std::ranges::none_of(river_town::Shops,
                                       [&](const auto &stop) { return id == stop.id; }))
                return;
              if (!ids.empty())
                ids += '|';
              ids += id;
            }
            // Do not move glass past another transparent submission in a depth tie.
            const auto &modelEquipment =
                level == river_town::BuildingLod::distant ? b.frozen : b.equipment;
            if (!b.placement.shadow || scene.size() != (modelEquipment ? 2u : 1u) ||
                (modelEquipment && scene.back().model != modelEquipment) ||
                b.index != placements.front().index + i)
              return;
            for (ModelPart *part in modelEquipment.get().parts)
              if (part.alphaMode == 2)
                return;
            const auto &t = b.placement.transform;
            inputs.push_back({scene.front().model.get(), t.position - offset, t.rotation.y});
          }
          model = river_town::BuildBlock(inputs);
          if (!model)
            return;
          if (compact)
          {
            for (auto &b : placements)
              b.scenes[river_town::BuildingLod::distant].clear();
            stream->update(); // No frame has used these source buffers yet.
          }
        }
        result.push_back({model, Instance{offset}, true});
      }
    hlods             = std::move(result);
    members           = std::move(ids);
    if (run.sharePositions)
    {
      const auto started = loads ? Clock::now() : Clock::time_point{};
      blockPositionBytes = PreparePositions(hlods, geometrySets);
      if (loads)
        loads->blockPositionsMs =
            std::chrono::duration<double, std::milli>(Clock::now() - started).count();
    }
    const auto before = stream ? stream->snapshot().bytes : residentBytes;
    for (size_t i = 0; i < (run.separate ? hlods.size() : 1); ++i)
    {
      auto model = hlods[i].model.get();
      if (stream)
        stream->trackPermanent(model);
      else
        for (ModelPart *part in model.parts)
          for (auto resource : [part resourceFootprints])
            if (resident.insert(resource.identity).second)
              residentBytes += resource.bytes;
    }
    hlodBytes = (stream ? stream->snapshot().bytes : residentBytes) - before;
  }

  uint64_t groupedMask() const
  {
    uint64_t mask = 0;
    for (size_t i = 0; i < hlods.size(); ++i)
    {
      auto cell = std::span(buildings).subspan(i * cellSize, cellSize);
      // A baked block already includes every door. Mixed blocks need
      // individual submissions for both the color and shadow passes.
      const unsigned minimum = staticExterior ? river_town::BuildingLod::distant : 2;
      if (std::ranges::all_of(cell,
                              [minimum](const Building &b) { return b.lod.active >= minimum; }))
        mask |= uint64_t{1} << i;
    }
    return mask;
  }

  void prefetchExteriors(const alloy3d::CameraData &camera, const river_town::BuildingView &view)
  {
    if (simd_all(view.eye == view.predicted))
      return;
    for (const auto &b : buildings)
    {
      if (b.lod.active != b.lod.requested || (b.lod.active != 1 && b.lod.active != 2))
        continue;
      const auto hint = river_town::PredictExterior(
          camera, view, b.worldBounds, b.center(), b.radius, b.lod, b.state.canUseStaticExterior());
      if (hint.requested != b.lod.requested)
        stream->include(b.slot, hint); // Unranked, behind real requests in the same queue.
    }
  }

  size_t update(size_t frame, const std::optional<river_town::BuildingView> &view,
                const Building *entrance, size_t limit, bool prefetch)
  {
    // All submissions use one ordered Metal queue. Keep only superseded
    // patches until the last frame that submitted them has completed.
    retired[frame % 3].clear();
    using Lod          = river_town::BuildingLod;
    const auto whole   = compact ? groupedMask() : 0;
    uint64_t   restore = 0;
    auto       bit     = [&](const Building &b)
    { return uint64_t{1} << ((&b - buildings.data()) / cellSize); };
    for (const auto &b : buildings)
    {
      const bool hint =
          prefetch && view && b.lod.requested == Lod::distant && view->prefetchFar(b.worldBounds);
      if (whole && (whole & bit(b)))
      {
        if (b.lod.requested == Lod::distant && !hint)
          continue;
        restore |= bit(b);
      }
      if (view && b.lod.requested != b.lod.active)
        stream->include(b.slot, b.lod, view->priority(b.worldBounds, &b == entrance));
      else
        stream->include(b.slot, b.lod);
      // Unranked hints share the same queue and budget. Never change the
      // displayed level or supersede a visible request for the same asset.
      if (hint)
        stream->include(b.slot, Lod{});
    }
    // Opening one placement also needs an individual fallback for every
    // neighbour. Keep the baked block as the sole caster until all are ready.
    auto cell = [&](size_t i) { return std::span(buildings).subspan(i * cellSize, cellSize); };
    for (auto bits = restore; bits; bits &= bits - 1)
    {
      auto placements = cell(std::countr_zero(bits));
      // All fallbacks are prerequisites of the most urgent switch in
      // this cell. A purely speculative cell stays behind real requests.
      river_town::LoadPriority priority{3, 0};
      if (view)
        for (const auto &b : placements)
          if (b.lod.requested != Lod::distant)
            priority = std::min(priority, view->priority(b.worldBounds, &b == entrance));
      for (const auto &b : placements)
        stream->include(b.slot, Lod{Lod::distant, Lod::distant, true}, priority);
    }
    stream->update(limit);
    auto hold = whole;
    for (auto bits = restore; bits; bits &= bits - 1)
    {
      const auto i = std::countr_zero(bits);
      if (std::ranges::all_of(
              cell(i), [&](const Building &b) { return stream->ready(b.slot).test(Lod::Distant); }))
        hold &= ~(uint64_t{1} << i);
    }
    auto retire = [&](Building::Scene &scene)
    {
      if (frame && !scene.empty())
        retired[(frame - 1) % 3].push_back(std::move(scene));
      scene.clear();
    };
    size_t rebuilt = 0;
    for (auto &b : buildings)
    {
      if (hold && (hold & bit(b)))
        continue;
      const auto prior = b.lod.active;
      b.lod.handoff(stream->ready(b.slot), &b == entrance);
      if (prior != b.lod.active)
      {
        if (prior == Lod::distant)
          b.restoreEquipment(*stream);
        else if (b.lod.active == Lod::distant)
        {
          b.binding.reset();
          b.equipment.reset();
        }
        retire(b.scenes[prior]);
        b.assembleStreamed(*stream);
        ++rebuilt;
      }
    }
    if (compact)
    {
      const auto next = groupedMask();
      for (auto bits = whole ^ next; bits; bits &= bits - 1)
      {
        const auto i = std::countr_zero(bits);
        for (auto &b : cell(i))
          if (b.lod.active == Lod::distant)
          {
            if (next & (uint64_t{1} << i))
              retire(b.scenes[Lod::distant]);
            else
              b.assembleStreamed(*stream);
          }
      }
    }
    return rebuilt;
  }

  river_town::Passage passage(const Building &shop, river_town::VisitArea area, bool open,
                              const Stream::Snapshot &resources, size_t rebuilt) const
  {
    using namespace river_town;
    if (area == VisitArea::Overview && stream)
    {
      // The flight has left the streaming radius. Open or lit buildings
      // still need their individual far exterior, even at this distance.
      const auto &c = resources.cache;
      // A failed far mesh leaves the previous complete building in place.
      // Only the shop entrance can reject a visit, never this checkpoint.
      if (rebuilt || c.pending || c.evicted != resources.released ||
          c.resident + c.failed != stream->requestedCount())
        return Passage::Wait;
    }
    // A failed component on a neighbouring shop must not block this doorway.
    bool retired = true;
    bool failed  = stream && stream->failed(shop.slot, area == VisitArea::Approach ? 1 : 0);
    if (area == river_town::VisitArea::Bank)
    {
      // Only the checkpoint between laps waits for the entire block.
      failed = false;
      for (const auto &b : buildings)
      {
        Check(b.lod.requested == 2, "visit endpoint does not request the far exterior");
        retired &= b.lod.active == 2;
        failed |= stream && stream->failed(b.slot, 2);
      }
      const auto &c = resources.cache;
      retired &= !stream ||
                 (!c.pending && c.resident == 2 * assets.size() && c.evicted == resources.released);
    }
    return river_town::CheckPassage(area, shop.lod.active, open, failed, retired);
  }

  void submit(Harness &h, std::span<const Placement> base, uint64_t grouped, uint64_t visible) const
  {
    for (const auto &b : buildings)
    {
      if (b.lod.active == river_town::BuildingLod::distant)
        continue;
      const auto &t = b.placement.transform;
      [h.draw submitModelLights:b.equipment.get()
                       position:t.position
                       rotation:t.rotation
                          scale:t.scale];
    }
    size_t start = 0;
    for (const auto &b : buildings)
    {
      const auto &scene = b.scenes[b.lod.active];
      const auto  index = size_t(&b - buildings.data());
      const auto  cell  = index / cellSize;
      if (start != b.index)
      {
        const auto range = base.subspan(start, b.index - start);
        if (scenery.bounds.empty())
          Submit(h, range);
        else
        {
          const auto bit = uint64_t{1} << cell;
          if ((visible | scenery.casters) & bit)
            Submit(h,
                   range,
                   visible & bit,
                   scenery.casters & bit,
                   occlusion ? occlusion->hidden[cell] : 0);
        }
      }
      if (grouped && (grouped & (uint64_t{1} << cell)))
      {
        if (index % cellSize == 0)
          Submit(h,
                 {&hlods[cell], 1},
                 !occlusion || !(occlusion->hiddenBlocks & (uint64_t{1} << cell)));
        if (scene.size() == 2)
          Submit(h, {&scene.back(), 1});
      }
      else
        Submit(h, scene);
      start = b.index + 1;
    }
    Submit(h, base.subspan(start));
  }
};

// Re-render the exact camera samples and observed LODs, including repeated
// entrance frames and skipped interiors. No cache, waits or shadow reuse.
struct LodSample
{
  size_t      point;
  std::string levels;
};

std::vector<LodSample> LodReference(const Path &file, size_t points, size_t buildings, bool distant)
{
  std::ifstream input(file);
  Check(bool(input), "cannot read LOD reference");
  std::vector<LodSample> samples;
  while (input >> std::ws && !input.eof())
  {
    LodSample row;
    Check((input >> row.point >> row.levels) && row.point < points &&
              (samples.empty() || row.point >= samples.back().point) &&
              row.levels.size() == buildings &&
              row.levels.find_first_not_of(distant ? "0123" : "012") == std::string::npos,
          "invalid sample or building LOD");
    samples.push_back(std::move(row));
  }
  Check(!samples.empty() && input.eof(), "incomplete LOD reference");
  return samples;
}

// Compare the actual v1 equipment poses and emitters with the placement state.
using DoorAxes = std::map<std::string, simd_float3>;
simd_float3 DoorAxis(MetalModel *m, const std::string &door)
{
  simd_float4x4 pose;
  auto          name = [NSString stringWithUTF8String:(door + "_Leaf").c_str()];
  NSInteger     node = [m rigIndexForName:name];
  Check(node >= 0 && [m rigTransformAtIndex:node transform:&pose], "missing test door");
  return simd_normalize(pose.columns[0].xyz);
}

DoorAxes ClosedAxes(MetalModel *m, const river_town::BuildingState &building)
{
  DoorAxes closed;
  for (const auto &[key, door] : building.doors)
    closed[key] = DoorAxis(m, key);
  return closed;
}

size_t VerifyEquipment(MetalModel *m, const river_town::BuildingState &building,
                       const DoorAxes &closed)
{
  for (const auto &[key, door] : building.doors)
  {
    const float angle = door.fraction() * std::numbers::pi_v<float> / 2;
    Check(std::abs(simd_dot(closed.at(key), DoorAxis(m, key)) - std::cos(angle)) < .002f,
          "door position differs from requested state");
  }
  size_t lights = 0;
  for (const auto &link : [m lightSwitches])
  {
    bool on = building.lamps.at(link.name);
    lights += on;
    Check([m lightMultipliers][link.lightIndex] == float(on), "incorrect lamp multiplier");
    bool found = false;
    for (ModelPart *part in m.parts)
      if ([part materialName] == link.emitter)
      {
        found = true;
        Check((simd_length(part.emissive) > 0) == on, "incorrect lamp emission");
      }
    Check(found, "missing lamp emitter");
  }
  return lights;
}

void WriteLoads(const Path &path, const river_town::BuildingLoads &loads, size_t initialMetal,
                size_t finalMetal, Clock::time_point routeStart)
{
  auto rows   = [NSMutableArray arrayWithCapacity:loads.events.size()];
  auto starts = [NSMutableArray arrayWithCapacity:loads.events.size()];
  for (const auto &e : loads.events)
  {
    [rows addObject:@[ @(e.slot), [NSString stringWithUTF8String:e.name.c_str()], @(e.ms) ]];
    const auto offset = std::chrono::duration<double, std::milli>(e.start - routeStart).count();
    [starts addObject:@(offset)];
  }
  const auto [liveCount, live] = loads.liveTextures();
  const auto cache = alloy3d::metal::GetModelTextureCacheStats();
  auto report = @{
    @"events" : rows,
    @"start_ms" : starts,
    @"descriptions_ms" : @(loads.descriptionsMs),
    @"hlod_positions_ms" : @(loads.blockPositionsMs),
    @"peak_textures" : @(loads.peakCount),
    @"peak_texture_bytes" : @(loads.peakBytes),
    @"final_textures" : @(loads.count),
    @"final_texture_bytes" : @(loads.bytes),
    @"texture_cache_limit_bytes" : @(cache.limitBytes),
    @"created_textures" : @(cache.created - loads.initialCreated),
    @"live_textures" : @(liveCount),
    @"live_texture_bytes" : @(live),
    @"metal_before_bytes" : @(initialMetal),
    @"metal_after_bytes" : @(finalMetal)
  };
  auto output = [NSMutableDictionary dictionaryWithDictionary:report];
  if (loads.revisitStart != Clock::time_point{})
  {
    const auto dt = loads.revisitStart - routeStart;
    output[@"revisit_start_ms"] = @(std::chrono::duration<double, std::milli>(dt).count());
    output[@"revisit_created_textures"] = @(cache.created - loads.beforeRevisit);
  }
  auto data = [NSJSONSerialization dataWithJSONObject:output options:0 error:nil];
  Check([data writeToFile:[NSString stringWithUTF8String:path.c_str()]
                  options:NSDataWritingWithoutOverwriting
                    error:nil],
        "cannot write district load report");
}

// Isolate cache reuse from variable worker scheduling. Scenery remains resident
// across passes. Release each building GLB before the next one, including any
// autoreleased Metal objects. No active building keeps a texture alive.
void ReplayLoads(Harness &h, const BuildingRun &run)
{
  auto       plan   = ReadObject(run.replayLoads);
  auto       pack   = ReadObject(run.variants / "variants.json");
  const auto sets   = Number(pack[@"sets"]);
  NSArray   *passes = plan[@"passes"];
  Check([passes isKindOfClass:[NSArray class]] && passes.count &&
            [pack[@"id"] isEqual:plan[@"variant_id"]] && sets >= 2 && sets <= run.cells() &&
            sets == std::floor(sets) && run.cells() % size_t(sets) == 0,
        "invalid load replay or variant mismatch");
  std::vector<Path> folders{run.folder};
  for (const auto &[id, root] : run.additions)
    folders.push_back(root);
  river_town::BuildingLoads loads;
  for (NSArray *reads in passes)
    @autoreleasepool
    {
      Check([reads isKindOfClass:[NSArray class]] && reads.count, "empty load replay pass");
      loads.events.clear();
      const auto before = alloy3d::metal::GetModelTextureCacheStats();
      for (NSArray *event in reads)
        @autoreleasepool
        {
          Check([event isKindOfClass:[NSArray class]] && event.count == 2, "invalid load event");
          const auto  slot  = Number(event[0]);
          const auto  file  = river_town::Name(event[1]);
          const auto &names = river_town::BuildingLod::files;
          Check(slot >= 0 && slot < run.cells() * folders.size() && slot == std::floor(slot) &&
                    std::ranges::find(names, file) != names.end(),
                "invalid building component in load replay");
          const auto  set   = size_t(slot) / folders.size() % size_t(sets);
          const auto &base  = folders[size_t(slot) % folders.size()];
          const auto  root  = set ? run.variants / std::to_string(set) / base.filename() : base;
          const auto  start = Clock::now();
          auto        model = h.Load(root / file);
          loads.loaded(size_t(slot), file, start, model);
          Check(!model.textureLoadFailed, "missing or invalid replay texture");
          [model release];
        }
      const auto [count, bytes] = loads.liveTextures();
      const auto after          = alloy3d::metal::GetModelTextureCacheStats();
      auto       times          = [NSMutableArray arrayWithCapacity:loads.events.size()];
      for (const auto &event : loads.events)
        [times addObject:@(event.ms)];
      auto result = @{
        @"texture_cache_limit_bytes" : @(after.limitBytes),
        @"created_textures" : @(after.created - before.created),
        @"live_textures" : @(count),
        @"live_texture_bytes" : @(bytes),
        @"metal_bytes" : @(h.device.currentAllocatedSize),
        @"ms" : times
      };
      auto data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
      Check(data != nil, "could not serialize load replay");
      std::cout.write(static_cast<const char *>(data.bytes), data.length) << '\n';
    }
}

void ReplayBuilding(Harness &h, alloy3d::DirectionalShadow3D shadow, NSDictionary *town,
                    std::vector<Placement> &base, const BuildingRun &run)
{
  using namespace river_town;
  auto                                 state   = ReadEquipment(town);
  auto                                &spindle = state.at("spindle");
  std::optional<BuildingLoads>         loads;
  size_t                               initialMetal = 0;
  if (!run.loadReport.empty())
  {
    loads.emplace().events.reserve(2048);
    initialMetal = h.device.currentAllocatedSize;
  }
  const auto                           begin   = Clock::now();
  if (run.sharePositions)
    Check([h.draw setSharedPositionLibrary:h.library], "shared position pipeline unavailable");
  const size_t  sceneryPositionBytes = run.sharePositions ? PreparePositions(base) : 0;
  BuildingBlock block(h, town, base, run, state, loads ? &*loads : nullptr);
  if (run.district && !run.allPlacements)
    block.scenery.prepare(base, shadow);
  if (run.occlusion && !block.scenery.bounds.empty())
    block.occlusion = std::make_unique<DistrictOcclusion>(base, block.hlods);
  if (run.hlod && block.hlods.empty())
    std::cerr << "incompatible HLOD inputs, using individual buildings\n";
  const bool                           multiple = block.buildings.size() > 1;
  const bool                           tour     = run.visit && multiple;
  const bool                           allBuildings = tour && run.additions.size() == 3;
  const size_t stopCount = run.district ? DistrictStops : allBuildings ? Shops.size() : ThreeShopCount;
  std::array<Building *, DistrictStops> stops{};
  std::array<DoorAxes, DistrictStops>   closed;
  stops[0]         = &block.buildings[block.spindle];
  auto          ms = [](auto dt) { return std::chrono::duration<double, std::milli>(dt).count(); };
  const double  initMs     = ms(Clock::now() - begin);
  const auto    firstFrame = std::make_shared<std::atomic<double>>(0);
  auto          lastCommit = begin;
  NSDictionary *items  = town[@"equipment"][[NSString stringWithUTF8String:spindle.asset.c_str()]];
  NSDictionary *walk   = ReadObject(run.folder / "walk.json");
  NSArray      *frames = walk[@"frames"];
  Check(Number(walk[@"version"]) == 1 && [walk[@"unit"] isEqual:@"m"] &&
            [walk[@"up"] isEqual:@"+Y"] && [walk[@"placement"] isEqual:@"spindle"] &&
            [walk[@"equipment"] isEqual:@"Door_01"] &&
            [walk[@"clip"] isEqual:items[@"Door_01"][@"clip"]] &&
            [frames isKindOfClass:[NSArray class]],
        "invalid spindle walk");
  auto m = stops[0]->equipment.get();
  // A tour may visit another shop first. Apply spindle's initial switches
  // before submitting any frame, including when streaming the equipment.
  if (!run.grid || (run.district && !run.stream))
  {
    Check([m setAnimationName:walk[@"clip"]], "missing walk clip");
    stops[0]->binding->sync(spindle);
  }
  const float duration = run.district ? DoorDuration : run.grid ? 0.f : [m currentAnimationDuration];
  std::vector<WalkPoint> points;
  VisitMarkers           markers;
  if (tour)
  {
    Check(block.buildings.size() == (run.district ? run.cells() * Shops.size() : stopCount),
          "unexpected v1 visit count");
    for (size_t k = 0; k < stopCount; ++k)
    {
      const auto &stop    = Shops[k % Shops.size()];
      const auto  cell    = k / Shops.size();
      auto       &initial = state.at((cell ? std::to_string(cell) + "." : "") + std::string(stop.id));
      auto it = std::ranges::find_if(block.buildings,
                                     [&](const Building &b) { return &b.state == &initial; });
      Check(it != block.buildings.end() &&
                simd_distance(it->placement.transform.position, stop.origin + run.offset(cell)) < .001f &&
                std::abs(it->placement.transform.rotation.y - stop.yaw) < .0001f,
            "unexpected shop placement on visit route");
      auto model = it->equipment.get();
      Check(std::ranges::none_of(initial.doors,
                                 [](const auto &d) { return d.second.targetOpen(); }) &&
                !it->mainLamp() &&
                [it->definitions[@"Door_01"][@"clip"] isEqual:walk[@"clip"]] &&
                (!model || ([model setAnimationName:walk[@"clip"]] &&
                            std::abs([model currentAnimationDuration] - duration) < 1e-5f)),
            "incompatible shop door or initial state");
      stops[k] = &*it;
    }
  }
  else if (run.grid)
    points = GridWalk();
  else if (run.bank)
    points = BankWalk();
  else
    for (NSDictionary *f in frames)
    {
      Check([f isKindOfClass:[NSDictionary class]], "invalid walk point");
      const float time = Number(f[@"door_time_s"]);
      Check(time >= 0 && time < duration, "invalid walk door time");
      if (run.visit)
      {
        id   stop = f[@"stop"];
        auto mark = [&](size_t &index)
        {
          Check(index == 0 && !points.empty(), "duplicate or misplaced visit marker");
          index = points.size();
        };
        if ([stop isEqual:@"spindle.WalkOrigin"])
          mark([f[@"leg"] isEqual:@"return"] ? markers.exit : markers.origin);
        else if ([stop isEqual:@"door_half"])
          mark(markers.half);
        else if ([stop isEqual:@"door_open"])
          mark(markers.open);
      }
      points.push_back({Number(f[@"time_s"]),
                        Vector(f[@"eye"]),
                        Vector(f[@"target"]),
                        run.holdHalf ? duration * .5f : time});
    }
  auto                   path = run.district ? DistrictWalk(duration, run.hz, run.grid, run.sweeps)
                                : tour       ? ShopWalk(duration, run.hz, allBuildings)
                                : run.visit  ? VisitWalk(points, markers, duration, run.hz)
                                             : Resample(points, run.hz);
  std::vector<LodSample> reference;
  if (!run.reference.empty())
    reference = LodReference(
        run.reference, path.size(), block.buildings.size(), run.distant != DistantEquipment::Live);
  if (!run.capture.empty())
  {
    // A complete 120 Hz trace would write nearly 1.5 TB of raw BGRA. A
    // selection must fit in the space of one ordinary unresampled visit.
    if (run.district && run.hz)
      Check(reference.size() <= DistrictWalk(duration, 0, run.grid).size(),
            "select fewer district snapshots from the LOD trace");
    Check(std::filesystem::create_directory(run.capture), "snapshot directory already exists");
  }
  shadow.mode = run.redraw ? alloy3d::DirectionalShadowMode3D::WorldSpace
                           : alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
  [h.draw setDirectionalShadow:shadow];
  struct Sample
  {
    unsigned                        level;
    unsigned                        requested;
    Passage                         passage;
    bool                            targetOpen, lamp;
    float                           doorTime;
    std::array<float, DistrictStops> doors;
    std::array<bool, DistrictStops>  lamps;
    size_t                          readyParts, point;
    std::string                     levels, requests;
    size_t                          buildingTriangles;
    uint64_t                        grouped, visible;
    size_t                          rebuilt, limit;
    BuildingStream::Snapshot        resources;
    size_t                          triangles, levelBytes;
    double                          streamMs, interval;
    size_t                          draws, shadows, shadowBytes;
    bool                            reused;
    float                           height;
    double                          update, submit, encode, cpu;
    double                          cpuBegin, commitBegin, commitEnd;
    double                           occlusionMs;
    size_t                           hidden, hiddenBlocks, occlusionBytes;
    size_t                           positionDraws;
  } samples[3]{};
  DelayedParts delayed;
  IntegrationBudget budget;
  std::cout
      << "frame,time_s,door_s,lamp,level,height,triangles,level_bytes,resident_bytes,"
         "draws,shadow_draws,reused,update_ms,submit_ms,encode_ms,gpu_ms,pixel_hash,shadow_bytes";
  if (run.visit)
    std::cout << ",visit,area,passage,door_target_open";
  if (tour)
    std::cout << ",sample,visit_shop,shop_doors,shop_lamps";
  if (run.partDelay)
    std::cout << ",requested_level,sim_ready_parts";
  if (run.stream)
    std::cout
        << ",requested_level,resident,pending,failed,loaded,evicted,discarded,released,stream_ms";
  if (run.stream && run.verify)
    std::cout << ",live_buffers";
  if (multiple)
  {
    std::cout << ",building_levels,rebuilt,building_triangles";
    if (!tour)
      std::cout << ",sample";
    if (run.stream)
      std::cout << ",requested_levels";
  }
  if (run.hlod)
    std::cout << ",hlod,hlod_parts,hlod_bytes,hlod_members";
  if (run.grid)
    std::cout << ",blocks,asset_sets,hlod_mask";
  if (run.district)
    std::cout << ",visit_cell,placements,cpu_ms,gpu_interval_ms,peak_rss_bytes,"
                 "scenery_color_cells,scenery_shadow_cells,scenery_submitted_cells";
  if (run.occlusion)
    std::cout << ",occlusion_ms,hidden_placements,hidden_hlods,occlusion_bytes";
  if (run.sharePositions)
    std::cout << ",shared_position_draws,scenery_position_bytes,hlod_position_bytes";
  if (!block.variantID.empty())
    std::cout << ",variant_id";
  if (run.pace)
    std::cout << ",pace_hz";
  if (run.adaptive)
    std::cout << ",integration_limit";
  if (run.loadStats && run.stream && block.staticExterior)
    std::cout << ",first_equipment_ms,first_far_ms";
  if (run.loadStats || run.stream)
    std::cout << ",init_ms,first_frame_ms,commit_interval_ms";
  if (run.timeline)
  {
    if (run.pace)
      std::cout << ",target_ms";
    std::cout << ",origin_s,cpu_begin_ms,commit_begin_ms,commit_end_ms,kernel_begin_ms,"
                 "kernel_end_ms,gpu_begin_ms,gpu_end_ms,collect_begin_ms,collect_end_ms";
  }
  std::cout << '\n';
  double origin = 0, previousEnd = 0;
  auto   collect = [&](size_t i)
  {
    const size_t slot         = i % 3;
    auto         cmd          = h.commands[slot];
    const double collectBegin = run.timeline ? HostSeconds() : 0;
    [cmd waitUntilCompleted];
    const double collectEnd = run.timeline ? HostSeconds() : 0;
    Check(cmd.status == MTLCommandBufferStatusCompleted, "building GPU command failed");
    const auto &s     = samples[slot];
    const auto &point = path[s.point];
    std::cout << i << ',' << point.time << ',' << s.doorTime << ',' << s.lamp << ',' << s.level
              << ',' << s.height << ',' << s.triangles << ',' << s.levelBytes << ','
              << s.resources.bytes << ',' << s.draws << ',' << s.shadows << ',' << s.reused << ','
              << s.update << ',' << s.submit << ',' << s.encode << ',';
    if (cmd.GPUStartTime > 0 && cmd.GPUEndTime > cmd.GPUStartTime)
    {
      budget.gpuMs = 1000 * (cmd.GPUEndTime - cmd.GPUStartTime);
      std::cout << budget.gpuMs;
    }
    std::cout << ',';
    if (run.verify)
    {
      uint64_t hash = 14695981039346656037ULL;
      const auto pixels = h.Read(slot);
      if (!run.capture.empty())
      {
        std::ofstream image(run.capture / (std::to_string(i) + ".bgra"), std::ios::binary);
        image.write(reinterpret_cast<const char *>(pixels.data()),
                    pixels.size() * sizeof(uint32_t));
        image.close();
        Check(bool(image), "cannot write building snapshot");
      }
      for (auto pixel : pixels)
        hash = (hash ^ pixel) * 1099511628211ULL;
      std::cout << hash;
    }
    std::cout << ',' << s.shadowBytes;
    if (run.visit)
    {
      constexpr const char *areas[]   = {"street",
                                         "entrance",
                                         "inside",
                                         "exit",
                                         "bank",
                                         "approach",
                                         "overview",
                                         "flight",
                                         "sweep"};
      constexpr const char *actions[] = {"advance", "wait", "blocked"};
      std::cout << ',' << point.visit << ',' << areas[size_t(point.area)] << ','
                << actions[size_t(s.passage)] << ',' << s.targetOpen;
    }
    if (tour)
    {
      std::cout << ',' << s.point << ',' << Shops[point.shop].id;
      for (size_t k = 0; k < stopCount; ++k)
        std::cout << (k ? '|' : ',') << s.doors[k];
      std::cout << ',';
      for (size_t k = 0; k < stopCount; ++k)
        std::cout << s.lamps[k];
    }
    if (run.partDelay)
      std::cout << ',' << s.requested << ',' << s.readyParts;
    if (run.stream)
    {
      const auto &c = s.resources.cache;
      std::cout << ',' << s.requested << ',' << c.resident << ',' << c.pending << ',' << c.failed
                << ',' << c.loaded << ',' << c.evicted << ',' << c.discarded << ','
                << s.resources.released << ',' << s.streamMs;
      if (run.verify)
        std::cout << ',' << s.resources.buffers;
    }
    if (multiple)
    {
      std::cout << ',' << s.levels << ',' << s.rebuilt << ',' << s.buildingTriangles;
      if (!tour)
        std::cout << ',' << s.point;
      if (run.stream)
        std::cout << ',' << s.requests;
    }
    if (run.hlod)
      std::cout << ',' << std::popcount(s.grouped) << ','
                << (block.hlods.empty() ? 0 : block.hlods.front().model.get().parts.count) << ','
                << block.hlodBytes << ',' << block.members;
    if (run.grid)
      std::cout << ',' << run.cells() << ',' << (run.separate ? run.cells() : 1) << ','
                << s.grouped;
    if (run.district)
    {
      std::cout << ',' << point.cell << ',' << base.size() << ',' << s.cpu << ',';
      // The queue is ordered. Only subtract adjacent valid Metal timestamps.
      const double end = cmd.GPUEndTime;
      if (previousEnd > 0 && end >= previousEnd)
        std::cout << 1000 * (end - previousEnd);
      previousEnd = end;
      std::cout << ',';
      if (s.point + 1 == path.size() && s.passage == Passage::Advance)
      {
        rusage usage{};
        if (getrusage(RUSAGE_SELF, &usage) == 0)
          std::cout << usage.ru_maxrss;
      }
      auto count = [&](uint64_t mask)
      { return block.scenery.bounds.empty() ? run.cells() : std::popcount(mask); };
      std::cout << ',' << count(s.visible) << ',' << count(block.scenery.casters) << ','
                << count(s.visible | block.scenery.casters);
    }
    if (run.occlusion)
      std::cout << ',' << s.occlusionMs << ',' << s.hidden << ',' << s.hiddenBlocks << ','
                << s.occlusionBytes;
    if (run.sharePositions)
      std::cout << ',' << s.positionDraws << ',' << sceneryPositionBytes << ','
                << block.blockPositionBytes;
    if (!block.variantID.empty())
      std::cout << ',' << block.variantID;
    if (run.pace)
      std::cout << ',' << run.hz;
    if (run.adaptive)
      std::cout << ',' << s.limit;
    if (run.loadStats && run.stream && block.staticExterior)
      std::cout << ',' << s.resources.equipmentMs << ',' << s.resources.farMs;
    if (run.loadStats || run.stream)
    {
      if (i == 0)
        std::cout << ',' << initMs << ',' << firstFrame->load() << ',';
      else
        std::cout << ",,," << s.interval;
    }
    if (run.timeline)
    {
      // Read timestamps on ordinary slot reuse. The kernel and GPU can begin
      // before commit returns. Preserve their actual order and missing data.
      const auto precision = std::cout.precision(15);
      if (run.pace)
        std::cout << ',' << point.time * 1000.;
      std::cout << ',';
      if (!i)
        std::cout << origin;
      for (double stamp : {s.cpuBegin,
                           s.commitBegin,
                           s.commitEnd,
                           cmd.kernelStartTime,
                           cmd.kernelEndTime,
                           cmd.GPUStartTime,
                           cmd.GPUEndTime,
                           collectBegin,
                           collectEnd})
      {
        std::cout << ',';
        if (stamp > 0)
          std::cout << (stamp - origin) * 1000;
      }
      std::cout.precision(precision);
    }
    std::cout << '\n';
  };
  ReplayTimer timer(run.pace);
  size_t      point = 0, framesDrawn = 0;
  auto        waitingSince = Clock::now();
  const auto  routeStart   = waitingSince;
  if (run.timeline)
    origin = HostSeconds();
  const size_t length = reference.empty() ? path.size() : reference.size();
  for (; point < length; ++framesDrawn)
    @autoreleasepool
    {
      const size_t i = framesDrawn;
      if (i >= 3)
        collect(i - 3);
      const auto slot      = i % 3;
      auto      &s         = samples[slot];
      s.point              = reference.empty() ? point : reference[point].point;
      const auto &p        = path[s.point];
      if (loads && p.area == VisitArea::Sweep && p.visit == 2 &&
          loads->revisitStart == Clock::time_point{})
      {
        // The preceding overview drained the building stream. Do not touch
        // the worker's event vector until it has been joined.
        loads->revisitStart  = Clock::now();
        loads->beforeRevisit = alloy3d::metal::GetModelTextureCacheStats().created;
      }
      const auto &previous = samples[(i + 2) % 3];
      // For latency diagnostics only. No display sync or dropped samples.
      auto frameStart = lastCommit;
      if (run.pace)
      {
        const auto scheduled = routeStart + std::chrono::duration_cast<Clock::duration>(
                                                std::chrono::duration<double>(p.time));
        timer.waitUntil(scheduled);
        frameStart = std::max(frameStart, scheduled);
      }
      const auto cpuStart = run.district ? Clock::now() : Clock::time_point{};
      if (run.timeline)
        s.cpuBegin = HostSeconds();
      h.Begin(slot);
      auto       camera   = MakeCamera(p.eye, p.target, run.district ? 1600 : run.grid ? 650 : 350);
      const auto start    = Clock::now();
      auto      &building = *stops[p.cell * Shops.size() + p.shop];
      auto      &lod      = building.lod;
      auto      &shop     = building.state;
      for (auto &b : block.buildings)
      {
        const float height =
            b.request(camera, p.eye, &b == &building && NeedsInterior(p.area), run);
        if (&b == &building)
          s.height = height;
      }
      s.rebuilt = 0;
      if (run.stream)
      {
        const auto streamStart = Clock::now();
        std::optional<BuildingView> view;
        if (run.prioritize)
          view.emplace(camera, p, path[s.point ? s.point - 1 : 0]);
        if (run.district && view)
          block.prefetchExteriors(camera, *view);
        s.limit   = run.adaptive ? budget.limit(ms(streamStart - frameStart)) : 1;
        const bool atDoor = NeedsInterior(p.area) || p.area == VisitArea::Approach;
        s.rebuilt = block.update(i, view, atDoor ? &building : nullptr, s.limit, run.prefetch);
        s.resources            = block.stream->snapshot();
        s.requested            = lod.requested;
        s.streamMs             = ms(Clock::now() - streamStart);
      }
      else if (run.partDelay)
      {
        delayed.update(lod, i, run.partDelay);
        s.requested  = lod.requested;
        s.readyParts = delayed.ready.count();
      }
      else
        for (auto &b : block.buildings)
          b.lod.active = run.level < 0 ? b.lod.requested : unsigned(run.level);
      if (!reference.empty())
        for (size_t k = 0; k < block.buildings.size(); ++k)
          block.buildings[k].lod.active = reference[point].levels[k] - '0';
      if (multiple)
      {
        s.levels.clear();
        s.requests.clear();
        s.buildingTriangles = 0;
        for (const auto &b : block.buildings)
        {
          s.levels.push_back(char('0' + b.lod.active));
          s.buildingTriangles += b.triangles[b.lod.active];
          if (run.stream)
            s.requests.push_back(char('0' + b.lod.requested));
        }
      }
      // Follow the displayed levels, including asynchronous waits. This
      // changes the shadow casters only on an existing LOD transition.
      s.grouped    = block.groupedMask();
      s.level      = lod.active;
      s.triangles  = building.triangles[s.level];
      s.levelBytes = building.levelBytes[s.level];
      if (!run.stream)
        s.resources.bytes = block.residentBytes;
      const bool  moved = building.applyDoor(p.doorTime, run.visit, duration, block.lights);
      const auto &door  = shop.doors.at("Door_01");
      s.doorTime        = building.doorTime;
      s.lamp            = building.mainLamp();
      s.targetOpen      = door.targetOpen();
      s.passage         = Passage::Advance;
      if (run.visit && reference.empty() && !(run.district && p.area == VisitArea::Bank))
      {
        const bool open = s.targetOpen && door.fraction() * duration >= duration - .0011f;
        s.passage       = block.passage(building, p.area, open, s.resources, s.rebuilt);
      }
      if (tour)
        for (size_t k = 0; k < stopCount; ++k)
        {
          s.doors[k] = stops[k]->doorTime;
          s.lamps[k] = stops[k]->mainLamp();
          if (stops[k]->lod.active == BuildingLod::distant)
            Check(stops[k]->state.canUseStaticExterior(), "static exterior hides live equipment");
          if (run.verify && stops[k]->equipment)
          {
            if (closed[k].empty())
              closed[k] = ClosedAxes(stops[k]->equipment.get(), stops[k]->state);
            VerifyEquipment(stops[k]->equipment.get(), stops[k]->state, closed[k]);
          }
        }
      s.visible = block.scenery.bounds.empty() ? 0 : block.scenery.visible(camera);
      if (block.occlusion)
      {
        const auto started = Clock::now();
        s.hidden =
            block.occlusion->update(block.buildings, block.scenery, camera, s.grouped, s.visible);
        s.hiddenBlocks   = std::popcount(block.occlusion->hiddenBlocks);
        s.occlusionBytes = block.occlusion->bytes();
        s.occlusionMs    = ms(Clock::now() - started);
      }
      const auto updated = Clock::now();
      block.submit(h, base, s.grouped, s.visible);
      if (run.split)
        [h.draw setDynamicShadowModel:m];
      const auto queued = Clock::now();
      h.Encode(slot, camera);
      const auto encoded = Clock::now();
      if ((run.stream || run.loadStats) && !i)
        [h.commands[slot] addCompletedHandler:^(id<MTLCommandBuffer>) {
          firstFrame->store(ms(Clock::now() - begin));
        }];
      if (run.timeline)
        s.commitBegin = HostSeconds();
      [h.commands[slot] commit];
      if (run.timeline)
        s.commitEnd = HostSeconds();
      if (run.stream || run.loadStats)
      {
        const auto committed = Clock::now();
        if (run.district)
          s.cpu = ms(committed - cpuStart);
        if (run.adaptive)
          budget.record(ms(committed - start),
                        s.streamMs,
                        i ? s.resources.cache.loaded - previous.resources.cache.loaded : 0);
        s.interval           = ms(committed - lastCommit);
        lastCommit           = committed;
      }
      s.update      = ms(updated - start);
      s.submit      = ms(queued - updated);
      s.encode      = ms(encoded - queued);
      s.draws       = [h.draw modelDrawCallCount];
      if (run.sharePositions)
        s.positionDraws = [h.draw sharedPositionDrawCallCount];
      s.shadows     = [h.draw shadowDrawCallCount];
      s.shadowBytes = [h.draw memoryStats].shadowMapBytes;
      s.reused      = [h.draw lightStats].directionalShadowReused;
      if (run.verify)
      {
        // Only the preloaded shared reference reuses the exact same
        // equipment instance across the 2/3 boundary.
        auto sameCaster = [&](char a, char b)
        {
          return a == b ||
                 (!run.stream && run.distant == DistantEquipment::Shared && a >= '2' && b >= '2');
        };
        const bool changed = i == 0 || moved ||
                             (multiple ? !std::ranges::equal(previous.levels, s.levels, sameCaster)
                                       : previous.level != s.level);
        Check(s.reused == (!run.redraw && !changed) && s.reused == (s.shadows == 0),
              "incorrect building shadow invalidation");
      }
      Check([h.draw lightStats].submitted == block.lights,
            "lost building lamp");
      if (s.passage == Passage::Blocked)
      {
        // A failed load is terminal for this attempt, not permission to enter.
        if (p.area == VisitArea::Approach)
        {
          // No equipment to animate. Resume beyond this shop's door actions.
          do
            ++point;
          while (point < path.size() &&
                 (NeedsInterior(path[point].area) || path[point].doorTime >= 0));
          waitingSince = Clock::now();
        }
        else if (tour && p.area == VisitArea::Entrance)
        {
          // Resume outside at the next street action, without crossing the door.
          do
            ++point;
          while (point < path.size() && NeedsInterior(path[point].area));
          waitingSince = Clock::now();
        }
        else
          point = path.size();
        continue;
      }
      if (s.passage == Passage::Wait)
      {
        if (run.stream)
          Check(Clock::now() - waitingSince < std::chrono::seconds(10), "visit wait timed out");
        continue;
      }
      // Verification only. Keep rendering the same point until integration and
      // retirement complete, rather than assuming a particular worker latency.
      if (run.settle)
      {
        const auto &c = s.resources.cache;
        if (c.pending || c.evicted != s.resources.released || s.rebuilt ||
            c.resident + c.failed != block.stream->requestedCount())
        {
          Check(Clock::now() - waitingSince < std::chrono::seconds(10),
                "building failed to settle");
          continue;
        }
      }
      if (run.settle || (run.visit && run.stream))
        waitingSince = Clock::now();
      ++point;
    }
  for (size_t i = framesDrawn > 3 ? framesDrawn - 3 : 0; i < framesDrawn; ++i)
    collect(i);
  if (loads)
  {
    // Cancelled requests can complete after pending drops to zero.
    // Join the loader before reading its events or enumerating weak textures.
    block.stream.reset();
    WriteLoads(run.loadReport, *loads, initialMetal, h.device.currentAllocatedSize, routeStart);
  }
}

void Measure(Harness &h, const std::vector<Placement> &scene, const Options &opt, NSString *name,
             NSArray *view)
{
  auto                camera = Camera(view);
  constexpr unsigned  warmup = 10;
  const unsigned      total  = warmup + opt.frames;
  std::vector<double> submit, encode, gpu;
  unsigned            reused  = 0;
  auto                collect = [&](unsigned frame)
  {
    auto cmd = h.commands[frame % 3];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "town GPU command failed");
    if (frame >= warmup && cmd.GPUStartTime > 0 && cmd.GPUEndTime > cmd.GPUStartTime)
      gpu.push_back((cmd.GPUEndTime - cmd.GPUStartTime) * 1000);
  };
  for (unsigned frame = 0; frame < total; ++frame)
    @autoreleasepool
    {
      if (frame >= 3)
        collect(frame - 3);
      auto slot = frame % 3;
      h.Begin(slot);
      const auto start = Clock::now();
      Submit(h, scene);
      const auto queued = Clock::now();
      h.Encode(slot, camera);
      const auto encoded = Clock::now();
      [h.commands[slot] commit];
      if (frame >= warmup)
      {
        reused += [h.draw lightStats].directionalShadowReused;
        submit.push_back(std::chrono::duration<double, std::milli>(queued - start).count());
        encode.push_back(std::chrono::duration<double, std::milli>(encoded - queued).count());
      }
    }
  for (unsigned frame = total - 3; frame < total; ++frame)
    collect(frame);
  const auto pixels = h.Read((total - 1) % 3);
  Check(std::any_of(pixels.begin(), pixels.end(), [&](auto v) { return v != pixels.front(); }),
        "flat image");
  if (!opt.capture.empty())
  {
    auto path = opt.capture / (std::string(name.UTF8String) + ".bgra");
    Check(!std::filesystem::exists(path), "duplicate view filename");
    std::ofstream image(path, std::ios::binary);
    image.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * sizeof(uint32_t));
    image.close();
    Check(bool(image), "cannot write town snapshot");
  }
  uint64_t hash = 14695981039346656037ULL;
  for (auto pixel : pixels)
    hash = (hash ^ pixel) * 1099511628211ULL;
  auto median = [](auto &values)
  {
    std::sort(values.begin(), values.end());
    return (values[(values.size() - 1) / 2] + values[values.size() / 2]) / 2;
  };
  std::cout << (opt.merged.empty() ? "split" : "merged") << ',' << name.UTF8String << ','
            << opt.cull << ',' << opt.shadows << ',' << scene.size() << ',' <<
      [h.draw modelDrawCallCount] << ',' << [h.draw shadowDrawCallCount] << ',' << opt.frames << ','
            << median(submit) << ',' << median(encode) << ',' << gpu.size() << ',';
  if (!gpu.empty())
    std::cout << median(gpu);
  std::cout << ',' << hash << ',' << reused << ',' << [h.draw memoryStats].shadowMapBytes << '\n';
}

// Use one set of MetalModel objects throughout. Reloading identical meshes at
// each transition would hide missed invalidations behind new geometry IDs.
void ReplayCargo(Harness &h, alloy3d::DirectionalShadow3D shadow, const Path &root,
                 NSDictionary *town, const std::vector<Placement> &a)
{
  using Mode     = alloy3d::DirectionalShadowMode3D;
  NSArray *items = town[@"placements"];
  auto     index = [&](NSString *name)
  {
    NSUInteger found = NSNotFound;
    for (NSUInteger i = 0; i < items.count; ++i)
      if ([items[i][@"id"] isEqual:name])
      {
        Check(found == NSNotFound, "duplicate replay ID");
        found = i;
      }
    Check(found != NSNotFound, "expected town_a.json with cargo and spindle placements");
    return found;
  };
  const auto moving = index(@"cargo_moving"), fixed = index(@"cargo_fixed");
  Check(a[moving].model == a[fixed].model && a[moving].shadow && a[fixed].shadow,
        "expected two shadow casters sharing one crate");
  NSDictionary *next      = ReadTown(root / "town_b.json");
  NSDictionary *removed   = ReadTown(root / "town_removed.json");
  NSArray      *nextItems = next[@"placements"];
  Check([nextItems isKindOfClass:[NSArray class]] && nextItems.count == items.count,
        "invalid cargo B placements");
  NSDictionary *moved = nextItems[moving];
  Check([moved isKindOfClass:[NSDictionary class]], "invalid moving crate");
  NSMutableArray      *expected = [[items mutableCopy] autorelease];
  NSMutableDictionary *crate    = [[items[moving] mutableCopy] autorelease];
  crate[@"position"]            = moved[@"position"];
  expected[moving]              = crate;
  Check([expected isEqual:nextItems] && ![items isEqual:nextItems],
        "only cargo position may change");
  [expected removeObjectAtIndex:moving];
  Check([expected isEqual:removed[@"placements"]], "expected only moving crate removed");
  NSDictionary *views = town[@"views"];
  Check([views isEqual:next[@"views"]] && [views isEqual:removed[@"views"]], "cargo views differ");

  auto b = a, absent = a;
  b[moving].transform.position = Vector(moved[@"position"]);
  absent.erase(absent.begin() + moving);
  auto shop = a[index(@"spindle")].model.get();
  Check([shop setAnimationName:@"Door_01_Open"], "missing shop door clip");
  struct Step
  {
    NSString                     *view;
    const char                   *name;
    const std::vector<Placement> *scene;
    float                         doorTime;
    bool                          refresh;
  };
  const Step steps[] = {{@"cargo", "A", &a, 0, true},
                        {@"cargo", "B", &b, 0, true},
                        {@"cargo", "removed", &absent, 0, true},
                        {@"cargo", "A", &a, 0, true},
                        {@"cargo_edge", "A", &a, 0, false},
                        {@"cargo_edge", "B", &b, 0, true},
                        {@"cargo_edge", "removed", &absent, 0, true},
                        {@"cargo_edge", "A", &a, 0, true},
                        {@"bank", "A", &a, 0, false},
                        {@"square", "A", &a, 0, false},
                        {@"shop", "A", &a, 0, false},
                        {@"bank", "A", &a, 0, false},
                        {@"entrance", "closed", &a, 0, false},
                        {@"entrance", "half", &a, .45f, true},
                        {@"entrance", "open", &a, .899f, true},
                        {@"across", "open", &a, .899f, false},
                        {@"across", "closed", &a, 0, true}};
  shadow.mode        = Mode::WorldSpace;
  [h.draw setDirectionalShadow:shadow];
  std::map<std::string, Pixels> references;
  std::vector<const Pixels *>   expectedFrames;
  for (const auto &step : steps)
  {
    [shop setAnimationTime:step.doorTime];
    auto camera               = Camera(views[step.view]);
    auto pixels               = h.Run(camera, [&] { Submit(h, *step.scene); });
    auto key                  = std::string(step.view.UTF8String) + "/" + step.name;
    const auto [it, inserted] = references.try_emplace(key, std::move(pixels));
    Check(inserted || it->second == pixels, "reference image changed on repeat visit");
    expectedFrames.push_back(&it->second);
  }
  // A broken input where the moving box has no visible shadow cannot validate caching.
  auto noCast           = b;
  noCast[moving].shadow = false;
  auto        edge      = Camera(views[@"cargo_edge"]);
  auto        control   = h.Run(edge, [&] { Submit(h, noCast); });
  const auto &edgeB     = references.at("cargo_edge/B");
  Check(control == references.at("cargo_edge/removed") && control != edgeB,
        "expected only the off-screen box shadow to be visible at cargo_edge");
  size_t shadowPixels = 0;
  for (size_t i = 0; i < control.size(); ++i)
    shadowPixels += control[i] != edgeB[i];
  std::cerr << "cargo_edge: " << shadowPixels << " shadow-only pixels\n";
  Check(references.at("cargo/A") != references.at("cargo/B") &&
            references.at("cargo/A") != references.at("cargo/removed") &&
            references.at("cargo/B") != references.at("cargo/removed"),
        "cargo transitions lack contrast");
  Check(references.at("entrance/closed") != references.at("entrance/open") &&
            references.at("across/open") != references.at("across/closed"),
        "door transitions lack contrast");

  shadow.mode = Mode::CachedWorldSpace;
  [h.draw setDirectionalShadow:shadow];
  constexpr unsigned hold = 6, total = hold * std::size(steps);
  auto               compare = [&](unsigned frame)
  {
    if (h.Read(frame % 3) != *expectedFrames[frame / hold])
      throw std::runtime_error("stale shadow or changed pixels at frame " + std::to_string(frame));
  };
  std::cout << "frame,view,state,shadow_draws,reused\n";
  for (unsigned frame = 0; frame < total; ++frame)
    @autoreleasepool
    {
      if (frame >= 3)
        compare(frame - 3);
      const auto &step = steps[frame / hold];
      const auto  slot = frame % 3;
      h.Begin(slot);
      if (frame % hold == 0)
        [shop setAnimationTime:step.doorTime];
      auto camera = Camera(views[step.view]);
      Submit(h, *step.scene);
      h.Encode(slot, camera);
      [h.commands[slot] commit];
      const bool reused = [h.draw lightStats].directionalShadowReused;
      const auto calls  = [h.draw shadowDrawCallCount];
      if (reused != (!step.refresh || frame % hold != 0) || reused != (calls == 0))
        throw std::runtime_error("unexpected shadow update at frame " + std::to_string(frame));
      std::cout << frame << ',' << step.view.UTF8String << ',' << step.name << ',' << calls << ','
                << reused << '\n';
    }
  for (unsigned frame = total - 3; frame < total; ++frame)
    compare(frame);
}

// Independent of streaming policy: drop every resident model, keep only the
// logical equipment state and the v1 manifest, then load a new scene.
void ReplayEquipment(Harness &h, alloy3d::DirectionalShadow3D shadow, const Path &root,
                     NSDictionary *town, std::vector<Placement> &scene)
{
  using namespace river_town;
  auto                                    state       = ReadEquipment(town);
  NSArray                                *items       = town[@"placements"];
  NSDictionary                           *definitions = town[@"equipment"], *views = town[@"views"];
  std::map<std::string, size_t>           index;
  std::map<std::string, EquipmentBinding> bindings;
  auto model  = [&](const std::string &id) { return scene.at(index.at(id)).model.get(); };
  auto attach = [&]
  {
    for (size_t i = 0; i < scene.size(); ++i)
    {
      NSDictionary *p  = items[i];
      auto          id = Name(p[@"id"]);
      if (!state.contains(id))
        continue;
      const auto &building = state.at(id);
      Check(building.asset == Name(p[@"asset"]), "equipment placement changed asset");
      auto &asset = scene[i].model;
      // Do not change the shared template or the state of another placement.
      asset = Model([asset.get() newInstance], [](MetalModel *m) { [m release]; });
      index.emplace(id, i);
      bindings.try_emplace(id, asset, definitions[p[@"asset"]], building);
    }
    Check(bindings.size() == state.size() && state.contains("spindle") && state.contains("baker") &&
              state.contains("lane"),
          "missing equipment replay buildings");
    Check(model("baker") != model("lane") && [model("baker") sharesAssetWith:model("lane")],
          "expected separate poses sharing shop_house_02");
  };
  attach();
  auto reload = [&]
  {
    std::weak_ptr<MetalModel> old = scene[index.at("spindle")].model;
    bindings.clear();
    index.clear();
    scene.clear();
    Check(old.expired(), "equipment state retained old model");
    scene = LoadScene(h, items, root, {});
    attach();
  };
  auto sync = [&]
  {
    size_t changed = 0;
    for (auto &[id, binding] : bindings)
      changed += binding.sync(state.at(id));
    return changed;
  };

  std::map<std::string, DoorAxes> closed;
  size_t                          doorCount = 0;
  for (const auto &[id, building] : state)
  {
    closed[id] = ClosedAxes(model(id), building);
    doorCount += closed[id].size();
  }
  size_t lampCount = 0;
  for (const auto &[id, building] : state)
    lampCount += building.lamps.size();
  Check(state.size() == 6 && doorCount == 18 && lampCount == 10,
        "expected the six buildings and all v1 equipment");
  shadow.mode = alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
  [h.draw setDirectionalShadow:shadow];
  std::cout << "state,view,changed_buildings,lights,shadow_draws,pixel_hash\n";
  auto capture =
      [&](const char *label, NSString *view, size_t expectedChanges, bool lampOnly = false)
  {
    const auto changed = sync();
    Check(changed == expectedChanges && sync() == 0, "unexpected equipment update");
    size_t lights = 0;
    for (const auto &[id, building] : state)
      lights += VerifyEquipment(model(id), building, closed.at(id));
    auto camera = Camera(views[view]);
    auto draw   = [&]
    {
      for (const auto &p : scene)
      {
        const auto &i = p.transform;
        [h.draw submitModelLights:p.model.get()
                         position:i.position
                         rotation:i.rotation
                            scale:i.scale];
      }
      Submit(h, scene);
    };
    Pixels     pixels  = h.Run(camera, draw);
    const auto shadows = [h.draw shadowDrawCallCount];
    const bool refresh = expectedChanges != 0 && !lampOnly;
    Check((shadows > 0) == refresh && [h.draw lightStats].directionalShadowReused != refresh,
          "unexpected equipment shadow refresh");
    Check([h.draw lightStats].submitted == lights, "unexpected submitted lamp count");
    Check(h.Run(camera, draw) == pixels && [h.draw lightStats].directionalShadowReused,
          "unstable equipment image or shadow");
    uint64_t hash = 14695981039346656037ULL;
    for (auto pixel : pixels)
      hash = (hash ^ pixel) * 1099511628211ULL;
    std::cout << label << ',' << view.UTF8String << ',' << changed << ',' << lights << ','
              << shadows << ',' << hash << '\n';
    return pixels;
  };

  auto      &shop    = state.at("spindle");
  auto      &front   = shop.doors.at("Door_01");
  auto      &back    = shop.doors.at("Door_02");
  const auto initial = capture("initial", @"entrance", state.size());
  front.request(true);
  front.advance(.45f, .9f);
  const auto half = capture("opening", @"entrance", 1);
  Check(initial != half, "door did not move");
  reload();
  Check(capture("return_half", @"entrance", state.size()) == half && front.targetOpen(),
        "lost partial door motion");
  front.advance(.45f, .9f);
  const auto open = capture("open", @"entrance", 1);
  Check(open != half && open != initial, "full open pose wrapped");
  const auto dark            = capture("unlit", @"shop", 0);
  shop.lamps.at("shop_lamp") = true;
  const auto lit             = capture("lit", @"shop", 1, true);
  Check(lit != dark, "lamp lacks contrast");
  capture("away", @"bank", 0);
  reload();
  Check(capture("return_lit", @"shop", state.size()) == lit, "shop state lost on return");
  back.request(true);
  back.advance(.9f, .9f);
  state.at("baker").doors.at("Door_01").request(true);
  state.at("baker").doors.at("Door_01").advance(.9f, .9f);
  state.at("baker").lamps.at("home_lamp") = true;
  const auto multiple                     = capture("multiple", @"across", 2);
  reload();
  Check(capture("return_multiple", @"across", state.size()) == multiple,
        "lost simultaneous door or shared asset state");
  front.request(false);
  front.advance(.45f, .9f);
  const auto closing = capture("closing", @"entrance", 1);
  reload();
  Check(capture("return_closing", @"entrance", state.size()) == closing && !front.targetOpen(),
        "lost closing direction");
  front.advance(.45f, .9f);
  back.request(false);
  back.advance(.9f, .9f);
  shop.lamps.at("shop_lamp") = false;
  auto &baker                = state.at("baker");
  baker.doors.at("Door_01").request(false);
  baker.doors.at("Door_01").advance(.9f, .9f);
  baker.lamps.at("home_lamp") = false;
  Check(capture("reset", @"entrance", 2) == initial, "did not restore closed unlit scene");
}

void Run(id<MTLDevice> device, const char *shader, const Path &manifest, const Options &opt)
{
  if (opt.building.textureCacheMiB)
    alloy3d::metal::SetModelTextureCacheLimit(size_t(opt.building.textureCacheMiB) << 20);
  NSDictionary *town  = ReadTown(manifest);
  NSDictionary *views = town[@"views"];
  const bool    district = opt.building.district;
  Harness       h(device, shader, district ? 2560 : 1440, 2, false, false, district ? 1600 : 900);
  h.clearColor = MTLClearColorMake(.48, .66, .79, 1);
  [h.draw setDirectionalLight:TownSun];
  [h.draw setFrustumCulling:opt.cull];
  [h.draw setShadowCulling:true];
  if (opt.building.grid)
    town = GridTown(town, opt.building);
  auto scene = LoadScene(h, town[@"placements"], manifest.parent_path(), opt);
  if (!opt.building.replayLoads.empty())
    return ReplayLoads(h, opt.building);
  if (opt.shadows || opt.replay || opt.equipment || !opt.building.folder.empty())
  {
    alloy3d::DirectionalShadow3D shadow;
    shadow.mode       = opt.shadowMode;
    shadow.enabled    = true;
    shadow.resolution = 2048;
    shadow.bounds     = {{-65, -5, -65}, {65, 32, 65}};
    if (district)
      shadow.bounds = {{-65, -5, -190}, {65, 32, 65}};
    else if (opt.building.grid)
      shadow.bounds = {{-32, -5, -180}, {384, 32, 180}};
    if (!opt.building.folder.empty())
      return ReplayBuilding(h, shadow, town, scene, opt.building);
    if (opt.equipment)
      return ReplayEquipment(h, shadow, manifest.parent_path(), town, scene);
    if (opt.replay)
      return ReplayCargo(h, shadow, manifest.parent_path(), town, scene);
    [h.draw setDirectionalShadow:shadow];
  }
  if (!opt.capture.empty())
    Check(std::filesystem::create_directory(opt.capture), "snapshot directory already exists");
  std::cout << "mode,view,cull,shadows,placements,draws,shadow_draws,frames,submit_ms,encode_ms,"
               "gpu_samples,gpu_ms,pixel_hash,shadow_reused_frames,shadow_bytes\n";
  for (NSString *name in [views.allKeys sortedArrayUsingSelector:@selector(compare:)])
    @autoreleasepool
    {
      auto allowed =
          [NSCharacterSet characterSetWithCharactersInString:
                              @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"];
      Check(name.length &&
                [name rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound,
            "invalid view name");
      Measure(h, scene, opt, name, views[name]);
    }
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    id<MTLDevice> device = nil;
    try
    {
      Check(argc >= 3,
            "usage: alloy3d_town_bench shaders town.json [--merged file.glb | --shadows | "
            "--world-shadows | --cache-shadows] "
            "[--no-cull] [--frames N] [--capture new-directory] OR shaders town_a.json "
            "--cargo-replay OR shaders town.json --equipment-replay OR shaders town.json "
            "--district 2|4|8 [--all-placements | --occlusion] [--share-positions] "
            "[--variants directory] [--texture-cache-mib N] [--replay-loads plan.json] "
            "[--load-report new-file] [--sweep | --double-sweep] "
            "[--stream [--pace | --settle]] "
            "[--hz N] [--verify] "
            "[--timeline] [--world-shadows] [--lod-reference file] [--capture new-directory] "
            "OR shaders town.json --building-lod directory [--add-lod asset directory] [--level "
            "0|1|2 | "
            "--distance-limit] [--hz N] "
            "[--verify] [--world-shadows | --split-shadows] "
            "[--hold-half | --bank | --visit | --grid 2|4|8 [--separate-assets] [--pace] "
            "[--distant omit|shared|static] [--prefetch-far] [--compact-hlod]] [--hlod] "
            "[--capture directory] "
            "[--lod-reference file] [--part-delay N | --stream "
            "[--settle] [--prioritize] [--adaptive]] [--load-stats]");
      Options opt;
      if (argc == 4 && std::string_view(argv[3]) == "--cargo-replay")
        opt.replay = true;
      if (argc == 4 && std::string_view(argv[3]) == "--equipment-replay")
        opt.equipment = true;
      if (argc >= 5 && (std::string_view(argv[3]) == "--building-lod" ||
                        std::string_view(argv[3]) == "--district"))
        opt.building = ParseBuilding(argc, argv);
      for (int i = 3; !opt.replay && !opt.equipment && opt.building.folder.empty() && i < argc; ++i)
      {
        const std::string_view flag(argv[i]);
        if (flag == "--merged" && i + 1 < argc)
          opt.merged = argv[++i];
        else if (flag == "--capture" && i + 1 < argc)
          opt.capture = argv[++i];
        else if (flag == "--shadows" || flag == "--world-shadows" || flag == "--cache-shadows")
        {
          Check(!opt.shadows, "choose one directional shadow mode");
          opt.shadows = true;
          if (flag == "--world-shadows")
            opt.shadowMode = alloy3d::DirectionalShadowMode3D::WorldSpace;
          if (flag == "--cache-shadows")
            opt.shadowMode = alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
        }
        else if (flag == "--no-cull")
          opt.cull = false;
        else if (flag == "--frames" && i + 1 < argc)
        {
          const char *start = argv[++i], *end = start + std::strlen(start);
          auto        parsed = std::from_chars(start, end, opt.frames);
          Check(parsed.ec == std::errc{} && parsed.ptr == end && opt.frames && opt.frames <= 10000,
                "invalid frame count");
        }
        else
          throw std::invalid_argument("invalid option");
      }
      Check(!opt.shadows || opt.merged.empty(), "per-placement shadows require the split export");
      device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      Run(device, argv[1], argv[2], opt);
      [device release];
      return 0;
    }
    catch (const std::exception &e)
    {
      [device release];
      std::cerr << e.what() << '\n';
      return 1;
    }
  }
}
