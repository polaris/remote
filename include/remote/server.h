#ifndef REMOTE_SERVER_H
#define REMOTE_SERVER_H

#include "options.h"
#include "procedure.h"
#include "transport.h"
#include "detail/any_stream.h"
#include "detail/handler.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/ip/tcp.hpp>

#include <msgpack.hpp>

#include <memory>
#include <string_view>
#include <utility>

namespace remote {

namespace detail {

class server_impl;

}   // namespace detail

/// Serves msgpack-rpc requests: on the TCP connections it accepts, and on any connected stream
/// given to serve().
///
/// Register all procedures, then call start(). Each connection is served on its own strand, so
/// handlers for one connection never run concurrently, except synchronous handlers registered
/// with an executor, which run there. Handlers for different connections may run concurrently
/// if the io_context is run by more than one thread.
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
    /// The handler of a stream procedure, procedure<Name, stream<T>(Args...)>, returns a
    /// remote::generator of the items, or an awaitable of one:
    ///
    ///     server.add_procedure(api::count, [](int n) -> remote::generator<int> {
    ///         for (int i = 0; i < n; ++i) {
    ///             co_yield i;
    ///         }
    ///     });
    ///
    /// The generator runs on the strand, one item ahead of what the caller has room for, and
    /// may refer to the handler's arguments. An exception that it throws fails the stream, after
    /// the items before it, as error::procedure_failed. When the caller gives the stream up, the
    /// generator is destroyed where it last yielded. A notification of a stream procedure does
    /// not run the handler.
    ///
    /// A procedure whose name starts with "remote." does not compile here: such names belong to
    /// the library, which serves remote::procedures under one of them.
    ///
    /// Must be called before start(). Throws std::logic_error if the server has been started
    /// or a procedure with the same name is already registered.
    template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
        requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
    void add_procedure(const procedure<Name, Result(Args...), Properties...> &proc, Handler handler);

    /// Registers a synchronous handler that runs on the given executor, a thread_pool's for
    /// example, instead of the strand of its connection, so that a handler which blocks or
    /// computes for long does not hold up the connection. The arguments are converted on the
    /// strand, which also sends the response. The handler may run concurrently with itself,
    /// even for calls on the same connection, so it must be thread-safe. It cannot be
    /// interrupted, but it can poll context::cancelled(). Since its result goes back to the
    /// strand, destroy a thread_pool after the server and before the server's execution context.
    ///
    /// For a stream procedure, the handler and each step of the generator it returns run on the
    /// executor, possibly on different threads of it, while the items are sent from the strand.
    /// The generator is destroyed on the strand. So it must not hold anything that belongs to a
    /// thread, such as a locked std::mutex, across a co_yield.
    ///
    /// Must be called before start(), like the overload without an executor.
    template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
        requires synchronous_handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
    void add_procedure(const procedure<Name, Result(Args...), Properties...> &proc,
                       const boost::asio::any_io_executor &executor, Handler handler);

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

    /// Stops accepting connections and closes all open connections right away: the calls in
    /// flight on them fail on the other side. Thread-safe. See async_stop() for a graceful stop.
    void stop();

    /// Stops gracefully. The server stops accepting connections, and each open connection
    /// refuses the calls that arrive from now on with error::shutting_down, lets the calls it
    /// is handling finish, writes what it has queued, and closes. Completes once all
    /// connections are closed. Thread-safe.
    ///
    /// A peer that does not read its responses keeps its connection open, and so keeps this
    /// operation waiting. Cancel it to close the remaining connections right away, as stop()
    /// does; it then completes with boost::asio::error::operation_aborted.
    ///
    /// The completion signature is void(std::exception_ptr).
    template<typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_stop(Token &&token = {});

    /// The endpoint the server listens on. Throws std::logic_error if it does not listen.
    boost::asio::ip::tcp::endpoint local_endpoint() const;

    executor_type get_executor() const noexcept;

private:
    void add_handler(std::string_view name, detail::procedure_handler &&handler);

    // The coroutine behind async_stop(), and the strand it runs on.
    boost::asio::awaitable<void> stop_gracefully() const;
    const executor_type &stop_executor() const noexcept;

    void serve_stream(detail::any_stream stream);

    std::shared_ptr<detail::server_impl> impl_;
};

template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
    requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
void server::add_procedure(const procedure<Name, Result(Args...), Properties...> &proc, Handler handler) {
    add_handler(proc.name(), detail::make_handler<Result, Args...>(std::move(handler)));
}

template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
    requires synchronous_handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
void server::add_procedure(const procedure<Name, Result(Args...), Properties...> &proc,
                           const boost::asio::any_io_executor &executor, Handler handler) {
    add_handler(proc.name(), detail::make_handler_on<Result, Args...>(executor, std::move(handler)));
}

template<async_stream Stream>
void server::serve(Stream stream) {
    serve_stream(detail::any_stream{std::move(stream)});
}

template<typename Token>
auto server::async_stop(Token &&token) {
    return boost::asio::co_spawn(stop_executor(), stop_gracefully(), std::forward<Token>(token));
}

}   // namespace remote

#endif //REMOTE_SERVER_H
