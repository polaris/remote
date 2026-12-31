#ifndef REMOTE_DETAIL_TCP_H
#define REMOTE_DETAIL_TCP_H

#include <boost/asio/ip/tcp.hpp>
#include <boost/system/error_code.hpp>

namespace remote::detail {

/// Turns off Nagle's algorithm for a connected socket, as the client and the server do for each
/// connection. Requests and responses are small and latency-bound; do not let Nagle's algorithm
/// hold them back. Failure is not fatal: it happens when the peer has already disconnected,
/// which the first read reports.
inline void disable_nagle(boost::asio::ip::tcp::socket &socket) {
    boost::system::error_code ignored;
    socket.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_TCP_H
