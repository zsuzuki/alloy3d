#import <Foundation/Foundation.h>
#include "a3m.h"
#include <iostream>

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    if (argc != 3 || ![[@(argv[2]) pathExtension].lowercaseString isEqualToString:@"a3m"])
    {
      std::cerr << "Usage: alloy3d-convert input.glb output.a3m\n";
      return 2;
    }
    if (!alloy3d::a3m::Convert(argv[1], argv[2]))
    {
      std::cerr
          << "Cannot convert " << argv[1]
          << ": expected a self-contained GLB with triangle geometry and a writable output.\n";
      return 1;
    }
    std::cout << argv[2] << '\n';
    return 0;
  }
}
