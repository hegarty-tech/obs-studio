cmake_minimum_required(VERSION 3.28...3.30)

option(ENABLE_AUDIO_UNITS "Enable the Audio Unit (AUv2/AUv3) effect filter" ON)
if(NOT ENABLE_AUDIO_UNITS)
  target_disable(mac-audiounit)
  return()
endif()

add_library(mac-audiounit MODULE)
add_library(OBS::audiounit ALIAS mac-audiounit)

target_sources(mac-audiounit PRIVATE AUPlugin.h AUPlugin.mm audio-unit-filter.mm)

target_compile_features(mac-audiounit PRIVATE cxx_std_17)

target_link_libraries(
  mac-audiounit
  PRIVATE
    OBS::libobs
    "$<LINK_LIBRARY:FRAMEWORK,AppKit.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,AudioToolbox.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,AVFoundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreAudioKit.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Foundation.framework>"
)

set_target_properties_obs(
  mac-audiounit
  PROPERTIES FOLDER plugins
             PREFIX ""
             XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
             XCODE_ATTRIBUTE_CLANG_WARN_SUSPICIOUS_IMPLICIT_CONVERSION YES
)
