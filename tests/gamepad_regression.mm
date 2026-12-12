#include <alloy3d/game_pad.h>
#import <GameController/GameController.h>
#include <cstdio>
#include <stdexcept>

using namespace alloy3d::gamepad;

static void Check(bool ok, const char *message)
{
  if (!ok)
    throw std::runtime_error(message);
}

static void TestPolling()
{
  PadState raw, received;
  Check(!received.buttonA.Repeat(), "idle button repeated");
  raw.enabled  = true;
  raw.buttonA  = true;
  raw.leftX    = .75f;
  raw.triggerR = 1;
  raw.rotation = {1, 2, 3};
  raw.fetch(received);
  Check(received.buttonA.On() && received.buttonA.Repeat(), "initial press missing");
  for (int i = 0; i < 30; ++i)
  {
    raw.fetch(received);
    Check(!received.buttonA.On() && !received.buttonA.Repeat(), "early repeat");
  }
  raw.fetch(received);
  Check(received.buttonA.Repeat(), "held button failed to repeat");
  Check(!GetPadState(-1, received) && !received.enabled, "invalid pad enabled");
  Check(!received.buttonA.Pressed() && received.buttonA.Release() && !received.buttonA.Repeat(),
        "disconnect left a button held");
  Check(received.leftX == 0 && received.triggerR == 0 && simd_length(received.rotation) == 0,
        "disconnect retained analog or motion data");
  Check(!GetPadState(-1, received) && !received.buttonA.Release(), "repeated release");
}

static void TestCallbacks()
{
  auto       controller  = [GCController controllerWithExtendedGamepad];
  auto       gamepad     = controller.extendedGamepad;
  const auto key         = controller.hash;
  int        connections = 0, disconnections = 0, pressed = 0, released = 0;
  InitGamePad({}, {}, {});
  InitGamePad(
      [&](const PadState &state, UpdateType type)
      {
        if (state.checkHash(key) && type == UpdateType::PadState)
        {
          pressed += state.buttonA.On();
          released += state.buttonA.Release();
        }
      },
      [&](uint64_t hash) { connections += hash == key; },
      [&](uint64_t hash) { disconnections += hash == key; });

  auto center = [NSNotificationCenter defaultCenter];
  [center postNotificationName:GCControllerDidConnectNotification object:controller];
  [center postNotificationName:GCControllerDidConnectNotification object:controller];
  Check(connections == 1 && gamepad.valueChangedHandler, "duplicate or missing connection");
  [gamepad.buttonA setValue:1];
  gamepad.valueChangedHandler(gamepad, gamepad.buttonA);
  gamepad.valueChangedHandler(gamepad, gamepad.buttonB);
  [gamepad.buttonA setValue:0];
  gamepad.valueChangedHandler(gamepad, gamepad.buttonA);
  Check(pressed == 1 && released == 1, "button edges repeated or lost");
  [center postNotificationName:GCControllerDidDisconnectNotification object:controller];
  Check(disconnections == 1 && !gamepad.valueChangedHandler, "disconnect did not detach handler");
  InitGamePad({}, {}, {});
}

int main()
{
  @autoreleasepool
  {
    try
    {
      TestPolling();
      TestCallbacks();
      std::puts("PASS: gamepad polling, repeat, button edges, connection and disconnect");
      return 0;
    }
    catch (const std::exception &e)
    {
      std::fprintf(stderr, "FAIL: %s\n", e.what());
      return 1;
    }
  }
}
