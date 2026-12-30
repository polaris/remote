#ifndef REMOTE_SERVER_H
#define REMOTE_SERVER_H

#include "options.h"
#include "procedure.h"
#include "transport.h"
#include "detail/any_stream.h"
#include "detail/unique_function.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/ip/tcp.hpp>

#include <msgpack.hpp>

#include <concepts>
#include <memory>
#include <stdexcept>
#include <string>
#include <tuple>
#include <type_traits>
#include <utility>

namespace remote {

namespace detail {

/// Converts the params array of a request into the procedure's arguments, then returns an
/// awaitable that runs the handler and yields its serialized result. It holds the handler
/// itself: unlike std::function, it does not require a handler that can be copied, so the
/// handler needs no shared_ptr around it.
using procedure_handler = unique_function<boost::asio::awaitable<msgpack::sbuffer>(const msgpack::object &params)>;

struct invalid_arguments : std::runtime_error {
    using std::runtime_error::runtime_error;
};

class server_impl;

template<typename T>
struct is_awaitable : std::false_type {};

template<typename T, typename Executor>
struct is_awaitable<boost::asio::awaitable<T, Executor>> : std::true_type {};

template<typename T>
struct awaitable_value {
    using type = T;
};

template<typename T, typename Executor>
struct awaitable_value<boost::asio::awaitable<T, Executor>> {
    using type = T;
};

template<typename Result, typename Value>
concept returns = std::is_void_v<Result> || std::is_convertible_v<Value, Result>;

}   // namespace detail

/// Holds if Handler can serve a procedure with the given result and arguments: it can be called
/// with the arguments, and it returns the result, or an awaitable of the result. If Result is
/// void, whatever the handler returns is ignored.
template<typename Handler, typename Result, typename... Args>
concept handler_for =
        std::invocable<Handler &, std::decay_t<Args>...>
        && detail::returns<Result, typename detail::awaitable_value<
                                           std::invoke_result_t<Handler &, std::decay_t<Args>...>>::type>;

namespace detail {

template<typename Tuple>
Tuple convert_arguments(const msgpack::object &params) {
    constexpr auto arity = std::tuple_size_v<Tuple>;
    if (params.type != msgpack::type::ARRAY || params.via.array.size != arity) {
        throw invalid_arguments{"expected " + std::to_string(arity) + " argument(s)"};
    }
    try {
        return params.as<Tuple>();
    } catch (const msgpack::type_error &) {
        throw invalid_arguments{"argument type mismatch"};
    }
}

// `handler` points into the server's table of handlers, which is not changed after start() and
// outlives every request.
template<typename Result, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke(Handler *handler, Tuple arguments) {
    using handler_result = decltype(std::apply(*handler, std::move(arguments)));
    msgpack::sbuffer packed;
    if constexpr (std::is_void_v<Result>) {
        if constexpr (is_awaitable<handler_result>::value) {
            co_await std::apply(*handler, std::move(arguments));
        } else {
            std::apply(*handler, std::move(arguments));
        }
        msgpack::pack(packed, msgpack::type::nil_t{});
    } else {
        if constexpr (is_awaitable<handler_result>::value) {
            const Result result = co_await std::apply(*handler, std::move(arguments));
            msgpack::pack(packed, result);
        } else {
            const Result result = std::apply(*handler, std::move(arguments));
            msgpack::pack(packed, result);
        }
    }
    co_return packed;
}

}   // namespace detail

/// Serves msgpack-rpc requests: on the TCP connections it accepts, and on any connected stream
/// given to serve().
///
/// Register all procedures, then call start(). Each connection is served on its own strand, so
/// handlers for one connection never run concurrently. Handlers for different connections may
/// run concurrently if the io_context is run by more than one thread.
class server {
public:
    using executor_type = boost::asio::any_io_executor;

    /// Binds to the endpoint immediately. Port 0 selects a free port; see local_endpoint().
    server(const executor_type &executor, const boost::asio::ip::tcp::endpoint &endpoint,
           const options &opts = {});

    /// Does not listen: serves only the streams given to serve().
    explicit server(const executor_type &executor, const options &opts = {});

    server(const server &) = delete;
    server &operator=(const server &) = delete;
    server(server &&) = delete;
    server &operator=(server &&) = delete;

    /// Calls stop().
    ~server();

    /// Registers a handler for a procedure.
    ///
    /// The handler is called with the procedure's arguments. It returns the result, or an
    /// boost::asio::awaitable of the result for handlers that need to wait for I/O. Exceptions
    /// thrown by the handler are reported to the caller as error::procedure_failed.
    ///
    /// Must be called before start(). Throws std::logic_error if the server has been started
    /// or a procedure with the same name is already registered.
    template<fixed_string Name, typename Result, typename... Args, typename Handler>
        requires handler_for<Handler, Result, Args...>
    void add_procedure(const procedure<Name, Result(Args...)> &proc, Handler handler);

    /// Starts accepting connections. Throws std::logic_error if the server has been started.
    void start();

    /// Serves a stream that is already connected: a Unix domain socket from an acceptor of your
    /// own, a TLS stream after its handshake, or one end of a pipe from make_pipe(). The stream
    /// may run on another executor; its handlers still run on a strand of the server's.
    ///
    /// Thread-safe. Throws std::logic_error if the server has not been started. A stream given
    /// to a stopped server is closed.
    template<async_stream Stream>
    void serve(Stream stream);

    /// Stops accepting connections and closes all open connections. Thread-safe.
    void stop();

    /// The endpoint the server listens on. Throws std::logic_error if it does not listen.
    boost::asio::ip::tcp::endpoint local_endpoint() const;

    executor_type get_executor() const noexcept;

private:
    void add_handler(std::string_view name, detail::procedure_handler &&handler);

    void serve_stream(detail::any_stream stream);

    std::shared_ptr<detail::server_impl> impl_;
};

template<fixed_string Name, typename Result, typename... Args, typename Handler>
    requires handler_for<Handler, Result, Args...>
void server::add_procedure(const procedure<Name, Result(Args...)> &proc, Handler handler) {
    using arguments = std::tuple<std::decay_t<Args>...>;
    add_handler(proc.name(), [handler = std::move(handler)](const msgpack::object &params) mutable {
        // Arguments are converted eagerly so that conversion errors are reported as
        // invalid_arguments before the handler runs.
        return detail::invoke<Result>(&handler, detail::convert_arguments<arguments>(params));
    });
}

template<async_stream Stream>
void server::serve(Stream stream) {
    serve_stream(detail::any_stream{std::move(stream)});
}

}   // namespace remote

#endif //REMOTE_SERVER_H
