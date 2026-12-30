#include <remote/detail/session.h>

#include <remote/error.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/cancellation_state.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/scope/scope_exit.hpp>
#include <boost/system/system_error.hpp>

#include <algorithm>
#include <exception>
#include <string>
#include <utility>
#include <variant>

namespace remote::detail {

namespace {

// The point in time a call times out. Zero or negative means never. Timeouts too large to
// add to the current time also mean never; adding them would overflow the time_point.
std::chrono::steady_clock::time_point deadline_after(std::chrono::milliseconds timeout) {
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

// Wakes the coroutines that wait on a timer used as a signal. It is called while calls are
// destroyed, so it must not throw: cancelling a timer does not fail, but would report a failure
// as an exception.
void wake(boost::asio::steady_timer &signal) noexcept {
    try {
        signal.cancel();
    } catch (...) {  // NOLINT(bugprone-empty-catch): see above
    }
}

}   // namespace

pending_call::pending_call(const boost::asio::any_io_executor &strand, std::chrono::steady_clock::time_point deadline)
        : signal{strand, deadline} {
}

void pending_call::complete() {
    done = true;
    signal.cancel();
}

incoming_call::incoming_call(session &owner_session, msgpack::object_handle message_handle,
                             std::string_view method_name, msgpack::object call_params,
                             std::optional<std::uint32_t> call_msgid)
        : owner{owner_session.weak_from_this()}
        , strand{owner_session.get_executor()}
        , message{std::move(message_handle)}
        , method{method_name}
        , params{call_params}
        , notification{!call_msgid.has_value()}
        , msgid{call_msgid.value_or(0)}
        , context{*this} {
    owner_session.begin_in_flight();
    // Should this allocation fail, the shared_ptr calls the deleter, which frees the place again.
    place = std::shared_ptr<void>{nullptr, [weak_owner = owner](const void * /*unused*/) noexcept {
                                      // The session may be gone: a response can be written after
                                      // the session has ended.
                                      if (const auto s = weak_owner.lock()) {
                                          s->end_in_flight();
                                      }
                                  }};
}

void incoming_call::cancel() {
    cancelled = true;
    cancellation.emit(boost::asio::cancellation_type::terminal);
}

session::session(boost::asio::any_io_executor strand, any_stream stream, std::shared_ptr<const handler_table> handlers,
                 const options &opts)
        : conn_{std::make_shared<connection>(std::move(stream), std::move(strand), opts)}
        , handlers_{std::move(handlers)}
        , call_timeout_{opts.call_timeout}
        , max_in_flight_{std::max(opts.max_in_flight, std::size_t{1})}
        , read_gate_{get_executor(), std::chrono::steady_clock::time_point::max()}
        , drained_{get_executor(), std::chrono::steady_clock::time_point::max()} {
}

boost::asio::awaitable<boost::system::error_code> session::run(std::shared_ptr<session> self) {
    boost::system::error_code reason;
    try {
        for (;;) {
            while (self->must_pause_reading()) {
                self->reader_paused_ = true;
                co_await self->read_gate_.async_wait(boost::asio::as_tuple(boost::asio::deferred));
                self->reader_paused_ = false;
            }
            if (!self->is_open()) {
                // Closed while the reader paused.
                throw boost::system::system_error{boost::asio::error::operation_aborted};
            }
            self->dispatch(co_await self->conn_->receive());
        }
    } catch (const boost::system::system_error &ex) {
        reason = ex.code();
    } catch (...) {
        reason = error::protocol_error;
    }
    self->conn_->close();
    self->fail_pending_calls(reason);
    self->cancel_incoming_calls();
    co_return reason;
}

void session::dispatch(msgpack::object_handle handle) {
    // The views in the message refer to the zone of the handle. Moving the handle moves only the
    // pointer to the zone, so they stay valid.
    const message msg = parse_message(handle.get());
    if (const auto *resp = std::get_if<response>(&msg)) {
        on_response(*resp, std::move(handle));
    } else if (const auto *req = std::get_if<request>(&msg)) {
        // At the limit, the reader goes on only to receive the responses to this side's calls.
        // Calls that come along find no place, and holding them back would need the reader to
        // stop: they are refused. While the session drains, no call finds a place.
        if (draining_ || in_flight_ >= max_in_flight_) {
            refuse(req->msgid);
            return;
        }
        auto call = std::make_shared<incoming_call>(*this, std::move(handle), req->method, req->params, req->msgid);
        // Registered right away: a remote.cancel for it may be the next message.
        incoming_.try_emplace(req->msgid, call.get());
        start(std::move(call));
    } else {
        const auto &notif = std::get<notification>(msg);
        if (notif.method == cancel_method) {
            // Handled even at the limit: it may free a place.
            on_cancel(notif.params);
            return;
        }
        if (draining_ || in_flight_ >= max_in_flight_) {
            return;   // a notification has no response to refuse it with, so it is dropped
        }
        start(std::make_shared<incoming_call>(*this, std::move(handle), notif.method, notif.params, std::nullopt));
    }
}

void session::start(std::shared_ptr<incoming_call> call) {
    // Each call runs in a coroutine of its own, so that a handler that waits does not hold up
    // the calls behind it.
    if (call->notification) {
        boost::asio::co_spawn(get_executor(), serve_notification(shared_from_this(), std::move(call)),
                              boost::asio::detached);
        return;
    }
    try {
        // The cancellation slot of the coroutine refers to the call's signal, so the completion
        // handler holds the call: it outlives the coroutine.
        const boost::asio::cancellation_slot slot = call->cancellation.slot();
        boost::asio::co_spawn(get_executor(), serve_request(shared_from_this(), call),
                              boost::asio::bind_cancellation_slot(slot, [call](const std::exception_ptr & /*ex*/) {}));
    } catch (...) {
        // Out of memory. Without its coroutine, nothing would unregister the call.
        end_incoming(*call);
        throw;
    }
}

void session::refuse(std::uint32_t msgid) {
    msgpack::sbuffer header = draining_ ? pack_error(msgid, error::shutting_down, "shutting down")
                                        : pack_error(msgid, error::overloaded, "too many calls");
    conn_->send({.header = std::move(header), .payload = {}});
}

void session::end_in_flight() noexcept {
    --in_flight_;
    wake_reader();
    if (draining_ && in_flight_ == 0) {
        wake(drained_);
    }
}

void session::drain() {
    if (std::exchange(draining_, true)) {
        return;
    }
    boost::asio::co_spawn(get_executor(), watch_drain(shared_from_this()), boost::asio::detached);
}

boost::asio::awaitable<void> session::watch_drain(std::shared_ptr<session> self) {
    // A call keeps its place until its response has been written, so once none is in flight,
    // every response is out. Only refusals may still be queued: they go out before the
    // connection closes.
    while (self->in_flight_ > 0 && self->is_open()) {
        co_await self->drained_.async_wait(boost::asio::as_tuple(boost::asio::deferred));
    }
    self->conn_->close_when_written();
}

bool session::must_pause_reading() const noexcept {
    return is_open() && in_flight_ >= max_in_flight_ && waiting_calls_ == 0;
}

void session::wake_reader() noexcept {
    if (reader_paused_) {
        wake(read_gate_);
    }
}

void session::on_cancel(const msgpack::object &params) {
    const auto msgid = parse_cancel(params);
    if (!msgid) {
        return;
    }
    // A request that has been answered is no longer registered.
    if (const auto it = incoming_.find(*msgid); it != incoming_.end()) {
        it->second->cancel();
    }
}

void session::end_incoming(const incoming_call &call) noexcept {
    if (call.notification) {
        return;   // notifications are not registered
    }
    const auto it = incoming_.find(call.msgid);
    if (it != incoming_.end() && it->second == &call) {
        incoming_.erase(it);
    }
}

void session::on_response(const response &resp, msgpack::object_handle handle) {
    const auto it = calls_.find(resp.msgid);
    if (it == calls_.end()) {
        return;   // a response nobody asked for
    }
    pending_call *const call_ptr = it->second;
    // Whether the call still waits or was given up on, its message ID is free again.
    calls_.erase(it);
    if (call_ptr == nullptr) {
        return;   // the late response to a call given up on
    }
    --waiting_calls_;
    pending_call &call = *call_ptr;
    if (resp.error.is_nil()) {
        call.result = resp.result;
        call.response = std::move(handle);
    } else {
        call.error = make_exception(resp.error);
    }
    call.complete();
}

boost::asio::awaitable<void> session::serve_request(std::shared_ptr<session> self,
                                                    std::shared_ptr<incoming_call> call) {
    // Once the response is on its way, there is nothing left to cancel.
    const boost::scope::scope_exit unregister{[&] { self->end_incoming(*call); }};
    const std::uint32_t msgid = call->msgid;
    outgoing_message response;
    try {
        const auto it = self->handlers_->find(call->method);
        if (it == self->handlers_->end()) {
            response.header = pack_error(msgid, error::unknown_procedure,
                                         "unknown procedure '" + std::string{call->method} + "'");
        } else {
            boost::asio::awaitable<msgpack::sbuffer> invocation = it->second(call->context, call->params);
            // The result follows the header as the handler serialized it.
            msgpack::sbuffer result = co_await std::move(invocation);
            response = {.header = pack_result_header(msgid), .payload = std::move(result)};
        }
    } catch (const invalid_arguments &ex) {
        response = {.header = pack_error(msgid, error::invalid_arguments, ex.what()), .payload = {}};
    } catch (const std::exception &ex) {
        response = {.header = pack_error(msgid, error::procedure_failed, ex.what()), .payload = {}};
    } catch (...) {
        response = {.header = pack_error(msgid, error::procedure_failed, "unknown exception"), .payload = {}};
    }
    // Even a cancelled request is answered: the response frees its msgid on the other side. The
    // call stays in flight until the response has been written.
    response.keep_alive = std::move(call->place);
    self->conn_->send(std::move(response));
}

boost::asio::awaitable<void> session::serve_notification(std::shared_ptr<session> self,
                                                         std::shared_ptr<incoming_call> call) {
    try {
        const auto it = self->handlers_->find(call->method);
        if (it != self->handlers_->end()) {
            co_await it->second(call->context, call->params);
        }
    } catch (...) {  // NOLINT(bugprone-empty-catch): see below
        // Notifications have no response, so there is nobody to report the error to.
    }
}

boost::asio::awaitable<msgpack::object_handle> session::call(std::shared_ptr<session> self, std::string method,
                                                            msgpack::sbuffer params,
                                                            std::optional<std::chrono::milliseconds> timeout) {
    // After a partial cancellation, too, the session stays usable for other calls. A cancellation
    // requested before this point has made the co_await of this coroutine throw already.
    co_await boost::asio::this_coro::reset_cancellation_state(boost::asio::enable_partial_cancellation());
    if (!self->is_open()) {
        throw boost::system::system_error{error::not_connected};
    }

    // A timeout set on the invocation overrides the default.
    pending_call call{self->get_executor(), deadline_after(timeout.value_or(self->call_timeout_))};
    const boost::scope::scope_exit unregister{[&] { self->end_call(call); }};
    self->start_call(call, method, std::move(params));
    // A reader that paused at the limit of calls in flight must go on: only it can deliver
    // the response.
    self->wake_reader();

    if (!call.done) {
        auto [ec] = co_await call.signal.async_wait(boost::asio::as_tuple(boost::asio::deferred));
        if (!call.done) {
            // Nobody waits for the response anymore: the other side may cancel the handler. The
            // response still comes, and frees the msgid.
            self->conn_->send({.header = pack_cancel(call.msgid), .payload = {}});
            throw boost::system::system_error{ec ? boost::asio::error::operation_aborted
                                             : make_error_code(error::timed_out)};
        }
    }
    if (call.error) {
        std::rethrow_exception(call.error);
    }
    // The result refers to the zone owned by the response handle.
    co_return msgpack::object_handle{call.result, std::move(call.response.zone())};
}

void session::start_call(pending_call &call, std::string_view method, msgpack::sbuffer params) {
    const std::uint32_t msgid = allocate_msgid();
    outgoing_message request{.header = pack_request_header(msgid, method), .payload = std::move(params)};
    calls_.emplace(msgid, &call);
    call.msgid = msgid;
    ++waiting_calls_;
    try {
        conn_->send(std::move(request));
    } catch (...) {
        calls_.erase(msgid);
        --waiting_calls_;
        throw;
    }
}

void session::end_call(const pending_call &call) noexcept {
    // The entry is checked: a call that failed to start may carry another call's message ID.
    const auto it = calls_.find(call.msgid);
    if (it != calls_.end() && it->second == &call) {
        // Keeps the entry, so that no allocation can fail here.
        it->second = nullptr;
        --waiting_calls_;
    }
}

void session::notify(outgoing_message notification) {
    conn_->send(std::move(notification));
}

void session::close() {
    conn_->close();
    wake_reader();
    wake(drained_);
}

void session::fail_pending_calls(const boost::system::error_code &reason) {
    // No response arrives anymore, so every message ID is free.
    auto calls = std::move(calls_);
    calls_.clear();
    waiting_calls_ = 0;
    for (const auto &[msgid, call] : calls) {
        if (call != nullptr) {
            call->error = std::make_exception_ptr(boost::system::system_error{reason});
            call->complete();
        }
    }
}

void session::cancel_incoming_calls() {
    // Cancelling does not resume a handler right away, so incoming_ does not change meanwhile.
    for (const auto &[msgid, call] : incoming_) {
        call->cancel();
    }
}

std::uint32_t session::allocate_msgid() {
    // A message ID is in use while its call waits for a response, and while the response to a
    // call given up on may still arrive. With 2^32 IDs, the next one is almost always free.
    for (;;) {
        const std::uint32_t msgid = next_msgid_++;
        if (!calls_.contains(msgid)) {
            return msgid;
        }
    }
}

}   // namespace remote::detail
