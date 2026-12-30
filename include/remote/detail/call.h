#ifndef REMOTE_DETAIL_CALL_H
#define REMOTE_DETAIL_CALL_H

#include "result.h"
#include "strand_op.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/cancellation_state.hpp>
#include <boost/asio/compose.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/system/error_code.hpp>

#include <msgpack.hpp>

#include <chrono>
#include <cstdint>
#include <deque>
#include <exception>
#include <memory>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>
#include <variant>

namespace remote::detail {

class client_impl;
class session;

/// The point in time that a wait with the given timeout ends. Zero or negative means never.
/// Timeouts too large to add to the current time also mean never; adding them would overflow
/// the time_point.
std::chrono::steady_clock::time_point deadline_after(std::chrono::milliseconds timeout) noexcept;

/// An item of a stream, as it arrived.
struct stream_item {
    msgpack::object_handle message;   // owns what value refers to
    msgpack::object value;
};

/// The items of a stream that this side reads, as far as the session takes part in them: the
/// items that arrived and were not taken yet, and the credit for more.
struct stream_buffer {
    std::deque<stream_item> items;
    std::uint32_t outstanding = 0;   // the items the other side may still send
    std::uint32_t consumed = 0;      // the items taken since credit was last granted
};

/// A call or a stream that this side makes, while it waits for its response. A session refers
/// to it by address while it is registered.
struct pending_call {
    explicit pending_call(const boost::asio::any_io_executor &strand);

    /// Marks the call as done and wakes the operation that waits for it.
    void complete();

    // Expires at the call's deadline; complete() cancels the wait early.
    boost::asio::steady_timer signal;
    std::uint32_t msgid = 0;
    bool done = false;
    msgpack::object_handle response;   // owns the memory that result refers to
    msgpack::object result;
    std::exception_ptr error;
    stream_buffer *stream = nullptr;   // set for a stream
};

/// Where a call goes: to the connection that a client has when the call starts, or to the
/// connection of a peer.
using call_target = std::variant<std::shared_ptr<client_impl>, std::weak_ptr<session>>;

/// Strand: the connection that a call to the target goes to, or nullptr if there is none.
std::shared_ptr<session> session_of(const call_target &target);

/// What async_call() starts a call with, and stream_state a stream.
struct call_request {
    call_target target;
    boost::asio::any_io_executor strand;   // the strand of the target's connections
    std::string method;
    msgpack::sbuffer params;
    std::optional<std::chrono::milliseconds> timeout;
};

/// The state of a call that this side makes, as a strand_op_state. It does not move, since the
/// session refers to its pending_call.
///
/// The strand starts the call, waits for its response and gives up on it; the members marked
/// "strand" are used there only. The completion handler's executor takes the outcome.
class call_state : public strand_op_state {
public:
    call_state(const call_state &) = delete;
    call_state &operator=(const call_state &) = delete;
    call_state(call_state &&) = delete;
    call_state &operator=(call_state &&) = delete;

    /// Strand. Sends the request. Returns false if the call ended right away: there was no
    /// connection, or the request could not be sent.
    bool begin() noexcept;

    /// Strand. Called when the wait for the response has ended. Gives up on the call if the
    /// response has not come: then the call timed out, or was cancelled.
    void end_wait(const boost::system::error_code &ec) noexcept;

    /// Strand. Ends the wait for the response, as a cancellation forwarded from the handler's
    /// executor asks, if the call still waits.
    void cancel() noexcept;

    /// The timer that wakes the operation when the response comes, or the call times out.
    boost::asio::steady_timer &signal() noexcept { return call_.signal; }

    /// Handler's executor, once the call has ended: why it failed, or nullptr.
    const std::exception_ptr &error() const noexcept { return call_.error; }

    /// Handler's executor, once the call has ended: the handle that owns the result.
    msgpack::object_handle take_result() noexcept;

protected:
    explicit call_state(call_request request);

    /// Unregisters a call that started and did not end: the operation was destroyed without
    /// completing, as when its io_context is destroyed.
    ~call_state();

private:
    call_request request_;
    pending_call call_;
    std::shared_ptr<session> session_;   // strand: the session that the call waits on
    bool started_ = false;               // strand
    bool finished_ = false;              // strand
};

/// The completion signature of a call: void(std::exception_ptr, Result), or
/// void(std::exception_ptr) if Result is void.
template<typename Result>
struct call_signature_of {
    using type = void(std::exception_ptr, Result);
};

template<>
struct call_signature_of<void> {
    using type = void(std::exception_ptr);
};

template<typename Result>
using call_signature = call_signature_of<Result>::type;

/// The implementation of the operation that async_call() composes. It runs on the completion
/// handler's associated executor: first when the call starts, and again when it has ended.
/// Everything in between happens on the strand, in the steps of strand_op.h.
template<typename Result>
class call_op {
public:
    explicit call_op(call_request request)
            : request_{std::move(request)} {
    }

    template<typename Self>
    void operator()(Self &self) {
        if (!state_) {
            start(self);
        } else {
            finish(self);
        }
    }

private:
    template<typename Self>
    void start(Self &self) {
        // Terminal and partial cancellation. Total cancellation promises that the operation had
        // no effect, but the other side may have run the handler already.
        self.reset_cancellation_state(boost::asio::enable_partial_cancellation());
        state_ = make_state<call_state>(self.get_allocator(), self.get_executor(), std::move(request_));
        start_on_strand(self, *state_);
    }

    template<typename Self>
    void finish(Self &self) {
        call_state &state = *state_;
        if (return_after_cancellations(self, state)) {
            return;
        }
        // Memory from the handler's allocator must be freed before the handler is called, so
        // that the handler can reuse it.
        if constexpr (std::is_void_v<Result>) {
            const std::exception_ptr error = state.error();
            state_.reset();
            self.complete(error);
        } else {
            std::exception_ptr error = state.error();
            msgpack::object_handle result = state.take_result();
            state_.reset();
            std::optional<Result> value;
            if (!error) {
                try {
                    value.emplace(convert_result<Result>(result));
                } catch (...) {
                    error = std::current_exception();
                }
            }
            result = {};
            if (value) {
                self.complete(error, std::move(*value));
            } else {
                self.complete(error, Result{});
            }
        }
    }

    call_request request_;   // moved into the state when the call starts
    state_ptr<call_state> state_;
};

/// Calls a procedure on the other side of a connection: sends the request on the strand,
/// waits for the response there, and completes on the completion handler's associated
/// executor, or the strand for a handler that has none. The call times out after the given
/// timeout, or else after the call_timeout of the connection's options.
///
/// Supports terminal and partial cancellation. A call that is cancelled or times out sends
/// remote.cancel, so that the other side cancels its handler.
template<typename Result, typename Token>
auto async_call(call_request request,
                Token &&token) {  // NOLINT(cppcoreguidelines-missing-std-forward): see below
    // async_compose takes the token by lvalue reference, and forwards it as Token itself.
    const boost::asio::any_io_executor strand = request.strand;
    return boost::asio::async_compose<Token, call_signature<Result>>(call_op<Result>{std::move(request)}, token,
                                                                    strand);
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_CALL_H
