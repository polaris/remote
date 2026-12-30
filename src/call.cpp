#include <remote/detail/call.h>

#include <remote/client.h>
#include <remote/error.h>
#include <remote/detail/session.h>

#include <boost/asio/error.hpp>
#include <boost/system/system_error.hpp>

namespace remote::detail {

std::chrono::steady_clock::time_point deadline_after(std::chrono::milliseconds timeout) noexcept {
    using clock = std::chrono::steady_clock;
    if (timeout <= std::chrono::milliseconds::zero()) {
        return clock::time_point::max();
    }
    const auto now = clock::now();
    // Compare in milliseconds: converting `timeout` to the clock's nanoseconds could overflow.
    if (timeout >= std::chrono::duration_cast<std::chrono::milliseconds>(clock::time_point::max() - now)) {
        return clock::time_point::max();
    }
    return now + timeout;
}

std::shared_ptr<session> session_of(const call_target &target) {
    if (const auto *client = std::get_if<std::shared_ptr<client_impl>>(&target)) {
        return (*client)->current_session();
    }
    return std::get<std::weak_ptr<session>>(target).lock();
}

pending_call::pending_call(const boost::asio::any_io_executor &strand)
        : signal{strand} {
}

void pending_call::complete() {
    done = true;
    signal.cancel();
}

call_state::call_state(call_request request)
        : strand_op_state{request.strand}
        , request_{std::move(request)}
        , call_{strand()} {
}

call_state::~call_state() {
    if (started_ && !finished_) {
        session_->end_call(call_);
    }
}

bool call_state::begin() noexcept {
    try {
        session_ = session_of(request_.target);
        if (!session_) {
            throw boost::system::system_error{error::not_connected};
        }
        session_->start_call(call_, request_.method, std::move(request_.params), request_.timeout);
        started_ = true;
        return true;
    } catch (...) {
        call_.error = std::current_exception();
        session_.reset();
        finished_ = true;
        return false;
    }
}

void call_state::end_wait(const boost::system::error_code &ec) noexcept {
    if (!call_.done) {
        // Nobody waits for the response anymore: the other side may cancel the handler.
        session_->abandon_call(call_);
        try {
            throw boost::system::system_error{ec ? boost::asio::error::operation_aborted
                                                 : make_error_code(error::timed_out)};
        } catch (...) {
            call_.error = std::current_exception();
        }
    }
    // Released on the strand of the connection, which the call does not need anymore.
    session_.reset();
    finished_ = true;
}

void call_state::cancel() noexcept {
    // Before the call starts, no cancellation can arrive: the operation posts the step that
    // starts it to the strand before anybody can emit a cancellation, and the strand runs what
    // is posted to it in order.
    if (started_ && !finished_) {
        try {
            // Ends the wait; end_wait() then gives up on the call.
            call_.signal.cancel();
        } catch (...) {  // NOLINT(bugprone-empty-catch): cancelling a timer does not fail
        }
    }
    cancel_done();
}

msgpack::object_handle call_state::take_result() noexcept {
    // The result refers to the zone owned by the response handle.
    return msgpack::object_handle{call_.result, std::move(call_.response.zone())};
}

}   // namespace remote::detail
