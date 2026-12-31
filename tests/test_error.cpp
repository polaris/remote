#include <remote/error.h>

#include <catch2/catch_test_macros.hpp>

#include <boost/asio/error.hpp>
#include <boost/system/errc.hpp>

#include <format>
#include <string>

using remote::condition;

TEST_CASE("error codes have readable messages", "[error]") {
    const boost::system::error_code ec = remote::error::unknown_procedure;
    CHECK(ec.category().name() == std::string{"remote"});
    CHECK(ec.message() == "unknown procedure");
}

TEST_CASE("errors and conditions can be formatted", "[error]") {
    CHECK(std::format("{}", remote::error::timed_out) == "timed out");
    CHECK(std::format("[{:>12}]", remote::error::timed_out) == "[   timed out]");
    CHECK(std::format("[{:*<11}]", remote::error::not_connected) == "[not connected]");
    CHECK(std::format("{}", condition::not_executed) == "not executed");
}

TEST_CASE("errors with a portable counterpart compare equal to it", "[error]") {
    using boost::system::errc::errc_t;
    const boost::system::error_code timed_out = remote::error::timed_out;
    CHECK(timed_out == errc_t::timed_out);
    CHECK(boost::system::error_code{remote::error::not_connected} == errc_t::not_connected);
    CHECK(boost::system::error_code{remote::error::message_too_large} == errc_t::message_size);
    CHECK(boost::system::error_code{remote::error::protocol_error} == errc_t::protocol_error);
    CHECK(boost::system::error_code{remote::error::procedure_failed} != errc_t::timed_out);
}

TEST_CASE("transient failures are retryable, wherever they come from", "[error]") {
    using remote::error;
    namespace asio_error = boost::asio::error;

    // From remote:
    CHECK(boost::system::error_code{error::not_connected} == condition::retryable);
    CHECK(boost::system::error_code{error::timed_out} == condition::retryable);
    CHECK(boost::system::error_code{error::overloaded} == condition::retryable);
    CHECK(boost::system::error_code{error::shutting_down} == condition::retryable);
    CHECK(boost::system::error_code{error::too_many_refusals} == condition::retryable);
    // From the operating system, which uses different codes on each platform:
    CHECK(boost::system::error_code{asio_error::eof} == condition::retryable);
    CHECK(boost::system::error_code{asio_error::connection_reset} == condition::retryable);
    CHECK(boost::system::error_code{asio_error::broken_pipe} == condition::retryable);
    CHECK(boost::system::error_code{asio_error::connection_refused} == condition::retryable);

    // Errors that recur when the call is sent again:
    CHECK(boost::system::error_code{error::unknown_procedure} != condition::retryable);
    CHECK(boost::system::error_code{error::invalid_arguments} != condition::retryable);
    CHECK(boost::system::error_code{error::procedure_failed} != condition::retryable);
    CHECK(boost::system::error_code{error::message_too_large} != condition::retryable);
    // A cancelled call was cancelled on purpose.
    CHECK(boost::system::error_code{asio_error::operation_aborted} != condition::retryable);
    // No longer reported, so it belongs to no condition.
    CHECK(boost::system::error_code{error::msgid_in_use} != condition::retryable);
}

TEST_CASE("errors before the procedure ran are not executed", "[error]") {
    using remote::error;

    CHECK(boost::system::error_code{error::not_connected} == condition::not_executed);
    CHECK(boost::system::error_code{error::unknown_procedure} == condition::not_executed);
    CHECK(boost::system::error_code{error::invalid_arguments} == condition::not_executed);
    CHECK(boost::system::error_code{error::overloaded} == condition::not_executed);
    CHECK(boost::system::error_code{error::shutting_down} == condition::not_executed);

    // The procedure ran and threw, or ran and its response was lost.
    CHECK(boost::system::error_code{error::procedure_failed} != condition::not_executed);
    CHECK(boost::system::error_code{error::timed_out} != condition::not_executed);
    CHECK(boost::system::error_code{error::too_many_refusals} != condition::not_executed);
    CHECK(boost::system::error_code{boost::asio::error::connection_reset} != condition::not_executed);
    // No longer reported.
    CHECK(boost::system::error_code{error::msgid_in_use} != condition::not_executed);
}
