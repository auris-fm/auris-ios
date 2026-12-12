# Install script for directory: /var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml

# Set the install prefix
if(NOT DEFINED CMAKE_INSTALL_PREFIX)
  set(CMAKE_INSTALL_PREFIX "/usr/local")
endif()
string(REGEX REPLACE "/$" "" CMAKE_INSTALL_PREFIX "${CMAKE_INSTALL_PREFIX}")

# Set the install configuration name.
if(NOT DEFINED CMAKE_INSTALL_CONFIG_NAME)
  if(BUILD_TYPE)
    string(REGEX REPLACE "^[^A-Za-z0-9_]+" ""
           CMAKE_INSTALL_CONFIG_NAME "${BUILD_TYPE}")
  else()
    set(CMAKE_INSTALL_CONFIG_NAME "Release")
  endif()
  message(STATUS "Install configuration: \"${CMAKE_INSTALL_CONFIG_NAME}\"")
endif()

# Set the component getting installed.
if(NOT CMAKE_INSTALL_COMPONENT)
  if(COMPONENT)
    message(STATUS "Install component: \"${COMPONENT}\"")
    set(CMAKE_INSTALL_COMPONENT "${COMPONENT}")
  else()
    set(CMAKE_INSTALL_COMPONENT)
  endif()
endif()

# Is this installation the result of a crosscompile?
if(NOT DEFINED CMAKE_CROSSCOMPILING)
  set(CMAKE_CROSSCOMPILING "TRUE")
endif()

# Set path to fallback-tool for dependency-resolution.
if(NOT DEFINED CMAKE_OBJDUMP)
  set(CMAKE_OBJDUMP "/usr/bin/objdump")
endif()

if(NOT CMAKE_INSTALL_LOCAL_ONLY)
  # Include the install script for the subdirectory.
  include("/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/src/cmake_install.cmake")
endif()

if(CMAKE_INSTALL_COMPONENT STREQUAL "Unspecified" OR NOT CMAKE_INSTALL_COMPONENT)
  file(INSTALL DESTINATION "${CMAKE_INSTALL_PREFIX}/lib" TYPE STATIC_LIBRARY FILES "/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/src/libggml.a")
  if(EXISTS "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml.a" AND
     NOT IS_SYMLINK "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml.a")
    execute_process(COMMAND "/usr/bin/ranlib" "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml.a")
  endif()
endif()

if(CMAKE_INSTALL_COMPONENT STREQUAL "Unspecified" OR NOT CMAKE_INSTALL_COMPONENT)
  file(INSTALL DESTINATION "${CMAKE_INSTALL_PREFIX}/include" TYPE FILE FILES
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-cpu.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-alloc.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-backend.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-blas.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-cann.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-cpp.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-cuda.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-opt.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-metal.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-rpc.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-virtgpu.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-sycl.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-vulkan.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-webgpu.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-zendnn.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/ggml-openvino.h"
    "/var/folders/v3/wk_148693jd3sk8490hmflxm0000gn/T/auris-llama-cpp/0eadefebd3f8f92a86d634a0e5b8fffc9dc792c0/ggml/include/gguf.h"
    )
endif()

if(CMAKE_INSTALL_COMPONENT STREQUAL "Unspecified" OR NOT CMAKE_INSTALL_COMPONENT)
  file(INSTALL DESTINATION "${CMAKE_INSTALL_PREFIX}/lib" TYPE STATIC_LIBRARY FILES "/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/src/libggml-base.a")
  if(EXISTS "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml-base.a" AND
     NOT IS_SYMLINK "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml-base.a")
    execute_process(COMMAND "/usr/bin/ranlib" "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/lib/libggml-base.a")
  endif()
endif()

if(CMAKE_INSTALL_COMPONENT STREQUAL "Unspecified" OR NOT CMAKE_INSTALL_COMPONENT)
  file(INSTALL DESTINATION "${CMAKE_INSTALL_PREFIX}/lib/cmake/ggml" TYPE FILE FILES
    "/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/ggml-config.cmake"
    "/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/ggml-config-version.cmake"
    )
endif()

string(REPLACE ";" "\n" CMAKE_INSTALL_MANIFEST_CONTENT
       "${CMAKE_INSTALL_MANIFEST_FILES}")
if(CMAKE_INSTALL_LOCAL_ONLY)
  file(WRITE "/Users/dev/code/auris/auris-ios/main/ThirdParty/llama-cpp-build/ios-device/ggml/install_local_manifest.txt"
     "${CMAKE_INSTALL_MANIFEST_CONTENT}")
endif()
