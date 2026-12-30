#ifndef REMOTE_DETAIL_CALL_H
#define REMOTE_DETAIL_CALL_H

#include "result.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/associated_allocator.hpp>
#include <boost/asio/cancellation_state.hpp>
#include <boost/asio/cancellation_type.hpp>
#include <boost/asio/compose.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/executor_work_guard.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/recycling_allocator.hpp>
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
#include <string>
#include <type_traits>
#include <utility>

namespace remote::detail {

class client_impl;
class session;

/// A call that this side makes, while it waits for its response. A session refers to it by
/// address while it is registered.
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
};

/// Where a call goes: to the connection that a client has when the call starts, or to the
/// connection of a peer. One of the two is set.
struct call_target {
    std::shared_ptr<client_impl> client;
    std::weak_ptr<session> peer;
};

/// What async_call() starts a call with.
struct call_request {
    call_target target;
    boost::asio::any_io_executor strand;   // the strand of the target's connections
    std::string method;
    msgpack::sbuffer params;
    std::optional<std::chrono::milliseconds> timeout;
};

/// The state of a call that this side makes, from its start until just before its completion
/// handler is called. It does not move, since the session refers to its pending_call.
///
/// The operation runs on two executors. The strand starts the call, waits for its response
/// and gives up on it; the members marked "strand" are used there only. The completion
/// handler's associated executor takes the outcome and calls the handler. Cancellations are
/// emitted there as well, and forwarded to the strand.
///
/// Allocated with the completion handler's associated allocator, by allocated_call_state,
/// which remembers the allocator so that destroy() can free the state with it.
class call_state {
public:
    call_state(const call_state &) = delete;
    call_state &operator=(const call_state &) = delete;
    call_state(call_state &&) = delete;
    call_state &operator=(call_state &&) = delete;

    /// Destroys the state and frees its memory.
    virtual void destroy() noexcept = 0;

    /// Strand. Sends the request. Returns false if the call ended right away: there was no
    /// connection, or the request could not be sent.
    bool begin() noexcept;

    /// Strand. Called when the wait for the response has ended. Gives up on the call if the
    /// response has not come: then the call timed out, or was cancelled.
    void end_wait(const boost::system::error_code &ec) noexcept;

    /// Strand. Ends the wait for the response, as a cancellation forwarded from the handler's
    /// executor asks, if the call still waits. Counts the cancellation as done, last.
    void cancel() noexcept;

    /// Handler's executor, once the call has ended: why it failed, or nullptr.
    const std::exception_ptr &error() const noexcept { return call_.error; }

    /// Handler's executor, once the call has ended: the handle that owns the result.
    msgpack::object_handle take_result() noexcept;

    /// The timer that wakes the operation when the response comes, or the call times out.
    boost::asio::steady_timer &signal() noexcept { return call_.signal; }

    const boost::asio::any_io_executor &strand() const noexcept { return request_.strand; }

    /// Handler's executor: counts a cancellation that was posted to the strand.
    void cancel_posted() noexcept { ++cancels_posted_; }

    /// Handler's executor: true while a cancellation posted to the strand has not run there. It
    /// refers to the state, which must not be freed meanwhile.
    bool cancels_pending() const noexcept {
        return cancels_done_.load(std::memory_order_acquire) != cancels_posted_;
    }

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
    std::size_t cancels_posted_ = 0;     // handler's executor
    std::atomic<std::size_t> cancels_done_{0};
};

struct call_state_deleter {
    void operator()(call_state *state) const noexcept { state->destroy(); }
};

using call_state_ptr = std::unique_ptr<call_state, call_state_deleter>;

/// A call_state allocated with the given allocator. It also keeps the completion handler's
/// executor busy while the call waits on the strand, so that, say, an io_context that only the
/// caller uses does not run out of work meanwhile.
template<typename Allocator, typename Executor>
class allocated_call_state final : public call_state {
    using allocator_type = std::allocator_traits<Allocator>::template rebind_alloc<allocated_call_state>;
    using traits = std::allocator_traits<allocator_type>;

public:
    static call_state_ptr make(const Allocator &allocator, const Executor &executor, call_request request) {
        allocator_type alloc{allocator};
        allocated_call_state *const state = traits::allocate(alloc, 1);
        try {
            traits::construct(alloc, state, alloc, executor, std::move(request));
        } catch (...) {
            traits::deallocate(alloc, state, 1);
            throw;
        }
        return call_state_ptr{state};
    }

    allocated_call_state(const allocator_type &alloc, const Executor &executor, call_request request)
            : call_state{std::move(request)}
            , alloc_{alloc}
            , work_{executor} {
    }

    void destroy() noexcept override {
        allocator_type alloc{alloc_};   // a copy: destroying the state destroys alloc_
        traits::destroy(alloc, this);
        traits::deallocate(alloc, this, 1);
    }

private:
    allocator_type alloc_;
    boost::asio::executor_work_guard<Executor> work_;
};

/// Allocates a call's state with the completion handler's associated allocator. For a handler
/// that has none, it uses Asio's recycling allocator, as Asio does for its own operations.
template<typename Allocator, typename Executor>
call_state_ptr make_call_state(const Allocator &allocator, const Executor &executor, call_request request) {
    if constexpr (std::is_same_v<Allocator, std::allocator<void>>) {
        return allocated_call_state<boost::asio::recycling_allocator<void>, Executor>::make({}, executor,
                                                                                         std::move(request));
    } else {
        return allocated_call_state<Allocator, Executor>::make(allocator, executor, std::move(request));
    }
}

/// The handler for a step of the operation that runs on the strand. It carries the operation
/// along without calling it: only the completion handler's executor may run the operation,
/// since running it clears its cancellation slot, which a cancellation may use meanwhile.
///
/// Its associated executor is the strand, and its associated allocator the completion
/// handler's, so that Asio allocates the operations it waits for with that allocator. It has
/// no cancellation slot: cancellations reach the strand through call_state::cancel().
template<typename Self, template<typename> class Step>
class strand_step {
public:
    strand_step(Self &&self, call_state &state)
            : self_{std::move(self)}
            , state_{&state} {
    }

    using executor_type = boost::asio::any_io_executor;

    executor_type get_executor() const noexcept { return state_->strand(); }

    using allocator_type = boost::asio::associated_allocator_t<Self>;

    allocator_type get_allocator() const noexcept { return boost::asio::get_associated_allocator(self_); }

    template<typename... Args>
    void operator()(Args &&...args) {
        Step<Self>::run(std::move(self_), *state_, std::forward<Args>(args)...);
    }

private:
    Self self_;
    call_state *state_;
};

template<typename Self>
struct wait_step;

template<typename Self>
struct return_step;

/// Strand: sends the request and waits for the response.
template<typename Self>
struct begin_step {
    static void run(Self &&self, call_state &state) {
        if (state.begin()) {
            state.signal().async_wait(strand_step<Self, wait_step>{std::move(self), state});
        } else {
            // The call ended right away. This step may run inside the function that started the
            // call, which must not call the completion handler: return_step goes back later. It
            // is posted to the strand, since the handler's executor may not support posting, as
            // an inline executor does not.
            boost::asio::post(strand_step<Self, return_step>{std::move(self), state});
        }
    }
};

/// Strand: the wait for the response has ended. Goes on on the handler's executor.
template<typename Self>
struct wait_step {
    static void run(Self &&self, call_state &state, const boost::system::error_code &ec) {
        state.end_wait(ec);
        boost::asio::dispatch(std::move(self));
    }
};

/// Strand: goes back to the handler's executor. Whatever was posted to the strand before this
/// step has run, the cancellations forwarded to it in particular.
template<typename Self>
struct return_step {
    static void run(Self &&self, call_state & /*state*/) {
        boost::asio::dispatch(std::move(self));
    }
};

/// Sits in the operation's cancellation slot and forwards a cancellation, which is emitted on
/// the completion handler's executor, to the strand. When the operation runs on that executor
/// again, it clears the slot, which destroys the forwarder.
class cancellation_forwarder {
public:
    explicit cancellation_forwarder(call_state &state) noexcept
            : state_{&state} {
    }

    void operator()(boost::asio::cancellation_type_t /*type*/) noexcept {
        try {
            boost::asio::post(state_->strand(), [state = state_] { state->cancel(); });
            state_->cancel_posted();
        } catch (...) {  // NOLINT(bugprone-empty-catch): see below
            // Posting fails only when out of memory. The call then waits for its response or
            // its timeout.
        }
    }

private:
    call_state *state_;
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
/// Everything in between happens on the strand, in the steps above.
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
        state_ = make_call_state(self.get_allocator(), self.get_executor(), std::move(request_));
        call_state &state = *state_;
        auto slot = self.get_cancellation_state().slot();
        if (slot.is_connected()) {
            slot.template emplace<cancellation_forwarder>(state);
        }
        try {
            // Runs begin_step right here if this thread runs the strand already, so that the
            // request goes out before anything that the caller sends afterwards.
            boost::asio::dispatch(strand_step<Self, begin_step>{std::move(self), state});
        } catch (...) {
            // The operation and its state are gone: so must be the forwarder.
            slot.clear();
            throw;
        }
    }

    template<typename Self>
    void finish(Self &self) {
        call_state &state = *state_;
        if (state.cancels_pending()) {
            // A cancellation forwarded to the strand has not run yet, and refers to the state.
            // The strand runs what is posted to it in order, so once it runs return_step, all
            // of them have run.
            boost::asio::post(strand_step<Self, return_step>{std::move(self), state});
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
    call_state_ptr state_;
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
