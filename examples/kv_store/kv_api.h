#ifndef REMOTE_EXAMPLES_KV_API_H
#define REMOTE_EXAMPLES_KV_API_H

#include <remote/procedure.h>

#include <optional>
#include <string>
#include <vector>

// The interface of the key-value store, shared by kv_server and kv_client.
//
// put, get and keys are idempotent: a client may send them again when it cannot tell whether
// they ran. erase is not marked: run twice, it has the same effect, but the second run reports
// that there was nothing to erase.
namespace kv {

inline constexpr remote::procedure<"kv.put", void(std::string, std::string), remote::idempotent> put;
inline constexpr remote::procedure<"kv.get", std::optional<std::string>(std::string), remote::idempotent> get;
inline constexpr remote::procedure<"kv.erase", bool(std::string)> erase;
inline constexpr remote::procedure<"kv.keys", std::vector<std::string>(), remote::idempotent> keys;

}   // namespace kv

#endif //REMOTE_EXAMPLES_KV_API_H
