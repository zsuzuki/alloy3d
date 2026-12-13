#pragma once
#include <memory>
#include <simd/simd.h>
#include <string>

namespace alloy3d
{
// Immutable, context-owned compiled model surface shader. Keep and reuse the handle.
class ModelShader
{
protected:
  ModelShader() = default;

public:
  virtual ~ModelShader()                      = default;
  ModelShader(const ModelShader &)            = delete;
  ModelShader &operator=(const ModelShader &) = delete;
};
using ModelShaderPtr = std::shared_ptr<ModelShader>;

// One exact glTF material name. A null shader selects built-in shading.
// Outline is linear RGB and width in pixels at a reference height of 720.
struct ModelMaterialStyle3D
{
  std::string    name;
  ModelShaderPtr shader;
  simd_float4    parameters{};
  simd_float4    outline{};
};
} // namespace alloy3d
