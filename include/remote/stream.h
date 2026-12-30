#ifndef REMOTE_STREAM_H
#define REMOTE_STREAM_H

#include "procedure.h"
#include "detail/stream_state.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/use_future.hpp>

#include <memory>
#include <optional>
#include <stdexcept>
#include <utility>

namespace remote {

class client;
class peer;

/// The items of a stream procedure, as the caller reads them. client::open() and peer::open()
/// call the procedure and return its stream:
///
///     remote::stream<int> numbers = client.open(api::count(3));
///     while (std::optional<int> n = co_await numbers.async_next()) {
///         …
///     }
///
/// The other side sends the items ahead of the reader, up to the stream_window of the reader's
/// options, and then waits until the reader takes some. A fast producer thus cannot flood a
/// slow reader.
///
/// Destroying a stream that has not ended, or closing it, gives the stream up: the other side
/// stops producing items. Like Asio's I/O objects, a stream must be destroyed before the
/// execution context of its connection. It can be moved, but not copied; a moved-from stream is
/// empty.
///
/// A stream may be used from any thread, though not from several at once, and only one
/// async_next() may wait on it at a time.
template<typename T>
class stream {
    static_assert(owning_value<T>, "the items of a stream must be of a type msgpack can serialize that owns its data");

public:
    using value_type = T;
    using executor_type = boost::asio::any_io_executor;

    /// An empty stream, to which an open one can be assigned.
    stream() noexcept = default;

    stream(stream &&) noexcept = default;

    /// Closes this stream, then takes over the other one.
    stream &operator=(stream &&other) noexcept {
        if (this != &other) {
            close();
            state_ = std::move(other.state_);
        }
        return *this;
    }

    stream(const stream &) = delete;
    stream &operator=(const stream &) = delete;

    /// Closes the stream.
    ~stream() { close(); }

    /// Waits for the next item:
    ///
    ///     std::optional<int> n = co_await numbers.async_next();
    ///
    /// Completes with the next item, or with no item once the stream has ended. If the stream
    /// fails, the operation fails with the error, once the items that came before it have been
    /// taken. A procedure that throws, or that the other side does not know, fails the stream as
    /// it fails a call. Fails with error::timed_out if no item comes within the timeout of the
    /// invocation, or else the call_timeout of the options; the stream is given up then.
    ///
    /// Completion signature: void(std::exception_ptr, std::optional<T>). Completes on the
    /// completion handler's associated executor, or the strand of the connection for a handler
    /// that has none, and allocates with the handler's associated allocator. Supports terminal,
    /// partial and total cancellation: a cancelled async_next() completes with
    /// boost::asio::error::operation_aborted, takes no item, and leaves the stream as it was.
    ///
    /// Throws std::logic_error if the stream is empty.
    template<typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_next(Token &&token = {}) {
        if (!state_) {
            throw std::logic_error{"async_next() on an empty stream"};
        }
        return detail::async_next<T>(state_, std::forward<Token>(token));
    }

    /// Waits for the next item, and blocks until it comes. The executor of the connection must
    /// be run by another thread. Calling this from a thread that runs it deadlocks.
    std::optional<T> next() { return async_next(boost::asio::use_future).get(); }

    /// Gives the stream up, unless it has ended: the other side stops producing items, and an
    /// async_next() that waits completes with boost::asio::error::operation_aborted. The stream
    /// is empty afterwards.
    void close() noexcept {
        if (state_) {
            detail::stream_state::close(std::move(state_));
        }
    }

private:
    friend class client;
    friend class peer;

    explicit stream(std::shared_ptr<detail::stream_state> state) noexcept
            : state_{std::move(state)} {
    }

    std::shared_ptr<detail::stream_state> state_;
};

}   // namespace remote

#endif //REMOTE_STREAM_H
