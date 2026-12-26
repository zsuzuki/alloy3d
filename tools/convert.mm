#import <Foundation/Foundation.h>
#include "a3m.h"
#include <iostream>
#include <string_view>

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    alloy3d::a3m::ConvertOptions options;
    int                          first = 1;
    while (first < argc)
    {
      const std::string_view flag(argv[first]);
      if (flag == "--share-vertices")
        options.shareVertices = true;
      else if (flag == "--optimize-vertex-cache")
        options.optimizeVertexCache = true;
      else if (flag == "--optimize-vertex-fetch")
        options.optimizeVertexFetch = true;
      else
        break;
      ++first;
    }
    if (argc != first + 2 || std::string_view(argv[first]).starts_with("--") ||
        ![[@(argv[first + 1]) pathExtension].lowercaseString isEqualToString:@"a3m"])
    {
      std::cerr << "Usage: alloy3d-convert [--share-vertices] [--optimize-vertex-cache] "
                   "[--optimize-vertex-fetch] input.glb output.a3m\n";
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
