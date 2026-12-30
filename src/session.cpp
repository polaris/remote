#include <remote/detail/session.h>

#include <remote/error.h>

#include <boost/asio/co_spawn.hpp>
#include <boost/asio/detached.hpp>
#include <boost/system/system_error.hpp>

#include <exception>
#include <string>
#include <utility>
#include <variant>

namespace remote::detail {

pending_call::pending_call(const boost::asio::any_io_executor &strand, std::chrono::steady_clock::time_point deadline)
        : signal{strand, deadline} {
}

void pending_call::complete() {
    done = true;
    signal.cancel();
}

incoming_call::incoming_call(boost::asio::any_io_executor strand, std::string_view method,
                             std::optional<std::uint32_t> msgid)
        : strand{std::move(strand)}
        , method{method}
        , msgid{msgid}
        , context{*this} {
}

session::session(boost::asio::any_io_executor strand, any_stream stream, std::shared_ptr<const handler_table> handlers,
                 const options &opts)
        : conn_{std::make_shared<connection>(std::move(stream), std::move(strand), opts)}
        , handlers_{std::move(handlers)} {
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
    co_return reason;
}

void session::dispatch(msgpack::object_handle handle) {
    // The views in the message refer to the zone of the handle. Moving the handle moves only the
    // pointer to the zone, so they stay valid.
    const message msg = parse_message(handle.get());
    if (const auto *resp = std::get_if<response>(&msg)) {
        on_response(*resp, std::move(handle));
    } else if (const auto *req = std::get_if<request>(&msg)) {
        // Each call runs in a coroutine of its own, so that a handler that waits does not hold up
        // the calls behind it.
        boost::asio::co_spawn(get_executor(), serve_request(shared_from_this(), *req, std::move(handle)),
                              boost::asio::detached);
    } else {
        boost::asio::co_spawn(get_executor(),
                              serve_notification(shared_from_this(), std::get<notification>(msg), std::move(handle)),
                              boost::asio::detached);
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

boost::asio::awaitable<void> session::serve_request(std::shared_ptr<session> self, request req,
                                                    [[maybe_unused]] msgpack::object_handle handle) {
    incoming_call call{self->get_executor(), req.method, req.msgid};
    outgoing_message response;
    try {
        const auto it = self->handlers_->find(req.method);
        if (it == self->handlers_->end()) {
            response.header = pack_error(req.msgid, error::unknown_procedure,
                                         "unknown procedure '" + std::string{req.method} + "'");
        } else {
            boost::asio::awaitable<msgpack::sbuffer> invocation = it->second(call.context, req.params);
            // The result follows the header as the handler serialized it.
            msgpack::sbuffer result = co_await std::move(invocation);
            response = {.header = pack_result_header(req.msgid), .payload = std::move(result)};
        }
    } catch (const invalid_arguments &ex) {
        response = {.header = pack_error(req.msgid, error::invalid_arguments, ex.what()), .payload = {}};
    } catch (const std::exception &ex) {
        response = {.header = pack_error(req.msgid, error::procedure_failed, ex.what()), .payload = {}};
    } catch (...) {
        response = {.header = pack_error(req.msgid, error::procedure_failed, "unknown exception"), .payload = {}};
    }
    self->conn_->send(std::move(response));
}

boost::asio::awaitable<void> session::serve_notification(std::shared_ptr<session> self, notification notif,
                                                         [[maybe_unused]] msgpack::object_handle handle) {
    incoming_call call{self->get_executor(), notif.method, std::nullopt};
    try {
        const auto it = self->handlers_->find(notif.method);
        if (it != self->handlers_->end()) {
            co_await it->second(call.context, notif.params);
        }
    } catch (...) {  // NOLINT(bugprone-empty-catch): see below
        // Notifications have no response, so there is nobody to report the error to.
    }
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
