#ifndef REMOTE_OPTIONS_H
#define REMOTE_OPTIONS_H

#include <chrono>
#include <cstddef>

namespace remote {

/// Settings shared by clients and servers.
///
/// A connection whose peer sends a message beyond `max_message_size` or `max_elements` is
/// closed. On a client, the calls pending on it fail with `error::message_too_large`. A server
/// cannot report the error: it closes the connection, and the client's calls fail with a
/// transport error such as `boost::asio::error::eof`.
struct options {
    /// The size of a message in bytes.
    std::size_t max_message_size = std::size_t{64} * 1024 * 1024;

    /// The number of elements in an array, or entries in a map. msgpack allocates storage for
    /// all elements when it reads the header, before they arrive, so this bounds that
    /// allocation. Values below 4, the size of a msgpack-rpc message, are treated as 4.
    std::size_t max_elements = std::size_t{1024} * 1024;

    /// Calls that this side makes, from a client or through a peer, fail with
    /// `error::timed_out` without a response within this time. Zero or negative means no
    /// timeout. The other side may still execute the call.
    std::chrono::milliseconds call_timeout{0};

    /// The number of calls from the other side that one connection handles at a time: requests
    /// until their responses have been written, and notifications until their handlers return.
    /// At the limit, the connection stops reading, so a peer that sends calls faster than it
    /// reads the responses cannot make this side buffer them. While this side waits for
    /// responses of its own, it reads on, so that handlers which call the other side back cannot
    /// deadlock, and refuses the calls beyond the limit: requests fail with
    /// `error::overloaded`, and notifications are dropped. A stream counts as a call until its
    /// end has been written. While a stream waits for the reader to take items, this side reads
    /// on as well, since only then can it learn that the reader has room again. Zero is treated
    /// as 1.
    std::size_t max_in_flight = 1024;

    /// The number of items of a stream that this side has room for, when it reads a stream: the
    /// other side sends that many items ahead of the ones that `stream::async_next()` has
    /// taken, and then waits until this side takes more. Zero is treated as 1.
    std::size_t stream_window = 16;
};

}   // namespace remote

#endif //REMOTE_OPTIONS_H
