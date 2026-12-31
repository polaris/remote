#include <remote/detail/retry.h>

#include <boost/system/system_error.hpp>

#include <algorithm>
#include <functional>
#include <random>
#include <thread>

namespace remote::detail {

namespace {

// The waits need nothing from their randomness but to differ between clients that failed at
// the same time. Seeding from the clock and the thread cannot fail, unlike std::random_device.
// Each thread has a generator of its own, so that no lock is needed.
std::minstd_rand &generator() noexcept {
    thread_local std::minstd_rand engine{static_cast<std::minstd_rand::result_type>(
            static_cast<std::size_t>(std::chrono::steady_clock::now().time_since_epoch().count())
            ^ std::hash<std::thread::id>{}(std::this_thread::get_id()))};
    return engine;
}

}   // namespace

retry_policy::retry_policy(const options &opts) noexcept
        : max_attempts{std::max(opts.max_attempts, std::size_t{1})}
        , delay{std::max(opts.retry_delay, std::chrono::milliseconds::zero())}
        , max_delay{std::max(opts.max_retry_delay, std::chrono::milliseconds::zero())} {
}

std::chrono::milliseconds retry_policy::wait_after(std::size_t failures) const noexcept {
    std::chrono::milliseconds wait = std::min(delay, max_delay);
    for (std::size_t i = 1; i < failures && wait < max_delay; ++i) {
        // Compared before doubling, so that doubling cannot overflow.
        wait = wait > max_delay / 2 ? max_delay : wait * 2;
    }
    if (wait <= std::chrono::milliseconds::zero()) {
        return std::chrono::milliseconds::zero();
    }
    std::uniform_int_distribution<std::chrono::milliseconds::rep> shortening{0, wait.count() / 2};
    return wait - std::chrono::milliseconds{shortening(generator())};
}

boost::system::error_code error_code_of(const std::exception_ptr &error) noexcept {
    if (!error) {
        return {};
    }
    try {
        std::rethrow_exception(error);
    } catch (const boost::system::system_error &ex) {
        return ex.code();
    } catch (...) {
        return {};
    }
}

}   // namespace remote::detail
