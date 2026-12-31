#ifndef REMOTE_PEER_H
#define REMOTE_PEER_H

#include "procedure.h"
#include "stream.h"
#include "detail/call.h"
#include "detail/protocol.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>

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
    /// call_timeout of the side that makes it, unless the invocation sets its own. It is sent
    /// once, even if options::max_attempts allows more: the connection of a peer does not come
    /// back once it has failed.
    ///
    /// A handler must not block until such a call completes, for example on a future: the
    /// response arrives on the strand that the blocked handler holds.
    template<typename Result, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_call(invocation<Result> call, Token &&token = {}) const;

    /// Calls a stream procedure on the other side, just like client::open.
    template<typename T>
    stream<T> open(invocation<stream<T>> call) const;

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

// The analyzer reports a false leak here, as in client::async_call.
// NOLINTBEGIN(clang-analyzer-unix.Malloc)
template<typename Result, typename Token>
auto peer::async_call(invocation<Result> call, Token &&token) const {
    static_assert(!detail::is_stream<Result>::value, "a stream procedure is called with open()");
    const auto timeout = call.timeout();
    // Copied for the same reason as in client::async_call.
    std::string method{call.method()};
    // Not sent again, whether idempotent or not: the connection of a peer does not come back.
    return detail::async_call<Result>({.target = session_,
                                       .strand = strand_,
                                       .method = std::move(method),
                                       .params = std::move(call).params(),
                                       .timeout = timeout,
                                       .idempotent = false},
                                      std::forward<Token>(token));
}
// NOLINTEND(clang-analyzer-unix.Malloc)

template<typename T>
stream<T> peer::open(invocation<stream<T>> call) const {
    const auto timeout = call.timeout();
    std::string method{call.method()};
    return stream<T>{detail::stream_state::open({.target = session_,
                                                 .strand = strand_,
                                                 .method = std::move(method),
                                                 .params = std::move(call).params(),
                                                 .timeout = timeout,
                                                 .idempotent = false})};
}

template<typename Result>
void peer::notify(invocation<Result> call) const {
    static_assert(!detail::is_stream<Result>::value, "a stream procedure cannot be called as a notification");
    send_notification({.header = detail::pack_notification_header(call.method()),
                       .payload = std::move(call).params()});
}

}   // namespace remote

#endif //REMOTE_PEER_H
