#ifndef REMOTE_DETAIL_BUFFERS_H
#define REMOTE_DETAIL_BUFFERS_H

#include <boost/asio/buffer.hpp>

#include <array>
#include <cstddef>

namespace remote::detail {

/// Up to `Capacity` buffers to write, held by value. A write_some may write fewer bytes than it
/// was given, so dropping the buffers beyond the capacity is allowed.
template<std::size_t Capacity>
class basic_buffer_list {
public:
    static constexpr std::size_t capacity = Capacity;

    template<typename ConstBufferSequence>
    explicit basic_buffer_list(const ConstBufferSequence &buffers) {
        for (auto it = boost::asio::buffer_sequence_begin(buffers);
             it != boost::asio::buffer_sequence_end(buffers) && size_ < capacity; ++it) {
            const boost::asio::const_buffer buffer{*it};
            if (buffer.size() != 0) {
                buffers_[size_++] = buffer;   // NOLINT(cppcoreguidelines-pro-bounds-constant-array-index): size_ < capacity
            }
        }
    }

    const boost::asio::const_buffer *begin() const noexcept { return buffers_.data(); }

    const boost::asio::const_buffer *end() const noexcept { return buffers_.data() + size_; }

    std::size_t size() const noexcept { return size_; }

private:
    std::array<boost::asio::const_buffer, capacity> buffers_{};
    std::size_t size_ = 0;
};

/// As many buffers as Asio's async_write passes to one write_some, so that a gathering write of
/// many messages takes as few system calls through any_stream as on a bare socket.
using buffer_list = basic_buffer_list<64>;

/// Few enough buffers that an operation holding them stays within the memory blocks that Asio
/// recycles from one operation to the next, about 1 KiB. Writes of a few messages then do not
/// allocate; an operation with a buffer_list does, but writes many messages at once.
using small_buffer_list = basic_buffer_list<8>;

template<typename MutableBufferSequence>
boost::asio::mutable_buffer first_buffer(const MutableBufferSequence &buffers) {
    const auto begin = boost::asio::buffer_sequence_begin(buffers);
    if (begin == boost::asio::buffer_sequence_end(buffers)) {
        return {};
    }
    return boost::asio::mutable_buffer{*begin};
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_BUFFERS_H
