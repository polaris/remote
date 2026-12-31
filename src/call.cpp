#include <remote/detail/call.h>

#include <remote/client.h>
#include <remote/error.h>
#include <remote/detail/session.h>

#include <boost/asio/error.hpp>
#include <boost/system/system_error.hpp>

#include <exception>
#include <memory>
#include <utility>
#include <variant>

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

retry_policy retry_policy_of(const call_target &target) noexcept {
    if (const auto *client = std::get_if<std::shared_ptr<client_impl>>(&target)) {
        return (*client)->retries();
    }
    return {};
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
    // The operation was destroyed while the call went on, as when its io_context is destroyed.
    // Then nothing runs the strand anymore, and this thread may use what belongs to it.
    if (waiting_) {
        session_->end_call(call_);
    }
    if (retrying_) {
        client()->remove_retrying(*this);
    }
}

bool call_state::begin() noexcept {
    if (const client_impl *const c = client()) {
        closes_ = c->closes();
    }
    return send() || retry();
}

bool call_state::send() noexcept {
    ++attempts_;
    // What the attempt before left behind.
    call_.done = false;
    call_.error = nullptr;
    try {
        session_ = session_of(request_.target);
        if (!session_) {
            throw boost::system::system_error{error::not_connected};
        }
        session_->start_call(call_, request_.method, next_request(), request_.timeout);
        waiting_ = true;
        return true;
    } catch (...) {
        call_.error = std::current_exception();
        session_.reset();
        return false;
    }
}

outgoing_message call_state::next_request() {
    if (!shared_params_ && retry_policy_of(request_.target).max_attempts <= 1) {
        return {.header = {}, .payload = std::move(request_.params), .shared_payload = nullptr, .keep_alive = nullptr};
    }
    if (!shared_params_) {
        shared_params_ = std::make_shared<const msgpack::sbuffer>(std::move(request_.params));
    }
    return {.header = {}, .payload = {}, .shared_payload = shared_params_, .keep_alive = nullptr};
}

bool call_state::end_wait(const boost::system::error_code &ec) noexcept {
    if (retrying_) {
        // The wait before the call is sent again has ended.
        retrying_ = false;
        client()->remove_retrying(*this);
        if (ec || cancelled_) {
            fail(boost::asio::error::operation_aborted);
            finished_ = true;
            return false;
        }
        return send() || retry();
    }
    waiting_ = false;
    if (!call_.done) {
        // Nobody waits for the response anymore: the other side may cancel the handler.
        session_->abandon_call(call_);
        fail(ec || cancelled_ ? boost::system::error_code{boost::asio::error::operation_aborted}
                              : make_error_code(error::timed_out));
    }
    // Released on the strand of the connection, which the call does not need anymore.
    session_.reset();
    if (!call_.error) {
        finished_ = true;
        return false;
    }
    return retry();
}

bool call_state::retry() noexcept {
    const retry_policy policy = retry_policy_of(request_.target);
    client_impl *const c = client();
    if (cancelled_ || c == nullptr || attempts_ >= policy.max_attempts) {
        finished_ = true;
        return false;
    }
    // A timeout leaves open whether the other side ran the call: only the response was late.
    // Only a call that may run twice is sent again then.
    const boost::system::error_code code = error_code_of(call_.error);
    if (code != condition::retryable || (!request_.idempotent && code != condition::not_executed)) {
        finished_ = true;
        return false;
    }
    try {
        // Fails once the client has been closed since the call started.
        if (!c->add_retrying(*this, closes_)) {
            finished_ = true;
            return false;
        }
        retrying_ = true;
        call_.signal.expires_after(policy.wait_after(attempts_));
        return true;
    } catch (...) {
        // Out of memory, or the timer failed: the call ends with the error of the attempt.
        if (retrying_) {
            retrying_ = false;
            c->remove_retrying(*this);
        }
        finished_ = true;
        return false;
    }
}

void call_state::fail(const boost::system::error_code &code) noexcept {
    try {
        throw boost::system::system_error{code};
    } catch (...) {
        call_.error = std::current_exception();
    }
}

client_impl *call_state::client() const noexcept {
    const auto *c = std::get_if<std::shared_ptr<client_impl>>(&request_.target);
    return c != nullptr ? c->get() : nullptr;
}

void call_state::cancel() noexcept {
    // Before the call starts, no cancellation can arrive: the operation dispatches the step that
    // starts it to the strand before anybody can emit a cancellation, and cancellations are
    // posted to the strand, which runs them after that step.
    abort();
    cancel_done();
}

void call_state::abort() noexcept {
    if (!finished_) {
        cancelled_ = true;
        try {
            // Ends the wait; end_wait() then gives up on the call.
            call_.signal.cancel();
        } catch (...) {  // NOLINT(bugprone-empty-catch): cancelling a timer does not fail
        }
    }
}

msgpack::object_handle call_state::take_result() noexcept {
    // The result refers to the zone owned by the response handle.
    return msgpack::object_handle{call_.result, std::move(call_.response.zone())};
}

}   // namespace remote::detail
