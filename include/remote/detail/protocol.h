#ifndef REMOTE_DETAIL_PROTOCOL_H
#define REMOTE_DETAIL_PROTOCOL_H

#include "../error.h"

#include <msgpack.hpp>

#include <cstdint>
#include <exception>
#include <memory>
#include <optional>
#include <string_view>
#include <variant>

// Messages follow the msgpack-rpc specification
// (https://github.com/msgpack-rpc/msgpack-rpc/blob/master/spec.md):
//
//   request       [0, msgid, method, params]
//   response      [1, msgid, error, result]
//   notification  [2, method, params]
//
// A successful response carries nil as error. A failed response produced by remote carries
// [code, message] as error, where code is a value of remote::error.
//
// remote extends the protocol with notifications whose methods start with "remote.":
//
//   remote.cancel  [msgid]          the caller no longer waits for the response to msgid
//   remote.credit  [msgid, count]   the caller of stream msgid has room for count more items
//   remote.item    [msgid, value]   an item of stream msgid
//
// A stream is a request that is answered with items before its response, which ends it. The
// side that serves it sends an item only while the caller has room for it: the caller grants
// credit for items right after the request, and again as it takes them.
//
// Other msgpack-rpc implementations ignore these notifications as calls of unknown procedures.

namespace remote::detail {

enum class message_type : int {
    request = 0,
    response = 1,
    notification = 2,
};

// The msgpack::object and std::string_view members refer to the zone of the object_handle the
// message was parsed from, or to the read buffer that zone keeps alive. They are valid only as
// long as that handle is alive.

struct request {
    std::uint32_t msgid = 0;
    std::string_view method;
    msgpack::object params;
};

struct response {
    std::uint32_t msgid = 0;
    msgpack::object error;
    msgpack::object result;
};

struct notification {
    std::string_view method;
    msgpack::object params;
};

using message = std::variant<request, response, notification>;

/// A message to send, in two parts that are written one after the other without being copied
/// into one buffer: a header packed for this message, and a payload that was serialized before,
/// such as the arguments of a call or the result of a procedure. The payload may be empty.
///
/// A part that is left out is an empty buffer, which allocates nothing. A default-constructed
/// msgpack::sbuffer would reserve 8 KiB, which the message holds until it has been written; so
/// do not write `.payload = {}`.
struct outgoing_message {
    msgpack::sbuffer header{0};
    msgpack::sbuffer payload{0};
    /// Follows the payload. Shared rather than owned, by a call that may be sent again.
    std::shared_ptr<const msgpack::sbuffer> shared_payload = nullptr;
    /// Released once the message has been written, or dropped because the connection closed.
    std::shared_ptr<void> keep_alive = nullptr;
};

/// Throws boost::system::system_error with error::protocol_error if obj is not a valid message.
message parse_message(const msgpack::object &obj);

inline constexpr std::string_view cancel_method = "remote.cancel";

/// The msgid of remote.cancel params, or nothing if they are not [msgid].
std::optional<std::uint32_t> parse_cancel(const msgpack::object &params);

inline constexpr std::string_view credit_method = "remote.credit";

struct credit_params {
    std::uint32_t msgid = 0;
    std::uint32_t count = 0;
};

/// The params of remote.credit, or nothing if they are not [msgid, count].
std::optional<credit_params> parse_credit(const msgpack::object &params);

inline constexpr std::string_view item_method = "remote.item";

struct item_params {
    std::uint32_t msgid = 0;
    msgpack::object value;   // refers to the zone of params
};

/// The params of remote.item, or nothing if they are not [msgid, value].
std::optional<item_params> parse_item(const msgpack::object &params);

// Messages are assembled from parts that have already been serialized: msgpack values are
// self-delimiting, so a serialized value can follow a header as is, in the same buffer or in
// the next buffer of a gathering write.

/// [0, msgid, method, …], to be followed by the serialized params array.
msgpack::sbuffer pack_request_header(std::uint32_t msgid, std::string_view method);

/// [2, method, …], to be followed by the serialized params array.
msgpack::sbuffer pack_notification_header(std::string_view method);

/// [1, msgid, nil, …], to be followed by the serialized result.
msgpack::sbuffer pack_result_header(std::uint32_t msgid);

/// [2, "remote.item", [msgid, …]], to be followed by the serialized item.
msgpack::sbuffer pack_item_header(std::uint32_t msgid);

/// Complete messages in one buffer.

msgpack::sbuffer pack_request(std::uint32_t msgid, std::string_view method, const msgpack::sbuffer &params);

msgpack::sbuffer pack_notification(std::string_view method, const msgpack::sbuffer &params);

msgpack::sbuffer pack_result(std::uint32_t msgid, const msgpack::sbuffer &result);

msgpack::sbuffer pack_error(std::uint32_t msgid, error code, std::string_view text);

msgpack::sbuffer pack_cancel(std::uint32_t msgid);

msgpack::sbuffer pack_credit(std::uint32_t msgid, std::uint32_t count);

/// Turns the error object of a response into the exception reported to the caller.
std::exception_ptr make_exception(const msgpack::object &error);

}   // namespace remote::detail

#endif //REMOTE_DETAIL_PROTOCOL_H
