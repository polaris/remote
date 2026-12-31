#include <remote/introspection.h>

#include <remote/detail/handler.h>

#include <algorithm>
#include <string>
#include <utility>
#include <vector>

namespace remote::detail {

void add_builtin_handlers(handler_table &handlers) {
    // The handlers do not change once they are complete, so the names are listed once, here,
    // and the handler of remote.procedures returns a copy of the list.
    std::vector<std::string> names;
    names.reserve(handlers.size() + 1);
    for (const auto &entry : handlers) {
        names.push_back(entry.first);
    }
    names.emplace_back(procedures.name());
    std::ranges::sort(names);
    // Registered as add_procedure() registers a handler: the library serves its own procedure
    // through the same path as those of its users.
    handlers.try_emplace(std::string{procedures.name()},
                         make_handler<std::vector<std::string>>([names = std::move(names)] { return names; }));
}

}   // namespace remote::detail
