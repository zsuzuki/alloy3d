#pragma once
#include "render_harness.h"
#include <alloy3d/occlusion.h>
#include <alloy3d/visibility.h>
#import <JavaScriptCore/JavaScriptCore.h>

// Replay the mall tour in an external, trusted YanagiWalk resource directory.
// The original JavaScript supplies motion and cameras, never rendering code.
namespace west_mall
{
using namespace alloy3d;
using Path = std::filesystem::path;

inline simd_float3 Vec(NSArray *a, NSUInteger i = 0)
{
  return {[a[i] floatValue], [a[i + 1] floatValue], [a[i + 2] floatValue]};
}

struct Asset
{
  MetalModel *model;
  bool        fixed;
  bool        wall;
  Bounds3D    bounds;
};

struct Scene
{
  Harness &h;
  Path     root;
  // These objects live in the replay's outer autorelease pool. Each frame
  // and each GLB load has its own, shorter pool.
  JSValue                      *frame;
  NSMutableDictionary          *bindings = [NSMutableDictionary dictionary];
  NSDictionary                 *rigs;
  NSMutableArray<MetalModel *> *owners = [NSMutableArray array];
  MetalModel                   *liner, *ship;
  std::vector<Asset>            scenery;
  std::vector<MetalModel *>     people[2];
  std::vector<RigPoseOverride>  cars;
  OcclusionWalls3D              walls;
  OcclusionCulling3D            depth;
  size_t                        hidden = 0;

  MetalModel *load(NSString *name, OcclusionWalls3D *faces = nullptr)
  {
    @autoreleasepool
    {
      const auto path  = root / (std::string(name.UTF8String) + ".glb");
      auto       model = [[[MetalModel alloc] initWithFile:@(path.c_str())
                                                    device:h.device
                                                 occlusion:faces
                                            wallsDirectory:nil] autorelease];
      if (!model.loaded || model.textureLoadFailed)
        throw std::runtime_error("failed to load geometry or textures: " + path.string());
      [owners addObject:model];
      return model;
    }
  }

  Scene(Harness &h, Path root, bool hiz) : h(h), root(root)
  {
    for (auto name : {"sun.ibl", "night.ibl"})
      Check(std::filesystem::is_regular_file(root / "Aomisaki" / name), name);
    auto js     = [[[JSContext alloc] init] autorelease];
    auto script = [&](const char *name)
    {
      auto text = [NSString stringWithContentsOfFile:@((root / name).c_str())
                                            encoding:NSUTF8StringEncoding
                                               error:nil];
      Check(text != nil, name);
      auto result = [js evaluateScript:text];
      Check(result && !js.exception, name);
      return result;
    };
    auto json = [&](const char *name)
    {
      auto data  = [NSData dataWithContentsOfFile:@((root / name).c_str())];
      id   value = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
      Check(value != nil, name);
      return value;
    };
    frame =
        [script("interactiveMall.js") callWithArguments:@[ script("west.js"), json("roof.json") ]];
    Check(frame && !js.exception, "invalid mall route");
    [frame[@"grid"] callWithArguments:@[ json("sales.json") ]];
    Check(!js.exception, "invalid mall grid");
    rigs = [frame[@"rigs"] toDictionary];
    Check(rigs.count && frame[@"scenery"].isArray, "missing tour");
    ship                   = load(@"shuttle87");
    bindings[@"shuttle87"] = ship;
    liner                  = load(@"liner90");
    for (NSString *name in
         @[ @"KT_Liner90A", @"KT_Liner90B", @"KT_Liner90C", @"KT_Gangway901", @"KT_Gangway902" ])
    {
      auto index = [liner rigIndexForName:name];
      Check(index >= 0, "missing train rig");
      cars.push_back({size_t(index), matrix_identity_float4x4});
    }
    for (NSString *name in [frame[@"scenery"] toArray])
    {
      // Only fixed, nearby scenery may contribute walls. Keep those models
      // in the draw list even if their bounding boxes test as hidden.
      const bool source =
          hiz && !rigs[name] &&
          [@[ @"hall92", @"grand92", @"links92", @"westrail91" ] containsObject:name];
      OcclusionWalls3D faces;
      auto             m = load(name, source ? &faces : nullptr);
      bindings[name]     = m;
      Asset item{m, !rigs[name] && !m.animationCount, !faces.faces.empty(), {}};
      if (item.fixed)
        item.fixed = [m getBounds:&item.bounds] && item.bounds.isValid();
      if (item.wall)
      {
        Check(item.fixed, "animated occluder");
        walls.faces.insert(walls.faces.end(), faces.faces.begin(), faces.faces.end());
      }
      scenery.push_back(item);
    }
    Check(!scenery.empty() && (!hiz || !walls.faces.empty()), "empty mall or wall set");
    for (int group = 0; group < 2; ++group)
      for (NSString *name in [frame[group ? @"staff" : @"walkers"] toArray])
      {
        auto m = load(name);
        if (!group)
          Check([m setAnimationName:@"Walk"], "missing walk clip");
        people[group].push_back(m);
      }
  }

  void pose(NSDictionary *state)
  {
    NSArray *train = state[@"cars"];
    Check(train.count == cars.size(), "train car count changed");
    for (size_t i = 0; i < cars.size(); ++i)
    {
      NSArray    *a     = train[i];
      const float angle = [a[3] floatValue], s = sinf(angle), c = cosf(angle);
      auto       &m = cars[i].transform;
      m.columns[0]  = {c, 0, -s, 0};
      m.columns[2]  = {s, 0, c, 0};
      m.columns[3]  = simd_make_float4(Vec(a), 1);
    }
    Check([liner applyRigPoseOverrides:cars], "train pose");
    for (NSString *name in rigs)
    {
      MetalModel                  *m = bindings[name];
      std::vector<RigPoseOverride> parts;
      for (NSString *part in rigs[name])
      {
        auto     i        = [m rigIndexForName:part];
        NSArray *position = state[@"poses"][part];
        Check(m && i >= 0 && position.count >= 3, "unknown moving part");
        auto transform       = matrix_identity_float4x4;
        transform.columns[3] = simd_make_float4(Vec(position), 1);
        parts.push_back({size_t(i), transform});
      }
      Check([m applyRigPoseOverrides:parts], "door or lift pose");
    }
  }

  void light(NSDictionary *state, int hour, simd_float3 eye)
  {
    auto level = [hour](float day, float dusk, float night)
    {
      return hour == 0 ? day : hour == 1 ? dusk : night;
    };
    const simd_float3 sky[] = {{.27f, .50f, .71f}, {.303f, .185f, .20f}, {.013f, .037f, .096f}};
    auto              color = sky[hour];
    h.clearColor            = MTLClearColorMake(color.x, color.y, color.z, 1);
    PostProcessing3D fx;
    fx.exposure = level(1.11, 1.19, 1.25);
    fx.bloom    = {level(.036, .065, .09), 1.13f, 4.25f};
    fx.ssao = fx.multiScaleSsao = true;
    h.post->set(fx);
    auto grid             = ModelLighting3D::OpenWorld();
    grid.pointShadowCount = 0;
    [h.draw setModelLighting:grid];
    [h.draw setModelMaterialDetail:ModelMaterialDetail3D{true}];
    DirectionalLight3D sun = {{.81f, level(-.72, -.33, -.54), .42f},
                              {level(1, 1, .55), level(.92, .59, .69), level(.8, .31, 1)},
                              0,
                              level(1, .98, .19)};
    [h.draw setDirectionalLight:sun];
    const float       inside = std::clamp((120.f - eye.y) / 10.f, 0.f, 1.f);
    HemisphereLight3D hemi   = {true,
                                {.55f, .72f, 1.f},
                                {.51f, .443f, .38f},
                                {0, 1, 0},
                                level(.5, .33, .18) * (1.f - .21f * inside)};
    [h.draw setHemisphereLight:hemi];
    auto              path = root / "Aomisaki" / (hour == 2 ? "night.ibl" : "sun.ibl");
    ImageBasedLight3D env  = {true, path.string(), level(.61, .42, .42) * (1.f - .09f * inside), 0};
    [h.draw setImageBasedLight:env];
    NSArray *range = state[@"fog"];
    Fog3D    fog   = {true,
                      color,
                      range ? [range[0] floatValue] : 98.f,
                      range ? [range[1] floatValue] : level(550, 555, 510)};
    [h.draw setFog:fog];
    DirectionalShadow3D shadow;
    shadow.enabled = shadow.stabilize = true;
    shadow.resolution                 = 3072;
    shadow.bounds                     = {{-1217, 73, -632}, {-1039, 164, -411}};
    shadow.filterRadius               = 1;
    shadow.depthBias                  = .00022f;
    [h.draw setDirectionalShadow:shadow];
  }

  CameraData update(double seconds, int hour)
  {
    NSDictionary *state = [[frame callWithArguments:@[ @(seconds), @0, @0, @0 ]] toDictionary];
    NSArray      *cam   = state[@"cam"];
    Check(cam.count == 7, "missing camera");
    const auto eye = Vec(cam);
    CameraData camera;
    camera.buildPerspective([cam[6] floatValue],
                            float(h.size) / h.colors[0].height,
                            .053f,
                            state[@"far"] ? [state[@"far"] floatValue] : 740.f,
                            DepthMode::Reversed);
    camera.buildModelView(eye, Vec(cam, 3), {0, 1, 0});
    light(state, hour, eye);
    pose(state);

    auto submit = [&](MetalModel *m, simd_float3 position, float yaw, bool lights)
    {
      const simd_float3 rotation{0, yaw, 0}, one{1, 1, 1};
      const simd_float4 white{1, 1, 1, 1};
      if (lights)
        [h.draw submitModelLights:m position:position rotation:rotation scale:one];
      [h.draw drawModel:m position:position rotation:rotation scale:one color:white];
    };
    for (int group = 0; group < 2; ++group)
    {
      NSArray *poses = state[group ? @"cast" : @"walking"];
      Check(poses.count == people[group].size(), "actor count changed");
      for (size_t i = 0; i < poses.count; ++i)
      {
        NSArray *p = poses[i];
        if ((!group && ![p[5] boolValue]) || simd_distance(eye, Vec(p)) > 165)
          continue;
        auto m = people[group][i];
        if (group && [p[5] length])
          Check([m setAnimationName:p[5]], "unknown actor animation");
        [m setAnimationTime:[p[4] floatValue]];
        submit(m, Vec(p), [p[3] floatValue], false);
      }
    }
    bool ready = false;
    hidden     = 0;
    if (!walls.faces.empty())
    {
      Frustum3D frustum(camera);
      size_t    candidates = 0;
      for (auto &item : scenery)
        if (item.fixed && !item.wall && frustum.intersects(item.bounds))
          ++candidates;
      if (depth.begin(camera, candidates))
      {
        depth.add(walls);
        ready = depth.finish();
      }
    }
    for (auto &item : scenery)
    {
      const bool drop = ready && item.fixed && !item.wall && depth.hidden(item.bounds);
      if (drop)
      {
        ++hidden;
        [h.draw setModelVisibility:ModelVisibility3D{.occluded = true}];
      }
      submit(item.model, {}, 0, true);
      if (drop)
        [h.draw setModelVisibility:ModelVisibility3D{}];
    }
    if (![state[@"hideTrain"] boolValue])
      submit(liner, {}, 0, false);
    if (![state[@"hideShip"] boolValue])
      submit(ship, Vec(state[@"ship"]), [state[@"ship"][3] floatValue], true);
    return camera;
  }
};
} // namespace west_mall
