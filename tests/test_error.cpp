#include <remote/error.h>

#include <catch2/catch_test_macros.hpp>

#include <format>
#include <string>

TEST_CASE("error codes have readable messages", "[error]") {
    const boost::system::error_code ec = remote::error::unknown_procedure;
    CHECK(ec.category().name() == std::string{"remote"});
    CHECK(ec.message() == "unknown procedure");
}

TEST_CASE("errors can be formatted", "[error]") {
    CHECK(std::format("{}", remote::error::timed_out) == "timed out");
    CHECK(std::format("[{:>12}]", remote::error::timed_out) == "[   timed out]");
    CHECK(std::format("[{:*<11}]", remote::error::not_connected) == "[not connected]");
}
