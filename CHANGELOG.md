# Changelog

## 0.3.0

### Added

- `options::max_elements`, next to the existing `options::max_message_size`.
- Call timeouts: `options::call_timeout` for every call of a client, `invocation::with_timeout` for a single call. Calls that exceed it fail with `remote::error::timed_out`.
- `remote::error::msgid_in_use`: a call whose message ID is still used by a pending call fails instead of receiving the other call's response.
- The `kv_store` example runs on a thread pool and has a stress test under ThreadSanitizer.

### Changed

These changes can break code or change behavior for existing users:

- **Message limits.** Arrays and maps with more than `max_elements` entries (default 1,048,576) and values nested deeper than 32 levels are rejected, in addition to messages larger than `max_message_size`. A server closes the connection; a client fails every call pending on the connection with `remote::error::message_too_large`. `remote::options` has new members, so code that relies on its layout or aggregate-initializes it by position needs to be checked.
- **Procedure names must be compile-time constants.** The constructor of `procedure` is `consteval`, so a name built at run time no longer compiles. Such a name could dangle, because procedures and invocations refer to the name without copying it.
- **Registration errors throw.** `server::add_procedure` throws `std::logic_error` when a procedure with the same name is already registered, or when the server has been started. `server::start` throws when it is called a second time.
- `server::get_executor` is `noexcept`, as `client::get_executor` already was.

### Fixed

- A message of a few bytes could make the unpacker reserve gigabytes, because msgpack allocates storage for array and map elements when it reads the header.
- Small strings, binaries and extension values no longer keep a whole 64 KiB read buffer alive while their request is handled. Only values of 64 KiB or more refer to the read buffer.
- The server no longer allocates a `std::string` for the method name of every request.
