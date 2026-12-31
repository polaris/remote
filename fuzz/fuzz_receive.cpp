// libFuzzer harness for connection::receive(), and for parse_message() on the messages that it
// receives: the bytes reach a connection through an in-memory pipe, as they would through a
// socket, and the connection applies its limits to them.
//
// The first two bytes of the input set the scene. The first sets how many bytes the pipe holds,
// 1 to 256: a read gets no more than that, so the unpacker sees messages cut at every point. The
// second picks the limits of the connection, small ones that inputs of a few bytes reach, or
// the defaults.
//
// receive() promises to throw boost::system::system_error with error::protocol_error or
// error::message_too_large for bytes that are not a stream of messages within the limits, and
// the end of the input ends the stream with boost::asio::error::eof. Any other exception is a
// finding, as is what AddressSanitizer and UndefinedBehaviorSanitizer find. So is a message of
// a few bytes that makes the connection reserve gigabytes: libFuzzer reports an allocation
// beyond its -malloc_limit_mb.

#include <remote/detail/any_stream.h>
#include <remote/detail/connection.h>
#include <remote/detail/protocol.h>
#include <remote/error.h>
#include <remote/options.h>
#include <remote/pipe.h>

#include <boost/asio/awaitable.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/deferred.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/write.hpp>
#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <memory>
#include <span>
#include <utility>

namespace {

namespace asio = boost::asio;

remote::options options_from(std::uint8_t byte) {
    const remote::options defaults;
    const std::array<std::size_t, 4> message_sizes{16, 256, 4096, defaults.max_message_size};
    const std::array<std::size_t, 4> element_counts{4, 16, 256, defaults.max_elements};
    const unsigned bits = byte;
    remote::options opts;
    opts.max_message_size = message_sizes.at(bits & 3U);
    opts.max_elements = element_counts.at((bits >> 2U) & 3U);
    return opts;
}

// Writes the bytes, then closes the pipe, so that the connection reads eof after them.
asio::awaitable<void> write_all(remote::pipe_stream end, std::span<const std::uint8_t> bytes) {
    co_await asio::async_write(end, asio::buffer(bytes.data(), bytes.size()), asio::deferred);
    end.close();
}

// Receives messages and parses them, until the connection fails, as a session does.
asio::awaitable<void> receive_all(std::shared_ptr<remote::detail::connection> conn) {
    for (;;) {
        const msgpack::object_handle handle = co_await conn->receive();
        static_cast<void>(remote::detail::parse_message(handle.get()));
    }
}

bool expected(const std::exception_ptr &ex) {
    try {
        std::rethrow_exception(ex);
    } catch (const boost::system::system_error &error) {
        return error.code() == remote::error::protocol_error || error.code() == remote::error::message_too_large
               || error.code() == asio::error::eof;
    } catch (...) {
        return false;
    }
}

}   // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
    if (size < 2) {
        return 0;
    }
    const std::span<const std::uint8_t> input{data, size};
    asio::io_context io;
    auto [ours, theirs] = remote::make_pipe(io.get_executor(), std::size_t{input[0]} + 1);
    const auto conn = std::make_shared<remote::detail::connection>(remote::detail::any_stream{std::move(ours)},
                                                                   io.get_executor(), options_from(input[1]));
    // Fails with broken_pipe if the connection closes its end first: then it reads no more.
    asio::co_spawn(io, write_all(std::move(theirs), input.subspan(2)), [](const std::exception_ptr & /*ex*/) {});
    asio::co_spawn(io, receive_all(conn), [conn](const std::exception_ptr &ex) {
        // receive_all() ends only with an exception. An unexpected one escapes io.run(), and
        // libFuzzer reports the crash, with the input that caused it.
        if (ex && !expected(ex)) {
            std::rethrow_exception(ex);
        }
        // Lets the writer finish, which may wait for room that the connection no longer makes.
        conn->close();
    });
    io.run();
    return 0;
}
