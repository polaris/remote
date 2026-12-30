#include <remote/procedure.h>

#include <catch2/catch_test_macros.hpp>

#include <optional>
#include <string>

// Most of what this file tests happens at compile time. A requires-expression turns a call that
// does not compile into false, so that static_assert can check that it does not compile.

namespace {

inline constexpr remote::procedure<"add", int(int, int)> add;
inline constexpr remote::procedure<"echo", std::string(const std::string &)> echo;
inline constexpr remote::procedure<"get", std::optional<std::string>(std::string)> get;

}   // namespace

// The name is part of the type.
static_assert(add.name() == "add");
static_assert(!std::is_same_v<decltype(add), const remote::procedure<"sub", int(int, int)>>);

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
