#ifndef REMOTE_TESTS_FAULTY_STREAMS_H
#define REMOTE_TESTS_FAULTY_STREAMS_H

#include <remote/pipe.h>

#include <boost/system/error_code.hpp>

#include <exception>
#include <type_traits>
#include <utility>

// Streams that fail in the ways that a connection can fail. Each one is built on one end of a
// pipe.

// One end of a pipe whose writes fail, as when a connection breaks in the direction that this
// side sends. They go to a second pipe whose other end is closed. The reads go on waiting, since
// nothing reaches them.
class broken_writes {
public:
    using executor_type = remote::pipe_stream::executor_type;

    broken_writes(remote::pipe_stream end, remote::pipe_stream dead_end)
            : end_{std::move(end)}
            , dead_end_{std::move(dead_end)} {
    }

    executor_type get_executor() const noexcept { return end_.get_executor(); }

    template<typename MutableBufferSequence, typename Token>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {
        return end_.async_read_some(buffers, std::forward<Token>(token));
    }

    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {
        return dead_end_.async_write_some(buffers, std::forward<Token>(token));
    }

    void close(boost::system::error_code &ec) noexcept {
        end_.close(ec);
        dead_end_.close();
    }

private:
    remote::pipe_stream end_;
    remote::pipe_stream dead_end_;
};

// One end of a pipe whose writes, after the first few, throw when they are started:
// std::bad_alloc, as any operation may when memory runs out, or another exception, as only a
// stream of one's own would. Such a write leaves its handler alone, unless takes_handler asks
// for a stream that breaks that rule: it takes the handler and throws all the same.
class throwing_writes {
public:
    using executor_type = remote::pipe_stream::executor_type;

    // NOLINTNEXTLINE(modernize-pass-by-value): libc++'s exception_ptr has no move constructor to use
    throwing_writes(remote::pipe_stream end, int good_writes, const std::exception_ptr &exception,
                    bool takes_handler = false)
            : end_{std::move(end)}
            , good_writes_{good_writes}
            , exception_{exception}
            , takes_handler_{takes_handler} {
    }

    executor_type get_executor() const noexcept { return end_.get_executor(); }

    template<typename MutableBufferSequence, typename Token>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {
        return end_.async_read_some(buffers, std::forward<Token>(token));
    }

    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {
        if (good_writes_ == 0) {
            if (takes_handler_) {
                [[maybe_unused]] const std::decay_t<Token> taken{std::forward<Token>(token)};
            }
            std::rethrow_exception(exception_);
        }
        --good_writes_;
        return end_.async_write_some(buffers, std::forward<Token>(token));
    }

    void close(boost::system::error_code &ec) noexcept { end_.close(ec); }

private:
    remote::pipe_stream end_;
    int good_writes_;
    std::exception_ptr exception_;
    bool takes_handler_;
};

// One end of a pipe whose reads, after the first few, throw when they are started, as the writes
// of throwing_writes do.
class throwing_reads {
public:
    using executor_type = remote::pipe_stream::executor_type;

    // NOLINTNEXTLINE(modernize-pass-by-value): libc++'s exception_ptr has no move constructor to use
    throwing_reads(remote::pipe_stream end, int good_reads, const std::exception_ptr &exception)
            : end_{std::move(end)}
            , good_reads_{good_reads}
            , exception_{exception} {
    }

    executor_type get_executor() const noexcept { return end_.get_executor(); }

    template<typename MutableBufferSequence, typename Token>
    auto async_read_some(const MutableBufferSequence &buffers, Token &&token) {
        if (good_reads_ == 0) {
            std::rethrow_exception(exception_);
        }
        --good_reads_;
        return end_.async_read_some(buffers, std::forward<Token>(token));
    }

    template<typename ConstBufferSequence, typename Token>
    auto async_write_some(const ConstBufferSequence &buffers, Token &&token) {
        return end_.async_write_some(buffers, std::forward<Token>(token));
    }

    void close(boost::system::error_code &ec) noexcept { end_.close(ec); }

private:
    remote::pipe_stream end_;
    int good_reads_;
    std::exception_ptr exception_;
};

#endif //REMOTE_TESTS_FAULTY_STREAMS_H
