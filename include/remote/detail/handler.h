#ifndef REMOTE_DETAIL_HANDLER_H
#define REMOTE_DETAIL_HANDLER_H

#include "unique_function.h"

#include <boost/asio/awaitable.hpp>

#include <msgpack.hpp>

#include <concepts>
#include <cstddef>
#include <functional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <unordered_map>
#include <utility>

namespace remote {

namespace detail {

template<typename T>
struct is_awaitable : std::false_type {};

template<typename T, typename Executor>
struct is_awaitable<boost::asio::awaitable<T, Executor>> : std::true_type {};

template<typename T>
struct awaitable_value {
    using type = T;
};

template<typename T, typename Executor>
struct awaitable_value<boost::asio::awaitable<T, Executor>> {
    using type = T;
};

template<typename Result, typename Value>
concept returns = std::is_void_v<Result> || std::is_convertible_v<Value, Result>;

}   // namespace detail

/// Holds if Handler can serve a procedure with the given result and arguments: it can be called
/// with the arguments, and it returns the result, or an awaitable of the result. If Result is
/// void, whatever the handler returns is ignored.
template<typename Handler, typename Result, typename... Args>
concept handler_for =
        std::invocable<Handler &, std::decay_t<Args>...>
        && detail::returns<Result, typename detail::awaitable_value<
                                           std::invoke_result_t<Handler &, std::decay_t<Args>...>>::type>;

namespace detail {

/// Thrown while converting the arguments of a call; reported to the caller as
/// error::invalid_arguments.
struct invalid_arguments : std::runtime_error {
    using std::runtime_error::runtime_error;
};

/// Converts the params array of a call into the procedure's arguments, then returns an awaitable
/// that runs the handler and yields its serialized result. It holds the handler itself: unlike
/// std::function, it does not require a handler that can be copied, so the handler needs no
/// shared_ptr around it.
using procedure_handler = unique_function<boost::asio::awaitable<msgpack::sbuffer>(const msgpack::object &params)>;

/// Lets a handler_table be searched with the std::string_view that parse_message() yields,
/// without building a std::string for every call.
struct transparent_string_hash {
    using is_transparent = void;

    std::size_t operator()(std::string_view name) const noexcept {
        return std::hash<std::string_view>{}(name);
    }
};

/// The procedures that one side of a connection serves, by name. Filled before the first
/// connection, then shared, unchanged, by every connection of that side.
using handler_table = std::unordered_map<std::string, procedure_handler, transparent_string_hash, std::equal_to<>>;

template<typename Tuple>
Tuple convert_arguments(const msgpack::object &params) {
    constexpr auto arity = std::tuple_size_v<Tuple>;
    if (params.type != msgpack::type::ARRAY || params.via.array.size != arity) {
        throw invalid_arguments{"expected " + std::to_string(arity) + " argument(s)"};
    }
    try {
        return params.as<Tuple>();
    } catch (const msgpack::type_error &) {
        throw invalid_arguments{"argument type mismatch"};
    }
}

// `handler` points into a handler_table, which does not change once connections use it and
// outlives every call.
template<typename Result, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke(Handler *handler, Tuple arguments) {
    using handler_result = decltype(std::apply(*handler, std::move(arguments)));
    msgpack::sbuffer packed;
    if constexpr (std::is_void_v<Result>) {
        if constexpr (is_awaitable<handler_result>::value) {
            co_await std::apply(*handler, std::move(arguments));
        } else {
            std::apply(*handler, std::move(arguments));
        }
        msgpack::pack(packed, msgpack::type::nil_t{});
    } else {
        if constexpr (is_awaitable<handler_result>::value) {
            const Result result = co_await std::apply(*handler, std::move(arguments));
            msgpack::pack(packed, result);
        } else {
            const Result result = std::apply(*handler, std::move(arguments));
            msgpack::pack(packed, result);
        }
    }
    co_return packed;
}

/// Wraps the handler of a procedure with the given result and arguments for a handler_table.
template<typename Result, typename... Args, typename Handler>
procedure_handler make_handler(Handler handler) {
    using arguments = std::tuple<std::decay_t<Args>...>;
    return [handler = std::move(handler)](const msgpack::object &params) mutable {
        // Arguments are converted eagerly so that conversion errors are reported as
        // invalid_arguments before the handler runs.
        return invoke<Result>(&handler, convert_arguments<arguments>(params));
    };
}

}   // namespace detail

}   // namespace remote

#endif //REMOTE_DETAIL_HANDLER_H
