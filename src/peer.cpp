#include <remote/peer.h>

#include <remote/error.h>
#include <remote/detail/session.h>

#include <boost/asio/dispatch.hpp>
#include <boost/system/system_error.hpp>

namespace remote {

peer::peer(std::weak_ptr<detail::session> session, executor_type strand)
        : session_{std::move(session)}
        , strand_{std::move(strand)} {
}

void peer::send_notification(detail::outgoing_message notification) const {
    boost::asio::dispatch(strand_, [weak_session = session_, notification = std::move(notification)]() mutable {
        if (const auto s = weak_session.lock()) {
            s->notify(std::move(notification));
        }
    });
}

}   // namespace remote
