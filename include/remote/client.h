#ifndef REMOTE_CLIENT_H
#define REMOTE_CLIENT_H

#include "error.h"
#include "options.h"
#include "procedure.h"
#include "stream.h"
#include "transport.h"
#include "detail/any_stream.h"
#include "detail/call.h"
#include "detail/handler.h"
#include "detail/protocol.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/use_future.hpp>
#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <chrono>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_set>
#include <utility>
#include <variant>

namespace remote {

namespace detail {

class session;

/// Gives tests access to internals. Defined only by the tests.
struct client_test_access;

/// A host and a service, which a client resolves before it connects.
struct host_and_service {
    std::string host;
    std::string service;
};

/// Where a client connects to.
using connect_target = std::variant<boost::asio::ip::tcp::endpoint, host_and_service>;

class client_impl : public std::enable_shared_from_this<client_impl> {
public:
    client_impl(const boost::asio::any_io_executor &executor, const options &opts);

    /// Connects to the target, and makes the connection the client's. If the options say so,
    /// the client connects to the target again whenever the connection fails, until it is
    /// closed or its connection replaced. Strand.
    static boost::asio::awaitable<void> connect(std::shared_ptr<client_impl> self, connect_target target);

    void notify(outgoing_message notification);

    /// Throws std::logic_error once the client has connected, or if a procedure with the same
    /// name is already registered.
    void add_handler(std::string_view name, procedure_handler &&handler);

    /// Ends the registration of procedures: from the first connection on, every connection serves
    /// the same ones. Thread-safe.
    void freeze_handlers();

    /// Replaces the connection with one over the given stream. Thread-safe.
    void attach(any_stream stream);

    /// Closes the connection, stops reconnecting, and ends the calls that wait before they are
    /// sent again. Thread-safe.
    void close();

    const boost::asio::any_io_executor &executor() const noexcept { return executor_; }

    const boost::asio::any_io_executor &strand() const noexcept { return strand_; }

    /// How often a call is sent, as the options set it.
    const retry_policy &retries() const noexcept { return retries_; }

    /// The current connection, or nullptr. Strand only.
    const std::shared_ptr<session> &current_session() const noexcept { return session_; }

    /// How often close() has run. Strand only.
    std::uint64_t closes() const noexcept { return closes_; }

    /// Registers a call that waits before it is sent again, so that close() can end the wait.
    /// Returns false, and registers nothing, if close() has run since closes() returned the
    /// given count: then the call is not sent again. Strand only.
    bool add_retrying(call_state &call, std::uint64_t closes_seen);

    /// Unregisters a call registered with add_retrying(). Strand only.
    void remove_retrying(call_state &call) noexcept;

private:
    friend struct client_test_access;

    /// Connects a socket to the target, resolving the target first if it is a host. Strand.
    static boost::asio::awaitable<any_stream> open(boost::asio::any_io_executor strand, connect_target target);

    /// Makes the connection over the stream the client's, replacing the one it has, and stops
    /// reconnecting. Once the connection fails, the client connects to `target` again, if one
    /// is given and the options say so. Strand.
    static void replace_session(const std::shared_ptr<client_impl> &self, any_stream stream,
                                std::optional<connect_target> target);

    /// Connects to the target again, after a wait that grows with every attempt that fails,
    /// until a connection is made, or stop_reconnecting() is called. Strand.
    static boost::asio::awaitable<void> reconnect(std::shared_ptr<client_impl> self, connect_target target,
                                                  std::uint64_t generation);

    /// Ends reconnecting, and keeps the current connection from being made again once it
    /// fails. Strand.
    void stop_reconnecting();

    const boost::asio::any_io_executor executor_;
    const boost::asio::any_io_executor strand_;
    const options options_;
    const retry_policy retries_;

    // The procedures the client serves: filled until the first connection, then moved into
    // shared_handlers_, which every connection shares and nothing changes.
    std::mutex handlers_mutex_;
    handler_table handlers_;
    std::shared_ptr<const handler_table> shared_handlers_;

    // Accessed on strand_ only.
    std::shared_ptr<session> session_;
    // Counts stop_reconnecting(). A failed connection is made again only if it has not run
    // since the connection was made.
    std::uint64_t generation_ = 0;
    // Ends the coroutine that reconnects, while one runs.
    std::shared_ptr<boost::asio::cancellation_signal> reconnecting_;
    std::uint64_t closes_ = 0;
    std::unordered_set<call_state *> retrying_;
};

}   // namespace detail

/// Connects to a msgpack-rpc server and calls procedures on it. It can serve procedures to the
/// server as well; see add_procedure().
///
/// All member functions are thread-safe. Calls may be issued concurrently; they are pipelined
/// over one connection and their responses may arrive in any order.
///
/// Asynchronous operations complete with an std::exception_ptr instead of an error code, so
/// that errors reported by the server keep their message. When used with
/// boost::asio::use_awaitable, boost::asio::deferred or boost::asio::use_future, failures are
/// thrown as boost::system::system_error.
class client {
public:
    using executor_type = boost::asio::any_io_executor;

    explicit client(const executor_type &executor, const options &opts = {});

    client(const client &) = delete;
    client &operator=(const client &) = delete;
    client(client &&) = delete;
    client &operator=(client &&) = delete;

    /// Closes the connection. Pending calls fail with boost::asio::error::operation_aborted.
    ~client();

    /// Registers a handler for a procedure that the server can call, just like
    /// server::add_procedure. A handler that takes a remote::context & first can call the server
    /// back through context::peer().
    ///
    /// Must be called before the client connects. Throws std::logic_error if it has connected
    /// or a procedure with the same name is already registered.
    template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
        requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
    void add_procedure(const procedure<Name, Result(Args...), Properties...> &proc, Handler handler);

    /// Registers a synchronous handler that runs on the given executor, just like the
    /// server::add_procedure overload that takes one.
    template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
        requires synchronous_handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
    void add_procedure(const procedure<Name, Result(Args...), Properties...> &proc,
                       const boost::asio::any_io_executor &executor, Handler handler);

    /// Connects to a server, replacing an existing connection. With options::reconnect, the
    /// client connects to the server again whenever the connection fails. If this connection
    /// cannot be made, the operation fails, and the client does not try again on its own.
    ///
    /// Completion signature: void(std::exception_ptr).
    template<typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_connect(const boost::asio::ip::tcp::endpoint &endpoint, Token &&token = {});

    /// Resolves host and service (a port number or service name), then connects to the first
    /// endpoint that accepts the connection. With options::reconnect, the client resolves them
    /// again for each attempt to connect again.
    ///
    /// Completion signature: void(std::exception_ptr).
    template<typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_connect(std::string host, std::string service, Token &&token = {});

    /// Uses a stream that is already connected, replacing an existing connection: a Unix
    /// domain socket, a TLS stream after its handshake, or one end of a pipe from make_pipe().
    /// The stream may run on another executor; the client still completes its operations on
    /// its own. Calls started after attach() returns, on the same thread, use the stream.
    template<async_stream Stream>
    void attach(Stream stream);

    /// Calls a remote procedure:
    ///
    ///     int sum = co_await client.async_call(add(1, 2));
    ///
    /// The invocation is taken by value. A temporary, as above, or an invocation passed with
    /// std::move sends its arguments without copying them.
    ///
    /// Completion signature: void(std::exception_ptr, Result), or void(std::exception_ptr) if
    /// Result is void. The call completes on the completion handler's associated executor, or
    /// the client's strand for a handler that has none, and allocates with the handler's
    /// associated allocator. Supports terminal and partial per-operation cancellation; a
    /// cancelled call completes with boost::asio::error::operation_aborted and its response is
    /// discarded.
    ///
    /// A call that fails may be sent again, as options::max_attempts describes. It then
    /// completes with the outcome of its last attempt.
    template<typename Result, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_call(invocation<Result> call, Token &&token = {});

    /// Calls a remote procedure and blocks until it completes.
    ///
    /// The executor must be run by another thread. Calling this from a thread that runs the
    /// executor deadlocks.
    template<typename Result>
    Result call(invocation<Result> call);

    /// Calls a stream procedure, and returns the stream of its items:
    ///
    ///     remote::stream<int> numbers = client.open(api::count(3));
    ///
    /// The request goes out on the client's strand: right away if this thread runs it, and in
    /// any case before what this thread sends afterwards. A failure to send it, such as
    /// error::not_connected, is reported by the stream's first async_next().
    template<typename T>
    stream<T> open(invocation<stream<T>> call);

    /// Sends a notification: a call that has no response. Errors are not reported.
    template<typename Result>
    void notify(invocation<Result> call);

    /// Closes the connection. Pending calls fail with boost::asio::error::operation_aborted,
    /// and so do the calls that wait before they are sent again. The client stops reconnecting.
    void close();

    executor_type get_executor() const noexcept;

private:
    friend struct detail::client_test_access;

    std::shared_ptr<detail::client_impl> impl_;
};

template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
    requires handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
void client::add_procedure(const procedure<Name, Result(Args...), Properties...> &proc, Handler handler) {
    impl_->add_handler(proc.name(), detail::make_handler<Result, Args...>(std::move(handler)));
}

template<fixed_string Name, typename Result, typename... Args, typename... Properties, typename Handler>
    requires synchronous_handler_for<Handler, Result, Args...> && (!detail::reserved_name(Name.view()))
void client::add_procedure(const procedure<Name, Result(Args...), Properties...> &proc,
                           const boost::asio::any_io_executor &executor, Handler handler) {
    impl_->add_handler(proc.name(), detail::make_handler_on<Result, Args...>(executor, std::move(handler)));
}

template<typename Token>
auto client::async_connect(const boost::asio::ip::tcp::endpoint &endpoint, Token &&token) {
    impl_->freeze_handlers();
    return boost::asio::co_spawn(impl_->strand(), detail::client_impl::connect(impl_, endpoint),
                                 std::forward<Token>(token));
}

template<typename Token>
auto client::async_connect(std::string host, std::string service, Token &&token) {
    impl_->freeze_handlers();
    detail::host_and_service target{.host = std::move(host), .service = std::move(service)};
    return boost::asio::co_spawn(impl_->strand(), detail::client_impl::connect(impl_, std::move(target)),
                                 std::forward<Token>(token));
}

template<async_stream Stream>
void client::attach(Stream stream) {
    impl_->attach(detail::any_stream{std::move(stream)});
}

// Run against libstdc++, the static analyzer of clang-tidy reports that the request's buffer
// leaks here. It follows the call into async_compose, gives up on some of the moves there, of a
// std::string and of an any_io_executor, and forgets what the moved operation holds, the buffer
// included. LeakSanitizer runs these calls in the tests and finds no leak.
// NOLINTBEGIN(clang-analyzer-unix.Malloc)
template<typename Result, typename Token>
auto client::async_call(invocation<Result> call, Token &&token) {
    static_assert(!detail::is_stream<Result>::value, "a stream procedure is called with open()");
    const auto timeout = call.timeout();
    const bool idempotent = call.is_idempotent();
    // The call starts on the strand, possibly after the invocation, and the string its method
    // name refers to, are gone: the name is copied. The arguments are moved as they were
    // serialized.
    std::string method{call.method()};
    return detail::async_call<Result>({.target = impl_,
                                       .strand = impl_->strand(),
                                       .method = std::move(method),
                                       .params = std::move(call).params(),
                                       .timeout = timeout,
                                       .idempotent = idempotent},
                                      std::forward<Token>(token));
}
// NOLINTEND(clang-analyzer-unix.Malloc)

template<typename Result>
Result client::call(invocation<Result> call) {
    return async_call(std::move(call), boost::asio::use_future).get();
}

template<typename T>
stream<T> client::open(invocation<stream<T>> call) {
    const auto timeout = call.timeout();
    // Copied for the same reason as in async_call().
    std::string method{call.method()};
    // Streams are not sent again.
    return stream<T>{detail::stream_state::open({.target = impl_,
                                                 .strand = impl_->strand(),
                                                 .method = std::move(method),
                                                 .params = std::move(call).params(),
                                                 .timeout = timeout,
                                                 .idempotent = false})};
}

template<typename Result>
void client::notify(invocation<Result> call) {
    static_assert(!detail::is_stream<Result>::value, "a stream procedure cannot be called as a notification");
    impl_->notify(detail::outgoing_message{.header = detail::pack_notification_header(call.method()),
                                           .payload = std::move(call).params()});
}

}   // namespace remote

#endif //REMOTE_CLIENT_H
