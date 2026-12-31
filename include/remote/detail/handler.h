#ifndef REMOTE_DETAIL_HANDLER_H
#define REMOTE_DETAIL_HANDLER_H

#include "unique_function.h"
#include "../context.h"
#include "../generator.h"
#include "../procedure.h"

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/awaitable.hpp>
#include <boost/asio/bind_cancellation_slot.hpp>
#include <boost/asio/cancellation_signal.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/use_awaitable.hpp>

#include <msgpack.hpp>

#include <concepts>
#include <cstddef>
#include <functional>
#include <optional>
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

/// Whether a handler that returns Value serves a procedure that returns Result: Value converts
/// to Result, or Result is void, which ignores Value. For a stream, Value is a generator of
/// items that convert to those of the stream.
template<typename Result, typename Value>
struct serves_result : std::bool_constant<std::is_void_v<Result> || std::is_convertible_v<Value, Result>> {};

template<typename T, typename Value>
struct serves_result<stream<T>, Value> : std::false_type {};

template<typename T, typename U>
struct serves_result<stream<T>, generator<U>> : std::bool_constant<std::is_convertible_v<U, T>> {};

template<typename Result, typename Value>
concept returns = serves_result<Result, Value>::value;

/// Holds if Handler can be called with the values and returns the result, or an awaitable of
/// the result.
template<typename Handler, typename Result, typename... Values>
concept callable_for =
        std::invocable<Handler &, Values...>
        && returns<Result, typename awaitable_value<std::invoke_result_t<Handler &, Values...>>::type>;

}   // namespace detail

/// Holds if Handler can serve a procedure with the given result and arguments: it can be called
/// with the arguments, or with a remote::context & followed by the arguments, and it returns the
/// result, or an awaitable of the result. If Result is void, whatever the handler returns is
/// ignored. For a stream<T>, the handler returns a remote::generator of the items.
template<typename Handler, typename Result, typename... Args>
concept handler_for = detail::callable_for<Handler, Result, std::decay_t<Args>...>
                      || detail::callable_for<Handler, Result, context &, std::decay_t<Args>...>;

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
using procedure_handler =
        unique_function<boost::asio::awaitable<msgpack::sbuffer>(context &ctx, const msgpack::object &params)>;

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

/// Adds the handlers of the procedures that every side serves, such as remote::procedures, to
/// the handlers of a side. Called once the side has registered its own: remote::procedures
/// lists them as they are then.
void add_builtin_handlers(handler_table &handlers);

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

/// Calls the handler with the arguments. A handler that cannot serve the call without the
/// context gets it first. The choice is made at compile time, from the handler's signature.
template<typename Result, typename Handler, typename... Values>
decltype(auto) call_handler(Handler &handler, [[maybe_unused]] context &ctx, std::tuple<Values...> &&arguments) {
    if constexpr (callable_for<Handler, Result, Values...>) {
        return std::apply(handler, std::move(arguments));
    } else {
        return std::apply(
                [&handler, &ctx](Values &&...values) -> decltype(auto) {
                    return std::invoke(handler, ctx, std::move(values)...);
                },
                std::move(arguments));
    }
}

/// What the handler returns when it serves a call with the tuple of arguments that the call's
/// params convert to, with or without the context.
template<typename Result, typename Handler, typename Tuple>
using handler_result_of = std::remove_cvref_t<decltype(call_handler<Result>(
        std::declval<Handler &>(), std::declval<context &>(), std::declval<Tuple>()))>;

/// The same, for the procedure's arguments.
template<typename Handler, typename Result, typename... Args>
using handler_result_t = handler_result_of<Result, Handler, std::tuple<std::decay_t<Args>...>>;

}   // namespace detail

/// Holds if Handler can serve the procedure, as handler_for says, and returns the result itself
/// rather than an awaitable of it.
template<typename Handler, typename Result, typename... Args>
concept synchronous_handler_for =
        handler_for<Handler, Result, Args...>
        && !detail::is_awaitable<detail::handler_result_t<Handler, Result, Args...>>::value;

namespace detail {

// `handler` points into a handler_table, which does not change once connections use it and
// outlives every call. `ctx` belongs to the call and outlives the returned awaitable.
template<typename Result, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke(Handler *handler, context *ctx, Tuple arguments) {
    using handler_result = std::remove_cvref_t<decltype(call_handler<Result>(*handler, *ctx, std::move(arguments)))>;
    msgpack::sbuffer packed = value_buffer();
    if constexpr (std::is_void_v<Result>) {
        if constexpr (is_awaitable<handler_result>::value) {
            co_await call_handler<Result>(*handler, *ctx, std::move(arguments));
        } else {
            call_handler<Result>(*handler, *ctx, std::move(arguments));
        }
        msgpack::pack(packed, msgpack::type::nil_t{});
    } else {
        if constexpr (is_awaitable<handler_result>::value) {
            const Result result = co_await call_handler<Result>(*handler, *ctx, std::move(arguments));
            msgpack::pack(packed, result);
        } else {
            const Result result = call_handler<Result>(*handler, *ctx, std::move(arguments));
            msgpack::pack(packed, result);
        }
    }
    co_return packed;
}

/// For a call of a stream procedure: waits until the caller has room for another item, and the
/// items that wait to be written leave room in the stream window of this side, and takes the
/// caller's room. Throws boost::system::system_error with boost::asio::error::operation_aborted
/// once the call is cancelled. Defined with the session.
boost::asio::awaitable<void> wait_for_credit(context *ctx);

/// For a call of a stream procedure: sends an item, serialized. The item counts as waiting to
/// be written until the connection has written it.
void send_item(context *ctx, msgpack::sbuffer item);

template<typename T, typename U>
msgpack::sbuffer pack_item(const U &item) {
    msgpack::sbuffer packed = value_buffer();
    if constexpr (std::is_same_v<U, T>) {
        msgpack::pack(packed, item);
    } else {
        const T value = item;
        msgpack::pack(packed, value);
    }
    return packed;
}

// The result of a call of a stream procedure, which ends the stream.
inline msgpack::sbuffer end_of_stream() {
    msgpack::sbuffer packed = value_buffer();
    msgpack::pack(packed, msgpack::type::nil_t{});
    return packed;
}

// Sends each item that the generator yields, as soon as wait_for_credit() lets it. The
// generator produces an item before the stream waits, so that the stream ends, or fails, as
// soon as it can.
template<typename T, typename U>
boost::asio::awaitable<msgpack::sbuffer> send_items(context *ctx, generator<U> items) {
    for (;;) {
        std::optional<U> item = items.next();
        if (!item) {
            break;
        }
        msgpack::sbuffer packed = pack_item<T>(*item);
        co_await wait_for_credit(ctx);
        send_item(ctx, std::move(packed));
    }
    co_return end_of_stream();
}

// Like invoke(), for a stream procedure. A notification has nobody to send the items to, so
// the handler does not run.
template<typename T, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke_stream(Handler *handler, context *ctx, Tuple arguments) {
    using handler_result = handler_result_of<stream<T>, Handler, Tuple>;
    if (ctx->is_notification()) {
        co_return msgpack::sbuffer{0};   // nobody receives it
    }
    // The generator may refer to the arguments, which live in this frame until it is done.
    if constexpr (is_awaitable<handler_result>::value) {
        co_return co_await send_items<T>(ctx, co_await call_handler<stream<T>>(*handler, *ctx, std::move(arguments)));
    } else {
        co_return co_await send_items<T>(ctx, call_handler<stream<T>>(*handler, *ctx, std::move(arguments)));
    }
}

// Like invoke(), for a synchronous handler that runs on another executor. co_spawn hands
// invoke() to that executor, and when it is done, resumes this coroutine on its own executor, the
// strand, with the result or the exception. The call's cancellation slot is not passed on: a
// synchronous handler cannot be interrupted anyway, and the slot would be signalled on the strand
// while the handler runs elsewhere. The handler can poll context::cancelled() instead.
template<typename Result, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke_on(boost::asio::any_io_executor executor, Handler *handler,
                                                   context *ctx, Tuple arguments) {
    co_return co_await boost::asio::co_spawn(
            executor, invoke<Result>(handler, ctx, std::move(arguments)),
            boost::asio::bind_cancellation_slot(boost::asio::cancellation_slot{}, boost::asio::use_awaitable));
}

// Calls the handler on the executor that runs this coroutine. The arguments stay where they
// are, since the generator that the handler returns may refer to them.
template<typename Result, typename Handler, typename Tuple>
boost::asio::awaitable<handler_result_of<Result, Handler, Tuple>> call_here(Handler *handler, context *ctx,
                                                                           Tuple *arguments) {
    co_return call_handler<Result>(*handler, *ctx, std::move(*arguments));
}

template<typename U>
boost::asio::awaitable<std::optional<U>> next_here(generator<U> *items) {
    co_return items->next();
}

// Like invoke_stream(), for a synchronous handler that runs on another executor: the handler
// and the steps of its generator run there, while the stream waits for room and sends the
// items on the strand. The generator is destroyed on the strand, when this coroutine ends.
template<typename T, typename Handler, typename Tuple>
boost::asio::awaitable<msgpack::sbuffer> invoke_stream_on(boost::asio::any_io_executor executor, Handler *handler,
                                                          context *ctx, Tuple arguments) {
    if (ctx->is_notification()) {
        co_return msgpack::sbuffer{0};   // nobody receives it
    }
    // As in invoke_on(), without the call's cancellation slot.
    const auto there =
            boost::asio::bind_cancellation_slot(boost::asio::cancellation_slot{}, boost::asio::use_awaitable);
    auto items = co_await boost::asio::co_spawn(executor, call_here<stream<T>>(handler, ctx, &arguments), there);
    for (;;) {
        auto item = co_await boost::asio::co_spawn(executor, next_here(&items), there);
        if (!item) {
            break;
        }
        msgpack::sbuffer packed = pack_item<T>(*item);
        co_await wait_for_credit(ctx);
        send_item(ctx, std::move(packed));
    }
    co_return end_of_stream();
}

/// Wraps the handler of a procedure with the given result and arguments for a handler_table.
template<typename Result, typename... Args, typename Handler>
procedure_handler make_handler(Handler handler) {
    using arguments = std::tuple<std::decay_t<Args>...>;
    return [handler = std::move(handler)](context &ctx, const msgpack::object &params) mutable {
        // Arguments are converted eagerly so that conversion errors are reported as
        // invalid_arguments before the handler runs.
        if constexpr (is_stream<Result>::value) {
            return invoke_stream<typename stream_value<Result>::type>(&handler, &ctx,
                                                                      convert_arguments<arguments>(params));
        } else {
            return invoke<Result>(&handler, &ctx, convert_arguments<arguments>(params));
        }
    };
}

/// Wraps a synchronous handler that runs on the given executor for a handler_table. The
/// arguments are still converted on the strand of the connection.
template<typename Result, typename... Args, typename Handler>
procedure_handler make_handler_on(boost::asio::any_io_executor executor, Handler handler) {
    using arguments = std::tuple<std::decay_t<Args>...>;
    return [executor = std::move(executor), handler = std::move(handler)](context &ctx,
                                                                          const msgpack::object &params) mutable {
        if constexpr (is_stream<Result>::value) {
            return invoke_stream_on<typename stream_value<Result>::type>(executor, &handler, &ctx,
                                                                         convert_arguments<arguments>(params));
        } else {
            return invoke_on<Result>(executor, &handler, &ctx, convert_arguments<arguments>(params));
        }
    };
}

}   // namespace detail

}   // namespace remote

#endif //REMOTE_DETAIL_HANDLER_H
