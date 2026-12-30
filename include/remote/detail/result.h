#ifndef REMOTE_DETAIL_RESULT_H
#define REMOTE_DETAIL_RESULT_H

#include "../error.h"

#include <boost/system/system_error.hpp>

#include <msgpack.hpp>

#include <type_traits>

namespace remote::detail {

/// Converts the result of a call to the procedure's result type. Throws error::invalid_result if
/// it does not convert.
template<typename Result>
Result convert_result([[maybe_unused]] const msgpack::object_handle &result) {
    if constexpr (!std::is_void_v<Result>) {
        try {
            return result.get().as<Result>();
        } catch (const msgpack::type_error &) {
            throw boost::system::system_error{error::invalid_result};
        }
    }
}

}   // namespace remote::detail

#endif //REMOTE_DETAIL_RESULT_H
