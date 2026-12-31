#ifndef REMOTE_DETAIL_RETRY_H
#define REMOTE_DETAIL_RETRY_H

#include "../options.h"

#include <boost/system/error_code.hpp>

#include <chrono>
#include <cstddef>
#include <exception>

namespace remote::detail {

/// How often a call may be sent, and how long to wait before an attempt that follows failed
/// ones, whether it sends a call again or connects again: as the options set it.
struct retry_policy {
    std::size_t max_attempts = 1;
    std::chrono::milliseconds delay{0};
    std::chrono::milliseconds max_delay{0};

    /// One attempt only.
    retry_policy() = default;

    explicit retry_policy(const options &opts) noexcept;

    /// The wait before the attempt that follows the given number of failed ones, at least one:
    /// delay for the first failure, twice as long for each further one, up to max_delay, and
    /// then shortened by a random part of up to half.
    std::chrono::milliseconds wait_after(std::size_t failures) const noexcept;
};

/// The error code of an exception, if it is a boost::system::system_error; else none.
boost::system::error_code error_code_of(const std::exception_ptr &error) noexcept;

}   // namespace remote::detail

#endif //REMOTE_DETAIL_RETRY_H
