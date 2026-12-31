#
# Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
#
cmake_minimum_required(VERSION 3.21)

if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin" AND NOT CMAKE_OSX_ARCHITECTURES)
  set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "macOS architectures to build" FORCE)
endif()

project(Alloy3D
  VERSION 0.1.0
  DESCRIPTION "Lightweight C++/Objective-C++ 3D rendering library for macOS Metal"
  LANGUAGES CXX OBJCXX
)

include(GNUInstallDirs)
include(CMakePackageConfigHelpers)

option(ALLOY3D_BUILD_VIEWER "Build the bundled Alloy3D sample viewer app" ON)
option(ALLOY3D_BUILD_GLB_CHECKER "Build the interactive and command-line GLB checker" ${ALLOY3D_BUILD_VIEWER})
option(ALLOY3D_BUILD_FOREST "Build the forest atmosphere sample app" ${ALLOY3D_BUILD_VIEWER})
option(ALLOY3D_BUILD_OPEN_WORLD "Build the 5 km streaming sample" ${ALLOY3D_BUILD_VIEWER})
option(ALLOY3D_BUILD_RAIN_STREET "Build the Rain Street reference scene (requires two local GLBs)" OFF)
option(ALLOY3D_INSTALL "Enable install rules for Alloy3D library targets and headers" ON)
option(ALLOY3D_BUILD_CONVERTER "Build the GLB to A3M converter" ${ALLOY3D_BUILD_VIEWER})
option(ALLOY3D_BUILD_TESTS "Build Metal regression tests and render benchmark" OFF)
option(ALLOY3D_BUILD_MODEL_BENCH "Build the model load and rendering benchmark" ${ALLOY3D_BUILD_TESTS})

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

if(NOT APPLE)
  message(FATAL_ERROR "Alloy3D is a macOS Metal library. Configure on macOS with Xcode or Command Line Tools installed.")
endif()

if(NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64" AND NOT CMAKE_OSX_ARCHITECTURES MATCHES "(^|;)arm64($|;)")
  message(FATAL_ERROR "Alloy3D currently supports arm64 macOS builds only. Configure with -DCMAKE_OSX_ARCHITECTURES=arm64.")
endif()

find_program(XCRUN_EXECUTABLE xcrun REQUIRED)

execute_process(
  COMMAND "${XCRUN_EXECUTABLE}" -sdk macosx --show-sdk-path
  OUTPUT_VARIABLE MACOSX_SDK_PATH
  OUTPUT_STRIP_TRAILING_WHITESPACE
  RESULT_VARIABLE MACOSX_SDK_RESULT
  ERROR_VARIABLE MACOSX_SDK_ERROR
)
if(NOT MACOSX_SDK_RESULT EQUAL 0 OR NOT EXISTS "${MACOSX_SDK_PATH}")
  message(FATAL_ERROR "macOS SDK was not found via xcrun. Install/select Xcode or Command Line Tools.")
endif()

set(METAL_CHECK_DIR "${CMAKE_BINARY_DIR}/CMakeFiles/alloy3d-metal-check")
set(METAL_MODULE_CACHE_DIR "${CMAKE_BINARY_DIR}/CMakeFiles/MetalModuleCache")
file(MAKE_DIRECTORY "${METAL_CHECK_DIR}")
file(MAKE_DIRECTORY "${METAL_MODULE_CACHE_DIR}")
file(WRITE "${METAL_CHECK_DIR}/check.metal" "#include <metal_stdlib>\nusing namespace metal;\nkernel void alloy3d_check() {}\n")
execute_process(
  COMMAND "${XCRUN_EXECUTABLE}" -sdk macosx metal -fmodules-cache-path=${METAL_MODULE_CACHE_DIR} -o "${METAL_CHECK_DIR}/check.ir" -c "${METAL_CHECK_DIR}/check.metal"
  RESULT_VARIABLE METAL_CHECK_RESULT
  ERROR_VARIABLE METAL_CHECK_ERROR
  OUTPUT_QUIET
)
if(NOT METAL_CHECK_RESULT EQUAL 0)
  message(FATAL_ERROR "Metal shader compiler failed. Install/select a working Xcode Metal toolchain.\n${METAL_CHECK_ERROR}")
endif()
execute_process(
  COMMAND "${XCRUN_EXECUTABLE}" -sdk macosx metallib -o "${METAL_CHECK_DIR}/check.metallib" "${METAL_CHECK_DIR}/check.ir"
  RESULT_VARIABLE METALLIB_CHECK_RESULT
  ERROR_VARIABLE METALLIB_CHECK_ERROR
  OUTPUT_QUIET
)
if(NOT METALLIB_CHECK_RESULT EQUAL 0)
  message(FATAL_ERROR "Metal shader linker failed. Install/select a working Xcode Metal toolchain with metallib support.\n${METALLIB_CHECK_ERROR}")
endif()

find_library(METAL_FRAMEWORK Metal REQUIRED)
find_library(COCOA_FRAMEWORK Cocoa REQUIRED)
find_library(COREGRAPHICS_FRAMEWORK CoreGraphics REQUIRED)
find_library(METALKIT_FRAMEWORK MetalKit REQUIRED)
find_library(GAMECONTROLLER_FRAMEWORK GameController REQUIRED)
find_library(CORETEXT_FRAMEWORK CoreText REQUIRED)
find_library(COREIMAGE_FRAMEWORK CoreImage REQUIRED)
find_library(IMAGEIO_FRAMEWORK ImageIO REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)

add_subdirectory(shaders)
add_subdirectory(application)
add_subdirectory(functions)

add_library(Alloy3D::functions ALIAS functions)
add_library(Alloy3D::application ALIAS application)

if(ALLOY3D_BUILD_MODEL_BENCH)
  add_executable(alloy3d_model_bench samples/model_bench/main.mm)
  target_include_directories(alloy3d_model_bench PRIVATE functions/internal tests)
  target_link_libraries(alloy3d_model_bench PRIVATE Alloy3D::application)
  add_dependencies(alloy3d_model_bench shaders)

  add_executable(alloy3d_instance_bench samples/instance_bench/main.mm)
  target_include_directories(alloy3d_instance_bench PRIVATE functions/internal tests)
  target_link_libraries(alloy3d_instance_bench PRIVATE Alloy3D::application)
  add_dependencies(alloy3d_instance_bench shaders)

  add_executable(alloy3d_town_bench samples/river_town/bench.mm)
  target_include_directories(alloy3d_town_bench PRIVATE functions/internal tests shaders)
  target_link_libraries(alloy3d_town_bench PRIVATE Alloy3D::application)
  add_dependencies(alloy3d_town_bench shaders)

  # Opt-in comparison with externally authored AlloyModel fixtures.
  add_executable(alloy3d_wall_bench EXCLUDE_FROM_ALL samples/river_town/wall_bench.mm)
  target_include_directories(alloy3d_wall_bench PRIVATE functions/internal tests shaders)
  target_link_libraries(alloy3d_wall_bench PRIVATE Alloy3D::application)
  add_dependencies(alloy3d_wall_bench shaders)

  # Optional external replay. No city assets or scripts in the default build.
  add_executable(alloy3d_west_mall_bench EXCLUDE_FROM_ALL samples/west_mall/bench.mm)
  target_include_directories(alloy3d_west_mall_bench PRIVATE functions/internal tests shaders)
  target_link_libraries(alloy3d_west_mall_bench PRIVATE Alloy3D::application "-framework JavaScriptCore")
  add_dependencies(alloy3d_west_mall_bench shaders)
endif()

if(ALLOY3D_BUILD_CONVERTER)
  add_executable(alloy3d-convert tools/convert.mm)
  target_include_directories(alloy3d-convert PRIVATE functions/src third_party/cgltf)
  target_link_libraries(alloy3d-convert PRIVATE Alloy3D::functions)
endif()

target_link_libraries(functions
  PUBLIC
    z
    ${METAL_FRAMEWORK}
    ${METALKIT_FRAMEWORK}
    ${GAMECONTROLLER_FRAMEWORK}
    ${CORETEXT_FRAMEWORK}
    ${COREIMAGE_FRAMEWORK}
    ${IMAGEIO_FRAMEWORK}
    ${COREGRAPHICS_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
)
target_link_libraries(application
  PUBLIC
    functions
    ${COCOA_FRAMEWORK}
    ${METALKIT_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
)

if(ALLOY3D_BUILD_OPEN_WORLD OR ALLOY3D_BUILD_TESTS)
  find_package(Python3 REQUIRED COMPONENTS Interpreter)
  set(OPEN_WORLD_ASSETS "${CMAKE_BINARY_DIR}/open-world-assets")
  add_custom_command(OUTPUT "${OPEN_WORLD_ASSETS}/world.txt"
    COMMAND ${Python3_EXECUTABLE} "${CMAKE_SOURCE_DIR}/tools/generate_open_world.py" "${OPEN_WORLD_ASSETS}"
    DEPENDS tools/generate_open_world.py tools/open_world_assets.py tools/generate_forest_assets.py
      assets/samples/open_world/material-atlas.png assets/samples/open_world/foliage-atlas.png
      assets/samples/open_world/meadow.png
    COMMENT "Generate original 5 km world assets" VERBATIM)
  add_custom_target(alloy3d_open_world_assets DEPENDS "${OPEN_WORLD_ASSETS}/world.txt")
endif()

if(ALLOY3D_BUILD_OPEN_WORLD)
  add_executable(alloy3d_open_world MACOSX_BUNDLE samples/open_world/main.mm)
  target_link_libraries(alloy3d_open_world PRIVATE Alloy3D::application)
  set_target_properties(alloy3d_open_world PROPERTIES MACOSX_BUNDLE_GUI_IDENTIFIER org.suzukiz.alloy3d.open-world)
  add_dependencies(alloy3d_open_world shaders alloy3d_open_world_assets)
  set_property(TARGET alloy3d_open_world APPEND PROPERTY LINK_DEPENDS
    "${OPEN_WORLD_ASSETS}/world.txt" "${CMAKE_BINARY_DIR}/shaders/shaders.metallib")
  add_custom_command(TARGET alloy3d_open_world POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "$<TARGET_BUNDLE_DIR:alloy3d_open_world>/Contents/Resources/shaders"
    COMMAND ${CMAKE_COMMAND} -E copy_directory "${OPEN_WORLD_ASSETS}" "$<TARGET_BUNDLE_DIR:alloy3d_open_world>/Contents/Resources/open-world"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CMAKE_BINARY_DIR}/shaders/shaders.metallib" "$<TARGET_BUNDLE_DIR:alloy3d_open_world>/Contents/Resources/shaders/shaders.metallib")
endif()

if(ALLOY3D_BUILD_GLB_CHECKER OR ALLOY3D_BUILD_TESTS)
  add_executable(alloy3d_bake_ibl tools/bake_ibl.cpp)
endif()

if(ALLOY3D_BUILD_GLB_CHECKER)
  set(CHECKER_STUDIO "${CMAKE_CURRENT_BINARY_DIR}/studio.ibl")
  add_custom_command(OUTPUT "${CHECKER_STUDIO}"
    COMMAND alloy3d_bake_ibl "${CHECKER_STUDIO}" studio 128
    DEPENDS alloy3d_bake_ibl VERBATIM)
  set_source_files_properties("${CHECKER_STUDIO}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  add_executable(alloy3d_glb_checker MACOSX_BUNDLE
    "${CHECKER_STUDIO}"
    samples/glb_checker/main.mm samples/glb_checker/scene.mm samples/glb_checker/check.mm
    samples/glb_checker/overlaps.mm samples/glb_checker/highlight.mm)
  target_compile_options(alloy3d_glb_checker PRIVATE -fobjc-arc)
  target_include_directories(alloy3d_glb_checker PRIVATE functions/internal third_party/cgltf)
  target_link_libraries(alloy3d_glb_checker PRIVATE Alloy3D::functions ${COCOA_FRAMEWORK})
  set_target_properties(alloy3d_glb_checker PROPERTIES
    MACOSX_BUNDLE_GUI_IDENTIFIER org.suzukiz.alloy3d.glb-checker
    MACOSX_BUNDLE_BUNDLE_NAME "Alloy3D GLB Checker")
  add_dependencies(alloy3d_glb_checker shaders)
  set_property(TARGET alloy3d_glb_checker APPEND PROPERTY LINK_DEPENDS
    "${CMAKE_BINARY_DIR}/shaders/shaders.metallib")
  add_custom_command(TARGET alloy3d_glb_checker POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "$<TARGET_BUNDLE_DIR:alloy3d_glb_checker>/Contents/Resources/shaders"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CMAKE_BINARY_DIR}/shaders/shaders.metallib"
      "$<TARGET_BUNDLE_DIR:alloy3d_glb_checker>/Contents/Resources/shaders/shaders.metallib")
endif()

if(ALLOY3D_BUILD_RAIN_STREET)
  add_subdirectory(samples/rain_street)
endif()

if(ALLOY3D_BUILD_TESTS)
  enable_testing()
  add_subdirectory(tests)
endif()

if(ALLOY3D_BUILD_VIEWER)
  set(ALLOY3D_VIEWER_SOURCES
    samples/viewer/main.cpp
  )

  add_executable(alloy3d_viewer MACOSX_BUNDLE ${ALLOY3D_VIEWER_SOURCES})
  target_link_libraries(alloy3d_viewer
    PRIVATE
      Alloy3D::application
  )

  set(SHADERS_LIB ${CMAKE_BINARY_DIR}/shaders/shaders.metallib)
  set(ALLOY3D_SAMPLE_RESOURCES
    assets/samples/models/animated_bouncer.glb
    assets/samples/models/cube_jump.glb
    assets/samples/models/sample_cube.glb
    assets/samples/models/sample_mdl.glb
  )

  set_target_properties(alloy3d_viewer PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_FRAMEWORK_IDENTIFIER org.suzukiz.alloy3d.viewer
  )

  foreach(RFILES ${ALLOY3D_SAMPLE_RESOURCES})
    file(RELATIVE_PATH fname "${CMAKE_CURRENT_SOURCE_DIR}/assets/samples" "${CMAKE_CURRENT_SOURCE_DIR}/${RFILES}")
    get_filename_component(fdir ${fname} DIRECTORY)
    set_source_files_properties(${RFILES} PROPERTIES MACOSX_PACKAGE_LOCATION "Resources/${fdir}")
    add_custom_command(TARGET alloy3d_viewer POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E copy_if_different
        ${CMAKE_CURRENT_SOURCE_DIR}/${RFILES}
        $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/${fname}
      COMMENT "COPY: ${RFILES}"
    )
  endforeach()

  foreach(JOINT_COUNT 25 100 200)
    set_property(TARGET alloy3d_viewer APPEND PROPERTY LINK_DEPENDS
      ${CMAKE_CURRENT_SOURCE_DIR}/assets/tests/animation/rig_${JOINT_COUNT}.glb)
    add_custom_command(TARGET alloy3d_viewer POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E make_directory
        $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/models
      COMMAND ${CMAKE_COMMAND} -E copy_if_different
        ${CMAKE_CURRENT_SOURCE_DIR}/assets/tests/animation/rig_${JOINT_COUNT}.glb
        $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/models/rig_${JOINT_COUNT}.glb
      COMMENT "COPY: animation fixture (${JOINT_COUNT} joints)"
    )
  endforeach()

  foreach(MATERIAL_FIXTURE opaque_alpha mask_checker blend_red blend_blue single_sided double_sided unlit)
    set_property(TARGET alloy3d_viewer APPEND PROPERTY LINK_DEPENDS
      ${CMAKE_CURRENT_SOURCE_DIR}/assets/tests/materials/${MATERIAL_FIXTURE}.glb)
    add_custom_command(TARGET alloy3d_viewer POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E copy_if_different
        ${CMAKE_CURRENT_SOURCE_DIR}/assets/tests/materials/${MATERIAL_FIXTURE}.glb
        $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/models/${MATERIAL_FIXTURE}.glb
      COMMENT "COPY: material fixture (${MATERIAL_FIXTURE})"
    )
  endforeach()

  add_dependencies(alloy3d_viewer shaders)
  add_custom_command(TARGET alloy3d_viewer POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory
      $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/shaders
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
      ${SHADERS_LIB}
      $<TARGET_FILE_DIR:alloy3d_viewer>/../Resources/shaders/shaders.metallib
    COMMENT "COPY: Shader Library"
  )
endif()

if(ALLOY3D_BUILD_FOREST)
  add_executable(alloy3d_forest MACOSX_BUNDLE samples/forest/main.cpp)
  target_link_libraries(alloy3d_forest PRIVATE Alloy3D::application)
  set_target_properties(alloy3d_forest PROPERTIES
    MACOSX_BUNDLE_GUI_IDENTIFIER org.suzukiz.alloy3d.forest)
  set(FOREST_ASSETS ground tree tree_2 tree_3 crown crown_2 crown_3
                leaves leaves_2 leaves_3 crown_lod crown_lod_2 crown_lod_3
                leaves_lod leaves_lod_2 leaves_lod_3 grass fern rock beam mote water droplet)
  foreach(VARIANT RANGE 1 3)
    foreach(VIEW RANGE 0 7)
      list(APPEND FOREST_ASSETS "billboard_${VARIANT}_${VIEW}")
    endforeach()
  endforeach()
  foreach(ASSET IN LISTS FOREST_ASSETS)
    set(RESOURCE "${CMAKE_CURRENT_SOURCE_DIR}/assets/samples/forest/${ASSET}.glb")
    target_sources(alloy3d_forest PRIVATE "${RESOURCE}")
    set_source_files_properties("${RESOURCE}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources/forest)
  endforeach()
  add_dependencies(alloy3d_forest shaders)
  set_property(TARGET alloy3d_forest APPEND PROPERTY LINK_DEPENDS
    ${CMAKE_BINARY_DIR}/shaders/shaders.metallib)
  add_custom_command(TARGET alloy3d_forest POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory
      $<TARGET_BUNDLE_DIR:alloy3d_forest>/Contents/Resources/shaders
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
      ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
      $<TARGET_BUNDLE_DIR:alloy3d_forest>/Contents/Resources/shaders/shaders.metallib)
endif()

if(ALLOY3D_INSTALL)
  install(TARGETS functions application
    EXPORT Alloy3DTargets
    ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}
    LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
    INCLUDES DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}
  )
  install(DIRECTORY include/ DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
  install(FILES ${CMAKE_BINARY_DIR}/shaders/shaders.metallib
    DESTINATION ${CMAKE_INSTALL_DATADIR}/alloy3d/shaders
    OPTIONAL
  )

  write_basic_package_version_file(
    ${CMAKE_CURRENT_BINARY_DIR}/Alloy3DConfigVersion.cmake
    VERSION ${PROJECT_VERSION}
    COMPATIBILITY SameMajorVersion
  )
  configure_package_config_file(
    cmake/Alloy3DConfig.cmake.in
    ${CMAKE_CURRENT_BINARY_DIR}/Alloy3DConfig.cmake
    INSTALL_DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/Alloy3D
  )
  install(EXPORT Alloy3DTargets
    NAMESPACE Alloy3D::
    DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/Alloy3D
  )
  install(FILES
    ${CMAKE_CURRENT_BINARY_DIR}/Alloy3DConfig.cmake
    ${CMAKE_CURRENT_BINARY_DIR}/Alloy3DConfigVersion.cmake
    DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/Alloy3D
  )
endif()
