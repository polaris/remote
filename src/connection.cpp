#include <remote/detail/connection.h>

#include <remote/error.h>

#include <boost/asio/bind_executor.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/write.hpp>
#include <boost/system/system_error.hpp>

#include <algorithm>
#include <exception>
#include <span>
#include <utility>

namespace remote::detail {

namespace {

constexpr std::size_t read_size = std::size_t{64} * 1024;

// The levels of nested arrays and maps in a message. The message array and a request's params
// array take two of them; the rest is for the arguments and results themselves.
constexpr std::size_t max_depth = 32;

// [type, msgid, method, params] is the largest array that msgpack-rpc itself needs. A smaller
// limit would reject every request and response.
constexpr std::size_t min_elements = 4;

// Decides, for each str, bin and ext value, whether it refers to the read buffer or is copied
// into the zone. A value that refers to the buffer keeps the whole buffer alive for as long as
// its message is, and a server keeps every in-flight request alive until its handler finishes.
// If small values referred to the buffer, a request of a few bytes could pin a 64 KiB buffer.
// Only values at least as large as a read are referenced, so that the pinned buffer is at most
// a small multiple of the value. Smaller values are copied, which is cheap: converting them to
// the handler's argument types copies them again anyway.
//
// Note that msgpack checks the str, bin and ext limits of unpack_limit only for copied values.
// receive() counts the bytes of every message, which bounds referenced values as well.
bool reference_large_payloads(msgpack::type::object_type /*type*/, std::size_t size, void * /*user_data*/) {
    return size >= read_size;
}

// msgpack allocates storage for the elements of an array or map when it reads the header,
// before the elements arrive, so a header of a few bytes could otherwise request gigabytes.
// Each nesting level can do so again: one message can reserve up to about
// max_depth * max_elements * sizeof(msgpack::object_kv).
//
// Every element takes at least one byte and every map entry at least two, so the bounds based
// on max_message_size never reject a message that fits; max_elements tightens them.
msgpack::unpack_limit limits_for(const options &opts) {
    const std::size_t elements = std::max(opts.max_elements, min_elements);
    return {/*array=*/std::min(elements, opts.max_message_size),
            /*map=*/std::min(elements, opts.max_message_size / 2),
            /*str=*/opts.max_message_size,
            /*bin=*/opts.max_message_size,
            /*ext=*/opts.max_message_size,
            /*depth=*/max_depth};
}

}   // namespace

connection::connection(any_stream stream, boost::asio::any_io_executor strand, const options &opts)
        : stream_{std::move(stream)}
        , strand_{std::move(strand)}
        , max_message_size_{opts.max_message_size}
        , unpacker_{&reference_large_payloads, nullptr, MSGPACK_UNPACKER_INIT_BUFFER_SIZE, limits_for(opts)} {
}

boost::asio::awaitable<msgpack::object_handle> connection::receive() {
    msgpack::object_handle handle;
    for (;;) {
        // The unpacker parses incrementally; count the bytes of the current message as they
        // are consumed, whether or not the message is complete yet.
        const std::size_t unparsed_before = unpacker_.nonparsed_size();
        bool complete = false;
        try {
            complete = unpacker_.next(handle);
        } catch (const msgpack::size_overflow &) {
            throw boost::system::system_error{error::message_too_large};
        } catch (const msgpack::unpack_error &ex) {
            throw boost::system::system_error{error::protocol_error, ex.what()};
        }
        message_size_ += unparsed_before - unpacker_.nonparsed_size();
        // While waiting for the payload of a str, bin or ext value, the unpacker consumes only
        // its header and leaves the payload unparsed, so count the buffered bytes as well.
        const std::size_t pending = complete ? 0 : unpacker_.nonparsed_size();
        if (message_size_ + pending > max_message_size_) {
            throw boost::system::system_error{error::message_too_large};
        }
        if (complete) {
            message_size_ = 0;
            co_return handle;
        }
        unpacker_.reserve_buffer(read_size);
        // The read completes on the strand, where the coroutine that awaits it runs.
        const std::size_t bytes_read = co_await stream_.async_read_some(
                boost::asio::buffer(unpacker_.buffer(), unpacker_.buffer_capacity()), boost::asio::deferred);
        unpacker_.buffer_consumed(bytes_read);
    }
}

void connection::send(outgoing_message outgoing) {
    if (!open_ || closing_) {
        return;
    }
    queue_.push_back(std::move(outgoing));
    if (writing_.empty()) {
        write_queued();
    }
}

void connection::write_queued() {
    // Everything queued goes out in one write. The messages stay in writing_ until the write
    // completes: they own the bytes that the buffers point to, and their presence tells send()
    // that a write is in flight.
    writing_.swap(queue_);
    try {
        buffers_.clear();
        for (const auto &queued : writing_) {
            buffers_.emplace_back(queued.header.data(), queued.header.size());
            if (queued.payload.size() != 0) {
                buffers_.emplace_back(queued.payload.data(), queued.payload.size());
            }
            if (queued.shared_payload && queued.shared_payload->size() != 0) {
                buffers_.emplace_back(queued.shared_payload->data(), queued.shared_payload->size());
            }
        }
        // A span, because async_write copies the buffer sequence it is given; buffers_ itself
        // does not change while the write is in flight. The completion runs on the strand,
        // whatever the stream's own executor is.
        boost::asio::async_write(stream_, std::span<const boost::asio::const_buffer>{buffers_},
                                 boost::asio::bind_executor(strand_, [self = shared_from_this()](
                                         const boost::system::error_code &ec, std::size_t /*bytes*/) {
                                     self->written(ec);
                                 }));
    } catch (...) {
        // Out of memory for the buffers, or a stream that took the handler and threw anyway:
        // any_stream turns every other exception into the error that the write completes with.
        // Either way, the write did not start, and nothing refers to the messages. The caller
        // may be a handler's coroutine, which would drop the exception, so the connection ends
        // here, and its reader reports why.
        writing_.clear();
        fail(error_code_for(std::current_exception()));
    }
}

void connection::written(const boost::system::error_code &ec) {
    writing_.clear();
    if (ec) {
        fail(ec);
        return;
    }
    if (!queue_.empty()) {
        write_queued();
    } else if (closing_) {
        close();
    }
}

void connection::fail(const boost::system::error_code &ec) {
    // A write in flight fails, too, when the connection is closed. Only a write that fails on an
    // open connection closes it.
    if (open_) {
        write_error_ = ec;
    }
    queue_.clear();
    close();
}

void connection::close_when_written() {
    closing_ = true;
    // Without a write in flight, nothing is queued either: send() starts a write right away.
    if (writing_.empty()) {
        close();
    }
}

void connection::close() {
    if (std::exchange(open_, false)) {
        // Pending reads and writes complete with an error.
        stream_.close();
    }
}

}   // namespace remote::detail
