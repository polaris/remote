#ifndef REMOTE_PROCEDURE_H
#define REMOTE_PROCEDURE_H

#include <msgpack.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <initializer_list>
#include <iterator>
#include <optional>
#include <string_view>
#include <type_traits>
#include <utility>

namespace remote {

/// A string that can be a template argument, so that a procedure's name is part of its type:
///
///     inline constexpr remote::procedure<"add", int(int, int)> add;
template<std::size_t N>
struct fixed_string {
    // The constructor is implicit, so that a string literal converts to a template argument.
    // NOLINTNEXTLINE(cppcoreguidelines-avoid-c-arrays, modernize-avoid-c-arrays)
    consteval fixed_string(const char (&str)[N]) noexcept {
        std::ranges::copy(str, std::ranges::begin(value));
    }

    constexpr std::string_view view() const noexcept { return {std::data(value), N - 1}; }

    // Public, because a template argument of class type must have only public members. Holds
    // the terminating null character, too.
    // NOLINTNEXTLINE(cppcoreguidelines-avoid-c-arrays, modernize-avoid-c-arrays, misc-non-private-member-variables-in-classes)
    char value[N]{};
};

namespace detail {

consteval bool unique_names(std::initializer_list<std::string_view> names) {
    for (const auto *it = names.begin(); it != names.end(); ++it) {
        if (std::find(std::next(it), names.end(), *it) != names.end()) {
            return false;
        }
    }
    return true;
}

}   // namespace detail

/// A call of a procedure with its arguments bound and serialized, ready to be sent by a client.
template<typename Result>
class invocation {
public:
    using result_type = Result;

    invocation(std::string_view method, msgpack::sbuffer params) noexcept
            : method_{method}
            , params_{std::move(params)} {
    }

    std::string_view method() const noexcept { return method_; }

    /// The arguments as a serialized msgpack array.
    const msgpack::sbuffer &params() const noexcept { return params_; }

    std::optional<std::chrono::milliseconds> timeout() const noexcept { return timeout_; }

    invocation with_timeout(std::chrono::milliseconds timeout) && {
        timeout_ = timeout;
        return std::move(*this);
    }

private:
    std::string_view method_;
    msgpack::sbuffer params_;
    std::optional<std::chrono::milliseconds> timeout_;
};

template<fixed_string Name, typename Signature>
class procedure;

/// Names a remote procedure and fixes its signature.
///
/// A procedure is declared once, typically in a header shared by client and server:
///
///     inline constexpr remote::procedure<"add", int(int, int)> add;
///
/// The server registers a handler for it, and the client calls it with bound arguments:
///
///     server.add_procedure(add, [](int a, int b) { return a + b; });
///     int sum = co_await client.async_call(add(1, 2));
///
/// Both sides are type-checked against the same declaration at compile time. Argument and
/// result types must be serializable with msgpack. The name is part of the type, so it cannot
/// dangle.
template<fixed_string Name, typename Result, typename... Args>
class procedure<Name, Result(Args...)> {
public:
    using result_type = Result;

    constexpr std::string_view name() const noexcept { return Name.view(); }

    /// Binds arguments to the procedure. The arguments are serialized right away, so they do
    /// not need to outlive the returned invocation.
    invocation<Result> operator()(const Args &... args) const {
        msgpack::sbuffer params;
        msgpack::packer<msgpack::sbuffer> packer{params};
        packer.pack_array(sizeof...(Args));
        (packer.pack(args), ...);
        return {name(), std::move(params)};
    }
};

namespace detail {

template<typename T>
struct is_procedure : std::false_type {};

template<fixed_string Name, typename Signature>
struct is_procedure<procedure<Name, Signature>> : std::true_type {};

}   // namespace detail

/// A set of procedures, typically all procedures of one API. Two procedures with the same name
/// do not compile:
///
///     using kv_service = remote::service<kv::put, kv::get, kv::erase>;
template<auto... Procedures>
    requires(detail::is_procedure<decltype(Procedures)>::value && ...)
            && (detail::unique_names({Procedures.name()...}))
class service {
public:
    static constexpr std::array<std::string_view, sizeof...(Procedures)> names{Procedures.name()...};

    static constexpr bool contains(std::string_view name) noexcept {
        return std::ranges::find(names, name) != names.end();
    }
};

}   // namespace remote

#endif //REMOTE_PROCEDURE_H
