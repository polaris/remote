#include <remote/client.h>

#include <remote/detail/session.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/connect.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/strand.hpp>
#include <boost/system/system_error.hpp>

#include <cstddef>
#include <exception>
#include <mutex>
#include <stdexcept>
#include <string>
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

}   // namespace

client_impl::client_impl(const boost::asio::any_io_executor &executor, const options &opts)
        : executor_{executor}
        , strand_{boost::asio::make_strand(executor)}
        , options_{opts}
        , retries_{opts} {
}

void client_impl::add_handler(std::string_view name, procedure_handler &&handler) {
    const std::scoped_lock lock{handlers_mutex_};
    if (shared_handlers_) {
        throw std::logic_error{"procedures must be added before the client connects"};
    }
    const auto [it, inserted] = handlers_.try_emplace(std::string{name}, std::move(handler));
    if (!inserted) {
        throw std::logic_error{"procedure '" + std::string{name} + "' is already registered"};
    }
}

void client_impl::freeze_handlers() {
    const std::scoped_lock lock{handlers_mutex_};
    if (!shared_handlers_) {
        add_builtin_handlers(handlers_);
        shared_handlers_ = std::make_shared<const handler_table>(std::move(handlers_));
    }
}

boost::asio::awaitable<void> client_impl::connect(std::shared_ptr<client_impl> self, connect_target target) {
    any_stream stream = co_await open(self->strand_, target);
    replace_session(self, std::move(stream), std::move(target));
}

boost::asio::awaitable<any_stream> client_impl::open(boost::asio::any_io_executor strand, connect_target target) {
    boost::asio::ip::tcp::socket socket{strand};
    if (const auto *endpoint = std::get_if<boost::asio::ip::tcp::endpoint>(&target)) {
        co_await socket.async_connect(*endpoint, boost::asio::deferred);
    } else {
        const auto &[host, service] = std::get<host_and_service>(target);
        boost::asio::ip::tcp::resolver resolver{strand};
        const auto endpoints = co_await resolver.async_resolve(host, service, boost::asio::deferred);
        co_await boost::asio::async_connect(socket, endpoints, boost::asio::deferred);
    }
    disable_nagle(socket);
    co_return any_stream{std::move(socket)};
}

void client_impl::attach(any_stream stream) {
    freeze_handlers();
    boost::asio::dispatch(strand_, [self = shared_from_this(), stream = std::move(stream)]() mutable {
        // The client cannot make this connection again.
        replace_session(self, std::move(stream), std::nullopt);
    });
}

void client_impl::replace_session(const std::shared_ptr<client_impl> &self, any_stream stream,
                                  std::optional<connect_target> target) {
    self->stop_reconnecting();
    if (self->session_) {
        // The old session fails the calls that still wait on it.
        self->session_->close();
    }
    // The handlers were frozen before the connection was started, and do not change anymore.
    auto s = std::make_shared<session>(self->strand_, std::move(stream), self->shared_handlers_, self->options_);
    self->session_ = s;
    if (!self->options_.reconnect) {
        target.reset();
    }
    boost::asio::co_spawn(
            self->strand_, session::run(s),
            [self, s, generation = self->generation_, target = std::move(target)](
                    const std::exception_ptr & /*ex*/, const boost::system::error_code & /*reason*/) mutable {
                if (self->session_ == s) {
                    self->session_.reset();
                }
                // The connection has failed, and the client has neither been closed nor been given
                // another connection since it was made: the client makes it again.
                if (target && self->generation_ == generation) {
                    auto stop = std::make_shared<boost::asio::cancellation_signal>();
                    self->reconnecting_ = stop;
                    // The completion handler keeps the signal alive while the coroutine uses it.
                    boost::asio::co_spawn(
                            self->strand_, reconnect(self, std::move(*target), generation),
                            boost::asio::bind_cancellation_slot(stop->slot(),
                                                                [stop](const std::exception_ptr & /*ex*/) {}));
                }
            });
}

boost::asio::awaitable<void> client_impl::reconnect(std::shared_ptr<client_impl> self, connect_target target,
                                                    std::uint64_t generation) {
    // Disconnected: the client waits, connects, and waits longer when that fails, until it is
    // connected again or stop_reconnecting() emits the cancellation that ends this coroutine.
    boost::asio::steady_timer timer{self->strand_};
    for (std::size_t failures = 1;; ++failures) {
        timer.expires_after(self->retries_.wait_after(failures));
        const auto [ec] = co_await timer.async_wait(boost::asio::as_tuple(boost::asio::deferred));
        if (ec || self->generation_ != generation) {
            co_return;
        }
        try {
            any_stream stream = co_await open(self->strand_, target);
            // A cancellation that comes after the connection was made does not reach open().
            if (self->generation_ == generation) {
                self->reconnecting_.reset();   // done, so replace_session() has nothing to stop
                replace_session(self, std::move(stream), std::move(target));
            }
            co_return;
        } catch (const boost::system::system_error &) {
            if (self->generation_ != generation) {
                co_return;
            }
            // The server cannot be reached yet: the next attempt waits longer.
        }
    }
}

void client_impl::stop_reconnecting() {
    ++generation_;
    if (reconnecting_) {
        reconnecting_->emit(boost::asio::cancellation_type::terminal);
        reconnecting_.reset();
    }
}

bool client_impl::add_retrying(call_state &call, std::uint64_t closes_seen) {
    if (closes_seen != closes_) {
        return false;
    }
    retrying_.insert(&call);
    return true;
}

void client_impl::remove_retrying(call_state &call) noexcept {
    retrying_.erase(&call);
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
        self->stop_reconnecting();
        ++self->closes_;
        // Ending the waits does not change retrying_: the calls take themselves out of it when
        // they get to run on the strand again.
        for (call_state *const call : self->retrying_) {
            call->abort();
        }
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
