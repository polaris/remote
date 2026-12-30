#include <remote/pipe.h>

#include <boost/asio/any_completion_executor.hpp>
#include <boost/asio/associated_cancellation_slot.hpp>
#include <boost/asio/bind_executor.hpp>
#include <boost/asio/cancellation_type.hpp>
#include <boost/asio/error.hpp>
#include <boost/asio/execution/context.hpp>
#include <boost/asio/execution_context.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/query.hpp>

#include <algorithm>
#include <cstring>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_set>
#include <vector>

namespace remote {

namespace detail {

namespace {

using handler_type = boost::asio::any_completion_handler<void(boost::system::error_code, std::size_t)>;

using handler_executor_type = boost::asio::any_completion_executor;

// A completion decided while the state was locked, invoked after unlocking it. The executor is
// the handler's own, with outstanding work.
struct completion {
    handler_type handler;
    handler_executor_type executor;
    boost::system::error_code ec;
    std::size_t bytes = 0;
};

completion complete_with(handler_type handler, handler_executor_type executor, boost::system::error_code ec,
                         std::size_t bytes = 0) {
    return {.handler = std::move(handler), .executor = std::move(executor), .ec = ec, .bytes = bytes};
}

// Takes the operation out of a slot that the caller has checked holds one.
template<typename Pending>
Pending take_pending(std::optional<Pending> &slot) {
    if (!slot.has_value()) {
        throw std::logic_error{"no pending operation"};
    }
    Pending pending = std::move(*slot);
    slot.reset();
    return pending;
}

// Invokes a handler on its executor, never inside the function that completed it. post()
// needs an executor that can promise not to run the handler at once, which the handler's
// type-erased executor cannot: the pipe's own executor posts it, and post() then dispatches it
// to the executor it is bound to. The completion keeps that executor's outstanding work until
// the handler has run.
void deliver(const boost::asio::any_io_executor &pipe_executor, completion c) {
    const handler_executor_type executor = c.executor;
    boost::asio::post(pipe_executor, boost::asio::bind_executor(executor, [c = std::move(c)]() mutable {
        // Removes the pipe's cancellation handler from the caller's slot. This runs on the
        // handler's executor, where the caller would emit a cancellation, so the two cannot race.
        boost::asio::get_associated_cancellation_slot(c.handler).clear();
        std::move(c.handler)(c.ec, c.bytes);
    }));
}

// Destroys the operations that wait on the pipes of an execution context when the context shuts
// down, as Asio does with the operations of its own I/O objects. A pipe keeps its waiting
// operations itself, and an operation may own the stream it waits on, as the reader of a
// connection does. Without this service, the two would keep each other alive once the context
// is gone, and leak.
class pipe_service final : public boost::asio::execution_context::service {
public:
    // The key that boost::asio::use_service() finds the service by. Its constructor does not
    // throw, though it is not declared noexcept.
    // NOLINTNEXTLINE(cppcoreguidelines-avoid-non-const-global-variables, bugprone-throwing-static-initialization)
    static inline boost::asio::execution_context::id id;

    explicit pipe_service(boost::asio::execution_context &context)
            : boost::asio::execution_context::service{context} {
    }

    void add(pipe_state &state) {
        const std::scoped_lock lock{mutex_};
        pipes_.insert(&state);
    }

    void remove(pipe_state &state) {
        const std::scoped_lock lock{mutex_};
        pipes_.erase(&state);
    }

private:
    void shutdown() override;

    std::mutex mutex_;
    std::unordered_set<pipe_state *> pipes_;
};

}   // namespace

class pipe_state : public std::enable_shared_from_this<pipe_state> {
public:
    pipe_state(boost::asio::any_io_executor executor, std::size_t capacity)
            : executor_{std::move(executor)}
            , service_{&boost::asio::use_service<pipe_service>(
                      boost::asio::query(executor_, boost::asio::execution::context))}
            , capacity_{std::max<std::size_t>(capacity, 1)} {
        service_->add(*this);
    }

    pipe_state(const pipe_state &) = delete;
    pipe_state &operator=(const pipe_state &) = delete;
    pipe_state(pipe_state &&) = delete;
    pipe_state &operator=(pipe_state &&) = delete;

    ~pipe_state() { service_->remove(*this); }

    void read(int side, const handler_executor_type &executor, boost::asio::mutable_buffer buffer,
              handler_type handler) {
        std::vector<completion> done;
        {
            const std::scoped_lock lock{mutex_};
            channel &in = incoming(side);
            if (abandoned_) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::operation_aborted));
            } else if (closed(side)) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::bad_descriptor));
            } else if (buffer.size() == 0) {
                done.push_back(complete_with(std::move(handler), executor, {}));
            } else if (!in.bytes.empty()) {
                const std::size_t n = take(in, buffer);
                done.push_back(complete_with(std::move(handler), executor, {}, n));
                fill_waiting_writer(in, done);
            } else if (in.writer_closed) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::eof));
            } else if (in.reader) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::in_progress));
            } else {
                install_cancellation(handler, side, /*reading=*/true);
                in.reader.emplace(pending_read{.buffer = buffer, .handler = std::move(handler), .executor = executor});
            }
        }
        for (auto &c : done) {
            deliver(executor_, std::move(c));
        }
    }

    void write(int side, const handler_executor_type &executor, const buffer_list &buffers,
               handler_type handler) {
        std::vector<completion> done;
        {
            const std::scoped_lock lock{mutex_};
            channel &out = outgoing(side);
            const bool empty = std::ranges::all_of(buffers, [](const boost::asio::const_buffer &b) { return b.size() == 0; });
            if (abandoned_) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::operation_aborted));
            } else if (closed(side)) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::bad_descriptor));
            } else if (out.reader_closed) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::broken_pipe));
            } else if (empty) {
                done.push_back(complete_with(std::move(handler), executor, {}));
            } else if (out.bytes.size() < capacity_) {
                const std::size_t n = put(out, buffers);
                done.push_back(complete_with(std::move(handler), executor, {}, n));
                fill_waiting_reader(out, done);
            } else if (out.writer) {
                done.push_back(complete_with(std::move(handler), executor, boost::asio::error::in_progress));
            } else {
                install_cancellation(handler, side, /*reading=*/false);
                out.writer.emplace(pending_write{.buffers = buffers, .handler = std::move(handler), .executor = executor});
            }
        }
        for (auto &c : done) {
            deliver(executor_, std::move(c));
        }
    }

    void close(int side) {
        std::vector<completion> done;
        {
            const std::scoped_lock lock{mutex_};
            if (std::exchange(closed(side), true)) {
                return;
            }
            channel &out = outgoing(side);
            out.writer_closed = true;
            if (out.writer) {
                done.push_back(abort(take_pending(out.writer), boost::asio::error::operation_aborted));
            }
            if (out.reader && out.bytes.empty()) {
                done.push_back(abort(take_pending(out.reader), boost::asio::error::eof));
            }
            channel &in = incoming(side);
            in.reader_closed = true;
            in.bytes.clear();
            if (in.reader) {
                done.push_back(abort(take_pending(in.reader), boost::asio::error::operation_aborted));
            }
            if (in.writer) {
                done.push_back(abort(take_pending(in.writer), boost::asio::error::broken_pipe));
            }
        }
        for (auto &c : done) {
            deliver(executor_, std::move(c));
        }
    }

    bool is_open(int side) {
        const std::scoped_lock lock{mutex_};
        return !closed(side);
    }

    /// The execution context shuts down: destroys the waiting operations without calling their
    /// handlers, which the context could not run anymore, and fails the operations that start
    /// later.
    void abandon() {
        std::optional<pending_read> first_reader;
        std::optional<pending_read> second_reader;
        std::optional<pending_write> first_writer;
        std::optional<pending_write> second_writer;
        {
            const std::scoped_lock lock{mutex_};
            abandoned_ = true;
            first_reader.swap(first_to_second_.reader);
            second_reader.swap(second_to_first_.reader);
            first_writer.swap(first_to_second_.writer);
            second_writer.swap(second_to_first_.writer);
        }
        // Destroyed here, after unlocking: destroying a handler may close an end of this pipe,
        // which locks the state.
    }

private:
    struct pending_read {
        boost::asio::mutable_buffer buffer;
        handler_type handler;
        handler_executor_type executor;
    };

    struct pending_write {
        buffer_list buffers;
        handler_type handler;
        handler_executor_type executor;
    };

    // The bytes flowing from one end to the other.
    struct channel {
        std::string bytes;   // unread
        bool writer_closed = false;
        bool reader_closed = false;
        std::optional<pending_read> reader;
        std::optional<pending_write> writer;
    };

    // The channel that `side` writes to, and the one it reads from.
    channel &outgoing(int side) noexcept { return side == 0 ? first_to_second_ : second_to_first_; }

    channel &incoming(int side) noexcept { return side == 0 ? second_to_first_ : first_to_second_; }

    bool &closed(int side) noexcept { return side == 0 ? first_closed_ : second_closed_; }

    static std::size_t take(channel &ch, boost::asio::mutable_buffer buffer) {
        const std::size_t n = std::min(buffer.size(), ch.bytes.size());
        std::memcpy(buffer.data(), ch.bytes.data(), n);
        ch.bytes.erase(0, n);
        return n;
    }

    std::size_t put(channel &ch, const buffer_list &buffers) const {
        std::size_t total = 0;
        for (const auto &b : buffers) {
            const std::size_t n = std::min(b.size(), capacity_ - ch.bytes.size());
            ch.bytes.append(static_cast<const char *>(b.data()), n);
            total += n;
            if (n < b.size()) {
                break;
            }
        }
        return total;
    }

    // A read made room: let a writer that waits for room continue.
    void fill_waiting_writer(channel &ch, std::vector<completion> &done) const {
        if (ch.writer && ch.bytes.size() < capacity_) {
            pending_write w = take_pending(ch.writer);
            const std::size_t n = put(ch, w.buffers);
            done.push_back(complete_with(std::move(w.handler), w.executor, {}, n));
        }
    }

    // A write added bytes: let a reader that waits for them continue.
    static void fill_waiting_reader(channel &ch, std::vector<completion> &done) {
        if (ch.reader && !ch.bytes.empty()) {
            pending_read r = take_pending(ch.reader);
            const std::size_t n = take(ch, r.buffer);
            done.push_back(complete_with(std::move(r.handler), r.executor, {}, n));
        }
    }

    template<typename Pending>
    static completion abort(Pending pending, boost::system::error_code ec) {
        return complete_with(std::move(pending.handler), std::move(pending.executor), ec);
    }

    // Lets the caller cancel a waiting operation. The cancellation handler may outlive the
    // pipe, so it holds the state weakly.
    void install_cancellation(handler_type &handler, int side, bool reading) {
        auto slot = boost::asio::get_associated_cancellation_slot(handler);
        if (slot.is_connected()) {
            slot.assign([weak = weak_from_this(), side, reading](boost::asio::cancellation_type type) {
                if (type == boost::asio::cancellation_type::none) {
                    return;
                }
                if (auto self = weak.lock()) {
                    self->cancel(side, reading);
                }
            });
        }
    }

    void cancel(int side, bool reading) {
        std::optional<completion> done;
        {
            const std::scoped_lock lock{mutex_};
            if (reading && incoming(side).reader) {
                done = abort(take_pending(incoming(side).reader), boost::asio::error::operation_aborted);
            } else if (!reading && outgoing(side).writer) {
                done = abort(take_pending(outgoing(side).writer), boost::asio::error::operation_aborted);
            }
        }
        if (done) {
            deliver(executor_, std::move(*done));
        }
    }

    const boost::asio::any_io_executor executor_;
    pipe_service *const service_;
    std::mutex mutex_;
    channel first_to_second_;
    channel second_to_first_;
    bool first_closed_ = false;
    bool second_closed_ = false;
    bool abandoned_ = false;
    const std::size_t capacity_;
};

void pipe_service::shutdown() {
    // The pipes are collected first, and abandoned after unlocking: abandoning one may destroy
    // pipes, which then remove themselves.
    std::vector<std::shared_ptr<pipe_state>> pipes;
    {
        const std::scoped_lock lock{mutex_};
        pipes.reserve(pipes_.size());
        for (pipe_state *state : pipes_) {
            // Empty for a pipe whose last owner is destroying it right now.
            if (auto pipe = state->weak_from_this().lock()) {
                pipes.push_back(std::move(pipe));
            }
        }
    }
    for (const auto &pipe : pipes) {
        pipe->abandon();
    }
}

}   // namespace detail

pipe_stream::pipe_stream(executor_type executor, std::shared_ptr<detail::pipe_state> state, int side) noexcept
        : executor_{std::move(executor)}
        , state_{std::move(state)}
        , side_{side} {
}

pipe_stream &pipe_stream::operator=(pipe_stream &&other) noexcept {
    if (this != &other) {
        close();
        executor_ = std::move(other.executor_);
        state_ = std::move(other.state_);
        side_ = other.side_;
    }
    return *this;
}

pipe_stream::~pipe_stream() {
    close();
}

void pipe_stream::close(boost::system::error_code &ec) noexcept {
    ec = {};
    close();
}

void pipe_stream::close() noexcept {
    if (state_) {
        try {
            state_->close(side_);
        } catch (...) {  // NOLINT(bugprone-empty-catch): closing must not throw
            // Only allocating the completions can fail. The pending operations then end
            // when the io_context is destroyed.
        }
    }
}

bool pipe_stream::is_open() const noexcept {
    return state_ && state_->is_open(side_);
}

void pipe_stream::start_read(boost::asio::mutable_buffer buffer, const handler_executor_type &handler_executor,
                             handler_type handler) {
    state_->read(side_, handler_executor, buffer, std::move(handler));
}

void pipe_stream::start_write(const detail::buffer_list &buffers, const handler_executor_type &handler_executor,
                              handler_type handler) {
    state_->write(side_, handler_executor, buffers, std::move(handler));
}

std::pair<pipe_stream, pipe_stream> make_pipe(const boost::asio::any_io_executor &executor, std::size_t capacity) {
    auto state = std::make_shared<detail::pipe_state>(executor, capacity);
    return {pipe_stream{executor, state, 0}, pipe_stream{executor, state, 1}};
}

}   // namespace remote
