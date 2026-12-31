#include <remote/remote.h>
#include <remote/detail/retry.h>

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/experimental/awaitable_operators.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/system/system_error.hpp>

#include <chrono>
#include <cstddef>
#include <exception>
#include <memory>
#include <optional>
#include <stdexcept>
#include <tuple>
#include <type_traits>
#include <utility>

namespace asio = boost::asio;
using namespace asio::experimental::awaitable_operators;
using namespace std::chrono_literals;

namespace {

constexpr auto test_timeout = 10s;

inline constexpr remote::procedure<"add", int(int, int), remote::idempotent> add;
// Returns how often the handlers of the server have run, this one included.
inline constexpr remote::procedure<"count", int()> count;
// Take as long as asked, then return how often the handlers have run, counted when they start.
inline constexpr remote::procedure<"slow", int(int), remote::idempotent> slow;
inline constexpr remote::procedure<"slow_unmarked", int(int)> slow_unmarked;
// Takes as long as asked the first time it runs, and no time after that.
inline constexpr remote::procedure<"slow_once", int(int), remote::idempotent> slow_once;

asio::ip::tcp::endpoint loopback() {
    return {asio::ip::address_v4::loopback(), 0};
}

boost::system::error_code code_of(const std::exception_ptr &ex) {
    return remote::detail::error_code_of(ex);
}

// A server with the procedures above, which counts how often their handlers have run.
class test_server {
public:
    test_server(asio::io_context &io, const asio::ip::tcp::endpoint &bind_to)
            : server_{io.get_executor(), bind_to} {
        server_.add_procedure(add, [](int a, int b) { return a + b; });
        server_.add_procedure(count, [this] { return ++runs_; });
        const auto take_time = [this](int milliseconds, bool always) -> asio::awaitable<int> {
            const int run = ++runs_;
            if (always || run == 1) {
                asio::steady_timer timer{co_await asio::this_coro::executor, std::chrono::milliseconds{milliseconds}};
                co_await timer.async_wait(asio::use_awaitable);
            }
            co_return run;
        };
        server_.add_procedure(slow, [take_time](int milliseconds) { return take_time(milliseconds, true); });
        server_.add_procedure(slow_unmarked, [take_time](int milliseconds) { return take_time(milliseconds, true); });
        server_.add_procedure(slow_once, [take_time](int milliseconds) { return take_time(milliseconds, false); });
        server_.start();
    }

    asio::ip::tcp::endpoint endpoint() const { return server_.local_endpoint(); }

    int runs() const noexcept { return runs_; }

    void stop() { server_.stop(); }

private:
    remote::server server_;
    int runs_ = 0;
};

// Runs the io_context until the coroutine completes, and returns its result. Fails the test
// instead of hanging if the coroutine takes too long.
template<typename T>
T run(asio::io_context &io, asio::awaitable<T> task) {
    // Only assigned when T is not void.
    std::optional<std::conditional_t<std::is_void_v<T>, int, T>> result;  // NOLINT(misc-const-correctness)
    std::exception_ptr error;
    bool done = false;
    asio::co_spawn(io, std::move(task), [&](const std::exception_ptr &ex, [[maybe_unused]] auto &&...value) {
        error = ex;
        if constexpr (!std::is_void_v<T>) {
            if (!ex) {
                result.emplace(std::move(value)...);
            }
        }
        done = true;
        io.stop();
    });
    io.restart();
    io.run_for(test_timeout);
    if (!done) {
        throw std::runtime_error{"the test did not finish in time"};
    }
    if (error) {
        std::rethrow_exception(error);
    }
    if constexpr (!std::is_void_v<T>) {
        return std::move(*result);
    }
}

asio::awaitable<void> sleep_for(std::chrono::milliseconds duration) {
    asio::steady_timer timer{co_await asio::this_coro::executor, duration};
    co_await timer.async_wait(asio::use_awaitable);
}

// Runs the io_context until it has nothing left to do. Returns false if it still had work
// when the test timeout ran out.
bool run_out_of_work(asio::io_context &io) {
    io.restart();
    io.run_for(test_timeout);
    return io.stopped();
}

}   // namespace

TEST_CASE("the waits between attempts double up to the limit, shortened by up to half", "[retry]") {
    const remote::detail::retry_policy policy{remote::options{.retry_delay = 100ms, .max_retry_delay = 1000ms}};
    // The randomness makes each wait differ: each is checked many times.
    const auto waits_within = [&](std::size_t failures, std::chrono::milliseconds longest) {
        for (int i = 0; i < 1000; ++i) {
            const auto wait = policy.wait_after(failures);
            if (wait < longest / 2 || wait > longest) {
                return false;
            }
        }
        return true;
    };
    CHECK(waits_within(1, 100ms));
    CHECK(waits_within(2, 200ms));
    CHECK(waits_within(3, 400ms));
    CHECK(waits_within(4, 800ms));
    CHECK(waits_within(5, 1000ms));
    CHECK(waits_within(1000, 1000ms));
}

TEST_CASE("the waits between attempts do not overflow", "[retry]") {
    const remote::detail::retry_policy policy{
            remote::options{.retry_delay = 1ms, .max_retry_delay = std::chrono::milliseconds::max()}};
    CHECK(policy.wait_after(1000) >= std::chrono::milliseconds::max() / 2);
}

TEST_CASE("options without retries mean one attempt, without waiting", "[retry]") {
    const remote::detail::retry_policy policy{
            remote::options{.max_attempts = 0, .retry_delay = -5ms, .max_retry_delay = -1ms}};
    CHECK(policy.max_attempts == 1);
    CHECK(policy.wait_after(3) == 0ms);
}

TEST_CASE("the error code of an exception is found if it has one", "[retry]") {
    CHECK(code_of(std::make_exception_ptr(boost::system::system_error{remote::error::overloaded}))
          == remote::error::overloaded);
    CHECK(!code_of(std::make_exception_ptr(std::runtime_error{"no code"})));
    CHECK(!code_of(nullptr));
}

TEST_CASE("idempotent calls that time out are sent again", "[retry]") {
    asio::io_context io;
    const test_server server{io, loopback()};
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 3, .retry_delay = 1ms, .max_retry_delay = 1ms}};
    run(io, client.async_connect(server.endpoint(), asio::use_awaitable));

    // The first attempt times out while its handler waits; the second one finds it quick.
    CHECK(run(io, client.async_call(slow_once(5000).with_timeout(100ms), asio::use_awaitable)) == 2);
    CHECK(server.runs() == 2);
}

TEST_CASE("calls that are not idempotent are not sent again after a timeout", "[retry]") {
    asio::io_context io;
    const test_server server{io, loopback()};
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 3, .retry_delay = 1ms, .max_retry_delay = 1ms}};
    run(io, client.async_connect(server.endpoint(), asio::use_awaitable));

    // The handler ran, and might have changed something: sending the call again could change it
    // twice.
    const std::exception_ptr ex = std::get<0>(
            run(io, client.async_call(slow_unmarked(5000).with_timeout(100ms), asio::as_tuple(asio::use_awaitable))));
    CHECK(code_of(ex) == remote::error::timed_out);
    CHECK(server.runs() == 1);
}

TEST_CASE("calls that the other side did not run are sent again, even if not idempotent", "[retry]") {
    asio::io_context io;
    test_server server{io, loopback()};
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 1000, .retry_delay = 5ms, .max_retry_delay = 5ms}};

    // The call starts without a connection, and fails with not_connected until the client has
    // connected.
    const int runs = run(io, [&]() -> asio::awaitable<int> {
        co_return co_await (client.async_call(count(), asio::use_awaitable)
                            && [&]() -> asio::awaitable<void> {
                                   co_await sleep_for(20ms);
                                   co_await client.async_connect(server.endpoint(), asio::use_awaitable);
                               }());
    }());
    CHECK(runs == 1);
}

TEST_CASE("calls are sent max_attempts times at most", "[retry]") {
    asio::io_context io;
    const test_server server{io, loopback()};
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 3, .retry_delay = 1ms, .max_retry_delay = 1ms}};
    run(io, client.async_connect(server.endpoint(), asio::use_awaitable));

    const std::exception_ptr ex = std::get<0>(
            run(io, client.async_call(slow(5000).with_timeout(200ms), asio::as_tuple(asio::use_awaitable))));
    CHECK(code_of(ex) == remote::error::timed_out);
    CHECK(server.runs() == 3);
}

TEST_CASE("closing the client ends the calls that wait to be sent again", "[retry]") {
    asio::io_context io;
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 2, .retry_delay = 1h, .max_retry_delay = 1h}};
    std::optional<boost::system::error_code> outcome;
    client.async_call(add(1, 2), [&](const std::exception_ptr &ex, int /*sum*/) { outcome = code_of(ex); });
    io.poll();   // the first attempt fails, since there is no connection
    CHECK(!outcome);

    client.close();
    CHECK(run_out_of_work(io));
    CHECK(outcome == asio::error::operation_aborted);
}

TEST_CASE("cancelled calls are not sent again", "[retry]") {
    asio::io_context io;
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 2, .retry_delay = 1h, .max_retry_delay = 1h}};
    asio::cancellation_signal signal;
    std::optional<boost::system::error_code> outcome;
    client.async_call(add(1, 2), asio::bind_cancellation_slot(signal.slot(), [&](const std::exception_ptr &ex,
                                                                                int /*sum*/) {
                          outcome = code_of(ex);
                      }));
    io.poll();   // the first attempt fails, since there is no connection
    CHECK(!outcome);

    signal.emit(asio::cancellation_type::terminal);
    CHECK(run_out_of_work(io));
    CHECK(outcome == asio::error::operation_aborted);
}

TEST_CASE("calls that are not idempotent fail with their connection", "[retry]") {
    asio::io_context io;
    test_server server{io, loopback()};
    remote::client client{io.get_executor(),
                          remote::options{.max_attempts = 1000, .retry_delay = 5ms, .max_retry_delay = 10ms}};
    run(io, client.async_connect(server.endpoint(), asio::use_awaitable));

    // The handler may have run before the connection failed.
    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        co_await sleep_for(50ms);
        server.stop();
    }, asio::detached);
    const std::exception_ptr ex =
            std::get<0>(run(io, client.async_call(slow_unmarked(300), asio::as_tuple(asio::use_awaitable))));
    CHECK(code_of(ex) == remote::condition::retryable);
    CHECK(code_of(ex) != remote::condition::not_executed);
}

TEST_CASE("clients connect again when their connection fails", "[reconnect]") {
    asio::io_context io;
    auto first = std::make_unique<test_server>(io, loopback());
    const auto endpoint = first->endpoint();
    remote::client client{io.get_executor(),
                          remote::options{.reconnect = true, .retry_delay = 10ms, .max_retry_delay = 20ms}};
    run(io, client.async_connect(endpoint, asio::use_awaitable));
    CHECK(run(io, client.async_call(add(1, 2), asio::use_awaitable)) == 3);

    // The server goes away, and the client cannot connect for a while.
    first->stop();
    run(io, sleep_for(100ms));
    first.reset();

    // Another server on the same port. Calls fail with not_connected until the client has
    // connected to it.
    const test_server second{io, endpoint};
    const int sum = run(io, [&]() -> asio::awaitable<int> {
        for (;;) {
            const auto [ex, value] = co_await client.async_call(add(3, 4), asio::as_tuple(asio::use_awaitable));
            if (!ex) {
                co_return value;
            }
            co_await sleep_for(5ms);
        }
    }());
    CHECK(sum == 7);
}

TEST_CASE("closing a client stops it from connecting again", "[reconnect]") {
    asio::io_context io;
    auto server = std::make_unique<test_server>(io, loopback());
    remote::client client{io.get_executor(),
                          remote::options{.reconnect = true, .retry_delay = 10ms, .max_retry_delay = 20ms}};
    run(io, client.async_connect(server->endpoint(), asio::use_awaitable));

    server->stop();
    run(io, sleep_for(50ms));   // the client tries to connect again, and fails
    server.reset();

    client.close();
    CHECK(run_out_of_work(io));
}

TEST_CASE("clients do not connect again over streams they were given", "[reconnect]") {
    asio::io_context io;
    remote::server server{io.get_executor()};
    server.add_procedure(add, [](int a, int b) { return a + b; });
    server.start();
    remote::client client{io.get_executor(),
                          remote::options{.reconnect = true, .retry_delay = 10ms, .max_retry_delay = 20ms}};
    auto [client_end, server_end] = remote::make_pipe(io.get_executor());
    server.serve(std::move(server_end));
    client.attach(std::move(client_end));
    CHECK(run(io, client.async_call(add(1, 2), asio::use_awaitable)) == 3);

    // The client cannot make the pipe again, so nothing is left to do once it has closed.
    server.stop();
    CHECK(run_out_of_work(io));
    const std::exception_ptr ex =
            std::get<0>(run(io, client.async_call(add(1, 2), asio::as_tuple(asio::use_awaitable))));
    CHECK(code_of(ex) == remote::error::not_connected);
}

TEST_CASE("idempotent calls are sent again over the new connection", "[retry][reconnect]") {
    asio::io_context io;
    auto first = std::make_unique<test_server>(io, loopback());
    const auto endpoint = first->endpoint();
    remote::client client{io.get_executor(), remote::options{.max_attempts = 1000,
                                                             .reconnect = true,
                                                             .retry_delay = 5ms,
                                                             .max_retry_delay = 10ms}};
    run(io, client.async_connect(endpoint, asio::use_awaitable));

    // The connection fails while the call waits for its response. The call waits out the time
    // without a connection, and is sent again once the client has connected to another server.
    std::unique_ptr<test_server> second;
    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        co_await sleep_for(50ms);
        first->stop();
        co_await sleep_for(50ms);
        first.reset();
        second = std::make_unique<test_server>(io, endpoint);
    }, asio::detached);
    CHECK(run(io, client.async_call(slow(300), asio::use_awaitable)) == 1);   // the second server's first run
}
