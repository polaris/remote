#include <remote/context.h>

#include <remote/peer.h>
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

remote::peer context::peer() const {
    return remote::peer{call_->owner.weak_from_this(), call_->strand};
}

}   // namespace remote
