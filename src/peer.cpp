#include <remote/peer.h>

#include <remote/error.h>
#include <remote/detail/session.h>

#include <boost/asio/dispatch.hpp>
#include <boost/system/system_error.hpp>

namespace remote {

namespace detail {

boost::asio::awaitable<msgpack::object_handle> transact(const std::weak_ptr<session> &weak_session,
                                                        std::string method, msgpack::sbuffer params,
                                                        std::optional<std::chrono::milliseconds> timeout) {
    std::shared_ptr<session> s = weak_session.lock();
    if (!s) {
        throw boost::system::system_error{error::not_connected};
    }
    return session::call(std::move(s), std::move(method), std::move(params), timeout);
}

}   // namespace detail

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
