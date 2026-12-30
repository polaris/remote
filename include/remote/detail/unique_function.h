#ifndef REMOTE_DETAIL_UNIQUE_FUNCTION_H
#define REMOTE_DETAIL_UNIQUE_FUNCTION_H

#include <array>
#include <concepts>
#include <cstddef>
#include <functional>
#include <memory>
#include <new>
#include <type_traits>
#include <utility>

namespace remote::detail {

template<typename Signature>
class unique_function;

/// A function wrapper like std::function that can also hold callables that cannot be copied,
/// such as a lambda that owns a std::unique_ptr. It cannot be copied itself.
///
/// A callable of up to three pointers that can be moved without throwing is stored inside the
/// object, so that wrapping it does not allocate; a larger one is allocated on the heap. The
/// condition on moving lets the wrapper's own move constructor be noexcept: moving it moves
/// the stored callable.
///
/// Like std::function, the call operator is const but calls the callable as non-const. C++23
/// adds std::move_only_function, which remote cannot use as a C++20 library.
template<typename R, typename... Args>
class unique_function<R(Args...)> {
    static constexpr std::size_t buffer_size = 3 * sizeof(void *);

    template<typename T>
    static constexpr bool stored_inline = sizeof(T) <= buffer_size && alignof(T) <= alignof(std::max_align_t)
                                          && std::is_nothrow_move_constructible_v<T>;

public:
    unique_function() noexcept = default;

    template<typename F>
        requires(!std::same_as<std::remove_cvref_t<F>, unique_function>)
                && std::is_invocable_r_v<R, std::decay_t<F> &, Args...>
    unique_function(F &&f) {   // NOLINT(google-explicit-constructor, hicpp-explicit-conversions): like std::function
        using T = std::decay_t<F>;
        if constexpr (stored_inline<T>) {
            ::new (storage()) T(std::forward<F>(f));
            vtable_ = &inline_vtable<T>;
        } else {
            ::new (storage()) T *(new T(std::forward<F>(f)));   // NOLINT(cppcoreguidelines-owning-memory): owned by the storage
            vtable_ = &heap_vtable<T>;
        }
    }

    unique_function(unique_function &&other) noexcept
            : vtable_{std::exchange(other.vtable_, nullptr)} {
        if (vtable_ != nullptr) {
            vtable_->move(other.storage(), storage());
        }
    }

    unique_function &operator=(unique_function &&other) noexcept {
        if (this != &other) {
            reset();
            if (other.vtable_ != nullptr) {
                other.vtable_->move(other.storage(), storage());
                vtable_ = std::exchange(other.vtable_, nullptr);
            }
        }
        return *this;
    }

    unique_function(const unique_function &) = delete;
    unique_function &operator=(const unique_function &) = delete;

    ~unique_function() { reset(); }

    explicit operator bool() const noexcept { return vtable_ != nullptr; }

    /// Calls the stored callable. Must not be called on an empty wrapper.
    R operator()(Args... args) const {
        return vtable_->invoke(storage(), std::forward<Args>(args)...);
    }

private:
    // One table of functions per stored type: what a virtual function table would be, without
    // making the callable derive from a base class.
    struct vtable {
        using invoke_function = R (*)(void *storage, Args &&...args);
        using move_function = void (*)(void *from, void *to) noexcept;
        using destroy_function = void (*)(void *storage) noexcept;

        // A constructor rather than designated initializers: MSVC warns (C4268) that the constant
        // tables below, built from designated initializers, are filled with zeros.
        constexpr vtable(invoke_function invoke_fn, move_function move_fn, destroy_function destroy_fn) noexcept
                : invoke{invoke_fn}
                , move{move_fn}
                , destroy{destroy_fn} {
        }

        invoke_function invoke;
        move_function move;   // moves into raw storage and destroys the source
        destroy_function destroy;
    };

    template<typename T>
    static T &object(void *storage) noexcept {
        return *std::launder(static_cast<T *>(storage));
    }

    template<typename T>
    static R call(T &callable, Args &&...args) {
        if constexpr (std::is_void_v<R>) {
            std::invoke(callable, std::forward<Args>(args)...);
        } else {
            return std::invoke(callable, std::forward<Args>(args)...);
        }
    }

    // The functions of the tables are static member functions rather than lambdas: MSVC neither
    // converts lambdas to function pointers in these constant initializers, nor finds the
    // destructor of a template parameter that a lambda names.
    template<typename T>
    struct inline_functions {
        static R invoke(void *storage, Args &&...args) {
            return call(object<T>(storage), std::forward<Args>(args)...);
        }

        static void move(void *from, void *to) noexcept {
            ::new (to) T(std::move(object<T>(from)));
            std::destroy_at(&object<T>(from));
        }

        static void destroy(void *storage) noexcept { std::destroy_at(&object<T>(storage)); }
    };

    template<typename T>
    static constexpr vtable inline_vtable{&inline_functions<T>::invoke, &inline_functions<T>::move,
                                          &inline_functions<T>::destroy};

    // The storage holds a pointer to the callable; moving the wrapper moves only the pointer.
    template<typename T>
    struct heap_functions {
        static R invoke(void *storage, Args &&...args) {
            return call(*object<T *>(storage), std::forward<Args>(args)...);
        }

        static void move(void *from, void *to) noexcept { ::new (to) T *(object<T *>(from)); }

        static void destroy(void *storage) noexcept {
            delete object<T *>(storage);   // NOLINT(cppcoreguidelines-owning-memory): owned by the storage
        }
    };

    template<typename T>
    static constexpr vtable heap_vtable{&heap_functions<T>::invoke, &heap_functions<T>::move,
                                        &heap_functions<T>::destroy};

    void *storage() const noexcept {
        return static_cast<void *>(storage_.data());
    }

    void reset() noexcept {
        if (vtable_ != nullptr) {
            std::exchange(vtable_, nullptr)->destroy(storage());
        }
    }

    // Mutable, because the const call operator calls the callable as non-const.
    alignas(std::max_align_t) mutable std::array<std::byte, buffer_size> storage_{};
    const vtable *vtable_ = nullptr;
};

}   // namespace remote::detail

#endif //REMOTE_DETAIL_UNIQUE_FUNCTION_H
