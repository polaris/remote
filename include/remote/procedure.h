#ifndef REMOTE_PROCEDURE_H
#define REMOTE_PROCEDURE_H

#include <msgpack.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <initializer_list>
#include <iterator>
#include <optional>
#include <span>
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

/// Marks a procedure as idempotent: running it twice has the same effect as running it once.
///
///     inline constexpr remote::procedure<"get", std::string(std::string), remote::idempotent> get;
///
/// A call of such a procedure may be sent again when it fails in a way that leaves open whether
/// the other side ran it, such as a timeout; see options::max_attempts.
struct idempotent {};

/// Specialize as std::true_type for an aggregate that msgpack serializes through an adaptor you
/// wrote, instead of through MSGPACK_DEFINE. remote cannot detect such adaptors.
template<typename T>
struct is_msgpack_adapted : std::false_type {};

/// The result of a procedure that sends its results as a stream of items, which the caller
/// reads one at a time while the procedure produces them:
///
///     inline constexpr remote::procedure<"count", remote::stream<int>(int)> count;
///
/// Defined in stream.h.
template<typename T>
class stream;

namespace detail {

/// A buffer to serialize the arguments, the result or an item of a call into. A message holds
/// its buffers until it has been written, and a default msgpack::sbuffer reserves 8 KiB, while
/// most values take a few bytes. The buffer doubles as it grows, so that a larger value takes a
/// few more steps.
inline msgpack::sbuffer value_buffer() {
    constexpr std::size_t initial_size = 64;
    return msgpack::sbuffer{initial_size};
}

template<typename T>
struct is_stream : std::false_type {};

template<typename T>
struct is_stream<stream<T>> : std::true_type {};

template<typename T>
struct stream_value {};

template<typename T>
struct stream_value<stream<T>> {
    using type = T;
};

template<typename T>
concept has_msgpack_members = requires(const T &cvalue, T &value, msgpack::packer<msgpack::sbuffer> &packer,
                                       const msgpack::object &obj) {
    cvalue.msgpack_pack(packer);
    value.msgpack_unpack(obj);
};

template<typename T>
struct is_std_array : std::false_type {};

template<typename T, std::size_t N>
struct is_std_array<std::array<T, N>> : std::true_type {};

// Types that refer to memory they do not own. A result of such a type would refer to the
// response after the client has released it.
template<typename T>
struct is_view : std::false_type {};

template<typename Char, typename Traits>
struct is_view<std::basic_string_view<Char, Traits>> : std::true_type {};

template<typename T, std::size_t Extent>
struct is_view<std::span<T, Extent>> : std::true_type {};

template<>
struct is_view<msgpack::object> : std::true_type {};

template<>
struct is_view<msgpack::type::raw_ref> : std::true_type {};

template<>
struct is_view<msgpack::type::ext_ref> : std::true_type {};

/// Holds if converting From to To narrows, as converting a double to an int does. List
/// initialization rejects narrowing conversions, which the requires-expression detects.
template<typename From, typename To>
concept narrowing = std::is_convertible_v<From, To> && !requires(From &&from) {
    // NOLINTNEXTLINE(cppcoreguidelines-avoid-c-arrays, modernize-avoid-c-arrays)
    std::type_identity_t<std::remove_cvref_t<To>[]>{std::forward<From>(from)};
};

consteval bool unique_names(std::initializer_list<std::string_view> names) {
    for (const auto *it = names.begin(); it != names.end(); ++it) {
        if (std::find(std::next(it), names.end(), *it) != names.end()) {
            return false;
        }
    }
    return true;
}

/// Whether a name belongs to the library: one that starts with "remote.", like that of
/// remote::procedures and those of the messages that cancel calls and carry streams. Nobody
/// else can register a handler under such a name.
constexpr bool reserved_name(std::string_view name) noexcept {
    return name.starts_with("remote.");
}

}   // namespace detail

/// Holds for types that msgpack can serialize, as far as remote can tell.
///
/// msgpack falls back to a type's members msgpack_pack and msgpack_unpack, which MSGPACK_DEFINE
/// declares, when it has no adaptor for the type. That fallback fails in its body, not in its
/// declaration, so a constraint cannot detect every type msgpack rejects. This concept rejects
/// pointers, and aggregates without MSGPACK_DEFINE, which is the usual mistake.
template<typename T>
concept msgpack_serializable =
        std::is_object_v<T> && !std::is_pointer_v<T> && !std::is_array_v<T>
        && (!std::is_aggregate_v<T> || detail::is_std_array<T>::value || detail::has_msgpack_members<T>
            || std::same_as<T, msgpack::type::nil_t> || is_msgpack_adapted<T>::value);

/// Holds for types that a procedure can return, and a stream can carry: serializable types
/// that own their data. Streams are ruled out first: checking whether a stream is serializable
/// would instantiate it, and with it the static_assert on its items.
template<typename T>
concept owning_value = !detail::is_stream<T>::value && msgpack_serializable<T> && !detail::is_view<T>::value;

/// Holds for types that can be the result of a procedure: void, a serializable type that owns
/// its data, or a stream of such a type.
template<typename T>
concept procedure_result = std::is_void_v<T> || owning_value<T>
                           || (detail::is_stream<T>::value && owning_value<typename detail::stream_value<T>::type>);

/// A call of a procedure with its arguments bound and serialized, ready to be sent by a client
/// or a peer.
template<typename Result>
class invocation {
public:
    using result_type = Result;

    invocation(std::string_view method, msgpack::sbuffer params, bool is_idempotent = false) noexcept
            : method_{method}
            , params_{std::move(params)}
            , idempotent_{is_idempotent} {
    }

    // msgpack::sbuffer cannot be copied, so copy its bytes, into a buffer of their size.
    invocation(const invocation &other)
            : method_{other.method_}
            , params_{other.params_.size()}
            , timeout_{other.timeout_}
            , idempotent_{other.idempotent_} {
        params_.write(other.params_.data(), other.params_.size());
    }

    invocation &operator=(const invocation &other) {
        if (this != &other) {
            invocation copy{other};
            *this = std::move(copy);
        }
        return *this;
    }

    invocation(invocation &&) noexcept = default;
    invocation &operator=(invocation &&) noexcept = default;
    ~invocation() = default;

    std::string_view method() const noexcept { return method_; }

    /// The arguments as a serialized msgpack array.
    const msgpack::sbuffer &params() const & noexcept { return params_; }

    /// Takes the arguments out of an invocation that is no longer needed, without copying them.
    msgpack::sbuffer params() && noexcept { return std::move(params_); }

    std::optional<std::chrono::milliseconds> timeout() const noexcept { return timeout_; }

    /// Sets the timeout of the call, instead of the call_timeout of the options. With retries,
    /// it applies to each attempt.
    invocation with_timeout(std::chrono::milliseconds timeout) && {
        timeout_ = timeout;
        return std::move(*this);
    }

    /// Whether the procedure is marked idempotent, so that the call may be sent again after a
    /// failure that leaves open whether the other side ran it.
    bool is_idempotent() const noexcept { return idempotent_; }

private:
    std::string_view method_;
    msgpack::sbuffer params_;
    std::optional<std::chrono::milliseconds> timeout_;
    bool idempotent_ = false;
};

template<fixed_string Name, typename Signature, typename... Properties>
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
///
/// The only property that may follow the signature is remote::idempotent.
template<fixed_string Name, typename Result, typename... Args, typename... Properties>
class procedure<Name, Result(Args...), Properties...> {
    // For a class template, a static_assert with a concept gives the clearest message: the
    // compiler names the type and the requirement it fails.
    static_assert(procedure_result<Result>,
                  "the result must be void, a type msgpack can serialize that owns its data, or a stream "
                  "of such a type");
    static_assert(((!detail::is_stream<std::remove_cvref_t<Args>>::value
                    && msgpack_serializable<std::remove_cvref_t<Args>>)
                   && ...),
                  "every argument must be of a type msgpack can serialize");
    static_assert(sizeof...(Properties) <= 1 && (std::is_same_v<Properties, idempotent> && ...),
                  "the only property of a procedure is remote::idempotent");

public:
    using result_type = Result;

    constexpr std::string_view name() const noexcept { return Name.view(); }

    /// Whether the procedure is marked remote::idempotent.
    constexpr bool is_idempotent() const noexcept { return sizeof...(Properties) != 0; }

    /// Binds arguments to the procedure. The arguments are serialized right away, so they do
    /// not need to outlive the returned invocation.
    invocation<Result> operator()(const Args &... args) const {
        msgpack::sbuffer params = detail::value_buffer();
        msgpack::packer<msgpack::sbuffer> packer{params};
        packer.pack_array(sizeof...(Args));
        (packer.pack(args), ...);
        return {name(), std::move(params), is_idempotent()};
    }

    /// Rejects arguments that would be narrowed, such as `add(1.5, 2)`. For such arguments
    /// this template is a better match than the overload above, which would convert them.
    template<typename... Ts>
        requires(sizeof...(Ts) == sizeof...(Args) && (detail::narrowing<Ts, Args> || ...))
    invocation<Result> operator()(Ts &&...) const = delete;
};

namespace detail {

template<typename T>
struct is_procedure : std::false_type {};

template<fixed_string Name, typename Signature, typename... Properties>
struct is_procedure<procedure<Name, Signature, Properties...>> : std::true_type {};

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
