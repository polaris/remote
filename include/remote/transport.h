#ifndef REMOTE_TRANSPORT_H
#define REMOTE_TRANSPORT_H

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/socket_base.hpp>
#include <boost/system/error_code.hpp>

#include <concepts>

namespace remote {

namespace detail {

template<typename Stream>
concept has_close = requires(Stream &stream, boost::system::error_code &ec) { stream.close(ec); };

template<typename Stream>
concept has_lowest_layer = requires(Stream &stream) { stream.lowest_layer(); };

template<typename Stream>
concept has_next_layer = requires(Stream &stream) { stream.next_layer(); };

/// Closes a stream: a socket directly, a layered stream such as a TLS stream through the
/// socket it is built on. Pending operations complete with an error.
template<typename Stream>
void close_stream(Stream &stream) noexcept {
    boost::system::error_code ignored;
    if constexpr (has_close<Stream>) {
        // A TCP socket sends its FIN at once instead of when the last descriptor is closed.
        if constexpr (requires { stream.shutdown(boost::asio::socket_base::shutdown_both, ignored); }) {
            stream.shutdown(boost::asio::socket_base::shutdown_both, ignored);
        }
        stream.close(ignored);
    } else if constexpr (has_lowest_layer<Stream>) {
        close_stream(stream.lowest_layer());
    } else {
        close_stream(stream.next_layer());
    }
}

}   // namespace detail

/// Holds for a connected byte stream that remote can send messages over: a TCP socket, a TLS
/// stream after its handshake, a Unix domain socket, or one end of a pipe from make_pipe().
///
/// The stream reads and writes as Asio's AsyncReadStream and AsyncWriteStream do, can be
/// moved, and can be closed, by itself or through the socket it is built on.
template<typename Stream>
concept async_stream =
        std::move_constructible<Stream>
        && requires(Stream &stream, boost::asio::mutable_buffer in, boost::asio::const_buffer out) {
               { stream.get_executor() } -> std::convertible_to<boost::asio::any_io_executor>;
               stream.async_read_some(in, boost::asio::deferred);
               stream.async_write_some(out, boost::asio::deferred);
           }
        && (detail::has_close<Stream> || detail::has_lowest_layer<Stream> || detail::has_next_layer<Stream>);

}   // namespace remote

#endif //REMOTE_TRANSPORT_H
