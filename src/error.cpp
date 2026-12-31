#include <remote/error.h>

#include <boost/asio/error.hpp>
#include <boost/system/errc.hpp>

#include <algorithm>
#include <initializer_list>
#include <string>

namespace remote {

namespace {

class remote_error_category final : public boost::system::error_category {
public:
    const char *name() const noexcept override {
        return "remote";
    }

    std::string message(int value) const override {
        switch (static_cast<error>(value)) {
            case error::not_connected:
                return "not connected";
            case error::protocol_error:
                return "protocol error";
            case error::message_too_large:
                return "message too large";
            case error::unknown_procedure:
                return "unknown procedure";
            case error::invalid_arguments:
                return "invalid arguments";
            case error::procedure_failed:
                return "procedure failed";
            case error::invalid_result:
                return "invalid result";
            case error::timed_out:
                return "timed out";
            case error::msgid_in_use:
                return "message id in use";
            case error::overloaded:
                return "overloaded";
            case error::shutting_down:
                return "shutting down";
            case error::too_many_refusals:
                return "too many refusals";
        }
        return "unknown error";
    }

    // Makes the errors that have a portable counterpart compare equal to it, so that, for
    // example, error::timed_out == boost::system::errc::timed_out.
    boost::system::error_condition default_error_condition(int value) const noexcept override {
        using boost::system::errc::make_error_condition;
        switch (static_cast<error>(value)) {
            case error::not_connected:
                return make_error_condition(boost::system::errc::not_connected);
            case error::protocol_error:
                return make_error_condition(boost::system::errc::protocol_error);
            case error::message_too_large:
                return make_error_condition(boost::system::errc::message_size);
            case error::timed_out:
                return make_error_condition(boost::system::errc::timed_out);
            default:
                return {value, *this};
        }
    }
};

bool is_one_of(const boost::system::error_code &code, std::initializer_list<boost::system::error_code> codes) {
    return std::ranges::any_of(codes, [&](const boost::system::error_code &c) { return code == c; });
}

// A condition category decides for each error code, of any category, whether it belongs to a
// condition. The codes of the operating system differ between platforms; Asio's enumerators
// name them portably.
class condition_category_impl final : public boost::system::error_category {
public:
    const char *name() const noexcept override {
        return "remote.condition";
    }

    std::string message(int value) const override {
        switch (static_cast<condition>(value)) {
            case condition::retryable:
                return "retryable";
            case condition::not_executed:
                return "not executed";
        }
        return "unknown condition";
    }

    bool equivalent(const boost::system::error_code &code, int value) const noexcept override {
        namespace asio_error = boost::asio::error;
        switch (static_cast<condition>(value)) {
            case condition::retryable:
                return is_one_of(code, {error::not_connected, error::timed_out, error::msgid_in_use,
                                        error::overloaded, error::shutting_down, error::too_many_refusals,
                                        asio_error::eof, asio_error::connection_reset,
                                        asio_error::connection_aborted, asio_error::connection_refused,
                                        asio_error::broken_pipe, asio_error::not_connected,
                                        asio_error::shut_down, asio_error::timed_out,
                                        asio_error::host_unreachable, asio_error::network_down,
                                        asio_error::network_reset, asio_error::network_unreachable});
            case condition::not_executed:
                return is_one_of(code, {error::not_connected, error::msgid_in_use, error::unknown_procedure,
                                        error::invalid_arguments, error::overloaded, error::shutting_down});
        }
        return false;
    }
};

}   // namespace

const boost::system::error_category &error_category() noexcept {
    static const remote_error_category category;
    return category;
}

const boost::system::error_category &condition_category() noexcept {
    static const condition_category_impl category;
    return category;
}

}   // namespace remote
