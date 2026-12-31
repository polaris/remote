#ifndef REMOTE_OPTIONS_H
#define REMOTE_OPTIONS_H

#include <chrono>
#include <cstddef>

namespace remote {

/// Settings shared by clients and servers.
///
/// A connection on which the other side sends a message beyond `max_message_size` or
/// `max_elements` is closed. The calls that this side made on it, from a client or through a
/// peer, fail with `error::message_too_large`. The other side is not told why: its connection
/// closes, and its calls fail with a transport error such as `boost::asio::error::eof`.
struct options {
    /// The size of a message in bytes.
    std::size_t max_message_size = std::size_t{64} * 1024 * 1024;

    /// The number of elements in an array, or entries in a map. msgpack allocates storage for
    /// all elements when it reads the header, before they arrive, so this bounds that
    /// allocation. Values below 4, the size of a msgpack-rpc message, are treated as 4.
    std::size_t max_elements = std::size_t{1024} * 1024;

    /// Calls that this side makes, from a client or through a peer, fail with
    /// `error::timed_out` without a response within this time. Zero or negative means no
    /// timeout. The other side may still execute the call. A call that is sent again, as
    /// `max_attempts` allows, has this time for each attempt.
    std::chrono::milliseconds call_timeout{0};

    /// How often a call that this side makes is sent, at most. A call that fails with an error
    /// of `condition::retryable` is sent again if its procedure is `remote::idempotent`, or if
    /// the error is also of `condition::not_executed`, so that the other side did not run the
    /// call. A timeout is not: the other side may have run the call, and only its response was
    /// late. Before a call is sent again, it waits as `retry_delay` describes.
    ///
    /// Cancelled calls are not sent again, nor calls that started before `client::close()`.
    /// Neither are notifications, streams, and calls through a peer: the connection of a peer
    /// does not come back. Zero is treated as 1.
    std::size_t max_attempts = 1;

    /// Whether a client connects again when its connection fails, until the client is closed,
    /// connects elsewhere, or is given a stream. It waits before each attempt, as `retry_delay`
    /// describes. Only a connection made with `client::async_connect()` is made again: to the
    /// same endpoint, or to the same host and service, resolved again. Meanwhile, calls fail
    /// with `error::not_connected`, which `max_attempts` lets them wait out.
    bool reconnect = false;

    /// The wait before a call is sent again for the first time, and before a client connects
    /// again for the first time. Each further wait is twice as long as the one before, up to
    /// `max_retry_delay`. Each wait is shortened by a random part of up to half its length, so
    /// that clients which failed at the same time do not all try again at the same time.
    std::chrono::milliseconds retry_delay{100};

    /// The longest wait between two attempts.
    std::chrono::milliseconds max_retry_delay{std::chrono::seconds{10}};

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

    /// The number of refusals, as `max_in_flight` describes them, that one connection holds
    /// until they have been written. A refusal takes no place among the calls in flight, so
    /// without this limit the other side could make this side buffer refusals without end, by
    /// sending calls and reading nothing. A connection that would have to hold more is closed:
    /// the reader cannot stop, for the reasons that make it read on, and a request left
    /// unanswered would keep its caller waiting. The calls that this side made on the
    /// connection fail with `error::too_many_refusals`. The other side is not told why: its
    /// connection closes, and its calls fail with a transport error such as
    /// `boost::asio::error::eof`. The default leaves room for the refusals of several reads,
    /// so a side that reads its refusals does not reach it. Zero is treated as 1.
    std::size_t max_queued_refusals = 65536;

    /// The number of items of a stream that this side has room for, when it reads a stream: the
    /// other side sends that many items ahead of the ones that `stream::async_next()` has
    /// taken, and then waits until this side takes more. When this side serves a stream, it
    /// also bounds the items that wait to be written: once that many wait, the stream waits
    /// until the connection has written them, whatever room the caller grants. Otherwise a
    /// caller that grants room and reads nothing could make this side queue items without
    /// end. Zero is treated as 1.
    std::size_t stream_window = 16;
};

}   // namespace remote

#endif //REMOTE_OPTIONS_H
