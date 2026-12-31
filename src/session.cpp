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
#include <cstdint>
#include <exception>
#include <limits>
#include <string>
#include <utility>
#include <variant>

namespace remote::detail {

namespace {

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
        , max_queued_refusals_{std::max(opts.max_queued_refusals, std::size_t{1})}
        , stream_window_{static_cast<std::uint32_t>(std::clamp<std::size_t>(opts.stream_window, 1, UINT32_MAX))}
        , refusal_token_{std::make_shared<char>()}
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
    } catch (...) {
        // Mostly a system_error, from receiving or dispatching, such as too_many_refusals. Both
        // also allocate. A stream's exception from starting a read or a write does not get here:
        // any_stream completes the operation with the error code for it instead, since Asio
        // starts the read once this coroutine has suspended, outside its body, where the
        // exception would leave the io_context's run().
        reason = error_code_for(std::current_exception());
    }
    // A write that failed closed the connection, and the reader failed only because of that.
    if (self->conn_->write_error()) {
        reason = self->conn_->write_error();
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
        // The notifications of remote's own are handled even at the limit: a cancellation may
        // free a place, and the calls that streams belong to have their places already.
        if (notif.method == cancel_method) {
            on_cancel(notif.params);
            return;
        }
        if (notif.method == credit_method) {
            on_credit(notif.params);
            return;
        }
        if (notif.method == item_method) {
            on_item(notif.params, std::move(handle));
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
    // A refusal takes no place, so it is counted until it has been written. Too many of them
    // mean that the other side sends calls without reading. Then the reader cannot pause, for
    // the reasons that keep it reading at the limit, and a request left unanswered would keep
    // its caller waiting and its message ID taken: the connection ends.
    const auto queued = static_cast<std::size_t>(refusal_token_.use_count() - 1);
    if (queued >= max_queued_refusals_) {
        throw boost::system::system_error{error::too_many_refusals};
    }
    msgpack::sbuffer header = draining_ ? pack_error(msgid, error::shutting_down, "shutting down")
                                        : pack_error(msgid, error::overloaded, "too many calls");
    conn_->send({.header = std::move(header), .keep_alive = refusal_token_});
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
    return is_open() && in_flight_ >= max_in_flight_ && waiting_calls_ == 0 && credit_waiters_ == 0;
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

void session::on_credit(const msgpack::object &params) {
    const auto credit = parse_credit(params);
    if (!credit) {
        return;
    }
    const auto it = incoming_.find(credit->msgid);
    if (it == incoming_.end()) {
        return;   // answered already, or never a stream
    }
    incoming_call &call = *it->second;
    // Saturates: a peer that grants more than it could ever take gains nothing by overflowing.
    constexpr auto most = std::numeric_limits<std::uint64_t>::max();
    call.credit = call.credit > most - credit->count ? most : call.credit + credit->count;
    if (call.credit_signal) {
        wake(*call.credit_signal);
    }
}

void session::on_item(const msgpack::object &params, msgpack::object_handle handle) {
    const auto item = parse_item(params);
    if (!item) {
        return;
    }
    const auto it = calls_.find(item->msgid);
    if (it == calls_.end() || it->second.call == nullptr || it->second.call->stream == nullptr) {
        return;   // nobody reads it
    }
    pending_call &call = *it->second.call;
    stream_buffer &buffer = *call.stream;
    if (buffer.outstanding == 0) {
        // More items than this side has room for: the stream fails, and the other side is told
        // to stop. The response still comes, and frees the message ID.
        const std::shared_ptr<void> owner = std::move(it->second.owner);   // released last
        it->second.call = nullptr;
        --waiting_calls_;
        call.error = std::make_exception_ptr(
                boost::system::system_error{error::protocol_error, "more items than credited"});
        call.complete();
        conn_->send({.header = pack_cancel(item->msgid)});
        return;
    }
    --buffer.outstanding;
    buffer.items.push_back({.message = std::move(handle), .value = item->value});
    wake(call.signal);   // an async_next() that waits takes it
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
    pending_call *const call_ptr = it->second.call;
    // Keeps a stream alive until the stream has seen its end.
    const std::shared_ptr<void> owner = std::move(it->second.owner);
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
        response = {.header = pack_error(msgid, error::invalid_arguments, ex.what())};
    } catch (const std::exception &ex) {
        response = {.header = pack_error(msgid, error::procedure_failed, ex.what())};
    } catch (...) {
        response = {.header = pack_error(msgid, error::procedure_failed, "unknown exception")};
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

void session::start_call(pending_call &call, std::string_view method, outgoing_message request,
                         std::optional<std::chrono::milliseconds> timeout) {
    if (!is_open()) {
        throw boost::system::system_error{error::not_connected};
    }
    // A timeout set on the invocation overrides the default.
    call.signal.expires_at(deadline_after(timeout.value_or(call_timeout_)));
    const std::uint32_t msgid = allocate_msgid();
    request.header = pack_request_header(msgid, method);
    calls_.emplace(msgid, outgoing_call{.call = &call, .owner = nullptr});
    call.msgid = msgid;
    ++waiting_calls_;
    try {
        conn_->send(std::move(request));
    } catch (...) {
        calls_.erase(msgid);
        --waiting_calls_;
        throw;
    }
    // A reader that paused at the limit of calls in flight must go on: only it can deliver the
    // response.
    wake_reader();
}

void session::start_stream(pending_call &call, std::shared_ptr<void> owner, std::string_view method,
                           msgpack::sbuffer params) {
    if (!is_open()) {
        throw boost::system::system_error{error::not_connected};
    }
    const std::uint32_t msgid = allocate_msgid();
    // The initial credit follows the request in the same buffer, so that both go out, or
    // neither does. Otherwise the request could go out with its message ID freed again.
    const msgpack::sbuffer credit = pack_credit(msgid, stream_window_);
    params.write(credit.data(), credit.size());
    outgoing_message request{.header = pack_request_header(msgid, method), .payload = std::move(params)};
    calls_.emplace(msgid, outgoing_call{.call = &call, .owner = std::move(owner)});
    call.msgid = msgid;
    call.stream->outstanding = stream_window_;
    ++waiting_calls_;
    try {
        conn_->send(std::move(request));
    } catch (...) {
        calls_.erase(msgid);
        --waiting_calls_;
        throw;
    }
    wake_reader();
}

void session::grant_credit(pending_call &call) noexcept {
    stream_buffer &buffer = *call.stream;
    // In batches, so that the credit does not take a message per item.
    if (buffer.consumed < std::max<std::uint32_t>(stream_window_ / 2, 1)) {
        return;
    }
    const auto it = calls_.find(call.msgid);
    if (it == calls_.end() || it->second.call != &call) {
        return;   // the stream has ended: the other side sends no more items
    }
    try {
        conn_->send({.header = pack_credit(call.msgid, buffer.consumed)});
    } catch (...) {
        return;   // out of memory: the next item taken tries again
    }
    buffer.outstanding += buffer.consumed;
    buffer.consumed = 0;
}

void session::abandon_call(pending_call &call) noexcept {
    end_call(call);
    try {
        // The response still comes, and frees the message ID.
        conn_->send({.header = pack_cancel(call.msgid)});
    } catch (...) {  // NOLINT(bugprone-empty-catch): see below
        // Sending fails only when out of memory. The handler on the other side then runs to its
        // end.
    }
}

void session::end_call(const pending_call &call) noexcept {
    // The entry is checked: a call that failed to start may carry another call's message ID.
    const auto it = calls_.find(call.msgid);
    if (it != calls_.end() && it->second.call == &call) {
        // Keeps the entry, so that no allocation can fail here. Whoever ends the call holds
        // the stream it may belong to, so releasing the owner does not destroy it.
        it->second.call = nullptr;
        it->second.owner.reset();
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
    // No response arrives anymore, so every message ID is free. The streams stay alive until
    // `calls` is destroyed, after all of them have seen their end.
    auto calls = std::move(calls_);
    calls_.clear();
    waiting_calls_ = 0;
    for (const auto &[msgid, entry] : calls) {
        if (entry.call != nullptr) {
            entry.call->error = std::make_exception_ptr(boost::system::system_error{reason});
            entry.call->complete();
        }
    }
}

void session::cancel_incoming_calls() {
    // Cancelling does not resume a handler right away, so incoming_ does not change meanwhile.
    for (const auto &[msgid, call] : incoming_) {
        call->cancel();
    }
}

boost::asio::awaitable<void> session::await_credit(std::shared_ptr<session> self, incoming_call *call) {
    if (!call->credit_signal) {
        call->credit_signal.emplace(self->get_executor(), std::chrono::steady_clock::time_point::max());
    }
    // A reader that paused at the limit of calls in flight must go on while the stream waits for
    // credit: only it can receive the credit. The writes that the stream may wait for instead
    // complete without it.
    const bool for_credit = call->credit == 0;
    if (for_credit) {
        ++self->credit_waiters_;
        self->wake_reader();
    }
    const boost::scope::scope_exit done{[&self, for_credit] {
        if (for_credit) {
            --self->credit_waiters_;
        }
    }};
    // A cancellation ends the wait, and so do on_credit() and the stream's items once they have
    // been written.
    co_await call->credit_signal->async_wait(boost::asio::as_tuple(boost::asio::deferred));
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

boost::asio::awaitable<void> wait_for_credit(context *ctx) {
    incoming_call &call = incoming_call::of(*ctx);
    for (;;) {
        // A caller that has given up on the stream takes no more items, even if it had room
        // for them.
        if (call.cancelled) {
            throw boost::system::system_error{boost::asio::error::operation_aborted};
        }
        std::shared_ptr<session> owner = call.owner.lock();
        if (!owner) {
            throw boost::system::system_error{boost::asio::error::operation_aborted};
        }
        // The caller's room alone is not enough: a caller that grants room and reads nothing
        // would make the connection queue items without end. So the items that wait to be
        // written must leave room in this side's own window, too. Only the last of them wakes
        // the stream, so once they fill the window, it waits until all have been written.
        const auto unwritten = static_cast<std::size_t>(call.unwritten_items.use_count());
        if (call.credit > 0 && unwritten < owner->stream_window()) {
            break;
        }
        co_await session::await_credit(std::move(owner), &call);
    }
    --call.credit;
}

void send_item(context *ctx, msgpack::sbuffer item) {
    incoming_call &call = incoming_call::of(*ctx);
    const auto owner = call.owner.lock();
    if (!owner) {
        return;
    }
    std::shared_ptr<void> unwritten = call.unwritten_items.lock();
    // The token owns nothing, so its pointer is null even while items hold it: the use count
    // tells whether it lives.
    if (unwritten.use_count() == 0) {
        // The first item to wait since the ones before were written. The connection releases
        // its messages on the strand, so the token wakes the stream there.
        unwritten = std::shared_ptr<void>{nullptr, [weak_call = call.weak_from_this()](const void * /*unused*/) noexcept {
            if (const auto waiting = weak_call.lock(); waiting && waiting->credit_signal) {
                wake(*waiting->credit_signal);
            }
        }};
        call.unwritten_items = unwritten;
    }
    owner->notify({.header = pack_item_header(call.msgid),
                   .payload = std::move(item),
                   .keep_alive = std::move(unwritten)});
}

}   // namespace remote::detail
