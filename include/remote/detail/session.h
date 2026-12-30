#ifndef REMOTE_DETAIL_SESSION_H
#define REMOTE_DETAIL_SESSION_H

#include "any_stream.h"
#include "connection.h"
#include "handler.h"
#include "protocol.h"
#include "../context.h"
#include "../options.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/system/error_code.hpp>

#include <msgpack.hpp>

#include <chrono>
#include <cstdint>
#include <exception>
#include <memory>
#include <optional>
#include <string_view>
#include <unordered_map>

namespace remote::detail {

/// A call that this side makes, while it waits for its response. It lives in the frame of the
/// coroutine that waits, and is registered with a session meanwhile.
struct pending_call {
    pending_call(const boost::asio::any_io_executor &strand, std::chrono::steady_clock::time_point deadline);

    /// Marks the call as done and wakes the coroutine that waits for it.
    void complete();

    // Expires at the call's deadline; complete() cancels the wait early.
    boost::asio::steady_timer signal;
    std::uint32_t msgid = 0;
    bool done = false;
    msgpack::object_handle response;   // owns the memory that result refers to
    msgpack::object result;
    std::exception_ptr error;
};

class session;

/// A call that the other side makes, while this side serves it. It lives in the frame of the
/// coroutine that serves it, which also owns the message that `method` refers to and holds the
/// session.
struct incoming_call {
    incoming_call(session &owner, std::string_view method, std::optional<std::uint32_t> msgid);

    session &owner;
    const boost::asio::any_io_executor strand;
    const std::string_view method;
    const std::optional<std::uint32_t> msgid;   // none for a notification
    remote::context context;
};

/// One connection, seen the same way from both of its ends: this side sends calls and receives
/// their responses, and it receives calls from the other side and runs their handlers. A client
/// and a server differ only in how they create sessions.
///
/// Not thread-safe: run() and all member functions must be called on the strand given to the
/// constructor.
class session : public std::enable_shared_from_this<session> {
public:
    session(boost::asio::any_io_executor strand, any_stream stream, std::shared_ptr<const handler_table> handlers,
            const options &opts);

    const boost::asio::any_io_executor &get_executor() const noexcept { return conn_->get_executor(); }

    /// Reads and dispatches messages until the connection ends, then fails the calls that still
    /// wait for a response. Returns why the connection ended. Spawn it on the strand.
    static boost::asio::awaitable<boost::system::error_code> run(std::shared_ptr<session> self);

    bool is_open() const noexcept { return conn_->is_open(); }

    /// Calls a procedure on the other side and waits for the response, or until the call times
    /// out: after the given timeout, or else after the call_timeout of the options. Returns the
    /// handle that owns the result. Throws error::not_connected if the connection is closed.
    /// Must be awaited on the strand.
    static boost::asio::awaitable<msgpack::object_handle> call(std::shared_ptr<session> self, std::string method,
                                                               msgpack::sbuffer params,
                                                               std::optional<std::chrono::milliseconds> timeout);

    /// Sends a notification, packed with pack_notification_header().
    void notify(outgoing_message notification);

    /// Closes the connection. run() then fails the calls that still wait.
    void close();

    /// For tests: the message ID that the next call tries first.
    void set_next_msgid(std::uint32_t msgid) noexcept { next_msgid_ = msgid; }

private:
    /// Registers a call under a message ID that no other call of this session uses, and sends
    /// the request: a header packed for that ID, followed by the params as they were
    /// serialized.
    void start_call(pending_call &call, std::string_view method, msgpack::sbuffer params);

    /// Unregisters a call, which may or may not have been started. If its response has not
    /// arrived, its message ID stays reserved until it does, so that the late response is not
    /// taken for the response to another call.
    void end_call(const pending_call &call) noexcept;

    void dispatch(msgpack::object_handle handle);

    void on_response(const response &resp, msgpack::object_handle handle);

    // `handle` owns the memory that the request or notification refers to.
    static boost::asio::awaitable<void> serve_request(std::shared_ptr<session> self, request req,
                                                      msgpack::object_handle handle);

    static boost::asio::awaitable<void> serve_notification(std::shared_ptr<session> self, notification notif,
                                                           msgpack::object_handle handle);

    void fail_pending_calls(const boost::system::error_code &reason);

    std::uint32_t allocate_msgid();

    const std::shared_ptr<connection> conn_;
    const std::shared_ptr<const handler_table> handlers_;
    const std::chrono::milliseconds call_timeout_;

    // The message IDs in use: of the calls this side made that wait for a response, and, mapped
    // to nullptr, of calls given up on whose responses are still to come.
    std::unordered_map<std::uint32_t, pending_call *> calls_;
    std::uint32_t next_msgid_ = 0;
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_SESSION_H
