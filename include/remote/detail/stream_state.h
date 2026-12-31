#ifndef REMOTE_DETAIL_STREAM_STATE_H
#define REMOTE_DETAIL_STREAM_STATE_H

#include "call.h"
#include "result.h"
#include "strand_op.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/cancellation_state.hpp>
#include <boost/asio/compose.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/system/error_code.hpp>

#include <chrono>
#include <exception>
#include <memory>
#include <optional>
#include <utility>

namespace remote::detail {

class session;

/// What stream::async_next() completes with, before the item is converted: an item, or the end
/// of the stream, with an error if the stream failed.
struct stream_next {
    std::exception_ptr error;
    std::optional<stream_item> item;
};

/// The state of a stream that this side reads. The remote::stream that reads it shares it with
/// the async_next() operations, and, while the stream is registered, with the session, which
/// refers to its pending_call by address. Its member functions run on the strand, except open()
/// and close().
class stream_state {
public:
    explicit stream_state(call_request request);

    stream_state(const stream_state &) = delete;
    stream_state &operator=(const stream_state &) = delete;
    stream_state(stream_state &&) = delete;
    stream_state &operator=(stream_state &&) = delete;
    ~stream_state() = default;

    /// Creates the state of a stream and starts the stream on the strand: right away if this
    /// thread runs the strand, so that the request goes out before anything this thread sends
    /// afterwards, as with async_call().
    static std::shared_ptr<stream_state> open(call_request request);

    /// Gives up on the stream on the strand, unless it has ended: unregisters it, sends
    /// remote.cancel, and drops the items that were not taken. An async_next() that waits
    /// completes with boost::asio::error::operation_aborted.
    static void close(std::shared_ptr<stream_state> state) noexcept;

    const boost::asio::any_io_executor &strand() const noexcept { return request_.strand; }

    /// Takes what async_next() completes with, if there is something: the oldest item that has
    /// arrived, or else the end of the stream. Grants the other side credit for the items taken.
    bool poll(stream_next &next) noexcept;

    /// True while an async_next() waits on signal().
    bool waiting() const noexcept { return waiting_; }

    /// An async_next() starts to wait on signal(), until the timeout.
    void start_wait();

    void end_wait() noexcept { waiting_ = false; }

    /// No item came within the timeout: gives up on the stream, which fails with
    /// error::timed_out.
    void time_out() noexcept;

    /// The timer that wakes an async_next() that waits: when an item arrives, the stream ends,
    /// or the timeout expires.
    boost::asio::steady_timer &signal() noexcept { return call_.signal; }

private:
    void begin(const std::shared_ptr<stream_state> &self) noexcept;

    void abandon() noexcept;

    /// The stream is over: wakes an async_next() that waits, which reports the end and error.
    void end(const std::exception_ptr &error) noexcept;

    call_request request_;
    pending_call call_;   // done once the stream has ended, by its response or otherwise
    stream_buffer buffer_;
    std::weak_ptr<session> session_;   // while the stream is registered
    std::chrono::milliseconds timeout_{0};
    bool waiting_ = false;
};

/// The state of an async_next() operation, as a strand_op_state.
class next_state : public strand_op_state {
public:
    next_state(const next_state &) = delete;
    next_state &operator=(const next_state &) = delete;
    next_state(next_state &&) = delete;
    next_state &operator=(next_state &&) = delete;

    /// Strand. Takes an item or the end if there is one, and otherwise starts to wait.
    bool begin() noexcept;

    /// Strand. The wait has ended: an item came, or the end, or the wait was cancelled, or it
    /// timed out. Returns false: the operation does not wait again.
    bool end_wait(const boost::system::error_code &ec) noexcept;

    /// Strand. Ends the wait, as a cancellation forwarded from the handler's executor asks.
    void cancel() noexcept;

    boost::asio::steady_timer &signal() noexcept { return stream_->signal(); }

    /// Handler's executor, once the operation has ended: what it completes with.
    stream_next take() noexcept { return std::move(next_); }

protected:
    explicit next_state(std::shared_ptr<stream_state> stream);

    ~next_state() = default;

private:
    std::shared_ptr<stream_state> stream_;
    stream_next next_;         // strand, then handler's executor
    bool waiting_ = false;     // strand
    bool cancelled_ = false;   // strand
};

/// The implementation of the operation that async_next() composes, like call_op.
template<typename T>
class next_op {
public:
    explicit next_op(std::shared_ptr<stream_state> stream) noexcept
            : stream_{std::move(stream)} {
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
        // A cancelled async_next() takes no item, so the stream goes on as if it had not been
        // called: total cancellation as well.
        self.reset_cancellation_state(boost::asio::enable_total_cancellation());
        state_ = make_state<next_state>(self.get_allocator(), self.get_executor(), std::move(stream_));
        start_on_strand(self, *state_);
    }

    template<typename Self>
    void finish(Self &self) {
        if (return_after_cancellations(self, *state_)) {
            return;
        }
        stream_next next = state_->take();
        // Memory from the handler's allocator is freed before the handler is called.
        state_.reset();
        std::optional<T> value;
        if (next.item) {
            try {
                value.emplace(convert_value<T>(next.item->value));
            } catch (...) {
                next.error = std::current_exception();
            }
            next.item.reset();
        }
        self.complete(next.error, std::move(value));
    }

    std::shared_ptr<stream_state> stream_;   // moved into the state when the operation starts
    state_ptr<next_state> state_;
};

/// Waits for the next item of a stream, on the stream's strand, and completes on the completion
/// handler's associated executor, or the strand for a handler that has none.
template<typename T, typename Token>
auto async_next(std::shared_ptr<stream_state> stream,
                Token &&token) {  // NOLINT(cppcoreguidelines-missing-std-forward): see below
    // async_compose takes the token by lvalue reference, and forwards it as Token itself.
    const boost::asio::any_io_executor strand = stream->strand();
    return boost::asio::async_compose<Token, void(std::exception_ptr, std::optional<T>)>(
            next_op<T>{std::move(stream)}, token, strand);
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_STREAM_STATE_H
