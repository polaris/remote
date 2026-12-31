#include <remote/remote.h>
#include <remote/detail/connection.h>
#include <remote/detail/protocol.h>

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/experimental/awaitable_operators.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/local/stream_protocol.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/read.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/write.hpp>
#include <boost/system/system_error.hpp>

#include <array>
#include <chrono>
#include <cstddef>
#include <exception>
#include <filesystem>
#include <memory>
#include <optional>
#include <random>
#include <stdexcept>
#include <string>
#include <tuple>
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

// One end of a pipe whose writes fail, as when a connection breaks in the direction that this
// side sends. They go to a second pipe whose other end is closed. The reads go on waiting, since
// nothing reaches them.
class broken_writes {
public:
    using executor_type = remote::pipe_stream::executor_type;

    broken_writes(remote::pipe_stream end, remote::pipe_stream dead_end)
            : end_{std::move(end)}
            , dead_end_{std::move(dead_end)} {
    }

    executor_type get_executor() const noexcept { return end_.get_executor(); }

    template<typename MutableBufferSequence, typename Token>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {
        return end_.async_read_some(buffers, std::forward<Token>(token));
    }

    // A false alarm: the analyzer reports a leak of the type-erased handler that any_stream
    // passes in, which it loses track of in get_associated_executor(). The pipe's operation
    // takes the handler over.
    // NOLINTBEGIN(clang-analyzer-cplusplus.NewDeleteLeaks)
    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {
        return dead_end_.async_write_some(buffers, std::forward<Token>(token));
    }
    // NOLINTEND(clang-analyzer-cplusplus.NewDeleteLeaks)

    void close(boost::system::error_code &ec) noexcept {
        end_.close(ec);
        dead_end_.close();
    }

private:
    remote::pipe_stream end_;
    remote::pipe_stream dead_end_;
};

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
