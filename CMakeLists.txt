cmake_minimum_required(VERSION 3.24)

project(remote
        VERSION 0.4.0
        DESCRIPTION "Typed msgpack-rpc for C++20, built on Boost.Asio coroutines"
        HOMEPAGE_URL "https://github.com/polaris/remote"
        LANGUAGES CXX)

option(REMOTE_BUILD_TESTS "Build the tests" ${PROJECT_IS_TOP_LEVEL})
option(REMOTE_BUILD_EXAMPLES "Build the examples" ${PROJECT_IS_TOP_LEVEL})
option(REMOTE_BUILD_BENCHMARKS "Build the benchmarks" OFF)
set(REMOTE_SANITIZERS "" CACHE STRING "Sanitizers to build with, for example address,undefined or thread")
option(REMOTE_WARNINGS_AS_ERRORS "Treat compiler warnings as errors" OFF)
option(REMOTE_CLANG_TIDY "Run clang-tidy on this project's sources while building" OFF)
option(REMOTE_BUILD_FUZZERS "Build the libFuzzer harnesses in fuzz/, which need Clang with libFuzzer" OFF)
set(REMOTE_FUZZ_SECONDS 30 CACHE STRING "How long each fuzzer runs as a test")

# A fuzzer without sanitizers finds only the bugs that crash.
if(REMOTE_BUILD_FUZZERS AND NOT REMOTE_SANITIZERS)
    set(REMOTE_SANITIZERS address,undefined)
endif()

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

include(GNUInstallDirs)
include(CMakePackageConfigHelpers)

find_package(Boost 1.85 REQUIRED CONFIG)
find_package(msgpack-cxx REQUIRED CONFIG)
find_package(Threads REQUIRED)

# Build settings for the targets of this project; not propagated to consumers.
add_library(remote_project_options INTERFACE)
target_compile_definitions(remote_project_options INTERFACE BOOST_ASIO_NO_DEPRECATED)
if(MSVC)
    # /bigobj: the tests of client and server need more sections than an object file holds by
    # default (C1128).
    target_compile_options(remote_project_options INTERFACE /W4 /bigobj $<$<BOOL:${REMOTE_WARNINGS_AS_ERRORS}>:/WX>)
else()
    target_compile_options(remote_project_options INTERFACE
            -Wall -Wextra -Wpedantic -Wshadow -Wconversion -Wsign-conversion
            $<$<BOOL:${REMOTE_WARNINGS_AS_ERRORS}>:-Werror>)
endif()
if(REMOTE_SANITIZERS)
    target_compile_options(remote_project_options INTERFACE -fsanitize=${REMOTE_SANITIZERS} -fno-omit-frame-pointer)
    target_link_options(remote_project_options INTERFACE -fsanitize=${REMOTE_SANITIZERS})
    # By default, UBSan reports undefined behavior and goes on, so a test that runs into it
    # still passes. Stopping makes the test fail.
    if(REMOTE_SANITIZERS MATCHES "undefined")
        target_compile_options(remote_project_options INTERFACE -fno-sanitize-recover=undefined)
    endif()
    # Asio keeps small blocks that are freed in a cache of the thread, for reuse. A sanitizer
    # would not see them freed, so it could not report their use after free.
    target_compile_definitions(remote_project_options INTERFACE BOOST_ASIO_DISABLE_SMALL_BLOCK_RECYCLING)
endif()
if(REMOTE_BUILD_FUZZERS)
    include(CheckCXXSourceCompiles)
    set(CMAKE_REQUIRED_LINK_OPTIONS -fsanitize=fuzzer)
    check_cxx_source_compiles([[
        #include <cstddef>
        #include <cstdint>
        extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *, std::size_t) { return 0; }
    ]] REMOTE_HAVE_LIBFUZZER)
    unset(CMAKE_REQUIRED_LINK_OPTIONS)
    if(NOT REMOTE_HAVE_LIBFUZZER)
        message(FATAL_ERROR "REMOTE_BUILD_FUZZERS needs a compiler with libFuzzer, such as Clang from LLVM. "
                            "Apple Clang has none.")
    endif()
    # The coverage that guides libFuzzer, for the library as well as the harnesses. Only the
    # harnesses link libFuzzer itself; see fuzz/CMakeLists.txt.
    target_compile_options(remote_project_options INTERFACE -fsanitize=fuzzer-no-link)
endif()

# Set before any target is created, so that it applies to the library, tests and examples.
if(REMOTE_CLANG_TIDY)
    # Prefer the version pinned in requirements.txt, installed into .venv.
    find_program(REMOTE_CLANG_TIDY_EXE NAMES clang-tidy HINTS ${PROJECT_SOURCE_DIR}/.venv/bin REQUIRED)
    set(CMAKE_CXX_CLANG_TIDY ${REMOTE_CLANG_TIDY_EXE})
    if(REMOTE_WARNINGS_AS_ERRORS)
        list(APPEND CMAKE_CXX_CLANG_TIDY --warnings-as-errors=*)
    endif()
endif()

add_library(remote
        src/call.cpp
        src/client.cpp
        src/connection.cpp
        src/context.cpp
        src/error.cpp
        src/introspection.cpp
        src/peer.cpp
        src/pipe.cpp
        src/protocol.cpp
        src/retry.cpp
        src/server.cpp
        src/session.cpp
        src/stream.cpp)
add_library(remote::remote ALIAS remote)
target_include_directories(remote PUBLIC
        $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
        $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>)
target_compile_features(remote PUBLIC cxx_std_20)
target_link_libraries(remote
        PUBLIC Boost::headers msgpack-cxx Threads::Threads
        PRIVATE $<BUILD_INTERFACE:remote_project_options>)
set_target_properties(remote PROPERTIES POSITION_INDEPENDENT_CODE ON)

if(REMOTE_BUILD_TESTS)
    find_package(Catch2 3 REQUIRED CONFIG)
    enable_testing()
    add_subdirectory(tests)
endif()

if(REMOTE_BUILD_EXAMPLES)
    add_subdirectory(examples)
endif()

if(REMOTE_BUILD_BENCHMARKS)
    add_subdirectory(bench)
endif()

if(REMOTE_BUILD_FUZZERS)
    enable_testing()
    add_subdirectory(fuzz)
endif()

install(TARGETS remote EXPORT remoteTargets)
install(DIRECTORY include/ DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
install(EXPORT remoteTargets
        NAMESPACE remote::
        DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/remote)
configure_package_config_file(cmake/remoteConfig.cmake.in
        ${CMAKE_CURRENT_BINARY_DIR}/remoteConfig.cmake
        INSTALL_DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/remote)
write_basic_package_version_file(${CMAKE_CURRENT_BINARY_DIR}/remoteConfigVersion.cmake
        COMPATIBILITY SameMinorVersion)
install(FILES
        ${CMAKE_CURRENT_BINARY_DIR}/remoteConfig.cmake
        ${CMAKE_CURRENT_BINARY_DIR}/remoteConfigVersion.cmake
        DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/remote)
