#include <remote/detail/stream_state.h>

#include <remote/error.h>
#include <remote/detail/session.h>

#include <boost/asio/dispatch.hpp>
#include <boost/asio/error.hpp>
#include <boost/system/system_error.hpp>

namespace remote::detail {

namespace {

// The error as an exception. If building it runs out of memory, std::bad_alloc stands in for
// it, as in call_state::end_wait().
std::exception_ptr make_error(const boost::system::error_code &ec) noexcept {
    try {
        throw boost::system::system_error{ec};
    } catch (...) {
        return std::current_exception();
    }
}

// Cancelling a timer does not fail, but would report a failure as an exception.
void wake(boost::asio::steady_timer &signal) noexcept {
    try {
        signal.cancel();
    } catch (...) {  // NOLINT(bugprone-empty-catch): see above
    }
}

}   // namespace

stream_state::stream_state(call_request request)
        : request_{std::move(request)}
        , call_{request_.strand} {
    call_.stream = &buffer_;
}

std::shared_ptr<stream_state> stream_state::open(call_request request) {
    auto state = std::make_shared<stream_state>(std::move(request));
    boost::asio::dispatch(state->strand(), [state] { state->begin(state); });
    return state;
}

void stream_state::close(std::shared_ptr<stream_state> state) noexcept {
    try {
        const boost::asio::any_io_executor strand = state->strand();
        boost::asio::dispatch(strand, [state = std::move(state)] { state->abandon(); });
    } catch (...) {  // NOLINT(bugprone-empty-catch): see below
        // Out of memory. While the stream is registered, its session keeps it alive, and lets
        // it go when the response comes or the connection ends.
    }
}

void stream_state::begin(const std::shared_ptr<stream_state> &self) noexcept {
    try {
        // Taken out of the request: the session holds the stream while it is registered, and a
        // client holds the session, so a stream that held its client would form a cycle.
        const std::shared_ptr<session> s = session_of(std::exchange(request_.target, {}));
        if (!s) {
            throw boost::system::system_error{error::not_connected};
        }
        timeout_ = request_.timeout.value_or(s->call_timeout());
        s->start_stream(call_, self, request_.method, std::move(request_.params));
        session_ = s;
    } catch (...) {
        end(std::current_exception());
    }
}

void stream_state::abandon() noexcept {
    if (!call_.done) {
        // Nobody reads the stream anymore: the other side may cancel its handler.
        if (const auto s = session_.lock()) {
            s->abandon_call(call_);
        }
        end(make_error(boost::asio::error::operation_aborted));
    }
    buffer_.items.clear();
}

void stream_state::end(const std::exception_ptr &error) noexcept {
    call_.error = error;
    call_.done = true;
    session_.reset();
    wake(call_.signal);
}

bool stream_state::poll(stream_next &next) noexcept {
    if (!buffer_.items.empty()) {
        next.item.emplace(std::move(buffer_.items.front()));
        buffer_.items.pop_front();
        ++buffer_.consumed;
        if (const auto s = session_.lock()) {
            s->grant_credit(call_);
        }
        return true;
    }
    if (call_.done) {
        // The items that came before the end, or before a failure, have all been taken.
        next.error = call_.error;
        session_.reset();
        return true;
    }
    return false;
}

void stream_state::start_wait() {
    call_.signal.expires_at(deadline_after(timeout_));
    waiting_ = true;
}

void stream_state::time_out() noexcept {
    // As for a call that times out: nobody waits anymore, and the other side may stop.
    if (const auto s = session_.lock()) {
        s->abandon_call(call_);
    }
    end(make_error(make_error_code(error::timed_out)));
}

next_state::next_state(std::shared_ptr<stream_state> stream)
        : strand_op_state{stream->strand()}
        , stream_{std::move(stream)} {
}

bool next_state::begin() noexcept {
    stream_state &stream = *stream_;
    if (stream.waiting()) {
        // Another async_next() waits on the stream already.
        next_.error = make_error(boost::asio::error::already_started);
        return false;
    }
    if (stream.poll(next_)) {
        return false;
    }
    try {
        stream.start_wait();
    } catch (...) {
        next_.error = std::current_exception();
        return false;
    }
    waiting_ = true;
    return true;
}

bool next_state::end_wait(const boost::system::error_code &ec) noexcept {
    stream_state &stream = *stream_;
    waiting_ = false;
    stream.end_wait();
    if (stream.poll(next_)) {
        return false;   // an item came, or the end, even if a cancellation came as well
    }
    if (cancelled_ || ec) {
        // Cancelled: the operation takes no item, and the stream goes on.
        next_.error = make_error(boost::asio::error::operation_aborted);
        return false;
    }
    // The timer expired.
    stream.time_out();
    stream.poll(next_);
    return false;
}

void next_state::cancel() noexcept {
    // Before the operation starts, no cancellation can arrive, as with call_state::cancel().
    if (waiting_) {
        cancelled_ = true;
        wake(stream_->signal());
    }
    cancel_done();
}

}   // namespace remote::detail
