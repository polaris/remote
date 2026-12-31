#include <remote/remote.h>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_string.hpp>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/executor_work_guard.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/thread_pool.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/write.hpp>
#include <boost/scope/scope_exit.hpp>

#include <msgpack.hpp>

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <stdexcept>
#include <string>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

namespace asio = boost::asio;
using namespace std::chrono_literals;

namespace {

namespace api {

inline constexpr remote::procedure<"add", int(int, int)> add;
// Counts from 0 to n - 1.
inline constexpr remote::procedure<"count", remote::stream<int>(int)> count;
// Counts like count, once the test opens the gate.
inline constexpr remote::procedure<"gated_count", remote::stream<int>(int)> gated_count;
// Counts like count, on a thread pool.
inline constexpr remote::procedure<"pooled_count", remote::stream<int>(int)> pooled_count;
// Counts until the caller gives up.
inline constexpr remote::procedure<"endless", remote::stream<int>()> endless;
// Counts like count, then throws.
inline constexpr remote::procedure<"fail_after", remote::stream<int>(int)> fail_after;
// Splits a text at its spaces.
inline constexpr remote::procedure<"words", remote::stream<std::string>(std::string)> words;
// Served by a generator of const char *, which convert to std::string.
inline constexpr remote::procedure<"greetings", remote::stream<std::string>()> greetings;
// Served by nobody.
inline constexpr remote::procedure<"missing", remote::stream<int>()> missing;
// The server opens count on the client, and sums the items.
inline constexpr remote::procedure<"sum_of_count", int(int)> sum_of_count;

}   // namespace api

constexpr auto test_timeout = 10s;

remote::generator<int> count_to(int n) {
    for (int i = 0; i < n; ++i) {
        co_yield i;
    }
}

remote::generator<int> count_then_fail(int n) {
    for (int i = 0; i < n; ++i) {
        co_yield i;
    }
    throw std::runtime_error{"no more items"};
}

// Refers to the text of its call, which lives until the generator is done.
// NOLINTNEXTLINE(cppcoreguidelines-avoid-reference-coroutine-parameters)
remote::generator<std::string> split(const std::string &text) {
    std::size_t start = 0;
    while (start < text.size()) {
        const std::size_t end = std::min(text.find(' ', start), text.size());
        co_yield text.substr(start, end - start);
        start = end + 1;
    }
}

// Records the thread that each step runs on.
remote::generator<int> count_recording(int n, std::vector<std::thread::id> *threads) {
    for (int i = 0; i < n; ++i) {
        threads->push_back(std::this_thread::get_id());
        co_yield i;
    }
}

// How many items an endless generator produced, and whether it has been destroyed.
struct production {
    int produced = 0;
    bool destroyed = false;
};

remote::generator<int> produce(production *p) {
    const boost::scope::scope_exit destroyed{[p] { p->destroyed = true; }};
    // Ends only in theory, so that no compiler takes the end of the body for unreachable.
    for (int i = 0; i < std::numeric_limits<int>::max(); ++i) {
        ++p->produced;
        co_yield i;
    }
}

asio::awaitable<int> sum(remote::stream<int> numbers) {
    int total = 0;
    while (const std::optional<int> n = co_await numbers.async_next(asio::use_awaitable)) {
        total += *n;
    }
    co_return total;
}

template<typename T>
asio::awaitable<std::vector<T>> read_all(remote::stream<T> items) {
    std::vector<T> values;
    while (std::optional<T> item = co_await items.async_next(asio::use_awaitable)) {
        values.push_back(std::move(*item));
    }
    co_return values;
}

std::vector<int> iota(int n) {
    std::vector<int> values(static_cast<std::size_t>(n));
    std::iota(values.begin(), values.end(), 0);
    return values;
}

// Runs the io_context until the coroutine completes, and returns its result. Fails the test
// instead of hanging if the coroutine takes too long.
template<typename T>
T run(asio::io_context &io, asio::awaitable<T> task) {
    std::optional<T> result;
    std::exception_ptr error;
    bool done = false;
    asio::co_spawn(io, std::move(task), [&](const std::exception_ptr &ex, std::optional<T> value) {
        error = ex;
        result = std::move(value);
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
    return std::move(*result);
}

// Runs what is ready, until nothing is. Over a pipe, which completes its operations by posting
// them, that delivers every message in flight, and every message that those cause.
void settle(asio::io_context &io) {
    io.restart();
    while (io.poll() != 0) {
    }
}

boost::system::error_code code_of(const std::exception_ptr &ex) {
    try {
        if (ex) {
            std::rethrow_exception(ex);
        }
    } catch (const boost::system::system_error &error) {
        return error.code();
    }
    return {};
}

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

// Reads from the raw end of a pipe until it has the given number of messages.
asio::awaitable<std::vector<msgpack::object_handle>> read_messages(remote::pipe_stream *end,
                                                                   msgpack::unpacker *unpacker, std::size_t count) {
    std::vector<msgpack::object_handle> messages;
    while (messages.size() < count) {
        msgpack::object_handle message;
        if (unpacker->next(message)) {
            messages.push_back(std::move(message));
            continue;
        }
        unpacker->reserve_buffer(4096);
        const std::size_t n = co_await end->async_read_some(
                asio::buffer(unpacker->buffer(), unpacker->buffer_capacity()), asio::use_awaitable);
        unpacker->buffer_consumed(n);
    }
    co_return messages;
}

// A client and a server, connected by a pipe, so that settle() can tell how far a stream got.
struct fixture {
    explicit fixture(const remote::options &client_options = {}, const remote::options &server_options = {})
            : server{io.get_executor(), server_options}
            , client{io.get_executor(), client_options} {
        server.add_procedure(api::add, [](int a, int b) { return a + b; });
        server.add_procedure(api::count, [](int n) { return count_to(n); });
        server.add_procedure(api::gated_count, [this](int n) -> asio::awaitable<remote::generator<int>> {
            if (!gate_open) {
                co_await gate.async_wait(asio::as_tuple(asio::use_awaitable));
            }
            co_return count_to(n);
        });
        server.add_procedure(api::pooled_count, pool.get_executor(), [this](int n) {
            pool_threads.push_back(std::this_thread::get_id());
            return count_recording(n, &pool_threads);
        });
        server.add_procedure(api::endless, [this] { return produce(&endless); });
        server.add_procedure(api::fail_after, [](int n) { return count_then_fail(n); });
        server.add_procedure(api::words, [](const std::string &text) { return split(text); });
        server.add_procedure(api::greetings, []() -> remote::generator<const char *> {
            co_yield "hello";
            co_yield "world";
        });
        server.add_procedure(api::sum_of_count,
                             [](const remote::context &ctx, int n) { return sum(ctx.peer().open(api::count(n))); });
        client.add_procedure(api::count, [](int n) { return count_to(n); });
        server.start();

        auto [client_end, server_end] = remote::make_pipe(io.get_executor());
        server.serve(std::move(server_end));
        client.attach(std::move(client_end));
    }

    template<typename T>
    T run(asio::awaitable<T> task) {
        return ::run(io, std::move(task));
    }

    void settle() { ::settle(io); }

    void open_gate() {
        gate_open = true;
        gate.cancel();
    }

    // Declared before the io_context, since the generators that refer to them may be destroyed
    // with it.
    production endless;
    std::vector<std::thread::id> pool_threads;
    bool gate_open = false;

    asio::io_context io;
    // Destroyed after the server, which sends what the pool's handlers produce.
    asio::thread_pool pool{2};
    remote::server server;
    remote::client client;
    asio::steady_timer gate{io, asio::steady_timer::time_point::max()};
};

}   // namespace

TEST_CASE("streams deliver their items in order, then end", "[stream]") {
    fixture f;
    CHECK(f.run(read_all(f.client.open(api::count(3)))) == iota(3));
    CHECK(f.run(read_all(f.client.open(api::count(0)))).empty());
    // Far more items than the window, so that the reader grants room many times.
    CHECK(f.run(read_all(f.client.open(api::count(1000)))) == iota(1000));
}

TEST_CASE("streams that have ended keep saying so", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::count(1));
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == std::nullopt);
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == std::nullopt);
}

TEST_CASE("generators may refer to the arguments of their call", "[stream]") {
    fixture f;
    CHECK(f.run(read_all(f.client.open(api::words("streams of words"))))
          == std::vector<std::string>{"streams", "of", "words"});
}

TEST_CASE("the items that a generator yields convert to those of its stream", "[stream]") {
    fixture f;
    CHECK(f.run(read_all(f.client.open(api::greetings()))) == std::vector<std::string>{"hello", "world"});
}

TEST_CASE("streams on one connection are read independently", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::count(3));
    auto text = f.client.open(api::words("a b"));
    CHECK(f.run(text.async_next(asio::use_awaitable)) == "a");
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
    CHECK(f.run(f.client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 1);
    const auto rest = f.run(read_all(std::move(text)));
    CHECK(rest == std::vector<std::string>{"b"});
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 2);
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == std::nullopt);
}

TEST_CASE("the other side produces only as many items as the reader has room for", "[stream]") {
    remote::options options;
    options.stream_window = 4;
    fixture f{options};
    auto numbers = f.client.open(api::endless());
    f.settle();
    // The window, and one more that waits for room.
    CHECK(f.endless.produced == 5);

    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
    f.settle();
    // The reader grants room in batches of half the window.
    CHECK(f.endless.produced == 5);

    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 1);
    f.settle();
    CHECK(f.endless.produced == 7);
}

TEST_CASE("streams go on while the other side is at its limit of calls", "[stream]") {
    remote::options client_options;
    client_options.stream_window = 1;
    remote::options server_options;
    server_options.max_in_flight = 1;
    fixture f{client_options, server_options};
    // The stream is the one call that the server handles. It still reads the room that the
    // client grants for each item.
    CHECK(f.run(read_all(f.client.open(api::count(5)))) == iota(5));
}

TEST_CASE("refusals that the other side reads do not add up", "[stream][backpressure]") {
    remote::options client_options;
    client_options.stream_window = 1;
    remote::options server_options;
    server_options.max_in_flight = 1;
    server_options.max_queued_refusals = 1;
    fixture f{client_options, server_options};
    // The stream waits for room, so the server reads on at its limit, and refuses the calls
    // behind it. Each refusal is read before the next call is made.
    auto numbers = f.client.open(api::endless());
    f.settle();
    for (int i = 0; i < 3; ++i) {
        CHECK(f.run(error_code_of(f.client.async_call(api::add(1, 2), asio::use_awaitable))) == remote::error::overloaded);
    }
    // The connection is still open.
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
}

TEST_CASE("a peer that withholds room and reads no refusals is disconnected", "[stream][backpressure]") {
    remote::options server_options;
    server_options.max_in_flight = 1;
    server_options.max_queued_refusals = 4;
    fixture f{{}, server_options};
    // The pipe holds less than a refusal, so the refusals stay queued.
    constexpr std::size_t pipe_capacity = 16;
    auto [raw, server_end] = remote::make_pipe(f.io.get_executor(), pipe_capacity);
    f.server.serve(std::move(server_end));

    // A stream without room keeps the server reading at its limit, and the calls behind it are
    // refused. Nobody reads the refusals.
    msgpack::sbuffer messages;
    msgpack::pack(messages, std::tuple{0, 1, std::string{"endless"}, std::tuple{}});
    for (int msgid = 2; msgid < 12; ++msgid) {
        msgpack::pack(messages, std::tuple{0, msgid, std::string{"add"}, std::tuple{1, 2}});
    }
    std::optional<boost::system::error_code> written;
    asio::co_spawn(
            f.io,
            [&]() -> asio::awaitable<void> {
                const auto [ec, n] = co_await asio::async_write(raw, asio::buffer(messages.data(), messages.size()),
                                                                asio::as_tuple(asio::use_awaitable));
                written = ec;
            },
            asio::detached);
    f.settle();

    // The server closed the connection before it had read all calls, and ended the stream.
    CHECK(written == asio::error::broken_pipe);
    CHECK(f.endless.produced == 1);
    CHECK(f.endless.destroyed);
}

TEST_CASE("a stream leaves no more of its items unwritten than its window", "[stream][backpressure]") {
    remote::options server_options;
    server_options.stream_window = 4;
    fixture f{{}, server_options};
    // The pipe holds less than an item, so the items stay queued.
    constexpr std::size_t pipe_capacity = 16;
    auto [raw, server_end] = remote::make_pipe(f.io.get_executor(), pipe_capacity);
    f.server.serve(std::move(server_end));

    // A caller that grants room for a thousand items, and reads none of them.
    msgpack::sbuffer messages;
    msgpack::pack(messages, std::tuple{0, 1, std::string{"endless"}, std::tuple{}});
    msgpack::pack(messages, std::tuple{2, std::string{"remote.credit"}, std::tuple{1, 1000}});
    asio::co_spawn(
            f.io,
            [&]() -> asio::awaitable<void> {
                co_await asio::async_write(raw, asio::buffer(messages.data(), messages.size()),
                                           asio::as_tuple(asio::use_awaitable));
            },
            asio::detached);
    f.settle();

    // The server's window, and one more that waits for the items to be written.
    CHECK(f.endless.produced == 5);
}

TEST_CASE("a stream whose items fill its window goes on once they are written", "[stream]") {
    remote::options server_options;
    server_options.stream_window = 1;
    fixture f{{}, server_options};
    // The client has room for more, but each item waits until the one before it was written.
    CHECK(f.run(read_all(f.client.open(api::count(100)))) == iota(100));
}

TEST_CASE("a stream window of zero counts as one", "[stream]") {
    remote::options options;
    options.stream_window = 0;
    fixture f{options};
    auto numbers = f.client.open(api::endless());
    f.settle();
    CHECK(f.endless.produced == 2);

    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
    f.settle();
    CHECK(f.endless.produced == 3);
}

TEST_CASE("a generator that throws fails its stream after the items before it", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::fail_after(2));
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 0);
    CHECK(f.run(numbers.async_next(asio::use_awaitable)) == 1);
    // And it keeps failing.
    for (int attempt = 0; attempt < 2; ++attempt) {
        try {
            f.run(numbers.async_next(asio::use_awaitable));
            FAIL("the stream did not fail");
        } catch (const boost::system::system_error &ex) {
            CHECK(ex.code() == remote::error::procedure_failed);
            CHECK_THAT(ex.what(), Catch::Matchers::ContainsSubstring("no more items"));
        }
    }
}

TEST_CASE("streams that the other side does not serve fail at their first item", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::missing());
    CHECK(f.run(error_code_of(numbers.async_next(asio::use_awaitable))) == remote::error::unknown_procedure);
}

TEST_CASE("streams opened without a connection fail at their first item", "[stream]") {
    asio::io_context io;
    remote::client client{io.get_executor()};
    auto numbers = client.open(api::count(1));
    CHECK(run(io, error_code_of(numbers.async_next(asio::use_awaitable))) == remote::error::not_connected);
}

TEST_CASE("giving up on a stream destroys its generator on the other side", "[stream]") {
    fixture f;
    auto numbers = std::make_unique<remote::stream<int>>(f.client.open(api::endless()));
    CHECK(f.run(numbers->async_next(asio::use_awaitable)) == 0);

    SECTION("by closing it") {
        numbers->close();
    }
    SECTION("by destroying it") {
        numbers.reset();
    }
    SECTION("by assigning another stream to it") {
        *numbers = f.client.open(api::count(1));
    }

    f.settle();
    CHECK(f.endless.destroyed);
    // The connection is still usable.
    CHECK(f.run(f.client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);
}

TEST_CASE("closing a stream ends the async_next that waits on it", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::gated_count(1));
    std::optional<boost::system::error_code> ec;
    numbers.async_next([&](const std::exception_ptr &ex, const std::optional<int> &item) {
        ec = code_of(ex);
        CHECK(!item);
    });
    f.settle();
    CHECK(!ec);

    numbers.close();
    f.settle();
    CHECK(ec == asio::error::operation_aborted);
}

TEST_CASE("a cancelled async_next leaves its stream as it was", "[stream]") {
    const auto type = GENERATE(asio::cancellation_type::terminal, asio::cancellation_type::partial,
                               asio::cancellation_type::total);
    fixture f;
    auto numbers = f.client.open(api::gated_count(3));
    asio::cancellation_signal signal;
    std::optional<boost::system::error_code> ec;
    numbers.async_next(asio::bind_cancellation_slot(signal.slot(),
                                                    [&](const std::exception_ptr &ex, const std::optional<int> &item) {
                                                        ec = code_of(ex);
                                                        CHECK(!item);
                                                    }));
    f.settle();
    CHECK(!ec);

    signal.emit(type);
    f.settle();
    CHECK(ec == asio::error::operation_aborted);

    f.open_gate();
    const auto items = f.run(read_all(std::move(numbers)));
    CHECK(items == iota(3));
}

TEST_CASE("only one async_next may wait on a stream at a time", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::gated_count(1));
    std::optional<int> first;
    numbers.async_next([&](const std::exception_ptr &ex, const std::optional<int> &item) {
        CHECK(!ex);
        first = item;
    });
    f.settle();
    CHECK(f.run(error_code_of(numbers.async_next(asio::use_awaitable))) == asio::error::already_started);

    f.open_gate();
    f.settle();
    CHECK(first == 0);
}

namespace {

void check_times_out(fixture &f, remote::stream<int> numbers) {
    CHECK(f.run(error_code_of(numbers.async_next(asio::use_awaitable))) == remote::error::timed_out);
    // The stream has been given up: it keeps failing, even once its items could come.
    f.open_gate();
    f.settle();
    CHECK(f.run(error_code_of(numbers.async_next(asio::use_awaitable))) == remote::error::timed_out);
    CHECK(f.run(f.client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);
}

}   // namespace

TEST_CASE("async_next fails with timed_out if no item comes in time", "[stream][timeout]") {
    SECTION("within the call timeout of the options") {
        remote::options options;
        options.call_timeout = 20ms;
        fixture f{options};
        check_times_out(f, f.client.open(api::gated_count(1)));
    }
    SECTION("within the timeout of the invocation") {
        fixture f;
        check_times_out(f, f.client.open(api::gated_count(1).with_timeout(20ms)));
    }
}

TEST_CASE("the timeout applies to each wait for an item, not to the whole stream", "[stream][timeout]") {
    remote::options options;
    options.call_timeout = 50ms;
    fixture f{options};
    auto numbers = f.client.open(api::count(3));
    for (int i = 0; i < 3; ++i) {
        // In all, longer than the timeout.
        std::this_thread::sleep_for(30ms);
        CHECK(f.run(numbers.async_next(asio::use_awaitable)) == i);
    }
}

TEST_CASE("empty streams cannot be read", "[stream]") {
    remote::stream<int> empty;
    CHECK_THROWS_AS(empty.async_next(asio::use_awaitable), std::logic_error);

    fixture f;
    auto numbers = f.client.open(api::count(2));
    remote::stream<int> moved = std::move(numbers);
    // A moved-from stream is empty.
    // NOLINTNEXTLINE(bugprone-use-after-move,clang-analyzer-cplusplus.Move)
    CHECK_THROWS_AS(numbers.async_next(asio::use_awaitable), std::logic_error);
    const auto items = f.run(read_all(std::move(moved)));
    CHECK(items == iota(2));
}

TEST_CASE("next() blocks until the next item comes", "[stream]") {
    fixture f;
    auto work = asio::make_work_guard(f.io);
    f.io.restart();
    std::thread runner{[&f] { f.io.run(); }};
    const boost::scope::scope_exit stop{[&] {
        work.reset();
        f.io.stop();
        runner.join();
    }};

    auto numbers = f.client.open(api::count(2));
    CHECK(numbers.next() == 0);
    CHECK(numbers.next() == 1);
    CHECK(numbers.next() == std::nullopt);
}

TEST_CASE("peers open streams on the other side of their connection", "[stream]") {
    fixture f;
    CHECK(f.run(f.client.async_call(api::sum_of_count(4), asio::use_awaitable)) == 6);
}

TEST_CASE("generators of handlers on an executor of their own run there", "[stream]") {
    fixture f;
    CHECK(f.run(read_all(f.client.open(api::pooled_count(3)))) == iota(3));
    // The handler, then each item.
    REQUIRE(f.pool_threads.size() == 4);
    for (const auto &thread : f.pool_threads) {
        CHECK(thread != std::this_thread::get_id());
    }
}

TEST_CASE("streams fail when their connection closes", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::gated_count(1));
    std::optional<boost::system::error_code> ec;
    numbers.async_next([&](const std::exception_ptr &ex, const std::optional<int> & /*item*/) { ec = code_of(ex); });
    f.settle();

    f.client.close();
    f.settle();
    CHECK(ec == asio::error::operation_aborted);
}

TEST_CASE("generators are destroyed when their connection closes", "[stream]") {
    fixture f;
    auto numbers = f.client.open(api::endless());
    f.settle();
    CHECK(f.endless.produced > 0);

    f.client.close();
    f.settle();
    CHECK(f.endless.destroyed);
}

TEST_CASE("streams outlive their client", "[stream]") {
    asio::io_context io;
    remote::server server{io.get_executor()};
    server.add_procedure(api::count, [](int n) { return count_to(n); });
    server.start();
    auto client = std::make_unique<remote::client>(io.get_executor());
    auto [client_end, server_end] = remote::make_pipe(io.get_executor());
    server.serve(std::move(server_end));
    client->attach(std::move(client_end));

    auto numbers = client->open(api::count(100));
    CHECK(run(io, numbers.async_next(asio::use_awaitable)) == 0);
    client.reset();

    // The items that had arrived can still be taken, then the stream fails.
    int expected = 1;
    for (;;) {
        try {
            const std::optional<int> item = run(io, numbers.async_next(asio::use_awaitable));
            REQUIRE(item == expected);
            ++expected;
        } catch (const boost::system::system_error &ex) {
            CHECK(ex.code() == asio::error::operation_aborted);
            break;
        }
    }
    CHECK(expected < 100);
}

TEST_CASE("items beyond the room granted fail a stream with protocol_error", "[stream]") {
    asio::io_context io;
    remote::options options;
    options.stream_window = 2;
    remote::client client{io.get_executor(), options};
    auto [client_end, raw] = remote::make_pipe(io.get_executor());
    client.attach(std::move(client_end));
    auto numbers = client.open(api::count(10));

    // The request, and the room that the reader grants with it.
    msgpack::unpacker unpacker;
    const auto opening = run(io, read_messages(&raw, &unpacker, 2));
    const auto request = opening[0].get().as<std::tuple<int, std::uint32_t, std::string, std::vector<int>>>();
    const std::uint32_t msgid = std::get<1>(request);
    CHECK(request == std::tuple{0, msgid, std::string{"count"}, std::vector{10}});
    CHECK(opening[1].get().as<std::tuple<int, std::string, std::tuple<std::uint32_t, std::uint32_t>>>()
          == std::tuple{2, std::string{"remote.credit"}, std::tuple{msgid, std::uint32_t{2}}});

    // One item more than that.
    msgpack::sbuffer items;
    for (int i = 0; i < 3; ++i) {
        msgpack::pack(items, std::tuple{2, std::string{"remote.item"}, std::tuple{msgid, i}});
    }
    run(io, asio::async_write(raw, asio::buffer(items.data(), items.size()), asio::use_awaitable));
    settle(io);

    // The items within the room are delivered, then the stream fails.
    CHECK(run(io, numbers.async_next(asio::use_awaitable)) == 0);
    CHECK(run(io, numbers.async_next(asio::use_awaitable)) == 1);
    CHECK(run(io, error_code_of(numbers.async_next(asio::use_awaitable))) == remote::error::protocol_error);

    // The other side is told to stop.
    const auto cancel = run(io, read_messages(&raw, &unpacker, 1));
    CHECK(cancel[0].get().as<std::tuple<int, std::string, std::tuple<std::uint32_t>>>()
          == std::tuple{2, std::string{"remote.cancel"}, std::tuple{msgid}});
}

TEST_CASE("notifications of stream procedures do not run their handlers", "[stream]") {
    fixture f;
    auto [raw, server_end] = remote::make_pipe(f.io.get_executor());
    f.server.serve(std::move(server_end));

    msgpack::sbuffer messages;
    msgpack::pack(messages, std::tuple{2, std::string{"endless"}, std::tuple{}});
    // A call after it: once its response is there, the notification has been served.
    msgpack::pack(messages, std::tuple{0, 1, std::string{"add"}, std::tuple{1, 2}});
    f.run(asio::async_write(raw, asio::buffer(messages.data(), messages.size()), asio::use_awaitable));

    msgpack::unpacker unpacker;
    const auto response = f.run(read_messages(&raw, &unpacker, 1));
    CHECK(std::get<3>(response[0].get().as<std::tuple<int, std::uint32_t, msgpack::object, int>>()) == 3);
    CHECK(f.endless.produced == 0);
}

TEST_CASE("a cancelled call sends no more items, even with room left", "[stream]") {
    fixture f;
    auto [raw, server_end] = remote::make_pipe(f.io.get_executor());
    f.server.serve(std::move(server_end));

    // A stream without room: its generator produces the first item, then waits.
    msgpack::sbuffer request;
    msgpack::pack(request, std::tuple{0, 1, std::string{"endless"}, std::tuple{}});
    f.run(asio::async_write(raw, asio::buffer(request.data(), request.size()), asio::use_awaitable));
    f.settle();
    CHECK(f.endless.produced == 1);

    // Room, and right behind it, the cancellation, which the server reads before the generator
    // goes on.
    msgpack::sbuffer messages;
    msgpack::pack(messages, std::tuple{2, std::string{"remote.credit"}, std::tuple{1, 5}});
    msgpack::pack(messages, std::tuple{2, std::string{"remote.cancel"}, std::tuple{1}});
    f.run(asio::async_write(raw, asio::buffer(messages.data(), messages.size()), asio::use_awaitable));

    // The response comes, without an item before it.
    msgpack::unpacker unpacker;
    const auto reply = f.run(read_messages(&raw, &unpacker, 1));
    const auto fields = reply[0].get().as<std::vector<msgpack::object>>();
    REQUIRE(fields.size() == 4);
    CHECK(fields[0].as<int>() == 1);
    CHECK(f.endless.destroyed);
}
