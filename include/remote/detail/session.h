#ifndef REMOTE_DETAIL_SESSION_H
#define REMOTE_DETAIL_SESSION_H

#include "any_stream.h"
#include "call.h"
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

class session;

/// A call that the other side makes, while its handler runs.
struct incoming_call : std::enable_shared_from_this<incoming_call> {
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

    /// The call that a context belongs to.
    static incoming_call &of(remote::context &ctx) noexcept { return *ctx.call_; }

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

    // For a stream: the items that the caller has room for, and a timer, used as a signal, that
    // on_credit() cancels, and so do the stream's items once they have been written. The timer
    // is created when the stream first waits.
    std::uint64_t credit = 0;
    std::optional<boost::asio::steady_timer> credit_signal;

    // For a stream: a token that each of its items holds while it waits to be written, so that
    // the use count tells how many wait. Once the last of them has been written, or dropped
    // because the connection closed, the token wakes the stream. Expired while none waits.
    std::weak_ptr<void> unwritten_items;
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

    /// Starts a call of a procedure on the other side: registers it under a message ID that no
    /// other call of this session uses, sends the request, a header packed for that ID followed
    /// by the params as they were serialized, which `request` holds as its payload or
    /// shared_payload, and sets the call's deadline: after the given timeout, or else after the
    /// call_timeout of the options. complete() wakes the call when the response arrives, or
    /// when the connection ends. Throws error::not_connected if the connection is closed.
    void start_call(pending_call &call, std::string_view method, outgoing_message request,
                    std::optional<std::chrono::milliseconds> timeout);

    /// Starts a stream: registers it like a call, and sends the request with credit for as many
    /// items as the stream_window of the options right behind it. While the stream is
    /// registered, the items that arrive go to the stream_buffer of the call, and the session
    /// keeps `owner` alive. The response ends the stream. Throws error::not_connected if the
    /// connection is closed.
    void start_stream(pending_call &call, std::shared_ptr<void> owner, std::string_view method,
                      msgpack::sbuffer params);

    /// Grants the other side credit for the items of a stream that this side has taken, once
    /// they make up half the stream window, and while the stream is registered.
    void grant_credit(pending_call &call) noexcept;

    /// Gives up on a call or a stream whose response has not arrived: unregisters it, and sends
    /// remote.cancel, so that the other side cancels its handler.
    void abandon_call(pending_call &call) noexcept;

    /// Unregisters a call, which may or may not have been started. If its response has not
    /// arrived, its message ID stays reserved until it does, so that the late response is not
    /// taken for the response to another call.
    void end_call(const pending_call &call) noexcept;

    /// Sends a notification, packed with pack_notification_header().
    void notify(outgoing_message notification);

    /// The call_timeout of the options.
    std::chrono::milliseconds call_timeout() const noexcept { return call_timeout_; }

    /// The stream_window of the options, at least 1.
    std::uint32_t stream_window() const noexcept { return stream_window_; }

    /// Waits until the caller of a stream that this side serves grants credit for more items,
    /// until the connection has written the stream's items that wait, or until the call is
    /// cancelled. While the stream has no credit, the reader does not pause, since only it can
    /// receive the credit.
    static boost::asio::awaitable<void> await_credit(std::shared_ptr<session> self, incoming_call *call);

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
    void dispatch(msgpack::object_handle handle);

    /// Spawns the coroutine that serves the call.
    void start(std::shared_ptr<incoming_call> call);

    /// Answers a request that finds no place among the calls in flight: with
    /// error::shutting_down while the session drains, otherwise with error::overloaded. Throws
    /// boost::system::system_error with error::too_many_refusals instead if max_queued_refusals
    /// refusals already wait to be written: the other side sends calls, but does not read.
    void refuse(std::uint32_t msgid);

    /// Waits until no call is in flight anymore, then lets the connection close.
    static boost::asio::awaitable<void> watch_drain(std::shared_ptr<session> self);

    /// Backpressure: the reader stops while max_in_flight calls from the other side are in
    /// flight, unless this side waits for responses of its own, or for credit for a stream it
    /// serves, which only the reader can deliver.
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

    /// Handles remote.credit: lets a stream that this side serves send more items.
    void on_credit(const msgpack::object &params);

    /// Handles remote.item: adds an item to the buffer of a stream that this side reads.
    void on_item(const msgpack::object &params, msgpack::object_handle handle);

    void end_incoming(const incoming_call &call) noexcept;

    void fail_pending_calls(const boost::system::error_code &reason);

    void cancel_incoming_calls();

    std::uint32_t allocate_msgid();

    const std::shared_ptr<connection> conn_;
    const std::shared_ptr<const handler_table> handlers_;
    const std::chrono::milliseconds call_timeout_;
    const std::size_t max_in_flight_;
    const std::size_t max_queued_refusals_;
    const std::uint32_t stream_window_;

    // Each refusal holds a copy until it has been written, or dropped because the connection
    // closed, so the copies besides this one count the refusals in the connection's queue.
    const std::shared_ptr<void> refusal_token_;

    // A call or stream that this side made, by message ID.
    struct outgoing_call {
        pending_call *call;            // nullptr once given up on
        std::shared_ptr<void> owner;   // for a stream: keeps the stream alive while registered
    };

    // The message IDs in use: of the calls this side made that wait for a response, and, with
    // call nullptr, of calls given up on whose responses are still to come.
    std::unordered_map<std::uint32_t, outgoing_call> calls_;
    std::size_t waiting_calls_ = 0;   // the entries of calls_ whose call is not nullptr
    std::uint32_t next_msgid_ = 0;

    // The requests from the other side whose handlers run, by msgid. A request that reuses the
    // msgid of one that still runs is served all the same, but cannot be cancelled.
    std::unordered_map<std::uint32_t, incoming_call *> incoming_;

    // The calls from the other side that this side is not done with yet.
    std::size_t in_flight_ = 0;

    // The streams that this side serves and that wait for credit.
    std::size_t credit_waiters_ = 0;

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
