set(ALLOY3D_STREET_GLB "" CACHE FILEPATH "Kirisame static Street.glb with calibrated lamps")
set(ALLOY3D_MIO_GLB "" CACHE FILEPATH "Mio STRIDE animated GLB")
add_executable(alloy3d_rain_street MACOSX_BUNDLE main.mm)
target_link_libraries(alloy3d_rain_street PRIVATE Alloy3D::application)
target_include_directories(alloy3d_rain_street PRIVATE ../../application/src)
target_compile_options(alloy3d_rain_street PRIVATE -fobjc-arc)
set_target_properties(alloy3d_rain_street PROPERTIES MACOSX_BUNDLE_GUI_IDENTIFIER org.suzukiz.alloy3d.rain-street)
add_dependencies(alloy3d_rain_street shaders)
set(resources "$<TARGET_BUNDLE_DIR:alloy3d_rain_street>/Contents/Resources")
set(library "${CMAKE_BINARY_DIR}/shaders/shaders.metallib")
foreach(asset IN ITEMS ALLOY3D_STREET_GLB ALLOY3D_MIO_GLB)
  if(NOT EXISTS "${${asset}}" OR IS_DIRECTORY "${${asset}}")
    message(FATAL_ERROR "Rain Street requires -D${asset}=/path/to/model.glb")
  endif()
endforeach()
set_property(TARGET alloy3d_rain_street APPEND PROPERTY LINK_DEPENDS
  "${library}" "${ALLOY3D_STREET_GLB}" "${ALLOY3D_MIO_GLB}")
add_custom_command(TARGET alloy3d_rain_street POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E make_directory "${resources}/shaders"
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${library}" "${resources}/shaders/shaders.metallib"
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${ALLOY3D_STREET_GLB}" "${resources}/Street.glb"
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${ALLOY3D_MIO_GLB}" "${resources}/Mio.glb" VERBATIM)
