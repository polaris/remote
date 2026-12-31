#ifndef REMOTE_INTROSPECTION_H
#define REMOTE_INTROSPECTION_H

#include "procedure.h"

#include <string>
#include <vector>

namespace remote {

/// Lists the procedures that the other side serves: their names, sorted, this one included.
/// Every client and every server serves it, without being asked to, so a client can ask its
/// server, and a server can ask a client through its peer:
///
///     std::vector<std::string> names = co_await client.async_call(remote::procedures(), asio::use_awaitable);
///
/// It is an ordinary procedure: the library registers a handler for it as add_procedure() does,
/// once the other procedures are known, so the names do not change while the side serves.
inline constexpr procedure<"remote.procedures", std::vector<std::string>(), idempotent> procedures;

}   // namespace remote

#endif //REMOTE_INTROSPECTION_H
