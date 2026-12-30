#ifndef REMOTE_EXAMPLES_KV_API_H
#define REMOTE_EXAMPLES_KV_API_H

#include <remote/procedure.h>

#include <optional>
#include <string>
#include <vector>

// The interface of the key-value store, shared by kv_server and kv_client.
namespace kv {

inline constexpr remote::procedure<"kv.put", void(std::string, std::string)> put;
inline constexpr remote::procedure<"kv.get", std::optional<std::string>(std::string)> get;
inline constexpr remote::procedure<"kv.erase", bool(std::string)> erase;
inline constexpr remote::procedure<"kv.keys", std::vector<std::string>()> keys;

}   // namespace kv

#endif //REMOTE_EXAMPLES_KV_API_H
