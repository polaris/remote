# libFuzzer harnesses for the code that reads what the other side sends; see the section on
# fuzzing in README.md.
foreach(harness IN ITEMS parse_message receive)
    add_executable(fuzz_${harness} fuzz_${harness}.cpp)
    target_link_libraries(fuzz_${harness} PRIVATE remote::remote remote_project_options)
    target_link_options(fuzz_${harness} PRIVATE -fsanitize=fuzzer)

    # As a test, each harness fuzzes for REMOTE_FUZZ_SECONDS, starting from its seeds. libFuzzer
    # adds the inputs that reach new code to the first directory it is given, so that one is in
    # the build tree, and it writes the input of a finding into the build tree as well.
    set(found ${CMAKE_CURRENT_BINARY_DIR}/corpus/${harness})
    file(MAKE_DIRECTORY ${found})
    add_test(NAME fuzz_${harness}
             COMMAND fuzz_${harness}
                     -max_total_time=${REMOTE_FUZZ_SECONDS}
                     -dict=${CMAKE_CURRENT_SOURCE_DIR}/msgpack_rpc.dict
                     -artifact_prefix=${CMAKE_CURRENT_BINARY_DIR}/
                     ${found} ${CMAKE_CURRENT_SOURCE_DIR}/corpus/${harness})
endforeach()
