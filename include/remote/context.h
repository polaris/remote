#ifndef REMOTE_CONTEXT_H
#define REMOTE_CONTEXT_H

#include <boost/asio/any_io_executor.hpp>

#include <string_view>

namespace remote {

class peer;

namespace detail {

struct incoming_call;

}   // namespace detail

/// What a handler can learn about the call it serves. A handler receives the context if it takes
/// a `remote::context &` as its first parameter, before the procedure's arguments:
///
///     server.add_procedure(api::add, [](remote::context &ctx, int a, int b) { … });
///
/// The context belongs to the call. It stays valid until the handler returns or, for a handler
/// that returns an awaitable, until the awaitable completes. Its member functions may be called
/// from any thread.
class context {
public:
    using executor_type = boost::asio::any_io_executor;

    context(const context &) = delete;
    context &operator=(const context &) = delete;
    context(context &&) = delete;
    context &operator=(context &&) = delete;
    ~context() = default;

    /// The name of the procedure that was called.
    std::string_view method() const noexcept;

    /// True for a notification: a call that has no response.
    bool is_notification() const noexcept;

    /// The strand of the connection that the call came in on. It runs the handler.
    executor_type get_executor() const noexcept;

    /// The other side of the connection, to call its procedures: a server calls back the client
    /// that called it, and a client the server. The peer may be kept after the call, but it does
    /// not keep the connection alive.
    remote::peer peer() const;

private:
    friend struct detail::incoming_call;

    explicit context(const detail::incoming_call &call) noexcept
            : call_{&call} {
    }

    const detail::incoming_call *call_;
};

}   // namespace remote

#endif //REMOTE_CONTEXT_H
