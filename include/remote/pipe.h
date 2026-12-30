#ifndef REMOTE_PIPE_H
#define REMOTE_PIPE_H

#include "detail/buffers.h"

#include <boost/asio/any_completion_executor.hpp>
#include <boost/asio/any_completion_handler.hpp>
#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/associated_executor.hpp>
#include <boost/asio/async_result.hpp>
#include <boost/asio/execution/outstanding_work.hpp>
#include <boost/asio/prefer.hpp>
#include <boost/system/error_code.hpp>

#include <cstddef>
#include <memory>
#include <utility>

namespace remote {

namespace detail {

class pipe_state;

}   // namespace detail

/// One end of an in-memory byte stream; make_pipe() creates both ends. Bytes written to one end
/// can be read from the other, as with a connected socket, but without the operating system.
/// A pipe satisfies async_stream, so it can connect a client and a server in a test:
///
///     auto [client_end, server_end] = remote::make_pipe(io.get_executor());
///     server.serve(std::move(server_end));
///     client.attach(std::move(client_end));
///
/// Each direction holds up to `capacity` unread bytes; a write waits until the other end has
/// read them, so a slow reader slows down the writer, as with TCP. Closing an end makes reads
/// at the other end fail with boost::asio::error::eof once its unread bytes are read, and writes
/// there fail with boost::asio::error::broken_pipe.
///
/// The two ends may be used from different threads. Each end allows one read and one write at a
/// time, like a socket. Reads and writes support per-operation cancellation. While an operation
/// waits, it counts as outstanding work of its handler's executor, so that io_context::run()
/// does not return.
///
/// Like Asio's own I/O objects, both ends must be destroyed before the execution context of the
/// executor given to make_pipe(). When that context shuts down, the operations that still wait
/// are destroyed without calling their handlers.
class pipe_stream {
public:
    using executor_type = boost::asio::any_io_executor;

    pipe_stream(pipe_stream &&other) noexcept = default;
    pipe_stream &operator=(pipe_stream &&other) noexcept;
    pipe_stream(const pipe_stream &) = delete;
    pipe_stream &operator=(const pipe_stream &) = delete;

    /// Closes this end.
    ~pipe_stream();

    executor_type get_executor() const noexcept { return executor_; }

    /// Reads into the first buffer of the sequence. Completion signature:
    /// void(boost::system::error_code, std::size_t).
    template<typename MutableBufferSequence, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token = {}) {   // NOLINT(cppcoreguidelines-missing-std-forward): async_initiate takes the token as an lvalue
        return boost::asio::async_initiate<Token, void(boost::system::error_code, std::size_t)>(
                [this](auto handler, boost::asio::mutable_buffer buffer) {
                    const handler_executor_type handler_executor = tracked_executor(handler);
                    start_read(buffer, handler_executor, std::move(handler));
                },
                token, detail::first_buffer(buffers));
    }

    /// Writes as many bytes as the other end has room for, at least one. Completion signature:
    /// void(boost::system::error_code, std::size_t).
    template<typename ConstBufferSequence, typename Token = boost::asio::default_completion_token_t<executor_type>>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token = {}) {   // NOLINT(cppcoreguidelines-missing-std-forward): async_initiate takes the token as an lvalue
        return boost::asio::async_initiate<Token, void(boost::system::error_code, std::size_t)>(
                [this](auto handler, const detail::buffer_list &list) {
                    const handler_executor_type handler_executor = tracked_executor(handler);
                    start_write(list, handler_executor, std::move(handler));
                },
                token, detail::buffer_list{buffers});
    }

    /// Closes this end. Its pending operations complete with boost::asio::error::operation_aborted.
    void close(boost::system::error_code &ec) noexcept;

    void close() noexcept;

    bool is_open() const noexcept;

private:
    using handler_type = boost::asio::any_completion_handler<void(boost::system::error_code, std::size_t)>;
    using handler_executor_type = boost::asio::any_completion_executor;

    friend std::pair<pipe_stream, pipe_stream> make_pipe(const executor_type &executor, std::size_t capacity);

    pipe_stream(executor_type executor, std::shared_ptr<detail::pipe_state> state, int side) noexcept;

    // The executor that a handler runs on, its own or else the pipe's, with outstanding work.
    template<typename Handler>
    handler_executor_type tracked_executor(const Handler &handler) const {
        const handler_executor_type executor{boost::asio::get_associated_executor(handler, executor_)};
        return boost::asio::prefer(executor, boost::asio::execution::outstanding_work_t::tracked);
    }

    void start_read(boost::asio::mutable_buffer buffer, const handler_executor_type &handler_executor,
                    handler_type handler);

    void start_write(const detail::buffer_list &buffers, const handler_executor_type &handler_executor,
                     handler_type handler);

    executor_type executor_;
    std::shared_ptr<detail::pipe_state> state_;
    int side_;
};

/// Creates the two ends of an in-memory stream. Completion handlers without an associated
/// executor of their own run on `executor`.
std::pair<pipe_stream, pipe_stream> make_pipe(const boost::asio::any_io_executor &executor,
                                              std::size_t capacity = std::size_t{64} * 1024);

}   // namespace remote

#endif //REMOTE_PIPE_H
