// libFuzzer harness for parse_message(), and for what parses the parts of a message: the input is
// unpacked as one msgpack value, which is then parsed as a message.
//
// parse_message() promises to throw boost::system::system_error with error::protocol_error for a
// value that is not a message, and nothing else. Any other exception escapes, and libFuzzer
// reports it as a finding, as it reports what AddressSanitizer and UndefinedBehaviorSanitizer
// find.

#include <remote/detail/protocol.h>
#include <remote/error.h>

#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <cstddef>
#include <cstdint>
#include <variant>

namespace {

void parse(const msgpack::object &obj) {
    const remote::detail::message message = remote::detail::parse_message(obj);
    if (const auto *notification = std::get_if<remote::detail::notification>(&message)) {
        // Each of these must cope with any params, whatever the method.
        static_cast<void>(remote::detail::parse_cancel(notification->params));
        static_cast<void>(remote::detail::parse_credit(notification->params));
        static_cast<void>(remote::detail::parse_item(notification->params));
    } else if (const auto *response = std::get_if<remote::detail::response>(&message)) {
        if (!response->error.is_nil()) {
            static_cast<void>(remote::detail::make_exception(response->error));
        }
    }
}

}   // namespace

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {
    // Small limits keep msgpack from reserving room for the elements of an array before it has
    // seen them, as a header that announces millions of them would make it do. fuzz_receive
    // fuzzes with the limits of a connection.
    const msgpack::unpack_limit limits{/*array=*/64, /*map=*/64, /*str=*/4096, /*bin=*/4096, /*ext=*/4096,
                                       /*depth=*/32};
    msgpack::object_handle handle;
    try {
        // NOLINTNEXTLINE(cppcoreguidelines-pro-type-reinterpret-cast): msgpack reads chars
        handle = msgpack::unpack(reinterpret_cast<const char *>(data), size, nullptr, nullptr, limits);
    } catch (const msgpack::unpack_error &) {
        return 0;   // not msgpack, or beyond the limits
    }
    try {
        parse(handle.get());
    } catch (const boost::system::system_error &ex) {
        if (ex.code() != remote::error::protocol_error) {
            throw;
        }
    }
    return 0;
}
