#ifndef REMOTE_GENERATOR_H
#define REMOTE_GENERATOR_H

#include <concepts>
#include <coroutine>
#include <exception>
#include <optional>
#include <type_traits>
#include <utility>

namespace remote {

/// The coroutine type of a handler that serves a stream. It produces the items with co_yield,
/// and ends the stream with co_return, or by running off its end:
///
///     server.add_procedure(api::count, [](int n) -> remote::generator<int> {
///         for (int i = 0; i < n; ++i) {
///             co_yield i;
///         }
///     });
///
/// A generator is lazy: its body does not run until the first item is asked for, and after
/// each co_yield it waits until the next one is. A connection asks for the next item as soon as
/// it has sent one, and sends it once the reader has room for it. So a generator runs at most
/// one item ahead of what its reader has room for, and a stream ends, or fails, as soon as the
/// body does.
///
/// A generator cannot co_await: its body runs a step at a time, on the strand of its connection
/// or on the executor given to add_procedure, and holds that until it yields. An exception that
/// escapes the body ends the stream with that error. Destroying a generator that has not ended
/// destroys its frame where it waits, at a co_yield, and with it the body's local variables.
///
/// A generator can be moved, but not copied. A moved-from generator yields nothing, like a
/// default-constructed one.
template<typename T>
class generator {
public:
    // The compiler calls the members of the promise on its object, so none of them is static:
    // clang-tidy would flag every generator coroutine for calling a static member through an
    // instance.
    // NOLINTBEGIN(readability-convert-member-functions-to-static)
    class promise_type {
    public:
        generator get_return_object() noexcept {
            return generator{std::coroutine_handle<promise_type>::from_promise(*this)};
        }

        // Lazy: the body does not run until the first item is asked for.
        std::suspend_always initial_suspend() noexcept { return {}; }

        // Suspends at the end as well, so that the frame stays until the generator destroys
        // it, and the handle can tell that the body has ended.
        std::suspend_always final_suspend() noexcept { return {}; }

        // The item is copied or moved right away, so that a temporary, which is destroyed at
        // the end of the co_yield expression, can be yielded as well.
        template<typename U>
            requires std::constructible_from<T, U>
        std::suspend_always yield_value(U &&item) noexcept(std::is_nothrow_constructible_v<T, U>) {
            current_.emplace(std::forward<U>(item));
            return {};
        }

        void return_void() noexcept {}

        void unhandled_exception() noexcept { error_ = std::current_exception(); }

        // A generator cannot co_await anything.
        template<typename U>
        std::suspend_never await_transform(U &&) = delete;

    private:
        friend class generator;

        std::optional<T> current_;
        std::exception_ptr error_;
    };
    // NOLINTEND(readability-convert-member-functions-to-static)

    /// A generator without a body, which yields no items.
    generator() noexcept = default;

    generator(generator &&other) noexcept
            : handle_{std::exchange(other.handle_, nullptr)} {
    }

    generator &operator=(generator &&other) noexcept {
        if (this != &other) {
            if (handle_) {
                handle_.destroy();
            }
            handle_ = std::exchange(other.handle_, nullptr);
        }
        return *this;
    }

    generator(const generator &) = delete;
    generator &operator=(const generator &) = delete;

    ~generator() {
        if (handle_) {
            handle_.destroy();
        }
    }

    /// Runs the body until it yields the next item, and returns that item, or nothing once the
    /// body has ended. Rethrows an exception that escaped the body. Once the body has ended,
    /// it returns nothing.
    std::optional<T> next() {
        if (!handle_ || handle_.done()) {
            return std::nullopt;
        }
        promise_type &promise = handle_.promise();
        promise.current_.reset();
        handle_.resume();
        if (promise.error_) {
            std::rethrow_exception(std::exchange(promise.error_, nullptr));
        }
        if (handle_.done()) {
            return std::nullopt;
        }
        return std::move(promise.current_);
    }

private:
    explicit generator(std::coroutine_handle<promise_type> handle) noexcept
            : handle_{handle} {
    }

    std::coroutine_handle<promise_type> handle_;
};

}   // namespace remote

#endif //REMOTE_GENERATOR_H
