#include <remote/server.h>

#include <remote/error.h>
#include <remote/detail/connection.h>
#include <remote/detail/protocol.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/detached.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/strand.hpp>
#include <boost/system/system_error.hpp>

#include <atomic>
#include <chrono>
#include <cstddef>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <variant>

namespace remote {

namespace detail {

namespace {

// Lets handlers_ be searched with the std::string_view that parse_message() yields, without
// building a std::string for every request.
struct transparent_string_hash {
    using is_transparent = void;

    std::size_t operator()(std::string_view name) const noexcept {
        return std::hash<std::string_view>{}(name);
    }
};

}   // namespace

class server_impl : public std::enable_shared_from_this<server_impl> {
public:
    server_impl(boost::asio::any_io_executor executor, const options &opts)
            : executor_{std::move(executor)}
            , options_{opts} {
    }

    void listen(const boost::asio::ip::tcp::endpoint &endpoint) {
        auto &acceptor = acceptor_.emplace(boost::asio::make_strand(executor_));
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
        if (started_.exchange(true)) {
            throw std::logic_error{"the server has already been started"};
        }
        if (acceptor_) {
            boost::asio::co_spawn(acceptor_->get_executor(), accept(shared_from_this()), boost::asio::detached);
        }
    }

    void serve(any_stream stream) {
        if (!started_) {
            throw std::logic_error{"the server must be started before it serves a stream"};
        }
        add_connection(std::move(stream));
    }

    void stop() {
        if (acceptor_) {
            boost::asio::dispatch(acceptor_->get_executor(), [self = shared_from_this()] {
                boost::system::error_code ignored;
                self->acceptor_->close(ignored);
            });
        }
        const std::scoped_lock lock{mutex_};
        stopped_ = true;
        for (const auto &[ptr, weak_conn] : connections_) {
            if (auto conn = weak_conn.lock()) {
                boost::asio::dispatch(conn->get_executor(), [conn] { conn->close(); });
            }
        }
    }

    const boost::asio::any_io_executor &executor() const noexcept { return executor_; }

    boost::asio::ip::tcp::endpoint local_endpoint() const {
        if (!local_endpoint_) {
            throw std::logic_error{"the server does not listen on a TCP endpoint"};
        }
        return *local_endpoint_;
    }

private:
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
            if (!self->add_connection(any_stream{std::move(socket)})) {
                break;
            }
        }
    }

    // Serves a connection on a strand of its own. Returns false, after closing the stream, if
    // the server has been stopped.
    bool add_connection(any_stream stream) {
        auto conn = std::make_shared<connection>(std::move(stream), boost::asio::make_strand(executor_), options_);
        {
            const std::scoped_lock lock{mutex_};
            if (stopped_) {
                // No operation has been started on the connection, so it can be closed here,
                // off its strand.
                conn->close();
                return false;
            }
            connections_.emplace(conn.get(), conn);
        }
        boost::asio::co_spawn(conn->get_executor(), serve_connection(shared_from_this(), conn), boost::asio::detached);
        return true;
    }

    static boost::asio::awaitable<void> serve_connection(std::shared_ptr<server_impl> self,
                                                         std::shared_ptr<connection> conn) {
        try {
            for (;;) {
                msgpack::object_handle handle = co_await conn->receive();
                message msg = parse_message(handle.get());
                if (auto *req = std::get_if<request>(&msg)) {
                    // Each request runs in its own coroutine, so a handler that waits does not
                    // hold up the requests behind it. Moving the handle moves only the pointer to
                    // its zone, so the views in the request stay valid.
                    boost::asio::co_spawn(conn->get_executor(), handle_request(self, conn, *req, std::move(handle)),
                                          boost::asio::detached);
                } else if (auto *notif = std::get_if<notification>(&msg)) {
                    boost::asio::co_spawn(conn->get_executor(), handle_notification(self, *notif, std::move(handle)),
                                          boost::asio::detached);
                }
                // Responses are ignored: the server never sends requests.
            }
        } catch (...) {  // NOLINT(bugprone-empty-catch): ending the loop is the handling
            // The peer disconnected or violated the protocol.
        }
        conn->close();
        const std::scoped_lock lock{self->mutex_};
        self->connections_.erase(conn.get());
    }

    // `handle` owns the memory that `req.params` refers to; it is passed in to keep it alive.
    static boost::asio::awaitable<void> handle_request(std::shared_ptr<server_impl> self,
                                                       std::shared_ptr<connection> conn, request req,
                                                       [[maybe_unused]] msgpack::object_handle handle) {
        outgoing_message response;
        try {
            const auto it = self->handlers_.find(req.method);
            if (it == self->handlers_.end()) {
                response.header = pack_error(req.msgid, error::unknown_procedure,
                                             "unknown procedure '" + std::string{req.method} + "'");
            } else {
                boost::asio::awaitable<msgpack::sbuffer> invocation = it->second(req.params);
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
        conn->send(std::move(response));
    }

    static boost::asio::awaitable<void> handle_notification(std::shared_ptr<server_impl> self, notification notif,
                                                            [[maybe_unused]] msgpack::object_handle handle) {
        try {
            const auto it = self->handlers_.find(notif.method);
            if (it != self->handlers_.end()) {
                co_await it->second(notif.params);
            }
        } catch (...) {  // NOLINT(bugprone-empty-catch): see below
            // Notifications have no response, so there is nobody to report the error to.
        }
    }

    const boost::asio::any_io_executor executor_;
    const options options_;
    std::optional<boost::asio::ip::tcp::acceptor> acceptor_;
    std::optional<boost::asio::ip::tcp::endpoint> local_endpoint_;
    std::atomic<bool> started_{false};

    // Written before start() only, read concurrently afterwards.
    std::unordered_map<std::string, procedure_handler, transparent_string_hash, std::equal_to<>> handlers_;

    std::mutex mutex_;
    bool stopped_ = false;
    std::unordered_map<const connection *, std::weak_ptr<connection>> connections_;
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
