#include <remote/client.h>

#include <remote/detail/session.h>

#include <boost/asio/connect.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/strand.hpp>
#include <boost/system/system_error.hpp>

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
        , options_{opts} {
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
        shared_handlers_ = std::make_shared<const handler_table>(std::move(handlers_));
    }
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
    freeze_handlers();
    boost::asio::dispatch(strand_, [self = shared_from_this(), stream = std::move(stream)]() mutable {
        replace_session(self, std::move(stream));
    });
}

void client_impl::replace_session(const std::shared_ptr<client_impl> &self, any_stream stream) {
    if (self->session_) {
        // The old session fails the calls that still wait on it.
        self->session_->close();
    }
    // The handlers were frozen before the connection was started, and do not change anymore.
    auto s = std::make_shared<session>(self->strand_, std::move(stream), self->shared_handlers_, self->options_);
    self->session_ = s;
    boost::asio::co_spawn(self->strand_, session::run(s),
                          [self, s](const std::exception_ptr & /*ex*/, const boost::system::error_code & /*reason*/) {
                              if (self->session_ == s) {
                                  self->session_.reset();
                              }
                          });
}

boost::asio::awaitable<msgpack::object_handle> client_impl::transact(const std::shared_ptr<client_impl> &self,
                                                                     std::string method, msgpack::sbuffer params,
                                                                     std::optional<std::chrono::milliseconds> timeout) {
    if (!self->session_) {
        throw boost::system::system_error{error::not_connected};
    }
    // The awaitable holds the session while the call waits, even if a reconnect replaces it.
    return session::call(self->session_, std::move(method), std::move(params), timeout);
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
