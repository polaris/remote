#ifndef REMOTE_ERROR_H
#define REMOTE_ERROR_H

#include <boost/system/error_code.hpp>

#include <format>
#include <string>
#include <string_view>
#include <type_traits>

namespace remote {

/// Errors reported by remote.
///
/// The numeric values of `unknown_procedure`, `invalid_arguments` and `procedure_failed` are
/// part of the wire format: a server sends them in the error object of a response.
enum class error {
    not_connected = 1,      ///< The client has no open connection.
    protocol_error = 2,     ///< The peer sent a message that is not valid msgpack-rpc.
    message_too_large = 3,  ///< An incoming message exceeds the configured size limit.
    unknown_procedure = 4,  ///< The server has no procedure with the requested name.
    invalid_arguments = 5,  ///< The arguments do not match the procedure's signature.
    procedure_failed = 6,   ///< The procedure threw an exception.
    invalid_result = 7,     ///< The result cannot be converted to the declared result type.
    timed_out = 8,          ///< The operation did not complete within the configured timeout.
    msgid_in_use = 9,       ///< The message id is still in use by a pending call.
};

const boost::system::error_category &error_category() noexcept;

inline boost::system::error_code make_error_code(error e) noexcept {
    return {static_cast<int>(e), error_category()};
}

}   // namespace remote

template<>
struct boost::system::is_error_code_enum<remote::error> : std::true_type {};

/// Formats an error as its message, for example "timed out". Accepts the format specification
/// of a string, so `std::format("{:>12}", remote::error::timed_out)` aligns it.
template<>
struct std::formatter<remote::error> : std::formatter<std::string_view> {
    auto format(remote::error e, std::format_context &ctx) const {
        const std::string message = remote::make_error_code(e).message();
        return std::formatter<std::string_view>::format(message, ctx);
    }
};

#endif //REMOTE_ERROR_H
