#import <Foundation/Foundation.h>
#include "a3m.h"
#include <iostream>
#include <string_view>

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    alloy3d::a3m::ConvertOptions options;
    int first = 1;
    if (argc > 1 && std::string_view(argv[1]) == "--share-vertices")
    {
      options.shareVertices = true;
      ++first;
    }
    if (argc != first + 2 || ![[@(argv[first + 1]) pathExtension].lowercaseString isEqualToString:@"a3m"])
    {
      std::cerr << "Usage: alloy3d-convert [--share-vertices] input.glb output.a3m\n";
      return 2;
    }
    const auto *input = argv[first], *output = argv[first + 1];
    if (!alloy3d::a3m::Convert(input, output, options))
    {
      std::cerr
          << "Cannot convert " << input
          << ": expected a self-contained GLB with triangle geometry and a writable output.\n";
      return 1;
    }
    std::cout << output << '\n';
    return 0;
  }
}
