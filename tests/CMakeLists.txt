include(Catch)

add_executable(remote_tests
        test_client_server.cpp
        test_error.cpp
        test_generator.cpp
        test_introspection.cpp
        test_procedure.cpp
        test_protocol.cpp
        test_retry.cpp
        test_stream.cpp
        test_transport.cpp
        test_unique_function.cpp)
target_link_libraries(remote_tests PRIVATE remote::remote Catch2::Catch2WithMain remote_project_options)

catch_discover_tests(remote_tests DISCOVERY_MODE PRE_TEST)
