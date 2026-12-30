add_executable(bench_calls bench_calls.cpp)
target_link_libraries(bench_calls PRIVATE remote::remote remote_project_options)
