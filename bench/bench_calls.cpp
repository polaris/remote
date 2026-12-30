// Measures the throughput of calls over loopback TCP.
//
//     bench_calls [runs]
//
// Client and server run on separate io_contexts, each on its own thread. Every scenario runs
// `runs` times (default 5); the table shows the median and the range.

#include <remote/remote.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/use_future.hpp>

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <exception>
#include <string>
#include <thread>
#include <vector>

namespace asio = boost::asio;

namespace {

namespace api {

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"echo", std::string(std::string)> echo;

}   // namespace api

struct scenario {
    const char *name;
    int workers;            // concurrent callers, each with one call in flight
    int calls_per_worker;
    std::size_t payload;    // bytes echoed per call; 0 calls add
};

constexpr scenario scenarios[] = {
        {"sequential, 1 call in flight", 1, 20000, 0},
        {"pipelined, 64 calls in flight", 64, 1000, 0},
        {"pipelined, 16 calls of 64 KiB", 16, 200, std::size_t{64} * 1024},
};

// The client outlives every worker: main() waits for the scenario to finish.
// NOLINTNEXTLINE(cppcoreguidelines-avoid-reference-coroutine-parameters)
asio::awaitable<void> worker(remote::client &client, const scenario &s) {
    const std::string payload(s.payload, 'x');
    for (int i = 0; i < s.calls_per_worker; ++i) {
        if (s.payload == 0) {
            co_await client.async_call(api::add(i, 1), asio::use_awaitable);
        } else {
            co_await client.async_call(api::echo(payload), asio::use_awaitable);
        }
    }
}

// Returns the time it takes to run all workers of a scenario.
// NOLINTNEXTLINE(cppcoreguidelines-avoid-reference-coroutine-parameters)
asio::awaitable<double> run(remote::client &client, const scenario &s) {
    const auto executor = co_await asio::this_coro::executor;
    asio::steady_timer all_done{executor, asio::steady_timer::time_point::max()};
    int remaining = s.workers;
    std::exception_ptr failure;
    const auto start = std::chrono::steady_clock::now();
    for (int i = 0; i < s.workers; ++i) {
        asio::co_spawn(executor, worker(client, s), [&](const std::exception_ptr &ex) {
            if (ex) {
                failure = ex;
            }
            if (--remaining == 0) {
                all_done.cancel();
            }
        });
    }
    co_await all_done.async_wait(asio::as_tuple(asio::use_awaitable));
    const std::chrono::duration<double> elapsed = std::chrono::steady_clock::now() - start;
    if (failure) {
        std::rethrow_exception(failure);
    }
    co_return elapsed.count();
}

}   // namespace

int main(int argc, char *argv[]) {
    try {
        const int runs = argc > 1 ? std::stoi(argv[1]) : 5;

        asio::io_context server_io{1};
        remote::server server{server_io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
        server.add_procedure(api::add, [](int a, int b) { return a + b; });
        server.add_procedure(api::echo, [](std::string s) { return s; });
        server.start();
        std::thread server_thread{[&server_io] { server_io.run(); }};

        asio::io_context client_io{1};
        auto work = asio::make_work_guard(client_io);
        std::thread client_thread{[&client_io] { client_io.run(); }};
        remote::client client{client_io.get_executor()};
        client.async_connect(server.local_endpoint(), asio::use_future).get();

        std::printf("%-32s %8s %10s %12s %10s %18s\n", "scenario", "calls", "median s", "calls/s", "MB/s",
                    "range calls/s");
        for (const auto &s : scenarios) {
            std::vector<double> seconds;
            for (int r = 0; r < runs; ++r) {
                seconds.push_back(asio::co_spawn(client_io, run(client, s), asio::use_future).get());
            }
            std::ranges::sort(seconds);
            const double median = seconds[seconds.size() / 2];
            const double calls = static_cast<double>(s.workers) * s.calls_per_worker;
            // Each call carries the payload twice: in the request and in the response.
            const double megabytes = calls * 2.0 * static_cast<double>(s.payload) / 1e6;
            std::printf("%-32s %8.0f %10.3f %12.0f %10.1f %8.0f - %7.0f\n", s.name, calls, median, calls / median,
                        megabytes / median, calls / seconds.back(), calls / seconds.front());
        }

        client.close();
        work.reset();
        client_thread.join();
        server.stop();
        server_thread.join();
    } catch (const std::exception &ex) {
        std::fprintf(stderr, "error: %s\n", ex.what());
        return 1;
    }
    return 0;
}
