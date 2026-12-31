#ifndef REMOTE_ERROR_H
#define REMOTE_ERROR_H

#include <boost/system/error_code.hpp>
#include <boost/system/error_condition.hpp>

#include <format>
#include <string>
#include <string_view>
#include <type_traits>

namespace remote {

/// Errors reported by remote.
///
/// The numeric values of `unknown_procedure`, `invalid_arguments`, `procedure_failed`,
/// `overloaded` and `shutting_down` are part of the wire format: they are sent in the error
/// object of a response.
enum class error {
    not_connected = 1,      ///< There is no open connection to send the call on.
    protocol_error = 2,     ///< The peer sent a message that is not valid msgpack-rpc.
    message_too_large = 3,  ///< An incoming message exceeds the configured size limit.
    unknown_procedure = 4,  ///< The other side has no procedure with the requested name.
    invalid_arguments = 5,  ///< The arguments do not match the procedure's signature.
    procedure_failed = 6,   ///< The procedure threw an exception.
    invalid_result = 7,     ///< The result cannot be converted to the declared result type.
    timed_out = 8,          ///< The operation did not complete within the configured timeout.
    msgid_in_use = 9,       ///< No longer reported: calls skip message ids that are still in use.
    overloaded = 10,        ///< The other side was handling too many calls, and refused this one.
    shutting_down = 11,     ///< The other side is stopping, and refused this call.
    too_many_refusals = 12, ///< The other side did not read the refusals of its calls.
};

/// Groups of errors that call for the same reaction, wherever the error came from: from remote,
/// or from the operating system when a connection fails. Compare an error code against them:
///
///     catch (const boost::system::system_error &ex) {
///         if (ex.code() == remote::condition::retryable) { … }
///     }
///
/// A code can belong to several conditions, or to none.
enum class condition {
    /// Sending the call again may succeed: the connection failed, or there was no response in
    /// time. Such a call may still have been executed; see `not_executed`.
    retryable = 1,

    /// The other side did not execute the call: it was never sent, or the other side rejected it
    /// before running the procedure. A call that is retryable and not executed can be sent again
    /// even if the procedure is not idempotent.
    not_executed = 2,
};

const boost::system::error_category &error_category() noexcept;

const boost::system::error_category &condition_category() noexcept;

inline boost::system::error_code make_error_code(error e) noexcept {
    return {static_cast<int>(e), error_category()};
}

inline boost::system::error_condition make_error_condition(condition c) noexcept {
    return {static_cast<int>(c), condition_category()};
}

}   // namespace remote

template<>
struct boost::system::is_error_code_enum<remote::error> : std::true_type {};

template<>
struct boost::system::is_error_condition_enum<remote::condition> : std::true_type {};

/// Formats an error as its message, for example "timed out". Accepts the format specification
/// of a string, so `std::format("{:>12}", remote::error::timed_out)` aligns it.
template<>
struct std::formatter<remote::error> : std::formatter<std::string_view> {
    auto format(remote::error e, std::format_context &ctx) const {
        const std::string message = remote::make_error_code(e).message();
        return std::formatter<std::string_view>::format(message, ctx);
    }
};

/// Formats a condition as its message, for example "retryable".
template<>
struct std::formatter<remote::condition> : std::formatter<std::string_view> {
    auto format(remote::condition c, std::format_context &ctx) const {
        const std::string message = remote::make_error_condition(c).message();
        return std::formatter<std::string_view>::format(message, ctx);
    }
};

#endif //REMOTE_ERROR_H
