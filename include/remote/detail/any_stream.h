#ifndef REMOTE_DETAIL_ANY_STREAM_H
#define REMOTE_DETAIL_ANY_STREAM_H

#include "buffers.h"
#include "../transport.h"

#include <boost/asio/any_completion_handler.hpp>
#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/system/error_code.hpp>

#include <concepts>
#include <cstddef>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

namespace remote::detail {

/// Any stream that satisfies async_stream, behind one type.
///
/// A TCP socket is held as it is. Any other stream is type-erased at run time, so that the
/// connection code that reads and writes it is compiled once, in the library, instead of in
/// every program for every type of stream. Type erasure costs an indirect call and a
/// type-erased completion handler, with a type-erased executor, for each read and write: about
/// five percent of the throughput of small calls, which TCP, the common case, does not pay.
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
                    if (tcp_) {
                        tcp_->async_read_some(buffer, std::move(handler));
                    } else {
                        impl_->async_read_some(buffer, std::move(handler));
                    }
                },
                token, first_buffer(buffers));
    }

    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {   // NOLINT(cppcoreguidelines-missing-std-forward): async_initiate takes the token as an lvalue
        return boost::asio::async_initiate<Token, void(boost::system::error_code, std::size_t)>(
                [this](auto handler, const ConstBufferSequence &sequence) {
                    if (tcp_) {
                        tcp_->async_write_some(sequence, std::move(handler));
                    } else {
                        impl_->async_write_some(buffer_list{sequence}, std::move(handler));
                    }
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

    template<typename Stream>
    struct model final : base {
        explicit model(Stream s)
                : stream{std::move(s)} {
        }

        executor_type get_executor() const noexcept override {
            return const_cast<Stream &>(stream).get_executor();   // NOLINT(cppcoreguidelines-pro-type-const-cast): some streams lack a const overload
        }

        void async_read_some(boost::asio::mutable_buffer buffer, handler_type handler) override {
            stream.async_read_some(buffer, std::move(handler));
        }

        void async_write_some(const buffer_list &buffers, handler_type handler) override {
            if (buffers.size() <= small_buffer_list::capacity) {
                stream.async_write_some(small_buffer_list{buffers}, std::move(handler));
            } else {
                stream.async_write_some(buffers, std::move(handler));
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
