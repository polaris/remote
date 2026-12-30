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

}   // namespace

pending_call::pending_call(const boost::asio::any_io_executor &strand, std::chrono::steady_clock::time_point deadline)
        : signal{strand, deadline} {
}

void pending_call::complete() {
    done = true;
    signal.cancel();
}

incoming_call::incoming_call(session &owner, msgpack::object_handle message, std::string_view method,
                             msgpack::object params, std::optional<std::uint32_t> msgid)
        : owner{owner}
        , strand{owner.get_executor()}
        , message{std::move(message)}
        , method{method}
        , params{params}
        , notification{!msgid.has_value()}
        , msgid{msgid.value_or(0)}
        , context{*this} {
}

void incoming_call::cancel() {
    cancelled = true;
    cancellation.emit(boost::asio::cancellation_type::terminal);
}

session::session(boost::asio::any_io_executor strand, any_stream stream, std::shared_ptr<const handler_table> handlers,
                 const options &opts)
        : conn_{std::make_shared<connection>(std::move(stream), std::move(strand), opts)}
        , handlers_{std::move(handlers)}
        , call_timeout_{opts.call_timeout} {
}

boost::asio::awaitable<boost::system::error_code> session::run(std::shared_ptr<session> self) {
    boost::system::error_code reason;
    try {
        for (;;) {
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
        auto call = std::make_shared<incoming_call>(*this, std::move(handle), req->method, req->params, req->msgid);
        // Registered right away: a remote.cancel for it may be the next message.
        incoming_.try_emplace(req->msgid, call.get());
        // Each call runs in a coroutine of its own, so that a handler that waits does not hold up
        // the calls behind it. The cancellation slot of the coroutine refers to the call's signal,
        // so the completion handler holds the call: it outlives the coroutine.
        const boost::asio::cancellation_slot slot = call->cancellation.slot();
        boost::asio::co_spawn(get_executor(), serve_request(shared_from_this(), call),
                              boost::asio::bind_cancellation_slot(slot, [call](const std::exception_ptr & /*ex*/) {}));
    } else {
        const auto &notif = std::get<notification>(msg);
        if (notif.method == cancel_method) {
            on_cancel(notif.params);
            return;
        }
        boost::asio::co_spawn(get_executor(), serve_notification(shared_from_this(), notif, std::move(handle)),
                              boost::asio::detached);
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
    // Even a cancelled request is answered: the response frees its msgid on the other side.
    self->conn_->send(std::move(response));
}

boost::asio::awaitable<void> session::serve_notification(std::shared_ptr<session> self, notification notif,
                                                         msgpack::object_handle handle) {
    incoming_call call{*self, std::move(handle), notif.method, notif.params, std::nullopt};
    try {
        const auto it = self->handlers_->find(notif.method);
        if (it != self->handlers_->end()) {
            co_await it->second(call.context, notif.params);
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
    try {
        conn_->send(std::move(request));
    } catch (...) {
        calls_.erase(msgid);
        throw;
    }
}

void session::end_call(const pending_call &call) noexcept {
    // The entry is checked: a call that failed to start may carry another call's message ID.
    const auto it = calls_.find(call.msgid);
    if (it != calls_.end() && it->second == &call) {
        // Keeps the entry, so that no allocation can fail here.
        it->second = nullptr;
    }
}

void session::notify(outgoing_message notification) {
    conn_->send(std::move(notification));
}

void session::close() {
    conn_->close();
}

void session::fail_pending_calls(const boost::system::error_code &reason) {
    // No response arrives anymore, so every message ID is free.
    auto calls = std::move(calls_);
    calls_.clear();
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
