#ifndef REMOTE_DETAIL_CONNECTION_H
#define REMOTE_DETAIL_CONNECTION_H

#include "protocol.h"
#include "../options.h"

#include <boost/asio/awaitable.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/ip/tcp.hpp>

#include <msgpack.hpp>

#include <cstddef>
#include <memory>
#include <vector>

namespace remote::detail {

/// A TCP stream of msgpack messages.
///
/// Not thread-safe: all member functions must be called on the socket's executor, which is
/// expected to be a strand. Writes are queued: while one write is in flight, further messages
/// wait, and then all of them go out together, in one write of many buffers.
class connection : public std::enable_shared_from_this<connection> {
public:
    connection(boost::asio::ip::tcp::socket socket, const options &opts);

    /// Waits for the next complete message. Throws boost::system::system_error when the
    /// connection fails or the peer violates the protocol.
    boost::asio::awaitable<msgpack::object_handle> receive();

    /// Queues a message for sending. Messages sent on a closed connection are dropped.
    void send(outgoing_message message);

    void close();

    bool is_open() const { return socket_.is_open(); }

    boost::asio::any_io_executor executor() { return socket_.get_executor(); }

private:
    void write_queued();

    void written(const boost::system::error_code &ec);

    boost::asio::ip::tcp::socket socket_;
    const std::size_t max_message_size_;
    std::size_t message_size_ = 0;
    msgpack::unpacker unpacker_;

    std::vector<outgoing_message> queue_;     // waiting for the next write
    std::vector<outgoing_message> writing_;   // in the write in flight
    std::vector<boost::asio::const_buffer> buffers_;
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_CONNECTION_H
