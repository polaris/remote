# Changelog

## 0.4.0

### Added

- **Streams.** A procedure declared as `procedure<"name", stream<T>(Args...)>` returns its results one item at a time. Its handler returns a `remote::generator`, or an awaitable of one, and yields the items with `co_yield`. The caller opens the stream with `client::open` or `peer::open` and reads it with `stream<T>::async_next`. The reader grants credit as it takes items, `options::stream_window` at a time, so a fast generator cannot flood a slow reader.
- **Calls in both directions.** A client can register procedures, and a handler on either side calls the other side through `context::peer()`, which returns a `remote::peer`.
- **Call context.** A handler that takes a `remote::context &` first learns the name of the procedure, whether the call is a notification, whether it was cancelled, and the peer.
- **Cancellation over the wire.** A call that is cancelled or times out cancels its handler on the other side: the operation that the handler awaits fails with `operation_aborted`. `async_call` supports partial cancellation as well as terminal.
- **Retries and reconnecting.** A call that fails may be sent again, up to `options::max_attempts` times, if the other side did not run it or if its procedure is marked `remote::idempotent`, after a wait that grows from `options::retry_delay` to `options::max_retry_delay`. With `options::reconnect`, a client connects again when its connection fails.
- **Introspection.** Every client and server serves `remote::procedures`, which lists the procedures that it serves.
- **Any byte stream.** `server::serve` and `client::attach` take any connected stream that satisfies `remote::async_stream`: a Unix domain socket, a TLS stream, or one end of an in-memory pipe from `remote::make_pipe`. A server constructed without an endpoint serves only such streams.
- **Handlers on an executor.** `add_procedure` takes an executor, a thread pool's for example, to run a synchronous handler that blocks there instead of on the strand of its connection.
- **Graceful stop.** `server::async_stop` refuses new calls with `remote::error::shutting_down`, lets the calls in flight finish, and completes once the connections are closed.
- **Backpressure.** A connection handles at most `options::max_in_flight` calls from the other side at a time, and stops reading at the limit.
- **Error conditions.** `remote::condition::retryable` and `remote::condition::not_executed` group the errors, of remote or of the operating system, after which a call can be sent again. An error of remote with a portable counterpart compares equal to it, `error::timed_out` to `boost::system::errc::timed_out` for example. `std::format` formats a `remote::error` as its message.
- `remote::service` groups the procedures of an API, and does not compile if two of them share a name.
- Handlers need not be copyable.
- Calls allocate with the allocator associated with their completion handler.
- Fuzzers for the code that reads messages, built with `REMOTE_BUILD_FUZZERS`, and a benchmark of calls and streams, built with `REMOTE_BUILD_BENCHMARKS`.
- A system handbook and a guided tour through the code, in German, in `docs/`.

### Changed

These changes can break code or change behavior for existing users:

- **Procedure names are template arguments.** `inline constexpr remote::procedure<"add", int(int, int)> add;` replaces `inline constexpr remote::procedure<int(int, int)> add{"add"};`. The name is part of the type, so procedures with different names have different types.
- **More is checked at compile time.** A call whose arguments would be narrowed, such as `add(1.5, 2)`, no longer compiles, and neither do pointers and aggregates without `MSGPACK_DEFINE` as arguments or results, views such as `std::string_view` as results, or handlers that do not match their procedure.
- **Names that start with `remote.` are reserved.** `add_procedure` does not compile for a procedure with such a name. The library uses these names for its own messages and procedures.
- **Calls from the other side are limited.** A connection handles at most 1,024 calls from the other side at a time by default. While this side waits for responses of its own, it refuses the calls beyond the limit with `remote::error::overloaded`.
- **Message IDs in use are skipped.** A call skips the IDs of calls that still wait for their response, including calls that were cancelled or timed out, instead of failing with `remote::error::msgid_in_use`, which is no longer reported.
- `remote::options` has new members, so code that aggregate-initializes it by position needs to be checked.
- Sanitizer builds with `undefined` stop at the first undefined behavior, so a test that runs into it fails.

### Fixed

- A late response to a call that was cancelled or timed out could reach a later call with the same message ID.
- A client ignored requests from the other side, such as those of another msgpack-rpc implementation, which then waited for a response forever. It answers them with `remote::error::unknown_procedure` now, unless it serves the procedure.

### Performance

- Messages that are queued while a write is in flight go out together in one gathering write, without being copied into one buffer.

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
