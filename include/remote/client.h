#ifndef REMOTE_CLIENT_H
#define REMOTE_CLIENT_H

#include "error.h"
#include "options.h"
#include "procedure.h"
#include "transport.h"
#include "detail/any_stream.h"
#include "detail/handler.h"
#include "detail/protocol.h"
#include "detail/result.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/use_future.hpp>
#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <chrono>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

namespace remote {

namespace detail {

class session;

/// Gives tests access to internals. Defined only by the tests.
struct client_test_access;

class client_impl : public std::enable_shared_from_this<client_impl> {
public:
    client_impl(const boost::asio::any_io_executor &executor, const options &opts);

    static boost::asio::awaitable<void> connect(std::shared_ptr<client_impl> self,
                                                boost::asio::ip::tcp::endpoint endpoint);

    static boost::asio::awaitable<void> connect(std::shared_ptr<client_impl> self, std::string host,
                                                std::string service);

    template<typename Result>
    static boost::asio::awaitable<Result> call(std::shared_ptr<client_impl> self, std::string method,
                                               msgpack::sbuffer params,
                                               std::optional<std::chrono::milliseconds> timeout);

    void notify(outgoing_message notification);

    /// Throws std::logic_error once the client has connected, or if a procedure with the same
    /// name is already registered.
    void add_handler(std::string_view name, procedure_handler &&handler);

    /// Ends the registration of procedures: from the first connection on, every connection serves
    /// the same ones. Thread-safe.
    void freeze_handlers();

    /// Replaces the connection with one over the given stream. Thread-safe.
    void attach(any_stream stream);

    void close();

    const boost::asio::any_io_executor &executor() const noexcept { return executor_; }

    const boost::asio::any_io_executor &strand() const noexcept { return strand_; }

private:
    friend struct client_test_access;

    static void replace_session(const std::shared_ptr<client_impl> &self, any_stream stream);

    /// Starts a call on the current connection and returns the awaitable that waits for the
    /// response. Throws error::not_connected if there is none. Must be called on the strand.
    static boost::asio::awaitable<msgpack::object_handle> transact(const std::shared_ptr<client_impl> &self,
                                                                   std::string method, msgpack::sbuffer params,
                                                                   std::optional<std::chrono::milliseconds> timeout);

    const boost::asio::any_io_executor executor_;
    const boost::asio::any_io_executor strand_;
    const options options_;

    // The procedures the client serves: filled until the first connection, then moved into
    // shared_handlers_, which every connection shares and nothing changes.
    std::mutex handlers_mutex_;
    handler_table handlers_;
    std::shared_ptr<const handler_table> shared_handlers_;

    // Accessed on strand_ only.
    std::shared_ptr<session> session_;
};

template<typename Result>
boost::asio::awaitable<Result> client_impl::call(std::shared_ptr<client_impl> self, std::string method,
                                                 msgpack::sbuffer params,
                                                 std::optional<std::chrono::milliseconds> timeout) {
    const msgpack::object_handle result = co_await transact(self, std::move(method), std::move(params), timeout);
    co_return convert_result<Result>(result);
}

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
    template<fixed_string Name, typename Result, typename... Args, typename Handler>
        requires handler_for<Handler, Result, Args...>
    void add_procedure(const procedure<Name, Result(Args...)> &proc, Handler handler);

    /// Registers a synchronous handler that runs on the given executor, just like the
    /// server::add_procedure overload that takes one.
    template<fixed_string Name, typename Result, typename... Args, typename Handler>
        requires synchronous_handler_for<Handler, Result, Args...>
    void add_procedure(const procedure<Name, Result(Args...)> &proc, const boost::asio::any_io_executor &executor,
                       Handler handler);

    /// Connects to a server, replacing an existing connection.
    ///
    /// Completion signature: void(std::exception_ptr).
    template<typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_connect(const boost::asio::ip::tcp::endpoint &endpoint, Token &&token = {});

    /// Resolves host and service (a port number or service name), then connects to the first
    /// endpoint that accepts the connection.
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
    /// Result is void. Supports per-operation cancellation; a cancelled call completes with
    /// boost::asio::error::operation_aborted and its response is discarded.
    template<typename Result, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_call(invocation<Result> call, Token &&token = {});

    /// Calls a remote procedure and blocks until it completes.
    ///
    /// The executor must be run by another thread. Calling this from a thread that runs the
    /// executor deadlocks.
    template<typename Result>
    Result call(invocation<Result> call);

    /// Sends a notification: a call that has no response. Errors are not reported.
    template<typename Result>
    void notify(invocation<Result> call);

    /// Closes the connection. Pending calls fail with boost::asio::error::operation_aborted.
    void close();

    executor_type get_executor() const noexcept;

private:
    friend struct detail::client_test_access;

    std::shared_ptr<detail::client_impl> impl_;
};

template<fixed_string Name, typename Result, typename... Args, typename Handler>
    requires handler_for<Handler, Result, Args...>
void client::add_procedure(const procedure<Name, Result(Args...)> &proc, Handler handler) {
    impl_->add_handler(proc.name(), detail::make_handler<Result, Args...>(std::move(handler)));
}

template<fixed_string Name, typename Result, typename... Args, typename Handler>
    requires synchronous_handler_for<Handler, Result, Args...>
void client::add_procedure(const procedure<Name, Result(Args...)> &proc, const boost::asio::any_io_executor &executor,
                           Handler handler) {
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
    return boost::asio::co_spawn(impl_->strand(),
                                 detail::client_impl::connect(impl_, std::move(host), std::move(service)),
                                 std::forward<Token>(token));
}

template<async_stream Stream>
void client::attach(Stream stream) {
    impl_->attach(detail::any_stream{std::move(stream)});
}

template<typename Result, typename Token>
auto client::async_call(invocation<Result> call, Token &&token) {
    const auto timeout = call.timeout();
    // The call starts on the strand, possibly after the invocation, and the string its method
    // name refers to, are gone: the name is copied. The arguments are moved as they were
    // serialized.
    std::string method{call.method()};
    return boost::asio::co_spawn(impl_->strand(),
                                 detail::client_impl::call<Result>(impl_, std::move(method),
                                                                   std::move(call).params(), timeout),
                                 std::forward<Token>(token));
}

template<typename Result>
Result client::call(invocation<Result> call) {
    return async_call(std::move(call), boost::asio::use_future).get();
}

template<typename Result>
void client::notify(invocation<Result> call) {
    impl_->notify(detail::outgoing_message{.header = detail::pack_notification_header(call.method()),
                                           .payload = std::move(call).params()});
}

}   // namespace remote

#endif //REMOTE_CLIENT_H
