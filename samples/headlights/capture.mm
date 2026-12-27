// Capture exactly the requested state. This executable never participates in the timing runs.
#include "street.h"
#include <Foundation/Foundation.h>
#include <array>
#include <iostream>
#include <fstream>
#include <sstream>
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      if (argc != 5)
        throw std::invalid_argument("capture OUTPUT RESOURCES WIDTH HEIGHT < shots");
      std::filesystem::path dir = argv[1];
      int                   w = std::stoi(argv[3]), h = std::stoi(argv[4]);
      if (w <= 0 || w > 4096 || h <= 0 || h > 4096)
        throw std::runtime_error("bad size");
      van::Street                           street(dir, argv[2], w, h);
      std::array<uint8_t, 32 * 32 * 12 * 8> bytes;
      for (std::string line; std::getline(std::cin, line);)
      {
        std::istringstream in(line);
        van::Camera        c;
        float              x, gain, ex, ey, ez, ax, ay, az;
        bool               lights;
        int                index;
        std::string        name;
        if (!(in >> x >> lights >> gain >> name >> index >> ex >> ey >> ez >> ax >> ay >> az >>
              c.fov) ||
            gain < 0 || gain > 1 || index < 0 || c.fov <= 0 || c.fov > 2.5f)
          throw std::runtime_error("bad shot: " + line);
        c.eye = {ex, ey, ez};
        c.aim = {ax, ay, az};
        std::span<const uint8_t> grid;
        if (gain > 0)
        {
          std::ifstream field(dir / name / "grid.bin", std::ios::binary);
          field.seekg(index * bytes.size());
          if (!field.read(reinterpret_cast<char *>(bytes.data()), bytes.size()))
            throw std::runtime_error("bad grid: " + name);
          grid = bytes;
        }
        street.draw(c, x, lights, gain, grid, true);
      }
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
