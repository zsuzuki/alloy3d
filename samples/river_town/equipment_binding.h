#pragma once
#include "equipment_state.h"
#include "render_harness.h"
#include <set>

namespace river_town
{
inline std::string Name(id value)
{
  Check([value isKindOfClass:[NSString class]] && [value length], "missing town equipment name");
  return [value UTF8String];
}

// Parse initial values once, independently of model residency and placement order.
inline EquipmentState ReadEquipment(NSDictionary *town)
{
  NSDictionary *definitions = town[@"equipment"];
  Check([definitions isKindOfClass:[NSDictionary class]], "missing town equipment");
  EquipmentState        state;
  std::set<std::string> ids;
  for (NSDictionary *p in town[@"placements"])
  {
    auto idString = Name(p[@"id"]);
    Check(ids.insert(idString).second, "duplicate town placement ID");
    auto          asset = Name(p[@"asset"]);
    NSDictionary *items = definitions[p[@"asset"]];
    if (!items)
      continue;
    Check([items isKindOfClass:[NSDictionary class]] && items.count, "invalid equipment list");
    auto &building = state[idString];
    building.asset = asset;
    for (NSString *key in items)
    {
      NSDictionary *item = items[key];
      Check([item isKindOfClass:[NSDictionary class]] &&
                [item[@"initial"] isKindOfClass:[NSNumber class]] &&
                CFGetTypeID((CFTypeRef)item[@"initial"]) == CFBooleanGetTypeID(),
            "expected initial switch state");
      const bool initial = [item[@"initial"] boolValue];
      if (item[@"clip"] || item[@"moving_node"])
      {
        Check(!item[@"light"] && !item[@"emitter"], "ambiguous equipment type");
        building.doors.emplace(Name(key), Door(initial));
      }
      else
        building.lamps.emplace(Name(key), initial);
    }
  }
  return state;
}

// A binding lasts only as long as one resident model. Each v1 door clip
// animates one independent leaf. Capture its absolute model-space pose, then
// apply all leaves together: selecting a clip resets the other nodes.
class EquipmentBinding
{
  struct Leaf
  {
    std::string id;
    size_t      clip;
    float       duration;
    float       applied = -1;
  };
  struct Lamp
  {
    std::string id;
    size_t      index;
    int         applied = -1;
  };
  std::shared_ptr<MetalModel>           model_;
  std::vector<Leaf>                     leaves_;
  std::vector<alloy3d::RigPoseOverride> poses_;
  std::vector<Lamp>                     lamps_;

public:
  EquipmentBinding(std::shared_ptr<MetalModel> model, NSDictionary *items,
                   const BuildingState &state)
      : model_(std::move(model))
  {
    auto             m = model_.get();
    std::set<size_t> nodes, clips, lights;
    for (const auto &[id, door] : state.doors)
    {
      NSDictionary *spec = items[[NSString stringWithUTF8String:id.c_str()]];
      const auto    name = Name(spec[@"clip"]);
      const auto    leaf = Name(spec[@"moving_node"]);
      size_t        clip = NSNotFound, node = NSNotFound;
      for (size_t i = 0; i < [m animationCount]; ++i)
        if (name == [m animationNameAtIndex:i].UTF8String)
        {
          Check(clip == NSNotFound, "ambiguous door clip");
          clip = i;
        }
      for (size_t i = 0; i < [m rigCount]; ++i)
        if (leaf == [m rigNameAtIndex:i].UTF8String)
        {
          Check(node == NSNotFound, "ambiguous moving node");
          node = i;
        }
      Check(node != NSNotFound && clip != NSNotFound && nodes.insert(node).second &&
                clips.insert(clip).second,
            "missing or shared door binding");
      const float duration = [m animationDurationAtIndex:clip];
      Check(std::isfinite(duration) && duration > 0, "invalid door clip duration");
      leaves_.push_back({id, clip, duration});
      poses_.push_back({node, {}});
    }
    const auto switches = [m lightSwitches];
    for (const auto &[id, on] : state.lamps)
    {
      NSDictionary *spec  = items[[NSString stringWithUTF8String:id.c_str()]];
      auto          light = Name(spec[@"light"]), emitter = Name(spec[@"emitter"]);
      size_t        index = NSNotFound;
      for (size_t i = 0; i < switches.size(); ++i)
        if (switches[i].name == id)
        {
          const auto &s = switches[i];
          Check(index == NSNotFound && s.resolved && s.light == light && s.emitter == emitter &&
                    s.lightIndex >= 0 && lights.insert(s.lightIndex).second,
                "invalid lamp binding");
          index = i;
        }
      Check(index != NSNotFound, "missing lamp switch");
      lamps_.push_back({id, index});
    }
    Check(lamps_.size() == switches.size(), "unbound lamp switch");
  }

  bool sync(const BuildingState &state)
  {
    auto m     = model_.get();
    bool moved = false, changed = false;
    for (size_t i = 0; i < leaves_.size(); ++i)
    {
      auto       &leaf     = leaves_[i];
      const float fraction = state.doors.at(leaf.id).fraction();
      if (leaf.applied == fraction)
        continue;
      if ([m currentAnimationIndex] != leaf.clip)
        [m setAnimationIndex:leaf.clip];
      // Animation time wraps at duration; never sample frame zero for an open door.
      [m setAnimationTime:std::min(fraction * leaf.duration, std::nextafter(leaf.duration, 0.f))];
      Check([m rigTransformAtIndex:poses_[i].index transform:&poses_[i].transform],
            "door pose missing");
      leaf.applied = fraction;
      moved        = true;
    }
    if (moved)
      Check([m applyRigPoseOverrides:poses_], "cannot combine door poses");
    for (auto &lamp : lamps_)
    {
      const bool enabled = state.lamps.at(lamp.id);
      if (lamp.applied == int(enabled))
        continue;
      Check([m setLightSwitch:lamp.index enabled:enabled], "cannot restore lamp");
      lamp.applied = int(enabled);
      changed      = true;
    }
    return moved || changed;
  }
};
} // namespace river_town
