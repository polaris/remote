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
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/system/error_code.hpp>

#include <msgpack.hpp>

#include <atomic>
#include <chrono>
#include <cstddef>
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

/// A call that the other side makes, while its handler runs.
struct incoming_call {
    /// Takes a place among the calls in flight. For a notification, which has no msgid, pass
    /// std::nullopt.
    incoming_call(session &owner_session, msgpack::object_handle message_handle, std::string_view method_name,
                  msgpack::object call_params, std::optional<std::uint32_t> call_msgid);

    ~incoming_call() = default;

    incoming_call(const incoming_call &) = delete;
    incoming_call &operator=(const incoming_call &) = delete;
    incoming_call(incoming_call &&) = delete;
    incoming_call &operator=(incoming_call &&) = delete;

    /// Cancels the handler: the asynchronous operation it waits for fails with
    /// boost::asio::error::operation_aborted, and so does the next one it starts. Strand only.
    void cancel();

    const std::weak_ptr<session> owner;
    const boost::asio::any_io_executor strand;
    const msgpack::object_handle message;   // owns what method and params refer to
    const std::string_view method;
    const msgpack::object params;
    const bool notification;
    const std::uint32_t msgid;   // 0 for a notification
    remote::context context;

    // Bound to the coroutine that serves a request, so that it outlives that coroutine.
    boost::asio::cancellation_signal cancellation;
    std::atomic<bool> cancelled{false};

    // The call's place among the calls in flight, freed when the last copy is destroyed. A
    // request hands it to its response, so that the place stays taken until the response has
    // been written, while the memory of the request is freed once the handler is done.
    std::shared_ptr<void> place;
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

    /// Reads and dispatches messages until the connection ends. Then it fails the calls that
    /// still wait for a response, and cancels the handlers that are still running, since nobody
    /// receives their responses. Returns why the connection ended. Spawn it on the strand.
    static boost::asio::awaitable<boost::system::error_code> run(std::shared_ptr<session> self);

    bool is_open() const noexcept { return conn_->is_open(); }

    /// Calls a procedure on the other side and waits for the response, or until the call times
    /// out: after the given timeout, or else after the call_timeout of the options. Returns the
    /// handle that owns the result. Throws error::not_connected if the connection is closed.
    /// Must be awaited on the strand.
    ///
    /// Supports terminal and partial cancellation. A call that is cancelled or times out sends
    /// remote.cancel, so that the other side cancels its handler.
    static boost::asio::awaitable<msgpack::object_handle> call(std::shared_ptr<session> self, std::string method,
                                                               msgpack::sbuffer params,
                                                               std::optional<std::chrono::milliseconds> timeout);

    /// Sends a notification, packed with pack_notification_header().
    void notify(outgoing_message notification);

    /// Closes the connection. run() then fails the calls that still wait.
    void close();

    /// Stops taking calls from the other side: they are refused with error::shutting_down from
    /// now on. Once the calls in flight are done and their responses written, the connection
    /// writes what it has queued, and closes.
    void drain();

    /// For tests: the message ID that the next call tries first.
    void set_next_msgid(std::uint32_t msgid) noexcept { next_msgid_ = msgid; }

    /// Called by incoming_call when it takes a place among the calls in flight.
    void begin_in_flight() noexcept { ++in_flight_; }

    /// Frees a place, and lets a reader that paused at the limit go on.
    void end_in_flight() noexcept;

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

    /// Spawns the coroutine that serves the call.
    void start(std::shared_ptr<incoming_call> call);

    /// Answers a request that finds no place among the calls in flight: with
    /// error::shutting_down while the session drains, otherwise with error::overloaded.
    void refuse(std::uint32_t msgid);

    /// Waits until no call is in flight anymore, then lets the connection close.
    static boost::asio::awaitable<void> watch_drain(std::shared_ptr<session> self);

    /// Backpressure: the reader stops while max_in_flight calls from the other side are in
    /// flight, unless this side waits for responses of its own, which only the reader can
    /// deliver.
    bool must_pause_reading() const noexcept;

    /// Lets the reader reconsider whether to pause. Nothing happens if it does not wait.
    void wake_reader() noexcept;

    void on_response(const response &resp, msgpack::object_handle handle);

    static boost::asio::awaitable<void> serve_request(std::shared_ptr<session> self,
                                                      std::shared_ptr<incoming_call> call);

    static boost::asio::awaitable<void> serve_notification(std::shared_ptr<session> self,
                                                           std::shared_ptr<incoming_call> call);

    /// Handles remote.cancel: cancels the handler of the request with the msgid in params.
    void on_cancel(const msgpack::object &params);

    void end_incoming(const incoming_call &call) noexcept;

    void fail_pending_calls(const boost::system::error_code &reason);

    void cancel_incoming_calls();

    std::uint32_t allocate_msgid();

    const std::shared_ptr<connection> conn_;
    const std::shared_ptr<const handler_table> handlers_;
    const std::chrono::milliseconds call_timeout_;
    const std::size_t max_in_flight_;

    // The message IDs in use: of the calls this side made that wait for a response, and, mapped
    // to nullptr, of calls given up on whose responses are still to come.
    std::unordered_map<std::uint32_t, pending_call *> calls_;
    std::size_t waiting_calls_ = 0;   // the entries of calls_ that are not nullptr
    std::uint32_t next_msgid_ = 0;

    // The requests from the other side whose handlers run, by msgid. A request that reuses the
    // msgid of one that still runs is served all the same, but cannot be cancelled.
    std::unordered_map<std::uint32_t, incoming_call *> incoming_;

    // The calls from the other side that this side is not done with yet.
    std::size_t in_flight_ = 0;

    // The reader waits on it while it pauses; wake_reader() cancels the wait.
    boost::asio::steady_timer read_gate_;
    bool reader_paused_ = false;

    // While the session drains, watch_drain() waits on it; end_in_flight() cancels the wait
    // when the last call is done.
    bool draining_ = false;
    boost::asio::steady_timer drained_;
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_SESSION_H
