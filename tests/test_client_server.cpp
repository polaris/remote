#include <remote/remote.h>
#include <remote/detail/session.h>

#include "faulty_streams.h"

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_string.hpp>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_allocator.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/bind_executor.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/experimental/awaitable_operators.hpp>
#include <boost/asio/experimental/parallel_group.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/read.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/strand.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/asio/thread_pool.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/write.hpp>
#include <boost/system/errc.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <future>
#include <memory>
#include <new>
#include <numeric>
#include <optional>
#include <stdexcept>
#include <string>
#include <thread>
#include <tuple>
#include <type_traits>
#include <variant>
#include <vector>

namespace asio = boost::asio;
using namespace asio::experimental::awaitable_operators;
using namespace std::chrono_literals;

namespace remote::detail {

// Reaches into a client for tests; the friend declarations are in client.h.
struct client_test_access {
    /// Sets the message ID that the next call on the client's connection tries first. The
    /// message IDs are allocated on the client's strand, so it is set there, too.
    static asio::awaitable<void> set_next_msgid(client &c, std::uint32_t msgid) {
        return asio::co_spawn(c.impl_->strand(), set_on_strand(c.impl_, msgid), asio::use_awaitable);
    }

    /// The strand that the client's connections run on.
    static asio::any_io_executor strand(const client &c) { return c.impl_->strand(); }

private:
    static asio::awaitable<void> set_on_strand(std::shared_ptr<client_impl> impl, std::uint32_t msgid) {
        impl->session_->set_next_msgid(msgid);
        co_return;
    }
};

}   // namespace remote::detail

namespace {

// The procedures used by the tests, declared once for client and server.
namespace api {

struct log_entry {
    std::uint64_t term = 0;
    std::uint64_t index = 0;
    std::string command;
    MSGPACK_DEFINE(term, index, command)
};

struct append_entries_request {
    std::uint64_t term = 0;
    std::uint32_t leader_id = 0;
    std::uint64_t prev_log_index = 0;
    std::uint64_t prev_log_term = 0;
    std::vector<log_entry> entries;
    std::uint64_t leader_commit = 0;
    MSGPACK_DEFINE(term, leader_id, prev_log_index, prev_log_term, entries, leader_commit)
};

struct append_entries_response {
    std::uint64_t term = 0;
    bool success = false;
    MSGPACK_DEFINE(term, success)
};

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"echo", std::string(const std::string &)> echo;
inline constexpr remote::procedure<"ping", void()> ping;
inline constexpr remote::procedure<"describe", std::tuple<int, std::string>(int)> describe;
inline constexpr remote::procedure<"lookup", std::optional<std::string>(int)> lookup;
inline constexpr remote::procedure<"fail", int(std::string)> fail;
inline constexpr remote::procedure<"delay", int(int)> delay;
inline constexpr remote::procedure<"record", void(int)> record;
inline constexpr remote::procedure<"range", std::vector<int>(int)> range;
inline constexpr remote::procedure<"append_entries", append_entries_response(append_entries_request)> append_entries;
inline constexpr remote::procedure<"call_info", std::tuple<std::string, bool, bool>()> call_info;
inline constexpr remote::procedure<"delayed_method", std::string(int)> delayed_method;
inline constexpr remote::procedure<"record_kind", void(int)> record_kind;

// Served by the server, they call the client back.
inline constexpr remote::procedure<"greet", std::string()> greet;
inline constexpr remote::procedure<"subscribe", void()> subscribe;
// Calls on_event(1) on the client, then notifies it with on_event(2).
inline constexpr remote::procedure<"call_then_notify", void()> call_then_notify;
inline constexpr remote::procedure<"probe_client", bool()> probe_client;

// track waits like delay, and records how many of its calls run at a time.
inline constexpr remote::procedure<"track", int(int)> track;

// wait_forever waits until it is cancelled; wait_cancelled reports whether it was.
inline constexpr remote::procedure<"wait_forever", void()> wait_forever;
inline constexpr remote::procedure<"wait_cancelled", bool()> wait_cancelled;

// Served on a thread pool: wait_for_release blocks until release is called, or until its call is
// cancelled, and returns whether it was cancelled.
inline constexpr remote::procedure<"wait_for_release", bool()> wait_for_release;
inline constexpr remote::procedure<"release", void()> release;

// Served by the client.
inline constexpr remote::procedure<"client_name", std::string()> client_name;
inline constexpr remote::procedure<"on_event", void(int)> on_event;
inline constexpr remote::procedure<"pooled_name", std::string()> pooled_name;   // on the thread pool

}   // namespace api

// Throws if the test does not finish in time instead of hanging the test run.
constexpr auto test_timeout = 10s;

// Calls the client back from a server handler. The peer is taken by value: the coroutine outlives
// the call to the handler that started it.
asio::awaitable<std::string> greet_caller(remote::peer caller) {
    co_return "hello " + co_await caller.async_call(api::client_name(), asio::use_awaitable);
}

// Whether the client answers a call to a procedure it does not serve with unknown_procedure.
asio::awaitable<bool> client_rejects_unknown(remote::peer caller) {
    try {
        co_await caller.async_call(api::add(1, 2), asio::use_awaitable);
    } catch (const boost::system::system_error &ex) {
        co_return ex.code() == remote::error::unknown_procedure;
    }
    co_return false;
}

// Whether the caller runs on the strand that the context names.
bool runs_on_strand_of(const remote::context &ctx) {
    const remote::context::executor_type executor = ctx.get_executor();
    const auto *strand = executor.target<asio::strand<asio::any_io_executor>>();
    return strand != nullptr && strand->running_in_this_thread();
}

struct fixture {
    explicit fixture(const remote::options &server_options = {}, const remote::options &client_options = {})
            : server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}, server_options}
            , client{io.get_executor(), client_options} {
        server.add_procedure(api::add, [](int a, int b) { return a + b; });
        server.add_procedure(api::echo, [](const std::string &s) { return s; });
        server.add_procedure(api::ping, [] {});
        server.add_procedure(api::describe, [](int i) { return std::tuple{i, std::to_string(i)}; });
        server.add_procedure(api::lookup, [](int i) -> std::optional<std::string> {
            if (i == 0) {
                return std::nullopt;
            }
            return std::to_string(i);
        });
        server.add_procedure(api::fail, [](const std::string &message) -> int {
            throw std::runtime_error{message};
        });
        server.add_procedure(api::delay, [](int milliseconds) -> asio::awaitable<int> {
            asio::steady_timer timer{co_await asio::this_coro::executor, std::chrono::milliseconds{milliseconds}};
            co_await timer.async_wait(asio::use_awaitable);
            co_return milliseconds;
        });
        server.add_procedure(api::record, [this](int value) { recorded.push_back(value); });
        server.add_procedure(api::range, [](int n) {
            std::vector<int> values(static_cast<std::size_t>(n));
            std::iota(values.begin(), values.end(), 0);
            return values;
        });
        server.add_procedure(api::append_entries, [](const api::append_entries_request &req) {
            return api::append_entries_response{.term = req.term, .success = req.entries.size() == 2};
        });
        server.add_procedure(api::call_info, [](remote::context &ctx) {
            return std::tuple{std::string{ctx.method()}, ctx.is_notification(), runs_on_strand_of(ctx)};
        });
        // The context outlives the awaitable, so the handler can take it by reference.
        server.add_procedure(api::delayed_method,
                             [](remote::context &ctx,  // NOLINT(cppcoreguidelines-avoid-reference-coroutine-parameters)
                                int milliseconds) -> asio::awaitable<std::string> {
                                 asio::steady_timer timer{ctx.get_executor(), std::chrono::milliseconds{milliseconds}};
                                 co_await timer.async_wait(asio::use_awaitable);
                                 co_return std::string{ctx.method()} + (runs_on_strand_of(ctx) ? " on strand" : "");
                             });
        server.add_procedure(api::record_kind, [this](const remote::context &ctx, int value) {
            recorded.push_back(ctx.is_notification() ? value : -value);
        });
        server.add_procedure(api::greet, [](remote::context &ctx) { return greet_caller(ctx.peer()); });
        server.add_procedure(api::subscribe, [this](remote::context &ctx) { subscribers.push_back(ctx.peer()); });
        server.add_procedure(api::call_then_notify, [](const remote::context &ctx) {
            const remote::peer peer = ctx.peer();
            peer.async_call(api::on_event(1), asio::detached);
            peer.notify(api::on_event(2));
        });
        server.add_procedure(api::probe_client, [](remote::context &ctx) { return client_rejects_unknown(ctx.peer()); });
        server.add_procedure(
                api::wait_forever,
                [this](remote::context &ctx)  // NOLINT(cppcoreguidelines-avoid-reference-coroutine-parameters)
                -> asio::awaitable<void> {
                    asio::steady_timer timer{co_await asio::this_coro::executor, std::chrono::hours{1}};
                    const auto [ec] = co_await timer.async_wait(asio::as_tuple(asio::use_awaitable));
                    cancelled_wait = ec == asio::error::operation_aborted && ctx.cancelled();
                    cancellation_seen.cancel();
                });
        server.add_procedure(api::track, [this](int milliseconds) -> asio::awaitable<int> {
            most_running = std::max(most_running, ++running);
            asio::steady_timer timer{co_await asio::this_coro::executor, std::chrono::milliseconds{milliseconds}};
            co_await timer.async_wait(asio::use_awaitable);
            --running;
            co_return milliseconds;
        });
        server.add_procedure(api::wait_for_release, pool.get_executor(), [this](const remote::context &ctx) {
            wait_thread = std::this_thread::get_id();
            // Gives up eventually, so that a test that fails does not hang.
            const auto give_up = std::chrono::steady_clock::now() + 5s;
            while (!released && !ctx.cancelled() && std::chrono::steady_clock::now() < give_up) {
                std::this_thread::sleep_for(1ms);
            }
            const bool cancelled = ctx.cancelled();
            wait_saw_cancellation = cancelled;
            wait_ended = true;
            return cancelled;
        });
        server.add_procedure(api::release, [this] { released = true; });
        server.add_procedure(api::wait_cancelled, [this]() -> asio::awaitable<bool> {
            if (!cancelled_wait) {
                co_await cancellation_seen.async_wait(asio::as_tuple(asio::use_awaitable));
            }
            co_return cancelled_wait.value_or(false);
        });
        client.add_procedure(api::client_name, [] { return std::string{"client"}; });
        client.add_procedure(api::pooled_name, pool.get_executor(), [this] {
            pooled_thread = std::this_thread::get_id();
            return std::string{"pooled"};
        });
        client.add_procedure(api::on_event, [this](int value) {
            events.push_back(value);
            event_signal.cancel();
        });
        server.start();
    }

    /// Runs a coroutine on the io_context until it completes and returns its result.
    template<typename T>
    T run(asio::awaitable<T> task) {
        // Only assigned when T is not void.
        std::optional<std::conditional_t<std::is_void_v<T>, int, T>> result;  // NOLINT(misc-const-correctness)
        std::exception_ptr error;
        bool done = false;
        asio::co_spawn(io, std::move(task), [&](const std::exception_ptr &ex, [[maybe_unused]] auto &&... value) {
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
            throw std::runtime_error{"test timed out"};
        }
        if (error) {
            std::rethrow_exception(error);
        }
        if constexpr (!std::is_void_v<T>) {
            return std::move(*result);
        }
    }

    void connect() {
        run(client.async_connect(server.local_endpoint(), asio::use_awaitable));
    }

    asio::io_context io;
    // Runs the handlers that are registered with its executor. It is destroyed after the server.
    asio::thread_pool pool{2};
    remote::server server;
    remote::client client;
    std::vector<int> recorded;

    // Peers of the clients that called subscribe, kept by the server.
    std::vector<remote::peer> subscribers;
    // Events the client received; event_signal is cancelled for each.
    std::vector<int> events;
    asio::steady_timer event_signal{io, asio::steady_timer::time_point::max()};

    // Whether the handler of wait_forever saw its wait cancelled and its context say so; set
    // when it returns, and then cancellation_seen is cancelled.
    std::optional<bool> cancelled_wait;
    asio::steady_timer cancellation_seen{io, asio::steady_timer::time_point::max()};

    // How many calls of track run, and the most that ran at a time.
    int running = 0;
    int most_running = 0;

    // Set by release. The handler of wait_for_release records the thread it ran on, and when it
    // ends, whether its call was cancelled.
    std::atomic<bool> released{false};
    std::atomic<std::thread::id> wait_thread;
    std::atomic<bool> wait_saw_cancellation{false};
    std::atomic<bool> wait_ended{false};
    // The thread that the client's handler of pooled_name ran on.
    std::atomic<std::thread::id> pooled_thread;
};

boost::system::error_code error_of(const std::function<void()> &f) {
    try {
        f();
    } catch (const boost::system::system_error &ex) {
        return ex.code();
    }
    return {};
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

// Completes with the error code of a call instead of throwing it.
template<typename T>
asio::awaitable<boost::system::error_code> error_code_of(asio::awaitable<T> call) {
    try {
        co_await std::move(call);
    } catch (const boost::system::system_error &ex) {
        co_return ex.code();
    }
    co_return boost::system::error_code{};
}

// Runs the io_context until done() is true, or until nothing happens for the test timeout.
template<typename Done>
void run_until(asio::io_context &io, Done done) {
    io.restart();
    while (!done() && io.run_one_for(test_timeout) != 0) {
    }
}

// Runs an io_context on threads of its own until destroyed. The server's pending accept keeps
// run() busy meanwhile.
class io_threads {
public:
    io_threads(asio::io_context &io, int count)
            : io_{&io} {
        io_->restart();
        for (int i = 0; i < count; ++i) {
            // std::thread rather than std::jthread: Apple's libc++ still marks jthread experimental.
            threads_.emplace_back([this] { io_->run(); });
        }
    }

    ~io_threads() {
        io_->stop();   // stop first, so the joins cannot hang
        for (std::thread &thread : threads_) {
            thread.join();
        }
    }

    io_threads(const io_threads &) = delete;
    io_threads &operator=(const io_threads &) = delete;
    io_threads(io_threads &&) = delete;
    io_threads &operator=(io_threads &&) = delete;

private:
    asio::io_context *io_;
    std::vector<std::thread> threads_;
};

// Emits a terminal cancellation on the strand, after as many more turns of it as given.
void emit_after(const asio::strand<asio::io_context::executor_type> &strand, asio::cancellation_signal &signal,
                int turns) {
    if (turns == 0) {
        signal.emit(asio::cancellation_type::terminal);
    } else {
        asio::post(strand, [&strand, &signal, turns] { emit_after(strand, signal, turns - 1); });
    }
}

// Waits until the flag is set, for at most the test timeout. Returns whether it was set.
bool wait_until(const std::atomic<bool> &flag) {
    const auto give_up = std::chrono::steady_clock::now() + test_timeout;
    while (!flag && std::chrono::steady_clock::now() < give_up) {
        std::this_thread::sleep_for(1ms);
    }
    return flag;
}

// An executor of an io_context that pauses in execute() after it has queued the function there,
// as a thread may be descheduled there, and counts the threads inside execute(). Its other
// properties are those of the io_context's executor.
template<typename Inner>
class pausing_executor {
public:
    pausing_executor(Inner inner, std::atomic<int> &inside) noexcept
            : inner_{std::move(inner)}
            , inside_{&inside} {
    }

    template<typename Function>
    void execute(Function &&function) const {
        ++*inside_;
        inner_.execute(std::forward<Function>(function));
        std::this_thread::sleep_for(50ms);
        --*inside_;
    }

    template<typename Property>
    auto query(const Property &property) const noexcept
            -> decltype(asio::query(std::declval<const Inner &>(), property)) {
        return asio::query(inner_, property);
    }

    template<typename Property>
    auto require(const Property &property) const
            -> pausing_executor<std::decay_t<decltype(asio::require(std::declval<const Inner &>(), property))>> {
        return {asio::require(inner_, property), *inside_};
    }

    friend bool operator==(const pausing_executor &a, const pausing_executor &b) noexcept {
        return a.inner_ == b.inner_ && a.inside_ == b.inside_;
    }

private:
    Inner inner_;
    std::atomic<int> *inside_;
};

// Counts what an allocator allocates, how much of it is still allocated, and how many of the
// allocations hold the state of a call.
struct allocation_counts {
    std::size_t allocations = 0;
    std::size_t live = 0;
    std::size_t call_states = 0;
};

template<typename T>
struct counting_allocator {
    using value_type = T;

    explicit counting_allocator(allocation_counts &c) noexcept
            : counts{&c} {
    }

    template<typename U>
    counting_allocator(const counting_allocator<U> &other) noexcept  // implicit, like that of std::allocator
            : counts{other.counts} {
    }

    T *allocate(std::size_t n) {
        ++counts->allocations;
        ++counts->live;
        if constexpr (std::is_base_of_v<remote::detail::call_state, T>) {
            ++counts->call_states;
        }
        return std::allocator<T>{}.allocate(n);
    }

    void deallocate(T *p, std::size_t n) noexcept {
        --counts->live;
        std::allocator<T>{}.deallocate(p, n);
    }

    template<typename U>
    bool operator==(const counting_allocator<U> &other) const noexcept {
        return counts == other.counts;
    }

    allocation_counts *counts;
};

boost::system::error_code send_raw(fixture &f, const std::vector<std::uint8_t> &bytes) {
    return f.run([&]() -> asio::awaitable<boost::system::error_code> {
        asio::ip::tcp::socket socket{co_await asio::this_coro::executor};
        co_await socket.async_connect(f.server.local_endpoint(), asio::use_awaitable);
        co_await asio::async_write(socket, asio::buffer(bytes), asio::use_awaitable);
        std::array<char, 16> buffer{};
        auto [ec, n] = co_await socket.async_read_some(asio::buffer(buffer), asio::as_tuple(asio::use_awaitable));
        co_return ec;
    }());
}

}   // namespace

TEST_CASE_METHOD(fixture, "calls return the result of the handler", "[client][server]") {
    connect();

    CHECK(run(client.async_call(api::add(2, 3), asio::use_awaitable)) == 5);
    CHECK(run(client.async_call(api::echo("hello"), asio::use_awaitable)) == "hello");
    CHECK(run(client.async_call(api::describe(7), asio::use_awaitable)) == std::tuple{7, std::string{"7"}});
    CHECK(run(client.async_call(api::lookup(3), asio::use_awaitable)) == std::optional<std::string>{"3"});
    CHECK(run(client.async_call(api::lookup(0), asio::use_awaitable)) == std::nullopt);
    CHECK_NOTHROW(run(client.async_call(api::ping(), asio::use_awaitable)));
}

TEST_CASE_METHOD(fixture, "calls use the default completion token", "[client]") {
    connect();

    const int sum = run([this]() -> asio::awaitable<int> {
        co_return co_await client.async_call(api::add(20, 22));
    }());
    CHECK(sum == 42);
}

TEST_CASE_METHOD(fixture, "calls accept completion callbacks", "[client]") {
    connect();

    std::optional<int> sum;
    client.async_call(api::add(1, 2), [&](const std::exception_ptr &ex, int result) {
        CHECK(!ex);
        sum = result;
        io.stop();
    });
    io.restart();
    io.run_for(test_timeout);
    CHECK(sum == 3);
}

TEST_CASE_METHOD(fixture, "user-defined types are serialized", "[client][server]") {
    connect();

    const api::append_entries_request request{
            .term = 3,
            .leader_id = 1,
            .prev_log_index = 10,
            .prev_log_term = 2,
            .entries = {{.term = 3, .index = 11, .command = "set x 1"},
                        {.term = 3, .index = 12, .command = "set y 2"}},
            .leader_commit = 10,
    };
    const auto response = run(client.async_call(api::append_entries(request), asio::use_awaitable));
    CHECK(response.term == 3);
    CHECK(response.success);
}

TEST_CASE_METHOD(fixture, "calls fail when the client is not connected", "[client]") {
    CHECK(error_of([&] { run(client.async_call(api::add(1, 2), asio::use_awaitable)); })
          == remote::error::not_connected);
}

TEST_CASE_METHOD(fixture, "clients connect by host name and service", "[client]") {
    run(client.async_connect("localhost", std::to_string(server.local_endpoint().port()), asio::use_awaitable));
    CHECK(run(client.async_call(api::add(1, 1), asio::use_awaitable)) == 2);
}

TEST_CASE_METHOD(fixture, "unknown procedures are reported", "[server]") {
    connect();

    // Static, so that the lambda below can use it without capturing it: MSVC does not let a
    // lambda use a local constexpr object that it has not captured.
    static constexpr remote::procedure<"missing", void()> missing;
    CHECK(error_of([&] { run(client.async_call(missing(), asio::use_awaitable)); }) == remote::error::unknown_procedure);
}

TEST_CASE_METHOD(fixture, "arguments that do not match the handler are reported", "[server]") {
    connect();

    SECTION("wrong type") {
        static constexpr remote::procedure<"add", int(std::string, std::string)> add_strings;
        CHECK(error_of([&] { run(client.async_call(add_strings("a", "b"), asio::use_awaitable)); })
              == remote::error::invalid_arguments);
    }
    SECTION("wrong number of arguments") {
        static constexpr remote::procedure<"add", int(int, int, int)> add_three;
        CHECK(error_of([&] { run(client.async_call(add_three(1, 2, 3), asio::use_awaitable)); })
              == remote::error::invalid_arguments);
    }
}

TEST_CASE_METHOD(fixture, "results that do not match the declared type are reported", "[client]") {
    connect();

    static constexpr remote::procedure<"add", std::string(int, int)> add_as_string;
    CHECK(error_of([&] { run(client.async_call(add_as_string(1, 2), asio::use_awaitable)); })
          == remote::error::invalid_result);
}

TEST_CASE_METHOD(fixture, "exceptions thrown by handlers are reported with their message", "[server]") {
    connect();

    try {
        run(client.async_call(api::fail("out of disk space"), asio::use_awaitable));
        FAIL("call did not throw");
    } catch (const boost::system::system_error &ex) {
        CHECK(ex.code() == remote::error::procedure_failed);
        CHECK_THAT(ex.what(), Catch::Matchers::ContainsSubstring("out of disk space"));
    }

    // The connection is still usable.
    CHECK(run(client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);
}

TEST_CASE_METHOD(fixture, "responses of asynchronous handlers arrive as they complete", "[client][server]") {
    connect();

    std::vector<int> completed;
    auto call_delay = [&](int milliseconds) -> asio::awaitable<void> {
        completed.push_back(co_await client.async_call(api::delay(milliseconds), asio::use_awaitable));
    };
    run([&]() -> asio::awaitable<void> {
        co_await (call_delay(300) && call_delay(10));
    }());
    CHECK(completed == std::vector{10, 300});
}

TEST_CASE_METHOD(fixture, "many concurrent calls are pipelined over one connection", "[client][server]") {
    connect();

    constexpr int call_count = 1000;
    using operation = decltype(client.async_call(api::add(0, 0), asio::deferred));
    std::vector<operation> operations;
    operations.reserve(call_count);
    for (int i = 0; i < call_count; ++i) {
        operations.push_back(client.async_call(api::add(i, i), asio::deferred));
    }
    const auto [order, errors, results] = run(asio::experimental::make_parallel_group(std::move(operations))
                                                      .async_wait(asio::experimental::wait_for_all(),
                                                                  asio::use_awaitable));
    for (int i = 0; i < call_count; ++i) {
        REQUIRE(!errors[static_cast<std::size_t>(i)]);
        REQUIRE(results[static_cast<std::size_t>(i)] == 2 * i);
    }
}

TEST_CASE("blocking calls can be made from many threads", "[client][server]") {
    asio::io_context io;
    auto work = asio::make_work_guard(io);
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.add_procedure(api::add, [](int a, int b) { return a + b; });
    server.start();
    remote::client client{io.get_executor()};

    constexpr int io_thread_count = 2;
    std::vector<std::thread> io_threads;
    io_threads.reserve(io_thread_count);
    for (int i = 0; i < io_thread_count; ++i) {
        io_threads.emplace_back([&io] { io.run(); });
    }

    client.async_connect(server.local_endpoint(), asio::use_future).get();

    std::atomic<int> failures{0};
    constexpr int caller_count = 8;
    std::vector<std::thread> callers;
    callers.reserve(caller_count);
    for (int t = 0; t < caller_count; ++t) {
        callers.emplace_back([&client, &failures, t] {
            for (int i = 0; i < 100; ++i) {
                if (client.call(api::add(t, i)) != t + i) {
                    ++failures;
                }
            }
        });
    }
    for (auto &caller : callers) {
        caller.join();
    }
    CHECK(failures == 0);

    client.close();
    server.stop();
    work.reset();
    io.stop();
    for (auto &thread : io_threads) {
        thread.join();
    }
}

TEST_CASE("servers reject a procedure registered twice", "[server]") {
    asio::io_context io;
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.add_procedure(api::add, [](int a, int b) { return a + b; });
    CHECK_THROWS_WITH(server.add_procedure(api::add, [](int a, int b) { return a * b; }),
        Catch::Matchers::ContainsSubstring("already registered"));
}

TEST_CASE("servers reject a second start", "[server]") {
    asio::io_context io;
    remote::server server{io.get_executor(), {asio::ip::address_v4::loopback(), 0}};
    server.start();
    CHECK_THROWS_WITH(server.start(), Catch::Matchers::ContainsSubstring("already been started"));
}

TEST_CASE_METHOD(fixture, "servers reject procedures added after start", "[server]") {
    CHECK_THROWS_WITH(server.add_procedure(api::ping, [] {}),
        Catch::Matchers::ContainsSubstring("before the server is started"));
    connect();
    CHECK(run(client.async_call(api::add(2, 3), asio::use_awaitable)) == 5);
}

TEST_CASE_METHOD(fixture, "large messages span many reads", "[client][server]") {
    connect();

    const std::string large(std::size_t{4} * 1024 * 1024, 'x');
    CHECK(run(client.async_call(api::echo(large), asio::use_awaitable)) == large);
}

TEST_CASE("servers close connections that send oversized messages", "[server]") {
    fixture f{remote::options{.max_message_size = 1024}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::echo("small"), asio::use_awaitable)) == "small");
    CHECK(error_of([&] { f.run(f.client.async_call(api::echo(std::string(4096, 'x')), asio::use_awaitable)); }));
}

TEST_CASE("servers close connections that stream an oversized value", "[server]") {
    fixture f{remote::options{.max_message_size = 1024}};

    // A single string that claims 1 MiB but is never completed. The unpacker consumes only its
    // header and buffers the payload, so the limit must also count buffered bytes.
    std::vector<std::uint8_t> bytes{0xdb, 0x00, 0x10, 0x00, 0x00};   // str32 of 1 MiB
    bytes.resize(bytes.size() + (std::size_t{8} * 1024), 'x');

    const auto ec = send_raw(f, bytes);
    CHECK((ec == asio::error::eof || ec == asio::error::connection_reset));
}

TEST_CASE("servers close connections that announce more elements than max_elements", "[server]") {
    // Headers for 17 elements that never follow. Without the limit, the server would allocate
    // storage for them and wait for the elements instead of closing the connection. The count
    // is kept small so that the allocation succeeds on every platform: a huge one could fail
    // with bad_alloc, which also closes the connection and would hide a missing limit.
    const auto bytes = GENERATE(std::vector<std::uint8_t>{0xdc, 0x00, 0x11},   // array16 of 17
                                std::vector<std::uint8_t>{0xde, 0x00, 0x11});  // map16 of 17
    fixture f{remote::options{.max_elements = 16}};
    const auto ec = send_raw(f, bytes);
    CHECK((ec == asio::error::eof || ec == asio::error::connection_reset));
}

TEST_CASE("servers close connections that send values nested deeper than the depth limit", "[server]") {
    std::vector<std::uint8_t> bytes{0x94, 0x00, 0x01, 0xa1, 'x'};   // [0, 1, "x",
    bytes.insert(bytes.end(), 100, 0x91);                            //   [[[[...
    bytes.push_back(0xc0);                                           //   nil ]]]]
    fixture f;
    const auto ec = send_raw(f, bytes);
    CHECK((ec == asio::error::eof || ec == asio::error::connection_reset));
}

TEST_CASE("servers close connections that send arrays with more than max_elements", "[server]") {
    fixture f{remote::options{.max_elements = 4}};
    f.connect();
    static constexpr remote::procedure<"sum", void(std::vector<int>)> sum;

    // Four elements are allowed: the request parses and reaches the method lookup.
    CHECK(error_of([&] { f.run(f.client.async_call(sum({1, 2, 3, 4}), asio::use_awaitable)); })
          == remote::error::unknown_procedure);
    // Five are not: the server closes the connection without a response, so the caller sees the
    // connection end, as for any closed connection.
    const auto ec = error_of([&] { f.run(f.client.async_call(sum({1, 2, 3, 4, 5}), asio::use_awaitable)); });
    CHECK((ec == asio::error::eof || ec == asio::error::connection_reset));
}

TEST_CASE("max_elements below the size of a message is treated as 4", "[client][server]") {
    // A request and a response are arrays of 4. Without the lower bound, no message would parse.
    const remote::options tiny{.max_elements = 0};
    fixture f{tiny, tiny};
    f.connect();

    CHECK(f.run(f.client.async_call(api::add(2, 3), asio::use_awaitable)) == 5);
}

TEST_CASE("clients reject oversized responses", "[client]") {
    fixture f{remote::options{}, remote::options{.max_message_size = 1024}};
    f.connect();

    CHECK(error_of([&] { f.run(f.client.async_call(api::echo(std::string(4096, 'x')), asio::use_awaitable)); })
          == remote::error::message_too_large);
}

TEST_CASE("clients reject responses with more elements than max_elements", "[client]") {
    fixture f{remote::options{}, remote::options{.max_elements = 4}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::range(4), asio::use_awaitable)) == std::vector{0, 1, 2, 3});
    CHECK(error_of([&] { f.run(f.client.async_call(api::range(5), asio::use_awaitable)); })
          == remote::error::message_too_large);
}

TEST_CASE_METHOD(fixture, "values above the reference threshold survive later reads", "[client][server]") {
    connect();

    // Values of at least 64 KiB refer to the read buffer instead of being copied. A second call
    // makes the connection read again while the first value's buffer may still be referenced.
    const std::string large(std::size_t{64} * 1024, 'a');
    const std::string small(100, 'b');
    const auto [first, second] = run([&]() -> asio::awaitable<std::tuple<std::string, std::string>> {
        co_return co_await (client.async_call(api::echo(large), asio::use_awaitable)
                            && client.async_call(api::echo(small), asio::use_awaitable));
    }());
    CHECK(first == large);
    CHECK(second == small);
}

TEST_CASE_METHOD(fixture, "late responses to cancelled calls are discarded", "[client]") {
    connect();

    const auto outcome = run([&]() -> asio::awaitable<std::variant<int, std::monostate>> {
        asio::steady_timer timeout{co_await asio::this_coro::executor, 20ms};
        co_return co_await (client.async_call(api::delay(200), asio::use_awaitable)
                            || timeout.async_wait(asio::use_awaitable));
    }());
    CHECK(outcome.index() == 1);

    // The response to the cancelled call arrives while this call is pending and is discarded.
    CHECK(run(client.async_call(api::delay(400), asio::use_awaitable)) == 400);
}

TEST_CASE_METHOD(fixture, "closing the client fails pending calls", "[client]") {
    connect();

    const auto ec = error_of([&] {
        run([&]() -> asio::awaitable<void> {
            asio::steady_timer timer{co_await asio::this_coro::executor, 20ms};
            co_await (client.async_call(api::delay(5000), asio::use_awaitable)
                      && [&]() -> asio::awaitable<void> {
                             co_await timer.async_wait(asio::use_awaitable);
                             client.close();
                         }());
        }());
    });
    CHECK(ec == asio::error::operation_aborted);
}

TEST_CASE_METHOD(fixture, "stopping the server fails pending calls", "[client][server]") {
    connect();

    const auto ec = error_of([&] {
        run([&]() -> asio::awaitable<void> {
            asio::steady_timer timer{co_await asio::this_coro::executor, 20ms};
            co_await (client.async_call(api::delay(5000), asio::use_awaitable)
                      && [&]() -> asio::awaitable<void> {
                             co_await timer.async_wait(asio::use_awaitable);
                             server.stop();
                         }());
        }());
    });
    CHECK(ec);
}

TEST_CASE_METHOD(fixture, "clients can reconnect", "[client]") {
    connect();
    CHECK(run(client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);

    client.close();
    connect();
    CHECK(run(client.async_call(api::add(3, 4), asio::use_awaitable)) == 7);
}

TEST_CASE_METHOD(fixture, "notifications invoke the handler without a response", "[client][server]") {
    connect();

    client.notify(api::record(1));
    client.notify(api::record(2));
    // Messages on one connection are handled in order, so the notifications have been
    // processed once this call returns.
    run(client.async_call(api::ping(), asio::use_awaitable));
    CHECK(recorded == std::vector{1, 2});
}

TEST_CASE_METHOD(fixture, "handlers that take a context learn about the call", "[server][context]") {
    connect();

    const auto [method, is_notification, on_strand] = run(client.async_call(api::call_info(), asio::use_awaitable));
    CHECK(method == "call_info");
    CHECK_FALSE(is_notification);
    CHECK(on_strand);   // the context's executor is the strand that runs the handler
}

TEST_CASE_METHOD(fixture, "the context stays valid while an asynchronous handler waits", "[server][context]") {
    connect();

    CHECK(run(client.async_call(api::delayed_method(10), asio::use_awaitable)) == "delayed_method on strand");
}

TEST_CASE_METHOD(fixture, "the context tells notifications from requests", "[server][context]") {
    connect();

    client.notify(api::record_kind(1));
    run(client.async_call(api::record_kind(2), asio::use_awaitable));
    CHECK(recorded == std::vector{1, -2});
}

TEST_CASE_METHOD(fixture, "servers call back the client that called them", "[client][server][bidi]") {
    connect();

    CHECK(run(client.async_call(api::greet(), asio::use_awaitable)) == "hello client");
}

TEST_CASE_METHOD(fixture, "servers call clients through peers they kept", "[client][server][bidi]") {
    connect();
    run(client.async_call(api::subscribe(), asio::use_awaitable));
    REQUIRE(subscribers.size() == 1);

    CHECK(run(subscribers.front().async_call(api::client_name(), asio::use_awaitable)) == "client");
    run([&]() -> asio::awaitable<void> {
        subscribers.front().notify(api::on_event(42));
        co_await event_signal.async_wait(asio::as_tuple(asio::use_awaitable));
    }());
    CHECK(events == std::vector{42});
}

TEST_CASE_METHOD(fixture, "peers of one connection compare equal", "[client][server][bidi]") {
    connect();
    run(client.async_call(api::subscribe(), asio::use_awaitable));
    run(client.async_call(api::subscribe(), asio::use_awaitable));

    remote::client other{io.get_executor()};
    run(other.async_connect(server.local_endpoint(), asio::use_awaitable));
    run(other.async_call(api::subscribe(), asio::use_awaitable));

    REQUIRE(subscribers.size() == 3);
    CHECK(subscribers[0] == subscribers[1]);
    CHECK_FALSE(subscribers[0] == subscribers[2]);
}

TEST_CASE_METHOD(fixture, "clients answer calls to procedures they do not serve with unknown_procedure",
                 "[client][bidi]") {
    connect();

    CHECK(run(client.async_call(api::probe_client(), asio::use_awaitable)));
}

TEST_CASE_METHOD(fixture, "calls through a peer fail once its connection is closed", "[server][bidi]") {
    connect();
    run(client.async_call(api::subscribe(), asio::use_awaitable));
    REQUIRE(subscribers.size() == 1);

    server.stop();
    // The connection is closed on its strand before the call starts there.
    CHECK(run(error_code_of(subscribers.front().async_call(api::client_name(), asio::use_awaitable)))
          == remote::error::not_connected);
}

TEST_CASE_METHOD(fixture, "cancelling a call cancels its handler on the other side", "[client][server][cancel]") {
    connect();

    run([&]() -> asio::awaitable<void> {
        asio::steady_timer timer{co_await asio::this_coro::executor, 20ms};
        co_await (client.async_call(api::wait_forever(), asio::use_awaitable) || timer.async_wait(asio::use_awaitable));
    }());
    CHECK(run(client.async_call(api::wait_cancelled(), asio::use_awaitable)));
}

TEST_CASE_METHOD(fixture, "calls that time out cancel their handler", "[client][server][cancel]") {
    connect();

    CHECK(run(error_code_of(client.async_call(api::wait_forever().with_timeout(20ms), asio::use_awaitable)))
          == remote::error::timed_out);
    CHECK(run(client.async_call(api::wait_cancelled(), asio::use_awaitable)));
}

TEST_CASE_METHOD(fixture, "calls support partial cancellation", "[client][cancel]") {
    connect();

    asio::cancellation_signal signal;
    std::optional<boost::system::error_code> outcome;
    client.async_call(api::wait_forever(), asio::bind_cancellation_slot(signal.slot(), [&](const std::exception_ptr &ex) {
                          outcome = code_of(ex);
                      }));
    // Messages are handled in order: once ping returns, the call waits for its response.
    run(client.async_call(api::ping(), asio::use_awaitable));
    signal.emit(asio::cancellation_type::partial);

    CHECK(run(client.async_call(api::wait_cancelled(), asio::use_awaitable)));
    CHECK(outcome == asio::error::operation_aborted);
}

TEST_CASE_METHOD(fixture, "calls ignore total cancellation", "[client][cancel]") {
    connect();

    asio::cancellation_signal signal;
    std::optional<int> result;
    client.async_call(api::delay(50), asio::bind_cancellation_slot(signal.slot(), [&](const std::exception_ptr &ex, int ms) {
                          CHECK(!ex);
                          result = ms;
                      }));
    // Total cancellation promises that the operation had no effect, which a call cannot promise
    // once its request is sent.
    signal.emit(asio::cancellation_type::total);
    run_until(io, [&] { return result.has_value(); });
    CHECK(result == 50);
}

TEST_CASE_METHOD(fixture, "calls complete on the executor associated with their completion handler",
                 "[client][bidi][compose]") {
    connect();
    const auto other = asio::make_strand(io);
    std::optional<bool> on_other;

    SECTION("calls from a client") {
        client.async_call(api::add(1, 2), asio::bind_executor(other, [&](const std::exception_ptr &ex, int sum) {
                              CHECK(!ex);
                              CHECK(sum == 3);
                              on_other = other.running_in_this_thread();
                          }));
    }

    SECTION("calls through a peer") {
        run(client.async_call(api::subscribe(), asio::use_awaitable));
        REQUIRE(subscribers.size() == 1);
        subscribers.front().async_call(api::client_name(), asio::bind_executor(other, [&](const std::exception_ptr &ex,
                                                                                          const std::string &name) {
                                           CHECK(!ex);
                                           CHECK(name == "client");
                                           on_other = other.running_in_this_thread();
                                       }));
    }

    run_until(io, [&] { return on_other.has_value(); });
    CHECK(on_other == true);
}

TEST_CASE_METHOD(fixture, "calls allocate with the allocator associated with their completion handler",
                 "[client][compose]") {
    allocation_counts counts;
    std::optional<std::size_t> live_in_handler;
    std::optional<boost::system::error_code> outcome;
    const auto handler = asio::bind_allocator(counting_allocator<void>{counts},
                                              [&](const std::exception_ptr &ex, int /*sum*/) {
                                                  outcome = code_of(ex);
                                                  live_in_handler = counts.live;
                                              });

    SECTION("calls that get a response") {
        connect();
        client.async_call(api::add(1, 2), handler);
        run_until(io, [&] { return outcome.has_value(); });
        CHECK(outcome == boost::system::error_code{});
    }

    SECTION("calls that fail right away") {
        client.async_call(api::add(1, 2), handler);
        run_until(io, [&] { return outcome.has_value(); });
        CHECK(outcome == remote::error::not_connected);
    }

    CHECK(counts.call_states == 1);
    // Memory from the allocator is freed before the handler is called, so that it can reuse it.
    CHECK(live_in_handler == 0);
}

TEST_CASE_METHOD(fixture, "calls that fail right away do not complete before async_call returns", "[client][compose]") {
    // The client is not connected, so every call fails right away. The second call starts from
    // the handler of the first, which runs on the client's strand: the call starts right there,
    // inside async_call, and still must not complete there.
    bool returned = false;
    std::optional<bool> completed_early;
    client.async_call(api::add(1, 2), [&](const std::exception_ptr & /*ex*/, int /*sum*/) {
        client.async_call(api::add(3, 4), [&](const std::exception_ptr &ex, int /*sum*/) {
            CHECK(code_of(ex) == remote::error::not_connected);
            completed_early = !returned;
        });
        returned = true;
    });
    run_until(io, [&] { return completed_early.has_value(); });
    CHECK(completed_early == false);
}

TEST_CASE_METHOD(fixture, "a call that a handler makes goes out before what the handler sends after it",
                 "[server][bidi][compose]") {
    connect();
    // The handler runs on the strand of its connection, so the call starts right there.
    run(client.async_call(api::call_then_notify(), asio::use_awaitable));
    run_until(io, [&] { return events.size() == 2; });
    CHECK(events == std::vector{1, 2});
}

TEST_CASE_METHOD(fixture, "calls keep the executor of their completion handler busy", "[client][compose]") {
    connect();
    const io_threads threads{io, 1};

    // Nothing but the call gives the other io_context work: run_for() returns once the handler
    // has run, and not before.
    asio::io_context other;
    std::optional<int> sum;
    client.async_call(api::add(1, 2), asio::bind_executor(other, [&](const std::exception_ptr &ex, int value) {
                          CHECK(!ex);
                          sum = value;
                      }));
    other.run_for(test_timeout);
    CHECK(sum == 3);
}

TEST_CASE_METHOD(fixture, "calls keep the executor of their completion handler busy until they have left it",
                 "[client][compose]") {
    connect();
    const io_threads threads{io, 1};

    // The client's thread pauses in the executor's execute() once it has queued the call's
    // completion there. run_for() must not return before the thread has left execute(): the
    // io_context goes once run_for() has returned, and the thread may still use it.
    asio::io_context other;
    std::atomic<int> inside{0};
    std::optional<int> sum;
    client.async_call(api::add(1, 2), asio::bind_executor(pausing_executor{other.get_executor(), inside},
                                                          [&](const std::exception_ptr &ex, int value) {
                                                              CHECK(!ex);
                                                              sum = value;
                                                          }));
    other.run_for(test_timeout);
    CHECK(sum == 3);
    CHECK(inside == 0);
    // Should the thread still be inside, it has to leave before inside goes.
    const auto give_up = std::chrono::steady_clock::now() + test_timeout;
    while (inside != 0 && std::chrono::steady_clock::now() < give_up) {
        std::this_thread::sleep_for(1ms);
    }
}

TEST_CASE_METHOD(fixture, "cancellations that race with responses are safe", "[client][cancel][compose]") {
    connect();

    // Each call completes on a strand of its own, where its cancellation is emitted, as Asio
    // requires. Some are emitted right after the call starts, some a turn or two of the strand
    // later, while the call waits or after it has completed: the threads decide.
    struct racer {
        explicit racer(asio::io_context &io)
                : strand{asio::make_strand(io)} {
        }

        asio::strand<asio::io_context::executor_type> strand;
        asio::cancellation_signal signal;
    };
    constexpr int calls = 3000;
    std::vector<std::unique_ptr<racer>> racers;
    racers.reserve(calls);
    for (int i = 0; i < calls; ++i) {
        racers.push_back(std::make_unique<racer>(io));
    }

    std::atomic<int> succeeded{0};
    std::atomic<int> aborted{0};
    std::atomic<int> failed{0};
    std::atomic<int> remaining{calls};
    std::promise<void> all_done;
    {
        const io_threads threads{io, 3};
        for (int i = 0; i < calls; ++i) {
            racer &r = *racers[static_cast<std::size_t>(i)];
            asio::dispatch(r.strand, [&, i] {
                client.async_call(
                        api::add(i, 1),
                        asio::bind_cancellation_slot(
                                r.signal.slot(), asio::bind_executor(r.strand, [&, i](const std::exception_ptr &ex, int sum) {
                                    if (!ex) {
                                        ++(sum == i + 1 ? succeeded : failed);
                                    } else {
                                        ++(code_of(ex) == asio::error::operation_aborted ? aborted : failed);
                                    }
                                    if (--remaining == 0) {
                                        all_done.set_value();
                                    }
                                })));
                emit_after(r.strand, r.signal, i % 3);
            });
        }
        REQUIRE(all_done.get_future().wait_for(test_timeout) == std::future_status::ready);
    }
    CHECK(succeeded + aborted == calls);
    CHECK(failed == 0);
}

TEST_CASE_METHOD(fixture, "a cancellation that crosses the response runs before the call's state is freed",
                 "[client][cancel][compose]") {
    connect();
    const io_threads threads{io, 3};
    const asio::any_io_executor client_strand = remote::detail::client_test_access::strand(client);
    const auto handler_strand = asio::make_strand(io);
    asio::cancellation_signal signal;
    std::atomic<bool> pinged{false};
    std::atomic<bool> client_strand_released{false};
    std::promise<boost::system::error_code> outcome;

    // The cancellation is emitted after the response has arrived, while the operation waits to
    // complete on handler_strand, and it is forwarded to the client's strand, which is kept
    // busy. So the forwarded cancellation has not run when the operation would free the state.
    asio::dispatch(handler_strand, [&] {
        client.async_call(api::add(1, 2),
                          asio::bind_cancellation_slot(
                                  signal.slot(), asio::bind_executor(handler_strand, [&](const std::exception_ptr &ex,
                                                                                         int /*sum*/) {
                                      outcome.set_value(code_of(ex));
                                  })));
        // Its response arrives after the response to add.
        client.async_call(api::ping(), [&](const std::exception_ptr & /*ex*/) { pinged = true; });
        // Holds handler_strand until the response to add has arrived, so that the operation
        // waits behind this to complete.
        asio::post(handler_strand, [&] {
            wait_until(pinged);
            // Lets the client's strand finish its part of add, which may come after ping's.
            std::this_thread::sleep_for(20ms);
            asio::post(client_strand, [&] { wait_until(client_strand_released); });
            signal.emit(asio::cancellation_type::terminal);
            // Runs after the operation, which is queued on handler_strand already.
            asio::post(handler_strand, [&] { client_strand_released = true; });
        });
    });
    auto result = outcome.get_future();
    REQUIRE(result.wait_for(test_timeout) == std::future_status::ready);
    // The response came first, so the call succeeded.
    CHECK(result.get() == boost::system::error_code{});

    // The variables above go only once the client's strand has run what was queued on it, the
    // forwarded cancellation included.
    std::promise<void> drained;
    asio::post(client_strand, [&] { drained.set_value(); });
    CHECK(drained.get_future().wait_for(test_timeout) == std::future_status::ready);
}

TEST_CASE_METHOD(fixture, "handlers are cancelled when their connection is lost", "[server][cancel]") {
    connect();
    client.async_call(api::wait_forever(), [](const std::exception_ptr & /*ex*/) {});
    // Messages are handled in order: once ping returns, the handler of wait_forever waits.
    run(client.async_call(api::ping(), asio::use_awaitable));

    client.close();
    connect();
    CHECK(run(client.async_call(api::wait_cancelled(), asio::use_awaitable)));
}

TEST_CASE("connections handle at most max_in_flight calls at a time", "[server][backpressure]") {
    fixture f{remote::options{.max_in_flight = 2}};
    f.connect();

    constexpr int call_count = 6;
    using operation = decltype(f.client.async_call(api::track(0), asio::deferred));
    std::vector<operation> operations;
    operations.reserve(call_count);
    for (int i = 0; i < call_count; ++i) {
        operations.push_back(f.client.async_call(api::track(20), asio::deferred));
    }
    const auto [order, errors, results] = f.run(asio::experimental::make_parallel_group(std::move(operations))
                                                        .async_wait(asio::experimental::wait_for_all(),
                                                                    asio::use_awaitable));
    for (int i = 0; i < call_count; ++i) {
        REQUIRE(!errors[static_cast<std::size_t>(i)]);
        REQUIRE(results[static_cast<std::size_t>(i)] == 20);
    }
    CHECK(f.most_running == 2);
}

TEST_CASE("calls beyond max_in_flight are refused while the connection waits for a response",
          "[server][backpressure][bidi]") {
    fixture f{remote::options{.max_in_flight = 1}};
    f.connect();

    // The handler of greet calls the client back, so the server reads on to receive the response,
    // past the calls sent after greet. They find no place: the server refuses the request, and
    // drops the notification, which it cannot refuse.
    std::optional<std::string> greeting;
    f.client.async_call(api::greet(), [&](const std::exception_ptr &ex, std::string text) {
        CHECK(!ex);
        greeting = std::move(text);
    });
    f.client.notify(api::record(1));
    const auto refused = f.run(error_code_of(f.client.async_call(api::record(2), asio::use_awaitable)));
    CHECK(refused == remote::error::overloaded);
    CHECK(refused == remote::condition::retryable);
    CHECK(refused == remote::condition::not_executed);

    // Once greet is done, the server takes calls again. Calls are handled in order, so the
    // notification would have been recorded before this call.
    f.run(f.client.async_call(api::record(3), asio::use_awaitable));
    CHECK(greeting == "hello client");
    CHECK(f.recorded == std::vector{3});
}

TEST_CASE("a peer that does not read its responses stops the connection from reading", "[server][backpressure]") {
    asio::io_context io;
    remote::server server{io.get_executor(), remote::options{.max_in_flight = 2}};
    int invoked = 0;
    server.add_procedure(api::echo, [&invoked](const std::string &text) {
        ++invoked;
        return text;
    });
    server.start();
    constexpr std::size_t pipe_capacity = std::size_t{64} * 1024;
    auto [ours, theirs] = remote::make_pipe(io.get_executor(), pipe_capacity);
    server.serve(std::move(theirs));

    // Requests, and so responses, larger than the pipe holds: they pass only while the other end
    // reads.
    constexpr int request_count = 10;
    msgpack::sbuffer requests;
    for (int i = 0; i < request_count; ++i) {
        const auto call = api::echo(std::string(2 * pipe_capacity, 'x'));
        const msgpack::sbuffer request =
                remote::detail::pack_request(static_cast<std::uint32_t>(i), call.method(), call.params());
        requests.write(request.data(), request.size());
    }
    bool written = false;
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                co_await asio::async_write(ours, asio::buffer(requests.data(), requests.size()), asio::use_awaitable);
                written = true;
            },
            asio::detached);
    io.run_for(100ms);
    // The first response fills the pipe, so both calls stay in flight, and the server stops reading.
    CHECK(invoked == 2);
    CHECK_FALSE(written);

    // Reading the responses lets the server go on.
    int responses = 0;
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                msgpack::unpacker unpacker;
                msgpack::object_handle handle;
                while (responses < request_count) {
                    unpacker.reserve_buffer(pipe_capacity);
                    const std::size_t n = co_await ours.async_read_some(
                            asio::buffer(unpacker.buffer(), unpacker.buffer_capacity()), asio::use_awaitable);
                    unpacker.buffer_consumed(n);
                    while (unpacker.next(handle)) {
                        ++responses;
                    }
                }
                io.stop();
            },
            asio::detached);
    io.restart();
    io.run_for(test_timeout);
    CHECK(responses == request_count);
    CHECK(invoked == request_count);
    CHECK(written);
}

namespace {

// Calls the client back, as greet does, and records how the call ends.
asio::awaitable<std::string> call_back_recording(remote::peer caller,
                                                 std::optional<boost::system::error_code> *outcome) {
    *outcome = co_await error_code_of(caller.async_call(api::client_name(), asio::use_awaitable));
    co_return std::string{};
}

}   // namespace

TEST_CASE("a peer that does not read its refusals is disconnected", "[server][backpressure][bidi]") {
    asio::io_context io;
    constexpr std::uint32_t max_queued_refusals = 4;
    remote::server server{io.get_executor(),
                          remote::options{.max_in_flight = 1, .max_queued_refusals = max_queued_refusals}};
    // The handler calls the other side back, so the server reads on at its limit, and refuses the
    // calls behind greet. The other side neither answers nor reads.
    std::optional<boost::system::error_code> callback_outcome;
    server.add_procedure(api::greet, [&callback_outcome](remote::context &ctx) {
        return call_back_recording(ctx.peer(), &callback_outcome);
    });
    server.start();
    // The pipe holds less than a refusal, so the refusals stay queued.
    constexpr std::size_t pipe_capacity = 16;
    auto [ours, theirs] = remote::make_pipe(io.get_executor(), pipe_capacity);
    server.serve(std::move(theirs));

    msgpack::sbuffer requests;
    const auto add_request = [&requests](std::uint32_t msgid, const auto &call) {
        const msgpack::sbuffer request = remote::detail::pack_request(msgid, call.method(), call.params());
        requests.write(request.data(), request.size());
    };
    add_request(0, api::greet());
    for (std::uint32_t msgid = 1; msgid <= 2 * max_queued_refusals; ++msgid) {
        add_request(msgid, api::record(static_cast<int>(msgid)));
    }
    std::optional<boost::system::error_code> write_outcome;
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                const auto [ec, n] = co_await asio::async_write(ours, asio::buffer(requests.data(), requests.size()),
                                                                asio::as_tuple(asio::use_awaitable));
                write_outcome = ec;
            },
            asio::detached);
    run_until(io, [&] { return callback_outcome.has_value() && write_outcome.has_value(); });

    // The server closed the connection when it would have held more refusals than allowed, before
    // it had read all requests. Its own call on the connection fails with too_many_refusals.
    CHECK(callback_outcome == remote::error::too_many_refusals);
    CHECK(write_outcome == asio::error::broken_pipe);
}

TEST_CASE("a connection that ends for an exception tells which", "[server][bidi]") {
    std::exception_ptr exception;
    boost::system::error_code expected;
    SECTION("out of memory") {
        exception = std::make_exception_ptr(std::bad_alloc{});
        expected = make_error_code(boost::system::errc::not_enough_memory);
    }
    SECTION("an exception that streams do not throw") {
        exception = std::make_exception_ptr(std::runtime_error{"not a stream's error"});
        expected = make_error_code(boost::system::errc::io_error);
    }

    asio::io_context io;
    remote::server server{io.get_executor(), remote::options{.max_in_flight = 1}};
    std::optional<boost::system::error_code> callback_outcome;
    server.add_procedure(api::greet, [&callback_outcome](remote::context &ctx) {
        return call_back_recording(ctx.peer(), &callback_outcome);
    });
    server.start();
    auto [ours, theirs] = remote::make_pipe(io.get_executor());
    // The server's first write is the call back. Its second write, of the refusal of the call
    // behind greet, throws when the reader starts it.
    server.serve(throwing_writes{std::move(theirs), 1, exception});

    // One request at a time, each handled before the next is sent, so that the server calls back
    // before it refuses.
    const auto send_request = [&](std::uint32_t msgid, const auto &call) {
        const msgpack::sbuffer request = remote::detail::pack_request(msgid, call.method(), call.params());
        asio::co_spawn(
                io,
                [&]() -> asio::awaitable<void> {
                    co_await asio::async_write(ours, asio::buffer(request.data(), request.size()),
                                               asio::as_tuple(asio::use_awaitable));
                },
                asio::detached);
        io.restart();
        while (io.poll() != 0) {
        }
    };
    send_request(0, api::greet());
    send_request(1, api::record(1));

    // The connection ended, and the server's call on it fails with the error code for the
    // exception, not with protocol_error.
    CHECK(callback_outcome == expected);
}

TEST_CASE("a connection whose stream throws when a read starts tells why it ended", "[server][bidi]") {
    std::exception_ptr exception;
    boost::system::error_code expected;
    SECTION("out of memory") {
        exception = std::make_exception_ptr(std::bad_alloc{});
        expected = make_error_code(boost::system::errc::not_enough_memory);
    }
    SECTION("an exception that streams do not throw") {
        exception = std::make_exception_ptr(std::runtime_error{"not a stream's error"});
        expected = make_error_code(boost::system::errc::io_error);
    }

    asio::io_context io;
    remote::server server{io.get_executor()};
    std::optional<boost::system::error_code> callback_outcome;
    server.add_procedure(api::greet, [&callback_outcome](remote::context &ctx) {
        return call_back_recording(ctx.peer(), &callback_outcome);
    });
    server.start();
    auto [ours, theirs] = remote::make_pipe(io.get_executor());
    // The server's first read brings the call of greet, which calls back. Its second read throws
    // when it is started, after the reader's coroutine has suspended, outside its body.
    server.serve(throwing_reads{std::move(theirs), 1, exception});

    const auto call = api::greet();
    const msgpack::sbuffer request = remote::detail::pack_request(0, call.method(), call.params());
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                co_await asio::async_write(ours, asio::buffer(request.data(), request.size()),
                                           asio::as_tuple(asio::use_awaitable));
            },
            asio::detached);
    while (io.poll() != 0) {
    }

    // The exception did not leave poll(). The connection ended, and the server's call on it
    // fails with the error code for the exception.
    CHECK(callback_outcome == expected);
}

TEST_CASE("a connection whose stream throws when a response is written closes", "[server]") {
    bool takes_handler = false;
    SECTION("a stream that leaves the handler alone") {
    }
    SECTION("a stream that takes the handler and throws all the same") {
        takes_handler = true;
    }

    asio::io_context io;
    remote::server server{io.get_executor()};
    server.add_procedure(api::add, [](int a, int b) { return a + b; });
    server.start();
    auto [ours, theirs] = remote::make_pipe(io.get_executor());
    // The server's first write is the response to add. The coroutine that serves the call starts
    // it, not the reader, and that coroutine would drop an exception.
    server.serve(throwing_writes{std::move(theirs), 0, std::make_exception_ptr(std::bad_alloc{}), takes_handler});

    const auto call = api::add(1, 2);
    const msgpack::sbuffer request = remote::detail::pack_request(0, call.method(), call.params());
    std::array<char, 64> response{};
    std::optional<boost::system::error_code> read_outcome;
    asio::co_spawn(
            io,
            [&]() -> asio::awaitable<void> {
                co_await asio::async_write(ours, asio::buffer(request.data(), request.size()),
                                           asio::as_tuple(asio::use_awaitable));
                const auto [ec, bytes] =
                        co_await ours.async_read_some(asio::buffer(response), asio::as_tuple(asio::use_awaitable));
                read_outcome = ec;
            },
            asio::detached);
    while (io.poll() != 0) {
    }

    // The server closed the connection, rather than keep it open with a write that never started.
    CHECK(read_outcome == asio::error::eof);
}

TEST_CASE_METHOD(fixture, "stopping a server gracefully lets the calls in flight finish", "[server][stop]") {
    connect();
    std::optional<int> result;
    client.async_call(api::delay(50), [&](const std::exception_ptr &ex, int value) {
        CHECK(!ex);
        result = value;
    });
    // Messages are handled in order: once ping returns, the handler of delay waits.
    run(client.async_call(api::ping(), asio::use_awaitable));

    run(server.async_stop(asio::use_awaitable));
    // The response was written before the connection closed.
    run_until(io, [&] { return result.has_value(); });
    CHECK(result == 50);
    CHECK_THROWS_AS(connect(), boost::system::system_error);
}

TEST_CASE_METHOD(fixture, "calls that arrive while a server stops are refused", "[server][stop]") {
    connect();
    std::optional<int> result;
    client.async_call(api::delay(100), [&](const std::exception_ptr &ex, int value) {
        CHECK(!ex);
        result = value;
    });
    run(client.async_call(api::ping(), asio::use_awaitable));

    std::optional<std::exception_ptr> stopped;
    server.async_stop([&](const std::exception_ptr &ex) { stopped = ex; });
    const auto refused = run(error_code_of(client.async_call(api::ping(), asio::use_awaitable)));
    CHECK(refused == remote::error::shutting_down);
    CHECK(refused == remote::condition::retryable);
    CHECK(refused == remote::condition::not_executed);

    // The call that was in flight still finishes, and then the stop completes.
    run_until(io, [&] { return result.has_value() && stopped.has_value(); });
    CHECK(result == 100);
    CHECK(stopped == std::exception_ptr{});
}

TEST_CASE_METHOD(fixture, "cancelling a graceful stop closes the connections right away", "[server][stop]") {
    connect();
    std::optional<boost::system::error_code> outcome;
    client.async_call(api::wait_forever(), [&](const std::exception_ptr &ex) { outcome = code_of(ex); });
    run(client.async_call(api::ping(), asio::use_awaitable));

    // wait_forever does not finish, so the stop would wait for it forever.
    asio::steady_timer patience{io, 50ms};
    const auto first = run(server.async_stop(asio::use_awaitable) || patience.async_wait(asio::use_awaitable));
    CHECK(first.index() == 1);

    run_until(io, [&] { return outcome.has_value(); });
    CHECK(outcome == remote::condition::retryable);
    // The handler of wait_forever is cancelled with its connection.
    run_until(io, [&] { return cancelled_wait.has_value(); });
    CHECK(cancelled_wait == true);
}

TEST_CASE_METHOD(fixture, "servers without connections stop gracefully right away", "[server][stop]") {
    run(server.async_stop(asio::use_awaitable));

    CHECK_THROWS_AS(connect(), boost::system::system_error);
}

TEST_CASE_METHOD(fixture, "synchronous handlers can run on a thread pool", "[server][pool]") {
    connect();
    std::optional<bool> cancelled;
    client.async_call(api::wait_for_release(), [&](const std::exception_ptr &ex, bool value) {
        CHECK(!ex);
        cancelled = value;
    });
    // wait_for_release blocks a thread of the pool, not the strand, so the connection takes the
    // call to release meanwhile.
    run(client.async_call(api::release(), asio::use_awaitable));
    run_until(io, [&] { return cancelled.has_value(); });
    CHECK(cancelled == false);
    CHECK(wait_thread.load() != std::this_thread::get_id());
}

TEST_CASE_METHOD(fixture, "clients run synchronous handlers on a thread pool too", "[client][pool][bidi]") {
    connect();
    run(client.async_call(api::subscribe(), asio::use_awaitable));

    REQUIRE(subscribers.size() == 1);
    CHECK(run(subscribers.front().async_call(api::pooled_name(), asio::use_awaitable)) == "pooled");
    CHECK(pooled_thread.load() != std::this_thread::get_id());
}

TEST_CASE_METHOD(fixture, "synchronous handlers on a thread pool see that their call was cancelled",
                 "[server][pool][cancel]") {
    connect();
    // The handler cannot be interrupted, but its context tells it that the caller gave up.
    CHECK(error_of([&] { run(client.async_call(api::wait_for_release().with_timeout(50ms), asio::use_awaitable)); })
          == remote::error::timed_out);
    run_until(io, [&] { return wait_ended.load(); });
    CHECK(wait_saw_cancellation);
}

TEST_CASE_METHOD(fixture, "clients reject procedures added after connecting", "[client]") {
    connect();

    CHECK_THROWS_AS(client.add_procedure(api::ping, [] {}), std::logic_error);
}

TEST_CASE("clients reject a procedure registered twice", "[client]") {
    asio::io_context io;
    remote::client client{io.get_executor()};
    client.add_procedure(api::ping, [] {});

    CHECK_THROWS_AS(client.add_procedure(api::ping, [] {}), std::logic_error);
}

TEST_CASE_METHOD(fixture, "malformed input closes only the offending connection", "[server]") {
    connect();

    const auto is_closed = [](const boost::system::error_code &ec) {
        return ec == asio::error::eof || ec == asio::error::connection_reset;
    };

    SECTION("bytes that are not msgpack") {
        // 0xc1 is never used in msgpack.
        CHECK(is_closed(send_raw(*this, {0xc1})));
    }
    SECTION("msgpack that is not msgpack-rpc") {
        msgpack::sbuffer buffer;
        msgpack::pack(buffer, std::tuple{"not", "rpc"});
        CHECK(is_closed(send_raw(*this, {buffer.data(), buffer.data() + buffer.size()})));
    }

    CHECK(run(client.async_call(api::add(1, 2), asio::use_awaitable)) == 3);
}

TEST_CASE("calls that respond within the call timeout succeed", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::delay(1), asio::use_awaitable)) == 1);
}

TEST_CASE("calls that exceed the call timeout fail with timed_out", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    CHECK(error_of([&] { f.run(f.client.async_call(api::delay(500), asio::use_awaitable)); })
          == remote::error::timed_out);
}

TEST_CASE("late responses to timed-out calls are discarded", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    CHECK(error_of([&] { f.run(f.client.async_call(api::delay(300), asio::use_awaitable)); })
          == remote::error::timed_out);

    // The response to the timed-out call arrives about 200 ms from now. Keep calls in flight
    // until well past that, so that it arrives while another call is pending. Each call must
    // still receive its own result.
    const auto mismatches = f.run([&]() -> asio::awaitable<int> {
        int count = 0;
        const auto until = std::chrono::steady_clock::now() + 400ms;
        for (int milliseconds = 10; std::chrono::steady_clock::now() < until; ++milliseconds) {
            if (co_await f.client.async_call(api::delay(milliseconds), asio::use_awaitable) != milliseconds) {
                ++count;
            }
        }
        co_return count;
    }());
    CHECK(mismatches == 0);
}

TEST_CASE("non-positive and huge call timeouts disable the timeout", "[client][timeout]") {
    const auto timeout = GENERATE(0ms, -1ms, std::chrono::milliseconds::max());
    CAPTURE(timeout.count());
    fixture f{remote::options{}, remote::options{.call_timeout = timeout}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::delay(300), asio::use_awaitable)) == 300);
}

TEST_CASE("calls cancelled by the caller report operation_aborted rather than timed_out", "[client][timeout]") {
    // The call timeout is longer than the caller's own deadline, so the call can only fail
    // because the caller cancelled it.
    fixture f{remote::options{}, remote::options{.call_timeout = 500ms}};
    f.connect();

    // Order of completion, then the call's results, then the timer's result.
    using race_result = std::tuple<std::array<std::size_t, 2>, std::exception_ptr, int, boost::system::error_code>;
    const race_result outcome = f.run([&]() -> asio::awaitable<race_result> {
        asio::steady_timer deadline{co_await asio::this_coro::executor, 20ms};
        // Unlike operator||, a parallel group reports the result of every operation,
        // including the one it cancelled.
        co_return co_await asio::experimental::make_parallel_group(
                f.client.async_call(api::delay(200), asio::deferred),
                deadline.async_wait(asio::deferred))
            .async_wait(asio::experimental::wait_for_one(), asio::use_awaitable);
    }());

    const auto &[order, call_error, call_result, timer_error] = outcome;
    CHECK(order[0] == 1);   // the caller's deadline fired first
    CHECK(!timer_error);
    REQUIRE(call_error);
    const std::exception_ptr error = call_error;
    CHECK(error_of([&] { std::rethrow_exception(error); }) == asio::error::operation_aborted);
}

TEST_CASE("with_timeout adds a timeout when none is configured", "[client][timeout]") {
    fixture f;
    f.connect();

    CHECK(error_of([&] {
              f.run(f.client.async_call(api::delay(300).with_timeout(100ms), asio::use_awaitable));
          }) == remote::error::timed_out);
}

TEST_CASE("with_timeout extends the configured timeout", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::delay(300).with_timeout(1s), asio::use_awaitable)) == 300);
}

TEST_CASE("with_timeout of zero disables the configured timeout", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    CHECK(f.run(f.client.async_call(api::delay(300).with_timeout(0ms), asio::use_awaitable)) == 300);
}

TEST_CASE("with_timeout applies to blocking calls", "[client][timeout]") {
    fixture f{remote::options{}, remote::options{.call_timeout = 100ms}};
    f.connect();

    // call() blocks this thread until the response arrives, so another thread has to run the
    // io_context. The server's pending accept keeps run() busy until it is stopped.
    f.io.restart();
    // std::thread rather than std::jthread: Apple's libc++ still marks jthread experimental.
    std::thread io_thread{[&f] { f.io.run(); }};
    // NOLINTNEXTLINE(cppcoreguidelines-special-member-functions): local scope guard, never copied
    struct stop_and_join {
        ~stop_and_join() {
            io.stop();      // stop first, so the join cannot hang
            thread.join();
        }
        asio::io_context &io;
        std::thread &thread;
    };
    const stop_and_join guard{.io = f.io, .thread = io_thread};

    CHECK(f.client.call(api::delay(300).with_timeout(1s)) == 300);
}

TEST_CASE_METHOD(fixture, "calls skip message IDs that are still in use", "[client]") {
    connect();

    const auto [pending_result, next_result] = run([&]() -> asio::awaitable<std::tuple<int, int>> {
        // Simulates the counter wrapping around while a call is pending: the second call tries
        // msgid 7 again. The calls start in order on the client's strand: the pending call takes
        // msgid 7 before the counter is set back.
        co_await remote::detail::client_test_access::set_next_msgid(client, 7);
        auto pending = client.async_call(api::delay(100), asio::use_awaitable);
        // The lambda takes the client as a parameter rather than capturing it: the coroutine runs
        // after the lambda, a temporary, is gone, and keeps only its parameters. The client
        // outlives the coroutine.
        // NOLINTNEXTLINE(cppcoreguidelines-avoid-reference-coroutine-parameters)
        auto next = [](remote::client &c) -> asio::awaitable<int> {
            co_await remote::detail::client_test_access::set_next_msgid(c, 7);
            co_return co_await c.async_call(api::add(1, 2), asio::use_awaitable);
        }(client);
        co_return co_await (std::move(pending) && std::move(next));
    }());

    CHECK(pending_result == 100);   // each call receives its own result
    CHECK(next_result == 3);
}

TEST_CASE_METHOD(fixture, "message IDs of abandoned calls are not reused before their responses arrive", "[client]") {
    connect();

    const auto [timeout_error, result] = run([&]() -> asio::awaitable<std::tuple<boost::system::error_code, int>> {
        co_await remote::detail::client_test_access::set_next_msgid(client, 7);
        const auto ec = co_await error_code_of(
                client.async_call(api::delay(100).with_timeout(10ms), asio::use_awaitable));
        // The response to msgid 7 is still to come: the server sends it once it has cancelled the
        // handler. A call that took msgid 7 now would receive it instead of its own.
        co_await remote::detail::client_test_access::set_next_msgid(client, 7);
        co_return std::tuple{ec, co_await client.async_call(api::delay(200), asio::use_awaitable)};
    }());

    CHECK(timeout_error == remote::error::timed_out);
    CHECK(result == 200);
}
