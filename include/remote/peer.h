#ifndef REMOTE_PEER_H
#define REMOTE_PEER_H

#include "procedure.h"
#include "detail/protocol.h"
#include "detail/result.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/co_spawn.hpp>

#include <msgpack.hpp>

#include <chrono>
#include <memory>
#include <optional>
#include <string>
#include <utility>

namespace remote {

class context;

namespace detail {

class session;

/// Starts a call on the session, if it still exists and is open, and returns the awaitable that
/// waits for the response. Throws error::not_connected otherwise. Must be called on the
/// session's strand.
boost::asio::awaitable<msgpack::object_handle> transact(const std::weak_ptr<session> &weak_session,
                                                        std::string method, msgpack::sbuffer params,
                                                        std::optional<std::chrono::milliseconds> timeout);

template<typename Result>
boost::asio::awaitable<Result> call_peer(std::weak_ptr<session> weak_session, std::string method,
                                         msgpack::sbuffer params,
                                         std::optional<std::chrono::milliseconds> timeout) {
    const msgpack::object_handle result = co_await transact(weak_session, std::move(method), std::move(params), timeout);
    co_return convert_result<Result>(result);
}

}   // namespace detail

/// The other side of a connection, as a handler sees it: a server reaches the client that called
/// it, and a client the server. A handler gets it from context::peer(), and may keep it to call
/// the other side later, for example to notify a client of events it subscribed to.
///
/// A peer does not keep the connection alive. Once the connection is closed, calls fail with
/// error::not_connected and notifications are dropped. Peers can be copied, and their member
/// functions may be called from any thread.
class peer {
public:
    using executor_type = boost::asio::any_io_executor;

    /// Calls a procedure on the other side, just like client::async_call. The call uses the
    /// call_timeout of the side that makes it, unless the invocation sets its own.
    ///
    /// A handler must not block until such a call completes, for example on a future: the
    /// response arrives on the strand that the blocked handler holds.
    template<typename Result, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_call(invocation<Result> call, Token &&token = {}) const;

    /// Sends a notification to the other side. Errors are not reported.
    template<typename Result>
    void notify(invocation<Result> call) const;

    /// The strand of the connection.
    executor_type get_executor() const noexcept { return strand_; }

    /// True if both refer to the same connection.
    friend bool operator==(const peer &a, const peer &b) noexcept {
        return !a.session_.owner_before(b.session_) && !b.session_.owner_before(a.session_);
    }

private:
    friend class context;

    peer(std::weak_ptr<detail::session> session, executor_type strand);

    void send_notification(detail::outgoing_message notification) const;

    std::weak_ptr<detail::session> session_;
    executor_type strand_;
};

template<typename Result, typename Token>
auto peer::async_call(invocation<Result> call, Token &&token) const {
    const auto timeout = call.timeout();
    // Copied for the same reason as in client::async_call.
    std::string method{call.method()};
    return boost::asio::co_spawn(strand_,
                                 detail::call_peer<Result>(session_, std::move(method), std::move(call).params(),
                                                           timeout),
                                 std::forward<Token>(token));
}

template<typename Result>
void peer::notify(invocation<Result> call) const {
    send_notification({.header = detail::pack_notification_header(call.method()),
                       .payload = std::move(call).params()});
}

}   // namespace remote

#endif //REMOTE_PEER_H
