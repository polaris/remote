#ifndef REMOTE_DETAIL_RESULT_H
#define REMOTE_DETAIL_RESULT_H

#include "../error.h"

#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <type_traits>

namespace remote::detail {

/// Converts a value that the other side sent, the result of a call or an item of a stream, to
/// the type that the procedure declares. Throws error::invalid_result if it does not convert.
template<typename T>
T convert_value(const msgpack::object &value) {
    try {
        return value.as<T>();
    } catch (const msgpack::type_error &) {
        throw boost::system::system_error{error::invalid_result};
    }
}

/// Converts the result of a call to the procedure's result type, as convert_value() does.
template<typename Result>
Result convert_result([[maybe_unused]] const msgpack::object_handle &result) {
    if constexpr (!std::is_void_v<Result>) {
        return convert_value<Result>(result.get());
    }
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_RESULT_H
