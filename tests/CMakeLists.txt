add_executable(alloy3d_a3m_probe ../tools/a3m_probe.mm)
target_include_directories(alloy3d_a3m_probe PRIVATE ../functions/src ../third_party/cgltf)
target_link_libraries(alloy3d_a3m_probe PRIVATE Alloy3D::functions)

add_executable(alloy3d_a3m_regression a3m_regression.mm)
target_include_directories(alloy3d_a3m_regression PRIVATE ../functions/internal ../functions/src ../third_party/cgltf)
target_link_libraries(alloy3d_a3m_regression PRIVATE Alloy3D::application)
set(A3M_FIXTURES "${CMAKE_BINARY_DIR}/a3m-fixtures")
add_custom_command(OUTPUT "${A3M_FIXTURES}/order.glb"
  "${A3M_FIXTURES}/repeated.glb" "${A3M_FIXTURES}/shared-morph.glb" "${A3M_FIXTURES}/external-buffer.glb"
  "${A3M_FIXTURES}/geometry.bin" "${A3M_FIXTURES}/index-65536.glb" "${A3M_FIXTURES}/index-65537.glb"
  COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/a3m_fixtures.py" "${A3M_FIXTURES}"
  DEPENDS a3m_fixtures.py rain_street.gltf VERBATIM)
add_custom_target(alloy3d_a3m_fixtures DEPENDS "${A3M_FIXTURES}/order.glb" "${A3M_FIXTURES}/repeated.glb"
  "${A3M_FIXTURES}/shared-morph.glb"
  "${A3M_FIXTURES}/external-buffer.glb" "${A3M_FIXTURES}/geometry.bin"
  "${A3M_FIXTURES}/index-65536.glb" "${A3M_FIXTURES}/index-65537.glb")
add_dependencies(alloy3d_a3m_regression shaders alloy3d_a3m_fixtures)
add_test(NAME a3m_regression COMMAND alloy3d_a3m_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests
  ${CMAKE_BINARY_DIR}/external-texture-fixtures/assets/models/chunks/detail/shared_external.glb ${A3M_FIXTURES})
set_tests_properties(a3m_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 60)

add_executable(alloy3d_streaming_regression streaming_regression.cpp)
target_link_libraries(alloy3d_streaming_regression PRIVATE Alloy3D::application)
add_test(NAME streaming_regression COMMAND alloy3d_streaming_regression)
set_tests_properties(streaming_regression PROPERTIES TIMEOUT 15)

add_executable(alloy3d_gamepad_regression gamepad_regression.mm)
target_link_libraries(alloy3d_gamepad_regression PRIVATE Alloy3D::application)
add_test(NAME gamepad_regression COMMAND alloy3d_gamepad_regression)
set_tests_properties(gamepad_regression PROPERTIES TIMEOUT 15)

add_executable(alloy3d_culling_probe ../tools/culling_probe.mm)
target_include_directories(alloy3d_culling_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_culling_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_culling_probe shaders)

add_executable(alloy3d_volumetric_regression volumetric_regression.mm)
target_include_directories(alloy3d_volumetric_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_volumetric_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_volumetric_regression shaders)
add_test(NAME volumetric_regression COMMAND alloy3d_volumetric_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(volumetric_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_screen_surface_regression screen_surface_regression.mm)
target_include_directories(alloy3d_screen_surface_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_screen_surface_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_screen_surface_regression shaders)
add_test(NAME screen_surface_regression COMMAND alloy3d_screen_surface_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(screen_surface_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_scene_depth_regression scene_depth_regression.mm)
target_include_directories(alloy3d_scene_depth_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_scene_depth_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_scene_depth_regression shaders)
add_test(NAME scene_depth_regression COMMAND alloy3d_scene_depth_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(scene_depth_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_bloom_regression bloom_regression.mm)
target_include_directories(alloy3d_bloom_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_bloom_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_bloom_regression shaders)
add_test(NAME bloom_regression COMMAND alloy3d_bloom_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(bloom_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_hdr_regression hdr_regression.mm)
target_include_directories(alloy3d_hdr_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_hdr_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_hdr_regression shaders)
add_test(NAME hdr_regression COMMAND alloy3d_hdr_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(hdr_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_material_shader_regression material_shader_regression.mm)
target_include_directories(alloy3d_material_shader_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_material_shader_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_material_shader_regression shaders)
add_test(NAME material_shader_regression COMMAND alloy3d_material_shader_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(material_shader_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_alpha_coverage_regression alpha_coverage_regression.mm)
target_include_directories(alloy3d_alpha_coverage_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_alpha_coverage_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_alpha_coverage_regression shaders)
add_test(NAME alpha_coverage_regression COMMAND alloy3d_alpha_coverage_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(alpha_coverage_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_wind_regression wind_regression.mm)
target_include_directories(alloy3d_wind_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_wind_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_wind_regression shaders)
add_test(NAME wind_regression COMMAND alloy3d_wind_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(wind_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_lod_regression lod_regression.mm)
target_include_directories(alloy3d_lod_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_lod_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_lod_regression shaders)
add_test(NAME lod_regression COMMAND alloy3d_lod_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(lod_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_visibility_regression visibility_regression.mm)
target_include_directories(alloy3d_visibility_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_visibility_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_visibility_regression shaders)
add_test(NAME visibility_regression COMMAND alloy3d_visibility_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(visibility_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_forest_probe ../tools/forest_probe.mm)
add_executable(alloy3d_transparent_batch_regression transparent_batch_regression.mm)
target_include_directories(alloy3d_transparent_batch_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_transparent_batch_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_transparent_batch_regression shaders)
add_test(NAME transparent_batch_regression COMMAND alloy3d_transparent_batch_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(transparent_batch_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_height_fog_regression height_fog_regression.mm)
target_include_directories(alloy3d_height_fog_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_height_fog_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_height_fog_regression shaders)
add_test(NAME height_fog_regression COMMAND alloy3d_height_fog_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(height_fog_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_surface_detail_regression surface_detail_regression.mm)
target_include_directories(alloy3d_surface_detail_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_surface_detail_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_surface_detail_regression shaders)
add_test(NAME surface_detail_regression COMMAND alloy3d_surface_detail_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/surface)
set_tests_properties(surface_detail_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_normal_mapping_regression normal_mapping_regression.mm)
target_include_directories(alloy3d_normal_mapping_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_normal_mapping_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_normal_mapping_regression shaders)
add_test(NAME normal_mapping_regression COMMAND alloy3d_normal_mapping_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/normals)
set_tests_properties(normal_mapping_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_rain_regression rain_regression.mm)
target_include_directories(alloy3d_rain_regression PRIVATE ../functions/internal ../shaders)
target_link_libraries(alloy3d_rain_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_rain_regression shaders)
add_test(NAME rain_regression COMMAND alloy3d_rain_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_CURRENT_SOURCE_DIR}/rain_street.gltf)
set_tests_properties(rain_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_msaa_regression msaa_regression.mm)
target_include_directories(alloy3d_msaa_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_msaa_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_msaa_regression shaders)
add_test(NAME msaa_regression COMMAND alloy3d_msaa_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(msaa_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_executable(alloy3d_forest_billboard_baker ../tools/bake_forest_billboards.mm)
target_include_directories(alloy3d_forest_billboard_baker PRIVATE ../functions/internal)
target_link_libraries(alloy3d_forest_billboard_baker PRIVATE Alloy3D::application)
add_dependencies(alloy3d_forest_billboard_baker shaders)
target_include_directories(alloy3d_forest_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_forest_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_forest_probe shaders)
add_test(NAME forest_scene COMMAND alloy3d_forest_probe
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/samples/forest
  ${CMAKE_BINARY_DIR}/forest-preview)
set_tests_properties(forest_scene PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 90)

add_executable(alloy3d_render_probe ../tools/render_probe.mm)
target_include_directories(alloy3d_render_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_render_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_render_probe shaders)
add_test(NAME render_stress COMMAND alloy3d_render_probe
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/samples/models/animated_bouncer.glb --stress)
set_tests_properties(render_stress PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_buffer_regression buffer_regression.mm)
target_include_directories(alloy3d_buffer_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_buffer_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_buffer_regression shaders)
add_test(NAME buffer_regression COMMAND alloy3d_buffer_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/samples/models/animated_bouncer.glb)
set_tests_properties(buffer_regression PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_jobs_regression jobs_regression.cpp)
target_link_libraries(alloy3d_jobs_regression PRIVATE Alloy3D::functions)
add_test(NAME jobs_regression COMMAND alloy3d_jobs_regression)
set_tests_properties(jobs_regression PROPERTIES TIMEOUT 15)

set(single_rig "${CMAKE_SOURCE_DIR}/assets/tests/animation/rig_25.glb")
set(packed_rig "${CMAKE_CURRENT_BINARY_DIR}/packed_rigs.glb")
set(cross_rig "${CMAKE_CURRENT_BINARY_DIR}/cross_rigs.glb")
add_custom_command(OUTPUT "${packed_rig}" "${cross_rig}"
  COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/pose_fixture.py"
    "${single_rig}" "${packed_rig}" "${cross_rig}"
  DEPENDS pose_fixture.py "${single_rig}" VERBATIM)
add_custom_target(alloy3d_pose_fixtures DEPENDS "${packed_rig}" "${cross_rig}")
add_executable(alloy3d_pose_jobs_regression MACOSX_BUNDLE pose_jobs_regression.mm)
target_include_directories(alloy3d_pose_jobs_regression PRIVATE ../application/src)
target_link_libraries(alloy3d_pose_jobs_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_pose_jobs_regression shaders alloy3d_pose_fixtures)
set_property(TARGET alloy3d_pose_jobs_regression APPEND PROPERTY LINK_DEPENDS
  "${CMAKE_BINARY_DIR}/shaders/shaders.metallib")
add_custom_command(TARGET alloy3d_pose_jobs_regression POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E make_directory
    "$<TARGET_BUNDLE_DIR:alloy3d_pose_jobs_regression>/Contents/Resources/shaders"
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CMAKE_BINARY_DIR}/shaders/shaders.metallib"
    "$<TARGET_BUNDLE_DIR:alloy3d_pose_jobs_regression>/Contents/Resources/shaders/shaders.metallib")
add_test(NAME pose_jobs_regression COMMAND alloy3d_pose_jobs_regression
  "${single_rig}" "${packed_rig}" "${cross_rig}")
set_tests_properties(pose_jobs_regression PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 30)

add_executable(alloy3d_animation_regression animation_regression.mm)
target_include_directories(alloy3d_animation_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_animation_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_animation_regression shaders)
add_test(NAME animation_regression COMMAND alloy3d_animation_regression
  ${CMAKE_CURRENT_SOURCE_DIR}/../assets/tests/animation
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib --require-no-alloc)
set_tests_properties(animation_regression PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_memory_regression memory_regression.mm)
target_include_directories(alloy3d_memory_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_memory_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_memory_regression shaders)
add_test(NAME memory_regression COMMAND alloy3d_memory_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib)
set_tests_properties(memory_regression PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_instance_regression instance_regression.mm)
target_include_directories(alloy3d_instance_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_instance_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_instance_regression shaders)
add_test(NAME instance_regression COMMAND alloy3d_instance_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/rendering
  ${CMAKE_SOURCE_DIR}/assets/tests/animation/rig_25.glb)
set_tests_properties(instance_regression PROPERTIES
  ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_camera_regression camera_regression.mm)
target_include_directories(alloy3d_camera_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_camera_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_camera_regression shaders)
add_test(NAME camera_cpu COMMAND alloy3d_camera_regression --cpu)
add_test(NAME camera_gpu COMMAND alloy3d_camera_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/rendering
  ${CMAKE_SOURCE_DIR}/assets/tests/animation/rig_25.glb)
set_tests_properties(camera_gpu PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_material_regression material_regression.mm)
add_executable(alloy3d_pbr_regression pbr_regression.mm)
target_include_directories(alloy3d_pbr_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_pbr_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_pbr_regression shaders)
add_test(NAME pbr_regression COMMAND alloy3d_pbr_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/pbr)
set_tests_properties(pbr_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
target_include_directories(alloy3d_material_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_material_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_material_regression shaders)
add_test(NAME material_regression COMMAND alloy3d_material_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(material_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_shadow_regression shadow_regression.mm)
target_include_directories(alloy3d_shadow_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_shadow_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_shadow_regression shaders)
add_test(NAME shadow_regression COMMAND alloy3d_shadow_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(shadow_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_highlight_probe ../tools/highlight_probe.mm)
target_include_directories(alloy3d_highlight_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_highlight_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_highlight_probe shaders)

add_executable(alloy3d_highlight_regression highlight_regression.mm)
target_include_directories(alloy3d_highlight_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_highlight_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_highlight_regression shaders)
add_test(NAME highlight_regression COMMAND alloy3d_highlight_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(highlight_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_mipmap_regression mipmap_regression.mm)
target_include_directories(alloy3d_mipmap_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_mipmap_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_mipmap_regression shaders)
add_test(NAME mipmap_regression COMMAND alloy3d_mipmap_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/mipmaps)
set_tests_properties(mipmap_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_environment_regression environment_regression.mm)
target_include_directories(alloy3d_environment_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_environment_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_environment_regression shaders)
add_test(NAME environment_regression COMMAND alloy3d_environment_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(environment_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_environment_probe ../tools/environment_probe.mm)
target_include_directories(alloy3d_environment_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_environment_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_environment_probe shaders)

add_executable(alloy3d_shader_regression shader_regression.mm)
target_include_directories(alloy3d_shader_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_shader_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_shader_regression shaders)
add_test(NAME shader_regression COMMAND alloy3d_shader_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(shader_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

foreach(SUITE material shadow)
  add_test(NAME shader_${SUITE} COMMAND alloy3d_${SUITE}_regression
    ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
    ${CMAKE_SOURCE_DIR}/assets/tests/materials --custom-surface)
  set_tests_properties(shader_${SUITE} PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
endforeach()

add_test(NAME frame_report COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/frame_report.py")
add_test(NAME display_check COMMAND ${Python3_EXECUTABLE} -B "${CMAKE_CURRENT_SOURCE_DIR}/display_check.py")
add_executable(alloy3d_frame_profile_regression frame_profile_regression.cpp)
target_include_directories(alloy3d_frame_profile_regression PRIVATE ../application/src)
add_test(NAME frame_profile_regression COMMAND alloy3d_frame_profile_regression
  "${CMAKE_CURRENT_BINARY_DIR}/profile-test.csv")

set(sprite_fixture ../assets/samples/forest/billboards/crown_1_0.png)
set_source_files_properties(${sprite_fixture} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
add_executable(alloy3d_renderer_lifecycle MACOSX_BUNDLE renderer_lifecycle.mm ${sprite_fixture})
target_include_directories(alloy3d_renderer_lifecycle PRIVATE ../application/src)
target_link_libraries(alloy3d_renderer_lifecycle PRIVATE Alloy3D::application)
add_dependencies(alloy3d_renderer_lifecycle shaders)
set_property(TARGET alloy3d_renderer_lifecycle APPEND PROPERTY LINK_DEPENDS
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib)
add_custom_command(TARGET alloy3d_renderer_lifecycle POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E make_directory
    $<TARGET_BUNDLE_DIR:alloy3d_renderer_lifecycle>/Contents/Resources/shaders
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
    $<TARGET_BUNDLE_DIR:alloy3d_renderer_lifecycle>/Contents/Resources/shaders/shaders.metallib)
foreach(FRAMES 0 1 3)
  add_test(NAME renderer_shutdown_${FRAMES} COMMAND alloy3d_renderer_lifecycle ${FRAMES})
  set_tests_properties(renderer_shutdown_${FRAMES} PROPERTIES
    ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 30)
endforeach()

add_executable(alloy3d_texture_transform_regression texture_transform_regression.mm)
target_include_directories(alloy3d_texture_transform_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_texture_transform_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_texture_transform_regression shaders)
add_test(NAME texture_transform_regression COMMAND alloy3d_texture_transform_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
  ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(texture_transform_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_open_world_probe ../tools/open_world_probe.mm)
target_include_directories(alloy3d_open_world_probe PRIVATE ../functions/internal)
target_link_libraries(alloy3d_open_world_probe PRIVATE Alloy3D::application)
add_dependencies(alloy3d_open_world_probe shaders alloy3d_open_world_assets)
add_test(NAME open_world_streaming COMMAND alloy3d_open_world_probe
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${OPEN_WORLD_ASSETS} ${CMAKE_BINARY_DIR}/open-world-preview)
set_tests_properties(open_world_streaming PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 120)

add_executable(alloy3d_town_building town_building.cpp)
target_include_directories(alloy3d_town_building PRIVATE ../samples/river_town)
target_link_libraries(alloy3d_town_building PRIVATE Alloy3D::functions)
add_test(NAME town_building COMMAND alloy3d_town_building)

add_executable(alloy3d_town_hlod town_hlod.mm)
target_include_directories(alloy3d_town_hlod PRIVATE ../functions/internal ../samples/river_town ../shaders)
target_link_libraries(alloy3d_town_hlod PRIVATE Alloy3D::application)
add_dependencies(alloy3d_town_hlod shaders)
add_test(NAME town_hlod COMMAND alloy3d_town_hlod
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(town_hlod PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_town_equipment town_equipment.cpp)
target_include_directories(alloy3d_town_equipment PRIVATE ../samples/river_town)
add_test(NAME town_equipment COMMAND alloy3d_town_equipment)

if(ALLOY3D_BUILD_MODEL_BENCH)
  add_dependencies(alloy3d_instance_bench alloy3d_open_world_assets)
  add_test(NAME instance_bench COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/instance_bench.py"
    $<TARGET_FILE:alloy3d_instance_bench> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
    ${CMAKE_SOURCE_DIR}/assets/tests/rendering ${OPEN_WORLD_ASSETS})
  set_tests_properties(instance_bench PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 90)
  add_test(NAME town_bench COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/town_bench.py"
    $<TARGET_FILE:alloy3d_town_bench> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
    ${CMAKE_SOURCE_DIR}/assets/tests/materials/unlit.glb)
  set_tests_properties(town_bench PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 90)
  add_test(NAME town_district_report COMMAND ${Python3_EXECUTABLE} -B
    "${CMAKE_CURRENT_SOURCE_DIR}/town_district_report.py" "${CMAKE_CURRENT_SOURCE_DIR}/../samples/river_town")
  add_test(NAME town_walls COMMAND ${Python3_EXECUTABLE} -B
    "${CMAKE_CURRENT_SOURCE_DIR}/town_walls.py" "${CMAKE_CURRENT_SOURCE_DIR}/../samples/river_town")
  set(ALLOY3D_TOWN_BUILD_DIR "" CACHE PATH "Optional external river town build with assets and building-lod")
  if(ALLOY3D_TOWN_BUILD_DIR)
    add_test(NAME town_building_replay COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/town_building_replay.py"
      $<TARGET_FILE:alloy3d_town_bench> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib "${ALLOY3D_TOWN_BUILD_DIR}")
    add_test(NAME town_six_buildings COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/town_six_buildings.py"
      $<TARGET_FILE:alloy3d_town_bench> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib "${ALLOY3D_TOWN_BUILD_DIR}")
    add_test(NAME town_district COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/town_district.py"
      $<TARGET_FILE:alloy3d_town_bench> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib "${ALLOY3D_TOWN_BUILD_DIR}")
    set_tests_properties(town_building_replay town_six_buildings town_district PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 120)
  endif()
  set(ALLOY3D_TOWN_CARGO_DIR "" CACHE PATH "Optional external river town cargo-shadow directory")
  if(ALLOY3D_TOWN_CARGO_DIR)
    add_test(NAME town_cargo_replay COMMAND alloy3d_town_bench
      ${CMAKE_BINARY_DIR}/shaders/shaders.metallib "${ALLOY3D_TOWN_CARGO_DIR}/town_a.json" --cargo-replay)
    add_test(NAME town_equipment_replay COMMAND alloy3d_town_bench
      ${CMAKE_BINARY_DIR}/shaders/shaders.metallib "${ALLOY3D_TOWN_CARGO_DIR}/town_a.json" --equipment-replay)
    set_tests_properties(town_cargo_replay town_equipment_replay PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 120)
  endif()
endif()

add_test(NAME open_world_replay COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/open_world_replay.py"
  $<TARGET_FILE:alloy3d_open_world_probe> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${OPEN_WORLD_ASSETS})
set_tests_properties(open_world_replay PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 120)

add_test(NAME open_world_hlod COMMAND ${Python3_EXECUTABLE} "${CMAKE_CURRENT_SOURCE_DIR}/hlod_regression.py"
  $<TARGET_FILE:alloy3d_open_world_probe> ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${OPEN_WORLD_ASSETS})
set_tests_properties(open_world_hlod PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 180)

add_test(NAME model_loader_lifetime COMMAND alloy3d_renderer_lifecycle 3
  ${CMAKE_SOURCE_DIR}/assets/tests/materials/mask_checker.glb)
set_tests_properties(model_loader_lifetime PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_open_world_navigation open_world_navigation.cpp)
target_link_libraries(alloy3d_open_world_navigation PRIVATE Alloy3D::application)
add_dependencies(alloy3d_open_world_navigation alloy3d_open_world_assets)
add_test(NAME open_world_navigation COMMAND alloy3d_open_world_navigation ${OPEN_WORLD_ASSETS})
set_tests_properties(open_world_navigation PROPERTIES TIMEOUT 20)

add_executable(alloy3d_bake_ibl ../tools/bake_ibl.cpp)
set(IBL_FIXTURES "${CMAKE_BINARY_DIR}/ibl-fixtures")
add_custom_command(OUTPUT "${IBL_FIXTURES}/white.ibl" "${IBL_FIXTURES}/red.ibl" "${IBL_FIXTURES}/directional.ibl"
 COMMAND ${CMAKE_COMMAND} -E make_directory "${IBL_FIXTURES}"
 COMMAND alloy3d_bake_ibl "${IBL_FIXTURES}/white.ibl" white 16
 COMMAND alloy3d_bake_ibl "${IBL_FIXTURES}/red.ibl" red 16
 COMMAND alloy3d_bake_ibl "${IBL_FIXTURES}/directional.ibl" directional 64
 DEPENDS alloy3d_bake_ibl)
add_custom_target(alloy3d_ibl_fixtures DEPENDS "${IBL_FIXTURES}/white.ibl" "${IBL_FIXTURES}/red.ibl" "${IBL_FIXTURES}/directional.ibl")
add_executable(alloy3d_ibl_regression ibl_regression.mm)
target_include_directories(alloy3d_ibl_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_ibl_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_ibl_regression shaders alloy3d_ibl_fixtures)
add_test(NAME ibl_regression COMMAND alloy3d_ibl_regression ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/pbr ${IBL_FIXTURES})
set_tests_properties(ibl_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_background_regression background_regression.mm)
target_include_directories(alloy3d_background_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_background_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_background_regression shaders)
add_test(NAME background_regression COMMAND alloy3d_background_regression ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${CMAKE_SOURCE_DIR}/assets/tests/materials)
set_tests_properties(background_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_ui_order_regression ui_order_regression.mm)
target_include_directories(alloy3d_ui_order_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_ui_order_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_ui_order_regression shaders)
add_test(NAME ui_order_regression COMMAND alloy3d_ui_order_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib)
set_tests_properties(ui_order_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

add_executable(alloy3d_external_texture_regression external_texture_regression.mm)
target_include_directories(alloy3d_external_texture_regression PRIVATE ../functions/internal)
target_link_libraries(alloy3d_external_texture_regression PRIVATE Alloy3D::application)
add_dependencies(alloy3d_external_texture_regression shaders)
set(EXTERNAL_TEXTURE_FIXTURES "${CMAKE_BINARY_DIR}/external-texture-fixtures")
add_custom_command(OUTPUT "${EXTERNAL_TEXTURE_FIXTURES}/assets/models/chunks/detail/shared_external.glb"
  COMMAND ${Python3_EXECUTABLE} "${CMAKE_SOURCE_DIR}/tools/generate_external_texture_fixtures.py"
    "${CMAKE_SOURCE_DIR}/assets/tests" "${EXTERNAL_TEXTURE_FIXTURES}"
  DEPENDS "${CMAKE_SOURCE_DIR}/tools/generate_external_texture_fixtures.py"
    "${CMAKE_SOURCE_DIR}/assets/tests/pbr/shared_texture.glb"
    "${CMAKE_SOURCE_DIR}/assets/tests/pbr/packed.glb"
    "${CMAKE_SOURCE_DIR}/assets/tests/normals/tilted.glb"
    "${CMAKE_SOURCE_DIR}/assets/tests/normals/mirrored_uv.glb" VERBATIM)
add_custom_target(alloy3d_external_texture_fixtures DEPENDS "${EXTERNAL_TEXTURE_FIXTURES}/assets/models/chunks/detail/shared_external.glb")
add_dependencies(alloy3d_external_texture_regression alloy3d_external_texture_fixtures)
add_dependencies(alloy3d_a3m_regression alloy3d_external_texture_fixtures)
add_dependencies(alloy3d_renderer_lifecycle alloy3d_external_texture_fixtures)
add_test(NAME model_texture_api COMMAND alloy3d_renderer_lifecycle 0
  ${CMAKE_SOURCE_DIR}/assets/tests/materials/mask_checker.glb
  ${EXTERNAL_TEXTURE_FIXTURES}/assets/models/chunks/detail)
set_tests_properties(model_texture_api PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_test(NAME occlusion_api COMMAND ${Python3_EXECUTABLE} -B "${CMAKE_CURRENT_SOURCE_DIR}/occlusion_api.py"
  $<TARGET_FILE:alloy3d_renderer_lifecycle> "${CMAKE_SOURCE_DIR}/assets/tests/materials")
set_tests_properties(occlusion_api PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)
add_test(NAME external_texture_regression COMMAND alloy3d_external_texture_regression
  ${CMAKE_BINARY_DIR}/shaders/shaders.metallib ${EXTERNAL_TEXTURE_FIXTURES})
set_tests_properties(external_texture_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77 TIMEOUT 90)

add_executable(alloy3d_light_grid_regression light_grid_regression.mm)
target_include_directories(alloy3d_light_grid_regression PRIVATE ../functions/src ../shaders)
target_link_libraries(alloy3d_light_grid_regression PRIVATE Alloy3D::application)
add_test(NAME light_grid_regression COMMAND alloy3d_light_grid_regression)
set_tests_properties(light_grid_regression PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1" SKIP_RETURN_CODE 77)

if(TARGET alloy3d_glb_checker)
  add_test(NAME glb_checker COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/glb_checker.py"
    "$<TARGET_FILE:alloy3d_glb_checker>" "${CMAKE_SOURCE_DIR}/assets")
  set_tests_properties(glb_checker PROPERTIES ENVIRONMENT "MTL_DEBUG_LAYER=1"
    SKIP_RETURN_CODE 77 TIMEOUT 120)
endif()
