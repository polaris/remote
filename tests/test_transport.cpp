#include <remote/remote.h>
#include <remote/detail/connection.h>
#include <remote/detail/protocol.h>

#include "faulty_streams.h"

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_allocator.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/experimental/awaitable_operators.hpp>
#include <boost/asio/handler_continuation_hook.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/local/stream_protocol.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/read.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/write.hpp>
#include <boost/system/errc.hpp>
#include <boost/system/system_error.hpp>

#include <array>
#include <chrono>
#include <cstddef>
#include <exception>
#include <filesystem>
#include <memory>
#include <new>
#include <optional>
#include <random>
#include <stdexcept>
#include <string>
#include <tuple>
#include <type_traits>
#include <utility>

#include <msgpack.hpp>

namespace asio = boost::asio;
using namespace asio::experimental::awaitable_operators;
using namespace std::chrono_literals;

namespace {

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"echo", std::string(const std::string &)> echo;

// Every stream that the documentation promises to support.
static_assert(remote::async_stream<asio::ip::tcp::socket>);
static_assert(remote::async_stream<remote::pipe_stream>);
#ifdef BOOST_ASIO_HAS_LOCAL_SOCKETS
static_assert(remote::async_stream<asio::local::stream_protocol::socket>);
#endif
static_assert(!remote::async_stream<int>);
static_assert(!remote::async_stream<asio::ip::tcp::acceptor>);

void add_procedures(remote::server &server) {
    server.add_procedure(add, [](int a, int b) { return a + b; });
    server.add_procedure(echo, [](const std::string &s) { return s; });
}

// Runs the io_context until the coroutine completes, and returns its result. Fails the test
// instead of hanging if the coroutine takes too long.
template<typename T>
T run(asio::io_context &io, asio::awaitable<T> task) {
    std::optional<T> result;
    std::exception_ptr error;
    asio::co_spawn(io, std::move(task), [&](const std::exception_ptr &ex, std::optional<T> value) {
        error = ex;
        result = std::move(value);
        io.stop();
    });
    io.restart();
    io.run_for(10s);
    if (error) {
        std::rethrow_exception(error);
    }
    if (!result) {
        throw std::runtime_error{"the test did not finish in time"};
    }
    return std::move(*result);
}

}   // namespace

TEST_CASE("pipes carry bytes in both directions", "[transport]") {
    asio::io_context io;
    auto [a, b] = remote::make_pipe(io.get_executor());

    const auto received = run(io, [](remote::pipe_stream from, remote::pipe_stream to) -> asio::awaitable<std::string> {
        co_await asio::async_write(from, asio::buffer(std::string_view{"ping"}), asio::use_awaitable);
        std::string in(4, '\0');
        co_await asio::async_read(to, asio::buffer(in), asio::use_awaitable);
        co_await asio::async_write(to, asio::buffer(std::string_view{"pong"}), asio::use_awaitable);
        std::string back(4, '\0');
        co_await asio::async_read(from, asio::buffer(back), asio::use_awaitable);
        co_return in + back;
    }(std::move(a), std::move(b)));
    CHECK(received == "pingpong");
}

TEST_CASE("a full pipe makes the writer wait for the reader", "[transport]") {
    asio::io_context io;
    auto [a, b] = remote::make_pipe(io.get_executor(), 4);

    const auto received = run(io, [](remote::pipe_stream from, remote::pipe_stream to) -> asio::awaitable<std::string> {
        // Takes four bytes at most; the next write waits until the reader makes room.
        const std::size_t first = co_await from.async_write_some(asio::buffer(std::string_view{"abcdefgh"}),
                                                                 asio::use_awaitable);
        CHECK(first == 4);
        std::string in(8, '\0');
        co_await (asio::async_write(from, asio::buffer(std::string_view{"efgh"}), asio::use_awaitable)
                  && asio::async_read(to, asio::buffer(in), asio::use_awaitable));
        co_return in;
    }(std::move(a), std::move(b)));
    CHECK(received == "abcdefgh");
}

TEST_CASE("closing one end of a pipe ends the stream at the other", "[transport]") {
    asio::io_context io;
    auto [a, b] = remote::make_pipe(io.get_executor());

    const auto results = run(io, [](remote::pipe_stream closing, remote::pipe_stream other)
                                     -> asio::awaitable<std::pair<boost::system::error_code, boost::system::error_code>> {
        co_await asio::async_write(closing, asio::buffer(std::string_view{"last"}), asio::use_awaitable);
        closing.close();

        // The bytes written before closing can still be read, then the stream ends.
        std::string in(4, '\0');
        co_await asio::async_read(other, asio::buffer(in), asio::use_awaitable);
        CHECK(in == "last");
        auto [read_error, read_bytes] = co_await other.async_read_some(asio::buffer(in), asio::as_tuple(asio::use_awaitable));
        auto [write_error, write_bytes] = co_await other.async_write_some(asio::buffer(in), asio::as_tuple(asio::use_awaitable));
        co_return std::pair{read_error, write_error};
    }(std::move(a), std::move(b)));
    CHECK(results.first == asio::error::eof);
    CHECK(results.second == asio::error::broken_pipe);
}

TEST_CASE("connections write what they have queued before they close when asked to", "[transport]") {
    asio::io_context io;
    // The pipe holds less than one message, so the messages are still queued when the
    // connection is asked to close.
    constexpr std::size_t pipe_capacity = 64;
    auto [ours, theirs] = remote::make_pipe(io.get_executor(), pipe_capacity);
    const auto conn = std::make_shared<remote::detail::connection>(remote::detail::any_stream{std::move(ours)},
                                                                   io.get_executor(), remote::options{});
    const auto message = [] {
        msgpack::sbuffer params;
        msgpack::pack(params, std::tuple{std::string(100, 'x')});
        return remote::detail::outgoing_message{.header = remote::detail::pack_notification_header("note"),
                                                .payload = std::move(params)};
    };
    constexpr int message_count = 5;
    for (int i = 0; i < message_count; ++i) {
        conn->send(message());
    }
    conn->close_when_written();
    conn->send(message());   // dropped

    int received = 0;
    boost::system::error_code end;
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                msgpack::unpacker unpacker;
                msgpack::object_handle handle;
                for (;;) {
                    unpacker.reserve_buffer(pipe_capacity);
                    const auto [ec, n] = co_await theirs.async_read_some(
                            asio::buffer(unpacker.buffer(), unpacker.buffer_capacity()),
                            asio::as_tuple(asio::use_awaitable));
                    if (ec) {
                        end = ec;
                        co_return;
                    }
                    unpacker.buffer_consumed(n);
                    while (unpacker.next(handle)) {
                        ++received;
                    }
                }
            },
            asio::detached);
    io.run_for(10s);
    CHECK(received == message_count);
    CHECK(end == asio::error::eof);
    CHECK_FALSE(conn->is_open());
}

namespace {

// Completes with the error code that the operation fails with, or with none.
template<typename T>
asio::awaitable<boost::system::error_code> error_code_of(asio::awaitable<T> operation) {
    try {
        co_await std::move(operation);
    } catch (const boost::system::system_error &ex) {
        co_return ex.code();
    }
    co_return boost::system::error_code{};
}

}   // namespace

TEST_CASE("calls fail with the error of the write that broke their connection", "[transport]") {
    asio::io_context io;
    remote::server server{io.get_executor()};
    add_procedures(server);
    server.start();
    auto [client_end, server_end] = remote::make_pipe(io.get_executor());
    server.serve(std::move(server_end));
    auto [dead_end, closed_end] = remote::make_pipe(io.get_executor());
    closed_end.close();
    remote::client client{io.get_executor()};
    client.attach(broken_writes{std::move(client_end), std::move(dead_end)});

    // The request cannot be written, and the connection closes. The call fails with the error of
    // the write, which is retryable, not with the operation_aborted of the read that waited.
    const auto ec = run(io, error_code_of(client.async_call(add(1, 2), asio::use_awaitable)));
    CHECK(ec == asio::error::broken_pipe);
    CHECK(ec == remote::condition::retryable);
}

TEST_CASE("an exception that ends a connection is told by its error code", "[transport]") {
    using remote::detail::error_code_for;
    CHECK(error_code_for(std::make_exception_ptr(boost::system::system_error{asio::error::eof})) == asio::error::eof);
    CHECK(error_code_for(std::make_exception_ptr(boost::system::system_error{remote::error::message_too_large}))
          == remote::error::message_too_large);
    CHECK(error_code_for(std::make_exception_ptr(std::bad_alloc{})) == boost::system::errc::not_enough_memory);
    CHECK(error_code_for(std::make_exception_ptr(std::runtime_error{"not a stream's error"}))
          == boost::system::errc::io_error);
}

TEST_CASE("an operation that a stream throws from when it starts completes with the error code for that",
          "[transport]") {
    asio::io_context io;
    const auto exception = std::make_exception_ptr(std::bad_alloc{});
    std::array<char, 4> bytes{};
    std::optional<boost::system::error_code> outcome;
    const auto record = [&outcome](const boost::system::error_code &ec, std::size_t transferred) {
        CHECK(transferred == 0);
        outcome = ec;
    };
    SECTION("a read") {
        auto [ours, theirs] = remote::make_pipe(io.get_executor());
        remote::detail::any_stream stream{throwing_reads{std::move(ours), 0, exception}};
        stream.async_read_some(asio::buffer(bytes), record);
        // Not inside the function that started it.
        CHECK(!outcome);
        io.run();
    }
    SECTION("a write") {
        auto [ours, theirs] = remote::make_pipe(io.get_executor());
        remote::detail::any_stream stream{throwing_writes{std::move(ours), 0, exception}};
        stream.async_write_some(asio::buffer(bytes), record);
        CHECK(!outcome);
        io.run();
    }
    CHECK(outcome == boost::system::errc::not_enough_memory);
}

namespace {

// A handler that continues an operation, as the next step of a composed operation does.
struct continuation {
    void operator()(const boost::system::error_code & /*ec*/, std::size_t /*transferred*/) const {}
};

bool asio_handler_is_continuation(continuation * /*handler*/) {
    return true;
}

}   // namespace

TEST_CASE("a watched handler continues what the handler inside continues", "[transport]") {
    using boost::asio::asio_handler_is_continuation;
    bool taken = false;
    remote::detail::watched_handler<continuation> continuing{continuation{}, taken};
    CHECK(asio_handler_is_continuation(&continuing));
    const auto first = [](const boost::system::error_code & /*ec*/, std::size_t /*transferred*/) {};
    remote::detail::watched_handler<std::decay_t<decltype(first)>> starting{first, taken};
    CHECK(!asio_handler_is_continuation(&starting));
    CHECK(!taken);
}

namespace {

// An allocator whose first allocation fails, as allocations do once memory runs out. Its copies
// count together.
template<typename T>
struct first_allocation_fails {
    using value_type = T;

    explicit first_allocation_fails(int *count) noexcept
            : allocations{count} {
    }

    template<typename U>
    first_allocation_fails(const first_allocation_fails<U> &other) noexcept   // implicit, like that of std::allocator
            : allocations{other.allocations} {
    }

    T *allocate(std::size_t n) {
        if ((*allocations)++ == 0) {
            throw std::bad_alloc{};
        }
        return std::allocator<T>{}.allocate(n);
    }

    void deallocate(T *p, std::size_t n) noexcept { std::allocator<T>{}.deallocate(p, n); }

    template<typename U>
    bool operator==(const first_allocation_fails<U> &other) const noexcept {
        return allocations == other.allocations;
    }

    int *allocations;
};

}   // namespace

TEST_CASE("a socket operation that cannot allocate completes with not_enough_memory", "[transport]") {
    asio::io_context io;
    asio::ip::tcp::acceptor acceptor{io, {asio::ip::address_v4::loopback(), 0}};
    asio::ip::tcp::socket peer{io};
    peer.connect(acceptor.local_endpoint());
    remote::detail::any_stream stream{acceptor.accept()};

    // The socket allocates the read with the handler's allocator, which fails, before it takes
    // the handler.
    int allocations = 0;
    std::array<char, 4> bytes{};
    std::optional<boost::system::error_code> outcome;
    stream.async_read_some(asio::buffer(bytes),
                           asio::bind_allocator(first_allocation_fails<void>{&allocations},
                                                [&outcome](const boost::system::error_code &ec, std::size_t) {
                                                    outcome = ec;
                                                }));
    CHECK(!outcome);
    io.run();
    CHECK(outcome == boost::system::errc::not_enough_memory);
}

TEST_CASE("waiting pipe operations can be cancelled", "[transport]") {
    asio::io_context io;
    auto [a, b] = remote::make_pipe(io.get_executor());

    const auto result = run(io, [](remote::pipe_stream end) -> asio::awaitable<boost::system::error_code> {
        asio::cancellation_signal signal;
        std::string in(4, '\0');
        auto read = end.async_read_some(asio::buffer(in),
                                        asio::bind_cancellation_slot(signal.slot(), asio::as_tuple(asio::use_awaitable)));
        // Nothing is written, so the read waits until it is cancelled.
        asio::post(co_await asio::this_coro::executor, [&signal] { signal.emit(asio::cancellation_type::terminal); });
        auto [ec, bytes] = co_await std::move(read);
        co_return ec;
    }(std::move(a)));
    CHECK(result == asio::error::operation_aborted);
}

TEST_CASE("operations that wait on a pipe are destroyed with the execution context", "[transport]") {
    std::array<char, 1> first_byte{};
    std::array<char, 1> second_byte{};
    std::weak_ptr<remote::pipe_stream> first_alive;
    std::weak_ptr<remote::pipe_stream> second_alive;
    {
        asio::io_context io;
        auto [first_end, second_end] = remote::make_pipe(io.get_executor());
        auto first = std::make_shared<remote::pipe_stream>(std::move(first_end));
        auto second = std::make_shared<remote::pipe_stream>(std::move(second_end));
        first_alive = first;
        second_alive = second;
        // Each coroutine owns the end that it reads from, as the reader of a connection owns the
        // connection: only destroying the operation that waits frees the end.
        const auto read = [](std::shared_ptr<remote::pipe_stream> end, char *byte) -> asio::awaitable<void> {
            co_await end->async_read_some(asio::buffer(byte, 1), asio::use_awaitable);
        };
        asio::co_spawn(io, read(std::move(first), first_byte.data()), asio::detached);
        asio::co_spawn(io, read(std::move(second), second_byte.data()), asio::detached);
        io.poll();   // both reads wait now
    }
    CHECK(first_alive.expired());
    CHECK(second_alive.expired());
}

TEST_CASE("clients and servers talk over a pipe", "[transport]") {
    asio::io_context io;
    remote::server server{io.get_executor()};
    add_procedures(server);
    server.start();

    remote::client client{io.get_executor()};
    auto [client_end, server_end] = remote::make_pipe(io.get_executor());
    server.serve(std::move(server_end));
    client.attach(std::move(client_end));

    CHECK(run(io, client.async_call(add(1, 2), asio::use_awaitable)) == 3);

    // Larger than the pipe's capacity, so that both directions fill up and wait.
    const std::string large(200'000, 'x');
    CHECK(run(io, client.async_call(echo(large), asio::use_awaitable)) == large);
}

#ifdef BOOST_ASIO_HAS_LOCAL_SOCKETS
TEST_CASE("clients and servers talk over Unix domain sockets", "[transport]") {
    using protocol = asio::local::stream_protocol;
    const auto path = std::filesystem::temp_directory_path()
                      / ("remote-test-" + std::to_string(std::random_device{}()) + ".sock");
    std::filesystem::remove(path);

    asio::io_context io;
    remote::server server{io.get_executor()};
    add_procedures(server);
    server.start();

    // Without reuse_address, which the constructor sets by default: with it, bind fails on
    // Windows (WSAEOPNOTSUPP). A Unix domain socket bound to a path has no use for it anyway.
    protocol::acceptor acceptor{io, protocol::endpoint{path.string()}, /*reuse_addr=*/false};
    acceptor.async_accept([&server](const boost::system::error_code &ec, protocol::socket socket) {
        if (!ec) {
            server.serve(std::move(socket));
        }
    });

    // A Unix domain socket connects as soon as the acceptor listens, before it accepts.
    protocol::socket socket{io};
    socket.connect(protocol::endpoint{path.string()});
    remote::client client{io.get_executor()};
    client.attach(std::move(socket));

    CHECK(run(io, client.async_call(add(20, 22), asio::use_awaitable)) == 42);

    acceptor.close();
    std::filesystem::remove(path);
}
#endif

TEST_CASE("a server without an endpoint serves only the streams it is given", "[transport]") {
    asio::io_context io;
    remote::server server{io.get_executor()};
    add_procedures(server);

    CHECK_THROWS_AS(server.local_endpoint(), std::logic_error);
    auto [client_end, server_end] = remote::make_pipe(io.get_executor());
    CHECK_THROWS_AS(server.serve(std::move(server_end)), std::logic_error);
}
