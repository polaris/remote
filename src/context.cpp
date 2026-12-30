#include <remote/context.h>

#include <remote/detail/session.h>

namespace remote {

std::string_view context::method() const noexcept {
    return call_->method;
}

bool context::is_notification() const noexcept {
    return !call_->msgid.has_value();
}

context::executor_type context::get_executor() const noexcept {
    return call_->strand;
}

}   // namespace remote
