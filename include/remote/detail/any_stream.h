#ifndef REMOTE_DETAIL_ANY_STREAM_H
#define REMOTE_DETAIL_ANY_STREAM_H

#include "buffers.h"
#include "../transport.h"

#include <boost/asio/any_completion_handler.hpp>
#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/append.hpp>
#include <boost/asio/associated_immediate_executor.hpp>
#include <boost/asio/associator.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/dispatch.hpp>
#include <boost/asio/handler_continuation_hook.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/system/errc.hpp>
#include <boost/system/error_code.hpp>
#include <boost/system/system_error.hpp>

#include <concepts>
#include <cstddef>
#include <exception>
#include <memory>
#include <new>
#include <optional>
#include <type_traits>
#include <utility>

namespace remote::detail {

/// The error code that an exception stands for when it ends an operation or a connection: the
/// code of a boost::system::system_error, errc::not_enough_memory for std::bad_alloc, and
/// errc::io_error for anything else, which only a stream of one's own throws when an operation
/// is started.
inline boost::system::error_code error_code_for(const std::exception_ptr &ex) noexcept {
    try {
        std::rethrow_exception(ex);
    } catch (const boost::system::system_error &error) {
        return error.code();
    } catch (const std::bad_alloc &) {
        return make_error_code(boost::system::errc::not_enough_memory);
    } catch (...) {
        return make_error_code(boost::system::errc::io_error);
    }
}

/// A completion handler that tells whether the operation it is given to has taken it: its first
/// move sets taken. An operation takes its handler once it has allocated what it needs, so if
/// starting the operation throws before then, the handler is still here to be completed.
template<typename Handler>
class watched_handler {
public:
    watched_handler(Handler handler, bool &taken)
            : handler_{std::move(handler)}
            , taken_{&taken} {
    }

    watched_handler(watched_handler &&other) noexcept(std::is_nothrow_move_constructible_v<Handler>)
            : handler_{std::move(other.handler_)} {
        if (other.taken_ != nullptr) {
            *std::exchange(other.taken_, nullptr) = true;
        }
    }

    watched_handler(const watched_handler &) = delete;
    watched_handler &operator=(const watched_handler &) = delete;
    watched_handler &operator=(watched_handler &&) = delete;
    ~watched_handler() = default;

    template<typename... Args>
    void operator()(Args &&...args) {
        std::move(handler_)(std::forward<Args>(args)...);
    }

    Handler &handler() noexcept { return handler_; }
    const Handler &handler() const noexcept { return handler_; }

private:
    Handler handler_;
    bool *taken_ = nullptr;   // only until the first move
};

/// A watched handler continues what the handler inside continues, as Asio's own wrappers of
/// handlers do: a socket then queues the completion of a composed operation's next step without a
/// lock.
template<typename Handler>
bool asio_handler_is_continuation(watched_handler<Handler> *watched) {
    using boost::asio::asio_handler_is_continuation;
    // NOLINTNEXTLINE(cppcoreguidelines-pro-type-vararg): Asio's default for a handler without a hook
    return asio_handler_is_continuation(std::addressof(watched->handler()));
}

/// Completes handler with the error code for ex and no bytes, as if the stream had failed the
/// operation that the exception kept from starting. Like any operation that completes right
/// away, it goes through the handler's immediate executor, by default the I/O executor that
/// never blocks, so that the handler does not run inside the function that started the
/// operation.
template<typename Handler>
void complete_with(Handler handler, const std::exception_ptr &ex, const boost::asio::any_io_executor &io_executor) {
    const auto immediate = boost::asio::get_associated_immediate_executor(handler, io_executor);
    boost::asio::dispatch(immediate, boost::asio::append(std::move(handler), error_code_for(ex), std::size_t{0}));
}

}   // namespace remote::detail

// The operation that takes a watched handler sees what the handler inside is associated with:
// its executor, allocator, cancellation slot and immediate executor.
template<template<typename, typename> class Associator, typename Handler, typename DefaultCandidate>
struct boost::asio::associator<Associator, remote::detail::watched_handler<Handler>, DefaultCandidate>
        : Associator<Handler, DefaultCandidate> {
    using typename Associator<Handler, DefaultCandidate>::type;

    static type get(const remote::detail::watched_handler<Handler> &h) noexcept {
        return Associator<Handler, DefaultCandidate>::get(h.handler());
    }

    static auto get(const remote::detail::watched_handler<Handler> &h, const DefaultCandidate &c) noexcept
            -> decltype(Associator<Handler, DefaultCandidate>::get(h.handler(), c)) {
        return Associator<Handler, DefaultCandidate>::get(h.handler(), c);
    }
};

namespace remote::detail {

/// Any stream that satisfies async_stream, behind one type.
///
/// A TCP socket is held as it is. Any other stream is type-erased at run time, so that the
/// connection code that reads and writes it is compiled once, in the library, instead of in
/// every program for every type of stream. Type erasure costs an indirect call and a
/// type-erased completion handler, with a type-erased executor, for each read and write: about
/// five percent of the throughput of small calls, which TCP, the common case, does not pay.
///
/// An operation that throws when it is started, std::bad_alloc for example, completes with the
/// error code for the exception instead, like an operation that fails.
class any_stream {
public:
    using executor_type = boost::asio::any_io_executor;

    // The first constraint excludes any_stream itself before async_stream is checked: checking
    // whether any_stream is move-constructible would consider this constructor again.
    template<typename Stream>
        requires(!std::same_as<std::remove_cvref_t<Stream>, any_stream>) && async_stream<Stream>
    explicit any_stream(Stream stream) {
        if constexpr (std::same_as<Stream, boost::asio::ip::tcp::socket>) {
            tcp_.emplace(std::move(stream));
        } else {
            impl_ = std::make_unique<model<Stream>>(std::move(stream));
        }
    }

    executor_type get_executor() const noexcept {
        if (tcp_) {
            return const_cast<boost::asio::ip::tcp::socket &>(*tcp_).get_executor();   // NOLINT(cppcoreguidelines-pro-type-const-cast): the socket lacks a const overload
        }
        return impl_->get_executor();
    }

    template<typename MutableBufferSequence, typename Token>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {   // NOLINT(cppcoreguidelines-missing-std-forward): async_initiate takes the token as an lvalue
        return boost::asio::async_initiate<Token, void(boost::system::error_code, std::size_t)>(
                [this](auto handler, boost::asio::mutable_buffer buffer) {
                    start(std::move(handler), [this, buffer](auto &watched) {
                        if (tcp_) {
                            tcp_->async_read_some(buffer, std::move(watched));
                        } else {
                            impl_->async_read_some(buffer, std::move(watched));
                        }
                    });
                },
                token, first_buffer(buffers));
    }

    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {   // NOLINT(cppcoreguidelines-missing-std-forward): async_initiate takes the token as an lvalue
        return boost::asio::async_initiate<Token, void(boost::system::error_code, std::size_t)>(
                [this](auto handler, const ConstBufferSequence &sequence) {
                    start(std::move(handler), [this, &sequence](auto &watched) {
                        if (tcp_) {
                            tcp_->async_write_some(sequence, std::move(watched));
                        } else {
                            const buffer_list list{sequence};
                            impl_->async_write_some(list, std::move(watched));
                        }
                    });
                },
                token, buffers);
    }

    void close() noexcept {
        if (tcp_) {
            close_stream(*tcp_);
        } else {
            impl_->close();
        }
    }

private:
    using handler_type = boost::asio::any_completion_handler<void(boost::system::error_code, std::size_t)>;

    // Starts an operation of the stream with handler, which start_operation gets as a
    // watched_handler. If starting the operation throws before it took the handler, the operation
    // completes with the error code for the exception instead. The exception must not get out:
    // Asio starts the operation that a coroutine awaits once the coroutine has suspended,
    // outside its body, so the exception would leave the io_context's run(), and the coroutine
    // would never resume.
    template<typename Handler, typename Start>
    void start(Handler handler, Start start_operation) {
        bool taken = false;
        watched_handler<Handler> watched{std::move(handler), taken};
        try {
            start_operation(watched);
        } catch (...) {
            if (taken) {
                throw;   // nothing is left here to complete
            }
            complete_with(std::move(watched.handler()), std::current_exception(), get_executor());
        }
    }

    struct base {
        base() = default;
        base(const base &) = delete;
        base &operator=(const base &) = delete;
        base(base &&) = delete;
        base &operator=(base &&) = delete;
        virtual ~base() = default;

        virtual executor_type get_executor() const noexcept = 0;
        virtual void async_read_some(boost::asio::mutable_buffer buffer, handler_type handler) = 0;
        virtual void async_write_some(const buffer_list &buffers, handler_type handler) = 0;
        virtual void close() noexcept = 0;
    };

    // By the time a stream of one's own is called, the watched handler sits in a type-erased
    // one, so the model looks whether the stream took that one before it threw.
    template<typename Stream>
    struct model final : base {
        explicit model(Stream s)
                : stream{std::move(s)} {
        }

        executor_type get_executor() const noexcept override {
            return const_cast<Stream &>(stream).get_executor();   // NOLINT(cppcoreguidelines-pro-type-const-cast): some streams lack a const overload
        }

        void async_read_some(boost::asio::mutable_buffer buffer, handler_type handler) override {
            try {
                stream.async_read_some(buffer, std::move(handler));
            } catch (...) {
                if (!handler) {
                    throw;   // the stream took the handler, so nothing is left here to complete
                }
                complete_with(std::move(handler), std::current_exception(), get_executor());
            }
        }

        void async_write_some(const buffer_list &buffers, handler_type handler) override {
            try {
                if (buffers.size() <= small_buffer_list::capacity) {
                    stream.async_write_some(small_buffer_list{buffers}, std::move(handler));
                } else {
                    stream.async_write_some(buffers, std::move(handler));
                }
            } catch (...) {
                if (!handler) {
                    throw;   // the stream took the handler, so nothing is left here to complete
                }
                complete_with(std::move(handler), std::current_exception(), get_executor());
            }
        }

        void close() noexcept override {
            close_stream(stream);
        }

        Stream stream;
    };

    std::optional<boost::asio::ip::tcp::socket> tcp_;
    std::unique_ptr<base> impl_;   // if the stream is not a TCP socket
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_ANY_STREAM_H
