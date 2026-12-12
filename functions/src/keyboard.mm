//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#import <alloy3d/keyboard.h>
#include <Foundation/NSObjCRuntime.h>
#include <GameController/GCKeyCodes.h>
#import <GameController/GameController.h>
#include <algorithm>
#include <array>
#include <optional>
#include <utility>

namespace alloy3d::keyboard
{

// GCKeyCode constants come from the framework at runtime. Build a compact
// lookup table only when the first keyboard event arrives.
static std::optional<KeyCode> TranslateKey(GCKeyCode code)
{
  static const auto keys = []
  {
    auto entries = std::to_array<std::pair<GCKeyCode, KeyCode>>({
        {GCKeyCodeSpacebar, KeyCode::SPC},
        {GCKeyCodeUpArrow, KeyCode::UP},
        {GCKeyCodeDownArrow, KeyCode::DOWN},
        {GCKeyCodeLeftArrow, KeyCode::LEFT},
        {GCKeyCodeRightArrow, KeyCode::RIGHT},
        {GCKeyCodePageUp, KeyCode::PGUP},
        {GCKeyCodePageDown, KeyCode::PGDOWN},
        {GCKeyCodeHome, KeyCode::HOME},
        {GCKeyCodeEnd, KeyCode::END},
        {GCKeyCodeDeleteOrBackspace, KeyCode::BS},
        {GCKeyCodeDeleteForward, KeyCode::DEL},
        {GCKeyCodeLeftControl, KeyCode::LCTRL},
        {GCKeyCodeRightControl, KeyCode::RCTRL},
        {GCKeyCodeLeftShift, KeyCode::LSHT},
        {GCKeyCodeRightShift, KeyCode::RSHT},
        {GCKeyCodeLeftGUI, KeyCode::LCMD},
        {GCKeyCodeRightGUI, KeyCode::RCMD},
        {GCKeyCodeLeftAlt, KeyCode::LALT},
        {GCKeyCodeRightAlt, KeyCode::RALT},
        {GCKeyCodeEscape, KeyCode::ESC},
        {GCKeyCodeTab, KeyCode::TAB},
        {GCKeyCodeReturnOrEnter, KeyCode::ENTER},
        {GCKeyCodeKeyA, KeyCode::A},
        {GCKeyCodeKeyB, KeyCode::B},
        {GCKeyCodeKeyC, KeyCode::C},
        {GCKeyCodeKeyD, KeyCode::D},
        {GCKeyCodeKeyE, KeyCode::E},
        {GCKeyCodeKeyF, KeyCode::F},
        {GCKeyCodeKeyG, KeyCode::G},
        {GCKeyCodeKeyH, KeyCode::H},
        {GCKeyCodeKeyI, KeyCode::I},
        {GCKeyCodeKeyJ, KeyCode::J},
        {GCKeyCodeKeyK, KeyCode::K},
        {GCKeyCodeKeyL, KeyCode::L},
        {GCKeyCodeKeyM, KeyCode::M},
        {GCKeyCodeKeyN, KeyCode::N},
        {GCKeyCodeKeyO, KeyCode::O},
        {GCKeyCodeKeyP, KeyCode::P},
        {GCKeyCodeKeyQ, KeyCode::Q},
        {GCKeyCodeKeyR, KeyCode::R},
        {GCKeyCodeKeyS, KeyCode::S},
        {GCKeyCodeKeyT, KeyCode::T},
        {GCKeyCodeKeyU, KeyCode::U},
        {GCKeyCodeKeyV, KeyCode::V},
        {GCKeyCodeKeyW, KeyCode::W},
        {GCKeyCodeKeyX, KeyCode::X},
        {GCKeyCodeKeyY, KeyCode::Y},
        {GCKeyCodeKeyZ, KeyCode::Z},
        {GCKeyCodeZero, KeyCode::Num0},
        {GCKeyCodeOne, KeyCode::Num1},
        {GCKeyCodeTwo, KeyCode::Num2},
        {GCKeyCodeThree, KeyCode::Num3},
        {GCKeyCodeFour, KeyCode::Num4},
        {GCKeyCodeFive, KeyCode::Num5},
        {GCKeyCodeSix, KeyCode::Num6},
        {GCKeyCodeSeven, KeyCode::Num7},
        {GCKeyCodeEight, KeyCode::Num8},
        {GCKeyCodeNine, KeyCode::Num9},
    });
    std::sort(entries.begin(), entries.end());
    return entries;
  }();
  auto it = std::lower_bound(keys.begin(),
                             keys.end(),
                             code,
                             [](const auto &entry, GCKeyCode key) { return entry.first < key; });
  if (it == keys.end() || it->first != code)
    return std::nullopt;
  return it->second;
}

void Fetch(KeyPressCallback kpcb)
{
  auto input = [GCKeyboard coalescedKeyboard].keyboardInput;
  if (!input)
    return;
  if (!kpcb)
  {
    input.keyChangedHandler = nil;
    return;
  }
  input.keyChangedHandler =
      ^(GCKeyboardInput *, GCControllerButtonInput *, GCKeyCode code, BOOL pressed) {
        if (auto key = TranslateKey(code))
          kpcb(*key, pressed);
      };
}

} // namespace alloy3d::keyboard
