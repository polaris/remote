#include <remote/remote.h>

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/co_spawn.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/address_v4.hpp>
#include <boost/asio/use_awaitable.hpp>

#include <chrono>
#include <exception>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace asio = boost::asio;

namespace {

constexpr auto test_timeout = std::chrono::seconds{10};

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"count", remote::stream<int>(int)> count;
inline constexpr remote::procedure<"version", std::string()> version;
// Asks the client that calls it which procedures the client serves.
inline constexpr remote::procedure<"ask_back", std::vector<std::string>()> ask_back;

template<typename Procedure, typename Handler>
concept servable = requires(remote::server &server, const Procedure &proc, Handler handler) {
    server.add_procedure(proc, std::move(handler));
};

template<typename Procedure, typename Handler>
concept servable_by_client = requires(remote::client &client, const Procedure &proc, Handler handler) {
    client.add_procedure(proc, std::move(handler));
};

static_assert(remote::procedures.name() == "remote.procedures");
static_assert(remote::procedures.is_idempotent());
// The library serves it, and nobody else can.
static_assert(!servable<decltype(remote::procedures), std::vector<std::string> (*)()>);
static_assert(!servable_by_client<decltype(remote::procedures), std::vector<std::string> (*)()>);

// Asks a client from a server handler. The peer is taken by value: the coroutine outlives the
// call to the handler that started it.
asio::awaitable<std::vector<std::string>> procedures_of(remote::peer caller) {
    co_return co_await caller.async_call(remote::procedures(), asio::use_awaitable);
}

remote::generator<int> count_to(int n) {
    for (int i = 0; i < n; ++i) {
        co_yield i;
    }
}

// Runs the io_context until the awaitable completes, and returns its result.
template<typename T>
T run(asio::io_context &io, asio::awaitable<T> awaitable) {
    std::optional<T> result;
    std::exception_ptr error;
    asio::co_spawn(io, std::move(awaitable), [&](const std::exception_ptr &ex, T value) {
        error = ex;
        result = std::move(value);
    });
    io.restart();
    io.run_for(test_timeout);
    if (error) {
        std::rethrow_exception(error);
    }
    if (!result) {
        throw std::runtime_error{"timed out"};
    }
    return std::move(*result);
}

void run(asio::io_context &io, asio::awaitable<void> awaitable) {
    bool done = false;
    std::exception_ptr error;
    asio::co_spawn(io, std::move(awaitable), [&](const std::exception_ptr &ex) {
        error = ex;
        done = true;
    });
    io.restart();
    io.run_for(test_timeout);
    if (error) {
        std::rethrow_exception(error);
    }
    if (!done) {
        throw std::runtime_error{"timed out"};
    }
}

}   // namespace

TEST_CASE("servers list the procedures they serve", "[introspection]") {
    asio::io_context io;
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.add_procedure(version, [] { return std::string{"1.0"}; });
    server.add_procedure(add, io.get_executor(), [](int a, int b) { return a + b; });
    server.add_procedure(count, count_to);
    server.start();
    remote::client client{io.get_executor()};
    run(io, client.async_connect(server.local_endpoint(), asio::use_awaitable));

    // Sorted, and with the procedure that lists them.
    const std::vector<std::string> names = run(io, client.async_call(remote::procedures(), asio::use_awaitable));
    CHECK(names == std::vector<std::string>{"add", "count", "remote.procedures", "version"});
    server.stop();
}

TEST_CASE("servers without procedures of their own list the built-in one", "[introspection]") {
    asio::io_context io;
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.start();
    remote::client client{io.get_executor()};
    run(io, client.async_connect(server.local_endpoint(), asio::use_awaitable));

    const std::vector<std::string> names = run(io, client.async_call(remote::procedures(), asio::use_awaitable));
    CHECK(names == std::vector<std::string>{"remote.procedures"});
    server.stop();
}

TEST_CASE("clients list the procedures they serve to their server", "[introspection]") {
    asio::io_context io;
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.add_procedure(ask_back, [](remote::context &ctx) { return procedures_of(ctx.peer()); });
    server.start();
    remote::client client{io.get_executor()};
    client.add_procedure(version, [] { return std::string{"1.0"}; });
    run(io, client.async_connect(server.local_endpoint(), asio::use_awaitable));

    const std::vector<std::string> names = run(io, client.async_call(ask_back(), asio::use_awaitable));
    CHECK(names == std::vector<std::string>{"remote.procedures", "version"});
    server.stop();
}
