#ifndef REMOTE_DETAIL_CONNECTION_H
#define REMOTE_DETAIL_CONNECTION_H

#include "any_stream.h"
#include "protocol.h"
#include "../options.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/system/error_code.hpp>

#include <msgpack.hpp>

#include <cstddef>
#include <exception>
#include <memory>
#include <vector>

namespace remote::detail {

/// The error code that tells why a connection ended because of an exception, which ex holds:
/// the code of a boost::system::system_error, errc::not_enough_memory for std::bad_alloc, and
/// errc::io_error for anything else, which only a stream of one's own throws when an operation
/// is started.
boost::system::error_code error_code_for(const std::exception_ptr &ex) noexcept;

/// A stream of msgpack messages over any connected byte stream.
///
/// Not thread-safe: all member functions must be called on the strand given to the
/// constructor, which need not be the stream's own executor. Writes are queued: while one
/// write is in flight, further messages wait, and then all of them go out together, in one
/// write of many buffers.
class connection : public std::enable_shared_from_this<connection> {
public:
    connection(any_stream stream, boost::asio::any_io_executor strand, const options &opts);

    /// Waits for the next complete message. Throws boost::system::system_error when the
    /// connection fails or the peer violates the protocol. Must be awaited by a coroutine that
    /// runs on the strand.
    boost::asio::awaitable<msgpack::object_handle> receive();

    /// Queues a message for sending. Messages sent on a closed or closing connection are
    /// dropped.
    void send(outgoing_message outgoing);

    /// Closes the connection right away. A write in flight fails, and queued messages are
    /// dropped.
    void close();

    /// Closes the connection once the messages queued so far have been written. Messages sent
    /// from now on are dropped, so that the queue runs empty.
    void close_when_written();

    bool is_open() const noexcept { return open_; }

    /// The error of a write that failed while the connection was open, and so closed it; none
    /// otherwise. A read that waits then fails only because the connection was closed.
    const boost::system::error_code &write_error() const noexcept { return write_error_; }

    const boost::asio::any_io_executor &get_executor() const noexcept { return strand_; }

private:
    void write_queued();

    void written(const boost::system::error_code &ec);

    any_stream stream_;
    const boost::asio::any_io_executor strand_;
    bool open_ = true;
    bool closing_ = false;   // close_when_written() was called
    boost::system::error_code write_error_;

    const std::size_t max_message_size_;
    std::size_t message_size_ = 0;
    msgpack::unpacker unpacker_;

    std::vector<outgoing_message> queue_;     // waiting for the next write
    std::vector<outgoing_message> writing_;   // in the write in flight
    std::vector<boost::asio::const_buffer> buffers_;
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_CONNECTION_H
