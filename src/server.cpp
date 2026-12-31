#include <remote/server.h>

#include <remote/detail/session.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/cancellation_state.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/strand.hpp>
#include <boost/asio/this_coro.hpp>
#include <boost/system/error_code.hpp>
#include <boost/system/system_error.hpp>

#include <atomic>
#include <chrono>
#include <exception>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unordered_map>
#include <utility>

namespace remote {

namespace detail {

class server_impl : public std::enable_shared_from_this<server_impl> {
public:
    server_impl(boost::asio::any_io_executor executor, const options &opts)
            : executor_{std::move(executor)}
            , strand_{boost::asio::make_strand(executor_)}
            , options_{opts}
            , sessions_ended_{strand_, boost::asio::steady_timer::time_point::max()} {
    }

    void listen(const boost::asio::ip::tcp::endpoint &endpoint) {
        auto &acceptor = acceptor_.emplace(strand_);
        acceptor.open(endpoint.protocol());
        acceptor.set_option(boost::asio::ip::tcp::acceptor::reuse_address{true});
        acceptor.bind(endpoint);
        acceptor.listen();
        local_endpoint_ = acceptor.local_endpoint();
    }

    void add_handler(std::string_view name, procedure_handler &&handler) {
        if (started_) {
            throw std::logic_error{"procedures must be added before the server is started"};
        }
        const auto [it, inserted] = handlers_.try_emplace(std::string{name}, std::move(handler));
        if (!inserted) {
            throw std::logic_error{"procedure '" + std::string{name} + "' is already registered"};
        }
    }

    void start() {
        if (started_) {
            throw std::logic_error{"the server has already been started"};
        }
        // From here on, the handlers do not change, and every session reads them. started_ is
        // set last: serve() may be called on another thread once it sees started_.
        add_builtin_handlers(handlers_);
        shared_handlers_ = std::make_shared<const handler_table>(std::move(handlers_));
        started_ = true;
        if (acceptor_) {
            boost::asio::co_spawn(acceptor_->get_executor(), accept(shared_from_this()), boost::asio::detached);
        }
    }

    void serve(any_stream stream) {
        if (!started_) {
            throw std::logic_error{"the server must be started before it serves a stream"};
        }
        add_session(std::move(stream));
    }

    void stop() {
        close_acceptor();
        const std::scoped_lock lock{mutex_};
        stopped_ = true;
        for (const auto &[key, weak_session] : sessions_) {
            if (auto s = weak_session.lock()) {
                boost::asio::dispatch(s->get_executor(), [s] { s->close(); });
            }
        }
    }

    // Spawned on strand_ by async_stop().
    static boost::asio::awaitable<void> stop_gracefully(std::shared_ptr<server_impl> self) {
        // Cancellation is checked below: when it comes, the connections must still be closed.
        co_await boost::asio::this_coro::throw_if_cancelled(false);
        const boost::asio::cancellation_state cancellation = co_await boost::asio::this_coro::cancellation_state;
        self->close_acceptor();
        {
            const std::scoped_lock lock{self->mutex_};
            self->stopped_ = true;
            for (const auto &[key, weak_session] : self->sessions_) {
                if (auto s = weak_session.lock()) {
                    boost::asio::dispatch(s->get_executor(), [s] { s->drain(); });
                }
            }
        }
        for (;;) {
            if (cancellation.cancelled() != boost::asio::cancellation_type::none) {
                self->stop();
                throw boost::system::system_error{boost::asio::error::operation_aborted};
            }
            if (self->all_sessions_ended()) {
                co_return;
            }
            // Cancelled when the last session ends, see add_session(), or when this operation is
            // cancelled.
            co_await self->sessions_ended_.async_wait(boost::asio::as_tuple(boost::asio::deferred));
        }
    }

    const boost::asio::any_io_executor &executor() const noexcept { return executor_; }

    const boost::asio::any_io_executor &strand() const noexcept { return strand_; }

    boost::asio::ip::tcp::endpoint local_endpoint() const {
        if (!local_endpoint_) {
            throw std::logic_error{"the server does not listen on a TCP endpoint"};
        }
        return *local_endpoint_;
    }

private:
    void close_acceptor() {
        if (acceptor_) {
            boost::asio::dispatch(strand_, [self = shared_from_this()] {
                boost::system::error_code ignored;
                self->acceptor_->close(ignored);
            });
        }
    }

    bool all_sessions_ended() {
        const std::scoped_lock lock{mutex_};
        return sessions_.empty();
    }

    static boost::asio::awaitable<void> accept(std::shared_ptr<server_impl> self) {
        if (!self->acceptor_) {
            co_return;
        }
        boost::asio::ip::tcp::acceptor &acceptor = *self->acceptor_;
        while (acceptor.is_open()) {
            auto [ec, socket] = co_await acceptor.async_accept(self->executor_, boost::asio::as_tuple(boost::asio::deferred));
            if (ec == boost::asio::error::operation_aborted) {
                break;
            }
            if (ec) {
                // Typically the process ran out of file descriptors. Back off instead of
                // spinning until connections are closed.
                boost::asio::steady_timer backoff{acceptor.get_executor(), std::chrono::milliseconds{100}};
                co_await backoff.async_wait(boost::asio::as_tuple(boost::asio::deferred));
                continue;
            }
            // Requests and responses are small and latency-bound; do not let Nagle's algorithm
            // hold them back. Failure is not fatal: it happens when the peer has already
            // disconnected, which the first read reports.
            boost::system::error_code ignored;
            socket.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);
            if (!self->add_session(any_stream{std::move(socket)})) {
                break;
            }
        }
    }

    // Serves a connection on a strand of its own. Returns false, after closing the stream, if
    // the server has been stopped.
    bool add_session(any_stream stream) {
        auto s = std::make_shared<session>(boost::asio::make_strand(executor_), std::move(stream), shared_handlers_,
                                           options_);
        {
            const std::scoped_lock lock{mutex_};
            if (stopped_) {
                // No operation has been started on the session, so it can be closed here, off
                // its strand.
                s->close();
                return false;
            }
            sessions_.emplace(s.get(), s);
        }
        // The completion handler holds the session, so that no other session can take its
        // address, the key in sessions_, before it is erased.
        boost::asio::co_spawn(s->get_executor(), session::run(s),
                              [self = shared_from_this(), s](const std::exception_ptr & /*ex*/,
                                                            const boost::system::error_code & /*reason*/) {
                                  bool last = false;
                                  {
                                      const std::scoped_lock lock{self->mutex_};
                                      self->sessions_.erase(s.get());
                                      last = self->stopped_ && self->sessions_.empty();
                                  }
                                  if (last) {
                                      // Wakes the coroutines of async_stop() that wait for it.
                                      boost::asio::dispatch(self->strand_,
                                                            [self] { self->sessions_ended_.cancel(); });
                                  }
                              });
        return true;
    }

    const boost::asio::any_io_executor executor_;
    // The acceptor and the coroutines of async_stop() run on it.
    const boost::asio::any_io_executor strand_;
    const options options_;
    std::optional<boost::asio::ip::tcp::acceptor> acceptor_;
    std::optional<boost::asio::ip::tcp::endpoint> local_endpoint_;

    // Filled before start(), then moved into shared_handlers_, which does not change.
    std::atomic<bool> started_{false};
    handler_table handlers_;
    std::shared_ptr<const handler_table> shared_handlers_;

    std::mutex mutex_;
    bool stopped_ = false;
    std::unordered_map<const session *, std::weak_ptr<session>> sessions_;

    // Strand only. The coroutines of async_stop() wait on it until the last session has ended.
    boost::asio::steady_timer sessions_ended_;
};

}   // namespace detail

server::server(const executor_type &executor, const boost::asio::ip::tcp::endpoint &endpoint, const options &opts)
        : impl_{std::make_shared<detail::server_impl>(executor, opts)} {
    impl_->listen(endpoint);
}

server::server(const executor_type &executor, const options &opts)
        : impl_{std::make_shared<detail::server_impl>(executor, opts)} {
}

server::~server() {
    try {
        stop();
    } catch (...) {  // NOLINT(bugprone-empty-catch): a destructor must not throw
        // stop() fails only if it cannot queue work, e.g. when out of memory. The connections
        // are then closed when the io_context is destroyed.
    }
}

void server::start() {
    impl_->start();
}

void server::stop() {
    impl_->stop();
}

boost::asio::awaitable<void> server::stop_gracefully() const {
    return detail::server_impl::stop_gracefully(impl_);
}

const server::executor_type &server::stop_executor() const noexcept {
    return impl_->strand();
}

boost::asio::ip::tcp::endpoint server::local_endpoint() const {
    return impl_->local_endpoint();
}

server::executor_type server::get_executor() const noexcept {
    return impl_->executor();
}

void server::add_handler(std::string_view name, detail::procedure_handler &&handler) {
    impl_->add_handler(name, std::move(handler));
}

void server::serve_stream(detail::any_stream stream) {
    impl_->serve(std::move(stream));
}

}   // namespace remote
