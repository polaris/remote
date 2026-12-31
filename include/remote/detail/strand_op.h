#ifndef REMOTE_DETAIL_STRAND_OP_H
#define REMOTE_DETAIL_STRAND_OP_H

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/associated_allocator.hpp>
#include <boost/asio/associated_executor.hpp>
#include <boost/asio/cancellation_type.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/executor_work_guard.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/recycling_allocator.hpp>
#include <boost/system/error_code.hpp>

#include <atomic>
#include <cstddef>
#include <memory>
#include <type_traits>
#include <utility>

// The building blocks of an operation that runs in three places: where it is initiated, which
// starts it; the strand of a connection, where it does its work and waits; and the completion
// handler's associated executor, where it takes its outcome and calls the handler. For a
// coroutine that co_awaits the operation, the first and the last are the coroutine's executor.
// async_call() and stream::async_next() are built from them.

namespace remote::detail {

/// The state of such an operation, from its start until just before its completion handler is
/// called. A derived class adds what the operation does, in these member functions:
///
///     bool begin() noexcept;                         strand: true to wait on signal()
///     bool end_wait(const error_code &ec) noexcept;  strand: the wait has ended; true to wait
///                                                    on signal() again
///     void cancel() noexcept;                        strand: a cancellation, forwarded; it
///                                                    calls cancel_done() last
///     boost::asio::steady_timer &signal() noexcept;  the timer that the operation waits on
///
/// Cancellations are emitted on the handler's executor and forwarded to the strand, where the
/// state is used. The state counts them, so that the operation frees it only once all have run.
///
/// Allocated with the completion handler's associated allocator, by allocated_state, which
/// remembers the allocator so that destroy() can free the state with it.
class strand_op_state {
public:
    strand_op_state(const strand_op_state &) = delete;
    strand_op_state &operator=(const strand_op_state &) = delete;
    strand_op_state(strand_op_state &&) = delete;
    strand_op_state &operator=(strand_op_state &&) = delete;

    /// Destroys the state and frees its memory.
    virtual void destroy() noexcept = 0;

    const boost::asio::any_io_executor &strand() const noexcept { return strand_; }

    /// Handler's executor: counts a cancellation that was posted to the strand.
    void cancel_posted() noexcept { ++cancels_posted_; }

    /// Handler's executor: true while a cancellation posted to the strand has not run there. It
    /// refers to the state, which must not be freed meanwhile.
    bool cancels_pending() const noexcept {
        return cancels_done_.load(std::memory_order_acquire) != cancels_posted_;
    }

protected:
    explicit strand_op_state(boost::asio::any_io_executor strand) noexcept
            : strand_{std::move(strand)} {
    }

    ~strand_op_state() = default;

    /// Strand: counts a cancellation as done. The last thing that a cancellation does with the
    /// state: once all are done, the operation may free it.
    void cancel_done() noexcept { cancels_done_.fetch_add(1, std::memory_order_release); }

private:
    boost::asio::any_io_executor strand_;
    std::size_t cancels_posted_ = 0;   // handler's executor
    std::atomic<std::size_t> cancels_done_{0};
};

struct state_deleter {
    void operator()(strand_op_state *state) const noexcept { state->destroy(); }
};

template<typename State>
using state_ptr = std::unique_ptr<State, state_deleter>;

/// A State allocated with the given allocator. It also keeps the completion handler's executor
/// busy while the operation waits on the strand, so that, say, an io_context that only the
/// caller uses does not run out of work meanwhile.
template<typename State, typename Allocator, typename Executor>
class allocated_state final : public State {
    using allocator_type = std::allocator_traits<Allocator>::template rebind_alloc<allocated_state>;
    using traits = std::allocator_traits<allocator_type>;

public:
    template<typename... Args>
    static state_ptr<State> make(const Allocator &allocator, const Executor &executor, Args &&...args) {
        allocator_type alloc{allocator};
        allocated_state *const state = traits::allocate(alloc, 1);
        try {
            traits::construct(alloc, state, alloc, executor, std::forward<Args>(args)...);
        } catch (...) {
            traits::deallocate(alloc, state, 1);
            throw;
        }
        return state_ptr<State>{state};
    }

    template<typename... Args>
    allocated_state(const allocator_type &alloc, const Executor &executor, Args &&...args)
            : State{std::forward<Args>(args)...}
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

/// Allocates an operation's state with the completion handler's associated allocator. For a
/// handler that has none, it uses Asio's recycling allocator, as Asio does for its own
/// operations.
template<typename State, typename Allocator, typename Executor, typename... Args>
state_ptr<State> make_state(const Allocator &allocator, const Executor &executor, Args &&...args) {
    if constexpr (std::is_same_v<Allocator, std::allocator<void>>) {
        return allocated_state<State, boost::asio::recycling_allocator<void>, Executor>::make(
                {}, executor, std::forward<Args>(args)...);
    } else {
        return allocated_state<State, Allocator, Executor>::make(allocator, executor, std::forward<Args>(args)...);
    }
}

/// The handler for a step of the operation that runs on the strand. It carries the operation
/// along without calling it: once the operation has started, only the completion handler's
/// executor may run it, since running it clears its cancellation slot, which a cancellation may
/// use meanwhile.
///
/// Its associated executor is the strand, and its associated allocator the completion
/// handler's, so that Asio allocates the operations it waits for with that allocator. It has
/// no cancellation slot: cancellations reach the strand through the state's cancel().
template<typename Self, typename State, template<typename, typename> class Step>
class strand_step {
public:
    strand_step(Self &&self, State &state)
            : self_{std::move(self)}
            , state_{&state} {
    }

    using executor_type = boost::asio::any_io_executor;

    executor_type get_executor() const noexcept { return state_->strand(); }

    using allocator_type = boost::asio::associated_allocator_t<Self>;

    allocator_type get_allocator() const noexcept { return boost::asio::get_associated_allocator(self_); }

    template<typename... Args>
    void operator()(Args &&...args) {
        Step<Self, State>::run(std::move(self_), *state_, std::forward<Args>(args)...);
    }

private:
    Self self_;
    State *state_;
};

template<typename Self, typename State>
struct wait_step;

template<typename Self, typename State>
struct return_step;

/// Strand: begins the operation, and waits if it has to.
template<typename Self, typename State>
struct begin_step {
    static void run(Self &&self, State &state) {
        if (state.begin()) {
            state.signal().async_wait(strand_step<Self, State, wait_step>{std::move(self), state});
        } else {
            // The operation ended right away. This step may run inside the function that
            // started the operation, which must not call the completion handler: return_step
            // goes back later. It is posted to the strand, since the handler's executor may not
            // support posting, as an inline executor does not.
            boost::asio::post(strand_step<Self, State, return_step>{std::move(self), state});
        }
    }
};

/// Strand: the wait has ended. Waits again if the state asks for it, as a call does that is
/// sent again, and else goes on on the handler's executor.
template<typename Self, typename State>
struct wait_step {
    static void run(Self &&self, State &state, const boost::system::error_code &ec) {
        if (state.end_wait(ec)) {
            state.signal().async_wait(strand_step<Self, State, wait_step>{std::move(self), state});
        } else {
            return_step<Self, State>::run(std::move(self), state);
        }
    }
};

/// Strand: goes back to the handler's executor. Whatever was posted to the strand before this
/// step has run, the cancellations forwarded to it in particular.
///
/// It keeps that executor busy until dispatch() has returned. Once the operation is queued
/// there, it may run and complete, and the executor's io_context may run out of work and be
/// destroyed, while this thread is still in dispatch(). Asio keeps the work of its own
/// operations in the same way.
template<typename Self, typename State>
struct return_step {
    static void run(Self &&self, State & /*state*/) {
        const auto work = boost::asio::make_work_guard(boost::asio::get_associated_executor(self));
        boost::asio::dispatch(std::move(self));
    }
};

/// Sits in the operation's cancellation slot and forwards a cancellation, which is emitted on
/// the completion handler's executor, to the strand. When the operation runs on that executor
/// again, it clears the slot, which destroys the forwarder.
template<typename State>
class cancellation_forwarder {
public:
    explicit cancellation_forwarder(State &state) noexcept
            : state_{&state} {
    }

    void operator()(boost::asio::cancellation_type_t /*type*/) noexcept {
        try {
            boost::asio::post(state_->strand(), [state = state_] { state->cancel(); });
            state_->cancel_posted();
        } catch (...) {  // NOLINT(bugprone-empty-catch): see below
            // Posting fails only when out of memory. The operation then ends as if it had not
            // been cancelled.
        }
    }

private:
    State *state_;
};

/// Where the operation is initiated: starts it. Puts a cancellation_forwarder into its slot, if
/// it has one, and runs begin_step on the strand.
template<typename Self, typename State>
void start_on_strand(Self &self, State &state) {
    auto slot = self.get_cancellation_state().slot();
    if (slot.is_connected()) {
        slot.template emplace<cancellation_forwarder<State>>(state);
    }
    try {
        // Runs begin_step right here if this thread runs the strand already, so that what the
        // operation sends goes out before anything that the caller sends afterwards.
        boost::asio::dispatch(strand_step<Self, State, begin_step>{std::move(self), state});
    } catch (...) {
        // The operation and its state are gone: so must be the forwarder.
        slot.clear();
        throw;
    }
}

/// Handler's executor, once the operation has ended: goes back to the strand if a cancellation
/// forwarded to it has not run yet, since it refers to the state, and returns true. The strand
/// runs what is posted to it in order, so once it runs return_step, all of them have run, and
/// the operation is back here.
template<typename Self, typename State>
bool return_after_cancellations(Self &self, State &state) {
    if (!state.cancels_pending()) {
        return false;
    }
    boost::asio::post(strand_step<Self, State, return_step>{std::move(self), state});
    return true;
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_STRAND_OP_H
