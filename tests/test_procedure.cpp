#include <remote/client.h>
#include <remote/generator.h>
#include <remote/procedure.h>
#include <remote/server.h>
#include <remote/stream.h>

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/any_io_executor.hpp>
#include <boost/asio/awaitable.hpp>

#include <array>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

// Most of what this file tests happens at compile time. A requires-expression turns a call that
// does not compile into false, so that static_assert can check that it does not compile.

namespace {

struct without_define {
    int value = 0;
};

struct with_define {
    int value = 0;
    MSGPACK_DEFINE(value)
};

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"echo", std::string(const std::string &)> echo;
inline constexpr remote::procedure<"get", std::optional<std::string>(std::string), remote::idempotent> get;
inline constexpr remote::procedure<"count", remote::stream<int>(int)> count;

// Names that start with "remote." belong to the library.
inline constexpr remote::procedure<"remote.ping", void()> reserved;
inline constexpr remote::procedure<"remote", void()> unreserved;
inline constexpr remote::procedure<"remotely.ping", void()> unreserved_too;

template<typename Procedure, typename... Ts>
concept callable_with = requires(const Procedure &proc, Ts &&... args) { proc(std::forward<Ts>(args)...); };

template<typename Procedure, typename Handler>
concept registrable = requires(remote::server &server, const Procedure &proc, Handler handler) {
    server.add_procedure(proc, std::move(handler));
};

template<typename Procedure, typename Handler>
concept registrable_on_executor = requires(remote::server &server, const Procedure &proc,
                                           const boost::asio::any_io_executor &executor, Handler handler) {
    server.add_procedure(proc, executor, std::move(handler));
};

template<typename Procedure, typename Handler>
concept registrable_on_client = requires(remote::client &client, const Procedure &proc, Handler handler) {
    client.add_procedure(proc, std::move(handler));
};

template<typename Result>
concept openable = requires(remote::client &client, remote::invocation<Result> call) {
    client.open(std::move(call));
};

}   // namespace

// The name is part of the type.
static_assert(add.name() == "add");
static_assert(!std::is_same_v<decltype(add), const remote::procedure<"sub", int(int, int)>>);

// Arguments that convert without narrowing are accepted; narrowing ones are rejected.
static_assert(callable_with<decltype(add), int, int>);
static_assert(callable_with<decltype(add), short, char>);
static_assert(!callable_with<decltype(add), double, int>);
static_assert(!callable_with<decltype(add), int, long long>);
static_assert(!callable_with<decltype(add), int>);
// NOLINTNEXTLINE(cppcoreguidelines-avoid-c-arrays, modernize-avoid-c-arrays): the type of a string literal
static_assert(callable_with<decltype(echo), const char (&)[6]>);
static_assert(callable_with<decltype(echo), std::string>);
static_assert(!callable_with<decltype(echo), std::string_view>);   // std::string's constructor is explicit

// Types msgpack can serialize, as far as the concept can tell.
static_assert(remote::msgpack_serializable<int>);
static_assert(remote::msgpack_serializable<std::string>);
static_assert(remote::msgpack_serializable<std::vector<with_define>>);
static_assert(remote::msgpack_serializable<std::array<int, 3>>);
static_assert(remote::msgpack_serializable<with_define>);
static_assert(!remote::msgpack_serializable<without_define>);
static_assert(!remote::msgpack_serializable<const char *>);
static_assert(!remote::msgpack_serializable<void>);

// Results must own their data: a view would refer to a response the client has released.
static_assert(remote::procedure_result<void>);
static_assert(remote::procedure_result<std::string>);
static_assert(!remote::procedure_result<std::string_view>);
static_assert(!remote::procedure_result<std::span<const int>>);
static_assert(!remote::procedure_result<msgpack::object>);

// Handlers are checked against the signature.
static_assert(remote::handler_for<int (*)(int, int), int, int, int>);
static_assert(remote::handler_for<boost::asio::awaitable<int> (*)(int, int), int, int, int>);
static_assert(remote::handler_for<short (*)(int, int), int, int, int>);           // the result converts
static_assert(!remote::handler_for<std::string (*)(int, int), int, int, int>);    // it does not convert
static_assert(!remote::handler_for<int (*)(int), int, int, int>);                 // wrong arity
static_assert(remote::handler_for<int (*)(const std::string &), void, const std::string &>);  // ignored
// A handler may take the context first, and only first. It is not copied.
static_assert(remote::handler_for<int (*)(remote::context &, int, int), int, int, int>);
static_assert(remote::handler_for<int (*)(const remote::context &, int, int), int, int, int>);
static_assert(remote::handler_for<boost::asio::awaitable<int> (*)(remote::context &, int), int, int>);
static_assert(!remote::handler_for<int (*)(int, remote::context &, int), int, int, int>);
static_assert(!remote::handler_for<int (*)(remote::context, int, int), int, int, int>);
static_assert(!remote::handler_for<std::string (*)(remote::context &, int, int), int, int, int>);
static_assert(registrable<decltype(add), int (*)(int, int)>);
static_assert(!registrable<decltype(add), std::string (*)(int, int)>);

// Only handlers that return the result itself can run on an executor of their own.
static_assert(remote::synchronous_handler_for<int (*)(int, int), int, int, int>);
static_assert(remote::synchronous_handler_for<int (*)(remote::context &, int, int), int, int, int>);
static_assert(remote::synchronous_handler_for<void (*)(), void>);
static_assert(!remote::synchronous_handler_for<boost::asio::awaitable<int> (*)(int, int), int, int, int>);
static_assert(!remote::synchronous_handler_for<boost::asio::awaitable<int> (*)(remote::context &, int), int, int>);
static_assert(!remote::synchronous_handler_for<std::string (*)(int, int), int, int, int>);

// A stream carries values that a procedure could return.
static_assert(remote::procedure_result<remote::stream<int>>);
static_assert(remote::procedure_result<remote::stream<std::vector<with_define>>>);
static_assert(!remote::procedure_result<remote::stream<std::string_view>>);
static_assert(!remote::procedure_result<remote::stream<remote::stream<int>>>);
static_assert(!remote::procedure_result<remote::stream<void>>);
static_assert(callable_with<decltype(count), int>);
static_assert(std::is_same_v<decltype(count(3)), remote::invocation<remote::stream<int>>>);

// The handler of a stream returns a generator of its items, or an awaitable of one.
static_assert(remote::handler_for<remote::generator<int> (*)(int), remote::stream<int>, int>);
static_assert(remote::handler_for<remote::generator<short> (*)(int), remote::stream<int>, int>);  // the items convert
static_assert(remote::handler_for<boost::asio::awaitable<remote::generator<int>> (*)(int), remote::stream<int>, int>);
static_assert(remote::handler_for<remote::generator<int> (*)(remote::context &, int), remote::stream<int>, int>);
static_assert(!remote::handler_for<remote::generator<std::string> (*)(int), remote::stream<int>, int>);  // they do not
static_assert(!remote::handler_for<std::vector<int> (*)(int), remote::stream<int>, int>);
static_assert(!remote::handler_for<int (*)(int), remote::stream<int>, int>);
static_assert(!remote::handler_for<remote::generator<int> (*)(int), std::vector<int>, int>);
static_assert(registrable<decltype(count), remote::generator<int> (*)(int)>);
static_assert(remote::synchronous_handler_for<remote::generator<int> (*)(int), remote::stream<int>, int>);
static_assert(
        !remote::synchronous_handler_for<boost::asio::awaitable<remote::generator<int>> (*)(int), remote::stream<int>, int>);

// A procedure may be marked idempotent. It is registered, called and put into a service like
// any other.
static_assert(get.is_idempotent());
static_assert(!add.is_idempotent());
static_assert(get.name() == "get");
static_assert(callable_with<decltype(get), std::string>);
static_assert(registrable<decltype(get), std::optional<std::string> (*)(std::string)>);

// Only streams are opened.
static_assert(openable<remote::stream<int>>);
static_assert(!openable<int>);
static_assert(!openable<void>);

// Neither a server nor a client registers a handler under a name that belongs to the library.
static_assert(!registrable<decltype(reserved), void (*)()>);
static_assert(!registrable_on_executor<decltype(reserved), void (*)()>);
static_assert(!registrable_on_client<decltype(reserved), void (*)()>);
static_assert(registrable<decltype(unreserved), void (*)()>);
static_assert(registrable<decltype(unreserved_too), void (*)()>);
static_assert(registrable_on_executor<decltype(unreserved), void (*)()>);
static_assert(registrable_on_client<decltype(unreserved), void (*)()>);

// A service rejects duplicate names.
using example_service = remote::service<add, echo, get>;
static_assert(example_service::names.size() == 3);
static_assert(example_service::contains("echo"));
static_assert(!example_service::contains("sub"));
template<auto... Procedures>
concept valid_service = requires { typename remote::service<Procedures...>; };
static_assert(valid_service<add, echo>);
static_assert(!valid_service<add, add>);
static_assert(!valid_service<add, remote::procedure<"add", void()>{}>);

TEST_CASE("invocations carry the serialized arguments", "[procedure]") {
    const auto call = add(2, 3);
    CHECK(call.method() == "add");

    const auto params = msgpack::unpack(call.params().data(), call.params().size());
    CHECK(params.get().as<std::tuple<int, int>>() == std::tuple{2, 3});
}

TEST_CASE("invocations know whether their procedure is idempotent", "[procedure]") {
    CHECK(get("key").is_idempotent());
    CHECK_FALSE(add(1, 2).is_idempotent());
    CHECK(get("key").with_timeout(std::chrono::milliseconds{5}).is_idempotent());

    const auto original = get("key");
    const auto copy = original;   // NOLINT(performance-unnecessary-copy-initialization): tests the copy
    CHECK(copy.is_idempotent());
}

TEST_CASE("invocations can be copied", "[procedure]") {
    const auto original = echo("text").with_timeout(std::chrono::milliseconds{5});
    const auto copy = original;   // NOLINT(performance-unnecessary-copy-initialization): tests the copy
    CHECK(copy.method() == original.method());
    CHECK(copy.timeout() == original.timeout());
    REQUIRE(copy.params().size() == original.params().size());
    CHECK(std::string_view{copy.params().data(), copy.params().size()}
          == std::string_view{original.params().data(), original.params().size()});
    CHECK(copy.params().data() != original.params().data());
}
