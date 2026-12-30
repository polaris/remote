#include <remote/client.h>

#include <remote/detail/session.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/connect.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/strand.hpp>
#include <boost/scope/scope_exit.hpp>
#include <boost/system/system_error.hpp>

#include <chrono>
#include <exception>
#include <utility>

namespace remote {

namespace detail {

namespace {

// Requests and responses are small and latency-bound; do not let Nagle's algorithm hold them
// back. Failure is not fatal: it happens when the peer has already disconnected, which the
// first read reports.
void disable_nagle(boost::asio::ip::tcp::socket &socket) {
    boost::system::error_code ignored;
    socket.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);
}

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

client_impl::client_impl(const boost::asio::any_io_executor &executor, const options &opts)
        : executor_{executor}
        , strand_{boost::asio::make_strand(executor)}
        , options_{opts}
        , handlers_{std::make_shared<const handler_table>()} {
}

boost::asio::awaitable<void> client_impl::connect(std::shared_ptr<client_impl> self,
                                                  boost::asio::ip::tcp::endpoint endpoint) {
    boost::asio::ip::tcp::socket socket{self->strand_};
    co_await socket.async_connect(endpoint, boost::asio::deferred);
    disable_nagle(socket);
    replace_session(self, any_stream{std::move(socket)});
}

boost::asio::awaitable<void> client_impl::connect(std::shared_ptr<client_impl> self, std::string host,
                                                  std::string service) {
    boost::asio::ip::tcp::resolver resolver{self->strand_};
    const auto endpoints = co_await resolver.async_resolve(host, service, boost::asio::deferred);
    boost::asio::ip::tcp::socket socket{self->strand_};
    co_await boost::asio::async_connect(socket, endpoints, boost::asio::deferred);
    disable_nagle(socket);
    replace_session(self, any_stream{std::move(socket)});
}

void client_impl::attach(any_stream stream) {
    boost::asio::dispatch(strand_, [self = shared_from_this(), stream = std::move(stream)]() mutable {
        replace_session(self, std::move(stream));
    });
}

void client_impl::replace_session(const std::shared_ptr<client_impl> &self, any_stream stream) {
    if (self->session_) {
        // The old session fails the calls that still wait on it.
        self->session_->close();
    }
    auto s = std::make_shared<session>(self->strand_, std::move(stream), self->handlers_, self->options_);
    self->session_ = s;
    boost::asio::co_spawn(self->strand_, session::run(s),
                          [self, s](const std::exception_ptr & /*ex*/, const boost::system::error_code & /*reason*/) {
                              if (self->session_ == s) {
                                  self->session_.reset();
                              }
                          });
}

boost::asio::awaitable<msgpack::object_handle> client_impl::transact(std::shared_ptr<client_impl> self,
                                                                     std::string method, msgpack::sbuffer params,
                                                                     std::optional<std::chrono::milliseconds> timeout) {
    // Holds the session while the call waits, even if a reconnect replaces it meanwhile.
    const std::shared_ptr<session> s = self->session_;
    if (!s || !s->is_open()) {
        throw boost::system::system_error{error::not_connected};
    }

    // A timeout set on the invocation overrides the client's default.
    const auto deadline = deadline_after(timeout.value_or(self->options_.call_timeout));
    pending_call call{self->strand_, deadline};
    const boost::scope::scope_exit unregister{[&] { s->end_call(call); }};
    s->start_call(call, method, std::move(params));

    if (!call.done) {
        auto [ec] = co_await call.signal.async_wait(boost::asio::as_tuple(boost::asio::deferred));
        if (!call.done) {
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

void client_impl::notify(outgoing_message notification) {
    boost::asio::dispatch(strand_, [self = shared_from_this(),
                                    notification = std::move(notification)]() mutable {
        if (self->session_) {
            self->session_->notify(std::move(notification));
        }
    });
}

void client_impl::close() {
    boost::asio::dispatch(strand_, [self = shared_from_this()] {
        if (self->session_) {
            self->session_->close();
            self->session_.reset();
        }
    });
}

}   // namespace detail

client::client(const executor_type &executor, const options &opts)
        : impl_{std::make_shared<detail::client_impl>(executor, opts)} {
}

client::~client() {
    try {
        impl_->close();
    } catch (...) {  // NOLINT(bugprone-empty-catch): a destructor must not throw
        // close() fails only if it cannot queue work on the strand, e.g. when out of memory.
        // The connection is then closed when the io_context is destroyed.
    }
}

void client::close() {
    impl_->close();
}

client::executor_type client::get_executor() const noexcept {
    return impl_->executor();
}

}   // namespace remote
