# remote

[![CI](https://github.com/polaris/remote/actions/workflows/ci.yml/badge.svg)](https://github.com/polaris/remote/actions/workflows/ci.yml)

Typed [msgpack-rpc](https://github.com/msgpack-rpc/msgpack-rpc/blob/master/spec.md) for C++20,
built on Boost.Asio coroutines.

Declare procedures in a header shared by client and server. Both sides are then checked against the same signature at compile time. There is no IDL and no code generator.

```cpp
// api.h
inline constexpr remote::procedure<"add", int(int, int)> add;

// server
server.add_procedure(add, [](int a, int b) { return a + b; });

// client
int sum = co_await client.async_call(add(1, 2));
```

## Features

- **Type-safe procedures.** Arguments and results are checked at compile time. Any type msgpack can serialize is supported, including standard containers, `std::optional`, `std::tuple`, and custom structs via `MSGPACK_DEFINE`. Procedure names must be compile-time constants, such as string literals.
- **Asio-native API.** Every asynchronous operation takes a completion token, so you can use `co_await`, futures, or callbacks. The API supports per-operation cancellation, including timeouts with `||`. Calls complete on the executor and allocate with the allocator associated with their completion handler.
- **Cancellation over the wire.** A call that is cancelled or times out cancels its handler on the other side.
- **Asynchronous handlers.** A handler can return `boost::asio::awaitable<T>` and wait on I/O itself. Requests on one connection run concurrently, and their responses go out as each handler finishes. A synchronous handler that blocks can run on a thread pool instead of the connection's strand.
- **Streaming results.** A procedure can return `remote::stream<T>`. Its handler yields the items with `co_yield`, and the caller reads them as they arrive. The reader sets the pace, so a fast producer cannot flood a slow reader.
- **Pipelining.** Many calls can be in flight on one connection at the same time.
- **Calls in both directions.** A client can serve procedures as well, and a handler can call the other side of its connection, for example to notify subscribers.
- **Introspection.** Every client and server serves `remote::procedures`, which lists the procedures that it serves.
- **Any byte stream.** TCP out of the box; Unix domain sockets, TLS streams and in-memory pipes through `server::serve` and `client::attach`.
- **Interoperable.** The wire format is plain msgpack-rpc, so implementations in other languages can talk to it.
- **Robust against bad input.** A malformed or oversized message closes only the offending connection. Fuzzers feed random bytes to the code that reads messages.
- **Backpressure.** A connection handles a bounded number of calls from the other side at a time, and stops reading at the limit.
- **Retries and reconnecting.** A client can send a failed call again, if the other side did not run it or the procedure is marked idempotent, and connect again when its connection fails.
- **Graceful stop.** `server::async_stop` lets the calls in flight finish, and refuses new ones until the connections are closed.

## Example

The [`examples/kv_store`](examples/kv_store) directory has a small key-value store:

```cpp
// kv_api.h - shared by server and client
namespace kv {
    inline constexpr remote::procedure<"kv.put", void(std::string, std::string), remote::idempotent> put;
    inline constexpr remote::procedure<"kv.get", std::optional<std::string>(std::string), remote::idempotent> get;
    inline constexpr remote::procedure<"kv.erase", bool(std::string)> erase;
    inline constexpr remote::procedure<"kv.keys", std::vector<std::string>(), remote::idempotent> keys;
}
```

```cpp
// Server
boost::asio::io_context io;
std::map<std::string, std::string> store;

remote::server server{io.get_executor(), {boost::asio::ip::tcp::v4(), 7070}};
server.add_procedure(kv::put, [&](std::string key, std::string value) {
    store.insert_or_assign(std::move(key), std::move(value));
});
server.add_procedure(kv::get, [&](const std::string &key) -> std::optional<std::string> {
    auto it = store.find(key);
    return it == store.end() ? std::nullopt : std::optional{it->second};
});
server.start();
io.run();
```

For the sake of brevity, the code snippet is executed in a single thread. The full example runs the `io_context` on a thread pool and keeps the map in [`kv_store`](examples/kv_store/kv_store.h), which serializes access with its own strand. A stress test under ThreadSanitizer checks that ([`test_kv_store.cpp`](examples/kv_store/test_kv_store.cpp)).

```cpp
// Client, in a coroutine
remote::client client{co_await boost::asio::this_coro::executor};
co_await client.async_connect("localhost", "7070");
co_await client.async_call(kv::put("greeting", "hello"));
std::optional<std::string> value = co_await client.async_call(kv::get("greeting"));
```

```console
$ ./kv_server 7070 &
$ ./kv_client localhost 7070 put greeting "hello world"
$ ./kv_client localhost 7070 get greeting
hello world
```

### Other ways to call

```cpp
// Blocking, from a thread that does not run the io_context
int sum = client.call(add(1, 2));

// Callback
client.async_call(add(1, 2), [](std::exception_ptr error, int sum) { /* ... */ });

// With a timeout, in a coroutine
// (operator|| comes from boost::asio::experimental::awaitable_operators)
boost::asio::steady_timer timer{co_await boost::asio::this_coro::executor, std::chrono::seconds{5}};
std::variant<int, std::monostate> result = co_await (client.async_call(add(1, 2), boost::asio::use_awaitable)
                                                     || timer.async_wait(boost::asio::use_awaitable));
// result.index() == 1 means the call timed out and was cancelled

// Notification: no response, no error reporting. log_event is declared in the shared header:
//     inline constexpr remote::procedure<"log_event", void(std::string)> log_event;
client.notify(log_event("started"));
```

Like Asio's own operations, a call completes on the executor associated with its completion handler, for example a strand bound with `boost::asio::bind_executor`. It allocates what it needs with the handler's associated allocator, and frees it before it calls the handler. A callback without an associated executor runs on the client's strand.

Use `call_timeout` when creating the client to give every call a deadline without wrapping each one. Calls that exceed it fail with `remote::error::timed_out`:

```cpp
remote::client client{executor, {.call_timeout = std::chrono::seconds{5}}};
```

`with_timeout` sets the deadline of a single call. It replaces the client's `call_timeout`, and zero turns the timeout off for that call:

```cpp
std::string report = co_await client.async_call(build_report("2026").with_timeout(std::chrono::minutes{2}));
```

### Cancellation

`async_call` supports terminal and partial cancellation. A cancelled call completes with `boost::asio::error::operation_aborted`. The client can go on making calls, but the server may have run the call, or part of it. Total cancellation promises that an operation had no effect, which a call cannot promise once its request is sent, so it is ignored.

When a call is cancelled or times out, the client tells the server with a `remote.cancel` notification, and the server cancels the handler: the operation the handler waits for fails with `operation_aborted`, and so does the next one it starts. A handler that returns an awaitable needs no code for that:

```cpp
server.add_procedure(build_report, [](std::string year) -> boost::asio::awaitable<std::string> {
    std::string report;
    for (int month = 1; month <= 12; ++month) {
        // Once the call is cancelled, this throws operation_aborted, which ends the handler.
        report += co_await render_month(year, month);
    }
    co_return report;
});
```

`context::cancelled()` tells a handler whether its call was cancelled, for example to tell a cancellation from other failures. The server also cancels the handlers of a connection that was lost, since nobody receives their responses. Calls through a `peer` behave the same way, in the other direction.

Other msgpack-rpc implementations ignore `remote.cancel` as a notification of an unknown procedure.

### Asynchronous handlers

A handler that returns `boost::asio::awaitable<T>` can wait without blocking the connection:

```cpp
inline constexpr remote::procedure<"delayed_echo", std::string(std::string)> delayed_echo;

server.add_procedure(delayed_echo, [](std::string text) -> boost::asio::awaitable<std::string> {
    boost::asio::steady_timer timer{co_await boost::asio::this_coro::executor, std::chrono::seconds{1}};
    co_await timer.async_wait(boost::asio::use_awaitable);
    co_return text;
});
```

### Handlers that block

A synchronous handler runs on the strand of its connection: while it runs, the connection handles nothing else, and neither does the thread. Pass an executor to `add_procedure` to run the handler there instead, a `thread_pool`'s for example:

```cpp
inline constexpr remote::procedure<"render", std::string(std::string)> render;

boost::asio::io_context io;
boost::asio::thread_pool pool{4};
remote::server server{io.get_executor(), {boost::asio::ip::tcp::v4(), 7070}};
server.add_procedure(render, pool.get_executor(), [](const std::string &scene) {
    return render_image(scene);   // takes seconds
});
```

The arguments are converted on the strand. The handler runs on the executor, and its result goes back to the strand, which sends the response. So the pool must outlive the server, and the `io_context` must outlive the pool: declared in this order, they are destroyed in the right one. Such a handler may run concurrently with itself, even for calls on the same connection, so it must be thread-safe. It cannot be interrupted, but it can poll `context::cancelled()`. Only synchronous handlers take an executor: one that returns an awaitable waits without blocking anyway, and can switch executors itself.

### Call context

A handler that takes `remote::context &` as its first parameter, before the procedure's arguments, learns about the call it serves:

```cpp
inline constexpr remote::procedure<"log_line", void(std::string)> log_line;

server.add_procedure(log_line, [](remote::context &ctx, const std::string &line) {
    std::clog << ctx.method() << (ctx.is_notification() ? " (notification): " : ": ") << line << '\n';
});
```

`method()` is the name of the procedure, `is_notification()` tells a notification from a request, and `get_executor()` returns the strand of the connection, which runs the handler. `peer()` returns the other side of the connection; see below. Whether a handler gets the context is decided at compile time from its signature. The context stays valid until the handler returns or, for a handler that returns an awaitable, until the awaitable completes.

### Calls in both directions

A client can serve procedures, too. It registers them before it connects. A handler on either side reaches the other side through the peer of its connection, which `context::peer()` returns, and it may keep the peer to call the other side later:

```cpp
inline constexpr remote::procedure<"subscribe", void()> subscribe;
inline constexpr remote::procedure<"on_event", void(std::string)> on_event;

// The client, before it connects:
client.add_procedure(on_event, [](const std::string &event) { std::cout << event << '\n'; });

// The server keeps the peers of its subscribers. Handlers of different connections can run on
// different threads, so the list needs a mutex if the io_context runs on several threads.
std::vector<remote::peer> subscribers;
server.add_procedure(subscribe, [&](remote::context &ctx) { subscribers.push_back(ctx.peer()); });

// Later:
for (const remote::peer &subscriber : subscribers) {
    subscriber.notify(on_event("disk full"));
}
```

A peer has `async_call`, `open` and `notify`, like the client. It does not keep its connection alive: once the connection is closed, calls through the peer fail with `remote::error::not_connected`. A handler that calls the other side must await the result with `co_await` instead of blocking on it, because the response arrives on the strand that runs the handler.

### Listing procedures

Every client and server serves `remote::procedures` without being asked to. It returns the names of the procedures that its side serves, sorted, its own name included. So a tool can find out what a server offers, and a server can ask a client through the client's peer:

```cpp
std::vector<std::string> names = co_await client.async_call(remote::procedures());
```

```console
$ ./kv_client localhost 7070 procedures
kv.erase
kv.get
kv.keys
kv.put
remote.procedures
```

The library serves it like any other procedure: once a side has registered its own procedures, the library registers a handler that returns their names, in the same way as `add_procedure` does. Names that start with `remote.` belong to the library, so `add_procedure` does not compile for a procedure with such a name.

### Streams

A procedure that returns `remote::stream<T>` produces a sequence of items instead of one result. Its handler returns a `remote::generator<T>`, a coroutine that yields the items with `co_yield`. The caller opens the stream with `open` and reads the items with `async_next`, which completes without an item once the stream has ended:

```cpp
inline constexpr remote::procedure<"count", remote::stream<int>(int)> count;

server.add_procedure(count, [](int n) -> remote::generator<int> {
    for (int i = 0; i < n; ++i) {
        co_yield i;
    }
});

// The client, in a coroutine:
remote::stream<int> numbers = client.open(count(3));
while (std::optional<int> n = co_await numbers.async_next()) {
    std::cout << *n << '\n';
}
```

The reader sets the pace. The other side sends up to `remote::options::stream_window` items ahead of those that `async_next` has taken, 16 by default, and then waits until the reader takes more. The generator runs only when an item is due, at most one item ahead of that. The side that serves the stream also waits while as many of its items as its own `stream_window` wait to be written, whatever room the reader grants. So a fast producer cannot flood a slow reader, and neither side buffers more than its window.

- **Failures.** An exception that the generator throws fails the stream with `procedure_failed`, once the reader has taken the items before it. Errors such as `unknown_procedure`, or `not_connected` for a client without a connection, are reported by the first `async_next`. An item that does not convert to `T` fails its `async_next` with `invalid_result`; the stream goes on.
- **Giving up.** Closing or destroying a stream that has not ended cancels it on the other side, which destroys the generator where it waits, and with it the generator's local variables. A cancelled `async_next` only ends that wait, and the stream goes on. It supports terminal, partial and total cancellation, since it takes no item when cancelled.
- **Timeouts.** The `call_timeout`, or the timeout of the invocation, bounds each wait for an item, not the whole stream. When it expires, the stream is given up and fails with `timed_out`.
- **Handlers.** A generator cannot `co_await`. A handler that must wait before it can produce the items returns `boost::asio::awaitable<remote::generator<T>>` instead. A handler registered with an executor runs there, and so does each step of its generator. The generator may refer to the handler's arguments, which live until it is done.

Only one `async_next` may wait on a stream at a time; another one fails with `boost::asio::error::already_started`. `next()` blocks instead, like `call`. A peer opens streams as the client does. `async_call`, `call` and `notify` reject stream procedures at compile time, and a notification of a stream procedure does not run its handler.

### Stopping a server

`server.stop()` closes all connections right away: the calls in flight on them fail on the client with a transport error, and the server cancels their handlers. `server.async_stop()` stops gracefully. The server stops accepting connections, and each open connection

1. refuses the calls that arrive from now on with `remote::error::shutting_down`, which belongs to `retryable` and `not_executed`,
2. lets the calls it is handling finish, and writes their responses,
3. writes what else it has queued, such as the refusals, and closes.

`async_stop` completes once all connections are closed. A client that does not read its responses would keep its connection open, and the stop waiting. Cancel the stop to close the remaining connections right away, as `stop()` does; it then completes with `operation_aborted`. For example, to give the calls in flight ten seconds:

```cpp
using namespace boost::asio::experimental::awaitable_operators;

boost::asio::steady_timer deadline{co_await boost::asio::this_coro::executor, std::chrono::seconds{10}};
co_await (server.async_stop(boost::asio::use_awaitable) || deadline.async_wait(boost::asio::use_awaitable));
```

## Transports

A server given an endpoint listens on TCP, and `client::async_connect` connects over TCP. Any other connected byte stream works as well: pass it to `server::serve` or `client::attach`. A stream qualifies if it satisfies the `remote::async_stream` concept: it reads and writes like Asio's AsyncReadStream and AsyncWriteStream, can be moved, and can be closed.

```cpp
// Unix domain sockets: accept with your own acceptor, then hand each socket over.
using boost::asio::local::stream_protocol;

remote::server server{io.get_executor()};   // no TCP endpoint
server.add_procedure(add, [](int a, int b) { return a + b; });
server.start();

stream_protocol::acceptor acceptor{io, stream_protocol::endpoint{"/tmp/example.sock"}};
acceptor.async_accept([&](boost::system::error_code ec, stream_protocol::socket socket) {
    if (!ec) {
        server.serve(std::move(socket));
    }
});

stream_protocol::socket socket{io};
socket.connect(stream_protocol::endpoint{"/tmp/example.sock"});
client.attach(std::move(socket));
```

- **TLS.** Do the handshake on a `boost::asio::ssl::stream<boost::asio::ip::tcp::socket>` yourself, then pass the stream on. remote closes it by closing the socket, without a TLS shutdown.
- **In-memory pipes.** `remote::make_pipe(executor)` returns the two ends of a byte stream that never leaves the process: for tests, or for a client and a server in the same program.

Whatever executor a stream uses, each connection runs on a strand of its own.

## Errors

Failures are thrown as `boost::system::system_error`. The error code tells you what went wrong:

| Code | Meaning |
|---|---|
| `remote::error::not_connected` | The client has no open connection, or the connection of a peer is closed. |
| `remote::error::unknown_procedure` | The other side has no handler for the procedure. |
| `remote::error::invalid_arguments` | The arguments don't match the handler's signature. |
| `remote::error::procedure_failed` | The handler threw. `what()` contains its message. |
| `remote::error::invalid_result` | The result, or an item of a stream, doesn't convert to the declared type. |
| `remote::error::protocol_error` | The peer sent something that isn't msgpack-rpc, or more items of a stream than the reader had room for. |
| `remote::error::message_too_large` | A response exceeded one of the client's [message limits](#message-limits). A request that exceeds the server's limits closes the connection instead. |
| `remote::error::timed_out` | No response, or no item of a stream, within `remote::options::call_timeout`. The server may still have run the call. |
| `remote::error::msgid_in_use` | No longer reported: calls skip message IDs that are still in use. |
| `remote::error::overloaded` | The other side was handling `max_in_flight` calls and refused this one without running it. See [Backpressure](#backpressure). |
| `remote::error::shutting_down` | The server is stopping gracefully and refused this call without running it. See [Stopping a server](#stopping-a-server). |
| `remote::error::too_many_refusals` | This side closed the connection: the other side kept sending calls beyond `max_in_flight` without reading the refusals. See [Backpressure](#backpressure). |
| `boost::asio::error::*` | Transport errors, and `operation_aborted` for cancelled calls. |
| `boost::system::errc::not_enough_memory` | This side ran out of memory while it handled the connection, and closed it. |
| `boost::system::errc::io_error` | This side's stream threw something other than a `boost::system::system_error`, and the connection was closed. |

Errors that call for the same reaction belong to the same condition, whether they come from remote or from the operating system:

- `remote::condition::retryable`: sending the call again may succeed. The connection failed, there was none, there was no response in time, or the other side refused the call for now.
- `remote::condition::not_executed`: the other side did not run the call.

```cpp
catch (const boost::system::system_error &ex) {
    if (ex.code() == remote::condition::retryable) { … }
}
```

## Retries and reconnecting

A client can send a call again when it fails, and connect again when its connection fails. Both are off by default:

```cpp
remote::client client{executor, {.max_attempts = 5, .reconnect = true}};
```

**Which calls are sent again.** A call that fails with an error of `retryable` is sent again, up to `max_attempts` times in all, if

- the error also belongs to `not_executed`: there was no connection, or the other side refused the call with `overloaded` or `shutting_down`, or
- the procedure is marked idempotent, so that running it twice has the same effect as running it once:

```cpp
inline constexpr remote::procedure<"kv.get", std::optional<std::string>(std::string), remote::idempotent> get;
```

A timeout is not `not_executed`. The other side may have run the call, and only the response was late. The same holds for a connection that fails while the call waits for its response. A procedure that is not idempotent, such as a transfer between two accounts, would then run twice. The `call_timeout`, or the timeout of the invocation, applies to each attempt, and the call completes with the outcome of its last one.

Cancelled calls are not sent again, and neither are notifications, streams, and calls through a peer, whose connection does not come back. `client.close()` fails the calls that wait to be sent again with `operation_aborted`.

**Reconnecting.** With `reconnect`, a client whose connection fails connects again: to the endpoint it connected to with `async_connect`, or to the host and service, which it resolves again. Until then, calls fail with `not_connected`, which belongs to `not_executed`, so with `max_attempts` they wait for the new connection. The client stops reconnecting when it is closed, connects elsewhere, or is given a stream with `attach`, which it cannot make again on its own. If `async_connect` itself fails, it reports the error, and the client does not try again.

**Waits.** Before each attempt the client waits: `retry_delay` (100 ms) before the first one, twice as long before each further one, up to `max_retry_delay` (10 s). Each wait is shortened by a random part of up to half, so that clients which lost their connection at the same time do not all come back at the same time.

## Message limits

A client or server closes the connection when the peer sends a message that exceeds one of these limits:

| Limit | Default | Bounds |
|---|---|---|
| `remote::options::max_message_size` | 64 MiB | The size of a message in bytes |
| `remote::options::max_elements` | 1,048,576 | The number of elements in an array, or entries in a map |
| Nesting depth | 32 | The levels of nested arrays and maps, counting the message itself and a request's argument array |

What the caller sees depends on which side the limit was exceeded:

- **A response, on the client.** The calls pending on the connection fail with `remote::error::message_too_large`.
- **A request, on the server.** The server has no way to report the error, so it closes the connection. The client's calls on it fail with a transport error such as `boost::asio::error::eof`, as for any closed connection.

msgpack allocates storage for the elements of an array or map when it reads its header, before the elements arrive. One message can therefore make a connection reserve up to about 32 × `max_elements` × 48 bytes, 1.5 GiB with the defaults. Most of that is address space that is never touched: memory is only used as elements arrive, up to about 24 times the bytes received. When serving untrusted peers, lower `max_elements` and `max_message_size` to what your procedures need.

## Backpressure

A connection handles at most `remote::options::max_in_flight` calls from the other side at a time, 1024 by default. A request counts until its response has been written, and a notification until its handler returns. At the limit, the connection stops reading: the stream fills up, and the other side's writes wait. So a peer that sends calls faster than they are handled, or that does not read its responses, cannot make this side buffer them.

There is one exception. While this side waits for responses to calls of its own, it reads on, since only the reader can deliver them; otherwise a handler that calls the other side back would wait forever. Calls that arrive meanwhile beyond the limit are refused:

- A request fails right away with `remote::error::overloaded`. It was not executed, so it can be sent again even if the procedure is not idempotent: the error belongs to `remote::condition::retryable` and `remote::condition::not_executed`.
- A notification is dropped, since there is no response to refuse it with.

A stream counts as one call until its end has been written. While its generator waits for the reader to take items, the connection reads on as well, since only then can it learn that the reader has room again.

Refusing these calls instead of queueing them bounds the memory that calls take, and keeps calls in both directions free of deadlocks: a handler on the other side that calls back into this side at its limit fails, rather than waiting for a place that its own caller holds.

The refusals are small, but they wait in the connection's queue until they have been written, and they hold no place. A peer that sends calls without reading could make that queue grow without end. So a connection holds at most `remote::options::max_queued_refusals` refusals, 65,536 by default. A connection that would have to queue one more is closed. Neither pausing the reader nor leaving the request unanswered would work: the reader must go on for the reasons above, and an unanswered caller would wait forever. The calls that this side made on the connection fail with `remote::error::too_many_refusals`, and the other side's calls with a transport error. A peer that reads its refusals does not come near the limit.

## Wire protocol

Messages are [msgpack-rpc](https://github.com/msgpack-rpc/msgpack-rpc/blob/master/spec.md) over TCP or any other byte stream:

```
request       [0, msgid, method, params]
response      [1, msgid, error, result]
notification  [2, method, params]
```

On failure, the server sends `[code, message]` as the error object, where `code` is a value of `remote::error`. The client accepts any error object; errors from other msgpack-rpc implementations are reported as `procedure_failed`.

Method names that start with `remote.` are reserved for extensions, and `add_procedure` does not compile for a procedure with such a name. Those that calls and streams rely on are notifications, so that other implementations can ignore them:

```
remote.cancel  [msgid]          the caller no longer waits for the response to msgid
remote.credit  [msgid, count]   the reader of stream msgid has room for count more items
remote.item    [msgid, value]   the next item of stream msgid
```

`remote.procedures` is a request without params. Every client and server answers it with the names of the procedures that it serves, as an array of strings. An implementation that does not know it answers with an error, as for any method that it does not serve.

A stream is a request whose response ends it. The caller sends `remote.credit` with the window right after the request, and more as it takes items, in batches of at least half the window. The other side sends at most as many `remote.item` notifications as it has been granted, then the response: nil as its result when the stream is complete, or an error. Items beyond the credit fail the stream with `protocol_error`, and the reader cancels it.

## Building

Requirements: a C++20 compiler with coroutine support, CMake 3.24+ and Python 3. The dependencies are Boost (header-only parts), msgpack-cxx, and Catch2 for the tests.

The build tools, Conan and clang-tidy, are pinned in `requirements.txt`. Install them into a virtual environment:

```sh
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
```

Then build and test:

```sh
conan install . --build=missing -s build_type=Debug -s compiler.cppstd=20
cmake --preset conan-debug
cmake --build --preset conan-debug
ctest --preset conan-debug
```

On Windows, activate the environment with `.venv\Scripts\activate`. With MSVC, Conan names the configure preset `conan-default`, so configure with `cmake --preset conan-default`; the build and test presets stay `conan-debug`.

CMake options:

| Option | Default | Description |
|---|---|---|
| `REMOTE_BUILD_TESTS` | on if top-level | Build the Catch2 test suite |
| `REMOTE_BUILD_EXAMPLES` | on if top-level | Build the examples |
| `REMOTE_BUILD_BENCHMARKS` | off | Build the benchmark in `bench/`, see [Benchmark](#benchmark) |
| `REMOTE_BUILD_FUZZERS` | off | Build the libFuzzer harnesses in `fuzz/`, see [Fuzzing](#fuzzing) |
| `REMOTE_FUZZ_SECONDS` | 30 | How long each harness fuzzes when it runs as a test |
| `REMOTE_SANITIZERS` | empty | For example `address,undefined` or `thread` |
| `REMOTE_WARNINGS_AS_ERRORS` | off | Treat compiler warnings, and clang-tidy findings, as errors. Used by CI |
| `REMOTE_CLANG_TIDY` | off | Run clang-tidy on every source file while building |

### clang-tidy

The checks are configured in [`.clang-tidy`](.clang-tidy). To run them as part of a build, enable `REMOTE_CLANG_TIDY`. CMake uses the clang-tidy from `.venv` if it exists:

```sh
cmake -S . -B build/tidy -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake \
      -DCMAKE_BUILD_TYPE=Debug -DREMOTE_CLANG_TIDY=ON
cmake --build build/tidy
```

To check without rebuilding, run it over the compilation database of an existing build:

```sh
run-clang-tidy.py -p build/Debug -quiet "$PWD/(src|tests|examples)/.*"
```

### Sanitizer builds

Use a separate build directory, reusing the toolchain file that `conan install` generated:

```sh
cmake -S . -B build/tsan -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake \
      -DCMAKE_BUILD_TYPE=Debug -DREMOTE_SANITIZERS=thread
cmake --build build/tsan
cd build/tsan && TSAN_OPTIONS=halt_on_error=1 ctest --output-on-failure
```

`halt_on_error=1` stops at the first data race. Without it, ThreadSanitizer reports the race and continues, and the corrupted state can hang the test instead of failing it. For `address,undefined`, use a second build directory. UndefinedBehaviorSanitizer would also report and continue, so the build stops it at the first finding with `-fno-sanitize-recover=undefined`.

Sanitizer builds define `BOOST_ASIO_DISABLE_SMALL_BLOCK_RECYCLING`. Asio otherwise keeps small blocks that are freed in a cache of the thread, for reuse, and AddressSanitizer would not see them freed.

CI builds and tests with GCC and Clang on Linux, with Apple Clang on macOS and with MSVC on Windows. It also runs the tests under AddressSanitizer, UndefinedBehaviorSanitizer and ThreadSanitizer, runs clang-tidy with findings treated as errors, and runs each fuzzer for a minute.

### Fuzzing

Two [libFuzzer](https://llvm.org/docs/LibFuzzer.html) harnesses in [`fuzz/`](fuzz) feed random bytes to the code that reads what the other side sends:

- `fuzz_parse_message` unpacks the bytes as one msgpack value and parses it as a message: with `parse_message`, the parsers of the params of the extensions, and the conversion of error objects.
- `fuzz_receive` writes the bytes through an in-memory pipe to a connection, whose `receive` reads them as messages within its limits. The first two bytes choose how many bytes a read gets at most and which limits apply.

Both run under AddressSanitizer and UndefinedBehaviorSanitizer. An exception that the code does not promise to throw is a finding as well, and so is an allocation beyond the malloc limit of libFuzzer. With the element limits taken out, `fuzz_receive` finds the bug that 0.3.0 fixed within a second: a message of a few bytes that made the unpacker reserve gigabytes.

The harnesses need Clang with libFuzzer. On Linux, the Clang of the distribution has it: configure with `-DCMAKE_CXX_COMPILER=clang++ -DREMOTE_BUILD_FUZZERS=ON`. Apple Clang has none, but the Clang of LLVM from Homebrew does. With its libc++, msgpack-cxx 7.0.0 needs `-include type_traits`, since it uses `std::remove_volatile` without including `<type_traits>`:

```sh
cmake -S . -B build/fuzz -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake \
      -DCMAKE_BUILD_TYPE=Debug -DCMAKE_CXX_COMPILER="$(brew --prefix llvm)/bin/clang++" \
      -DCMAKE_CXX_FLAGS="-include type_traits" -DREMOTE_BUILD_FUZZERS=ON
cmake --build build/fuzz
cd build/fuzz && ctest -R fuzz --output-on-failure
```

`REMOTE_BUILD_FUZZERS` builds with `address,undefined`, unless `REMOTE_SANITIZERS` names other sanitizers. As tests, the harnesses fuzz for `REMOTE_FUZZ_SECONDS` each, 30 by default, starting from the seeds in `fuzz/corpus`, which `fuzz/seeds.py` writes. To fuzz for longer, run a harness yourself, with a directory for the inputs it finds first and the seeds second:

```sh
build/fuzz/fuzz/fuzz_receive -dict=fuzz/msgpack_rpc.dict build/fuzz/fuzz/corpus/receive fuzz/corpus/receive
```

A finding stops the harness, which writes the input to a file named `crash-…` or `oom-…`. Passing that file to the harness runs the input again; with `-minimize_crash=1`, the harness shrinks it.

### Benchmark

[`bench/bench_calls.cpp`](bench/bench_calls.cpp) measures the calls per second between a client and a server over loopback TCP, each on an `io_context` and a thread of its own. Its scenarios make one call at a time, 64 calls in flight, and 16 calls of 64 KiB in flight, and read streams with windows of 1, 16 and 256 items, where an item counts as a call. Build it in a release build:

```sh
conan install . --build=missing -s build_type=Release -s compiler.cppstd=20
cmake --preset conan-release -DREMOTE_BUILD_BENCHMARKS=ON
cmake --build --preset conan-release --target bench_calls
build/Release/bench/bench_calls 5
```

Each scenario runs as often as the argument says, 5 times by default, on a connection of its own. The table shows the median and the range of the runs.

### Using remote in your project

As a Conan package:

```sh
conan create . -s compiler.cppstd=20
```

```cmake
find_package(remote REQUIRED CONFIG)
target_link_libraries(app PRIVATE remote::remote)
```

`cmake --install` also installs a CMake package config, for use without Conan.

## Design

- **One strand per connection.** Each connection, on client and server, runs on its own strand. Its reads, writes and bookkeeping are serialized without locks. Handlers for different server connections can run in parallel if the `io_context` runs on several threads, so handlers that share state must synchronize. `kv_store` in the example shows one way, with a strand.
- **One session per connection.** Client and server share the code that serves a connection. A session sends calls and matches the responses to them by message ID, and it runs the handlers for the calls it receives. It allocates message IDs on its strand, and skips those still in use. An ID stays in use until its response arrives, even after its call has been cancelled or has timed out, so a late response never reaches another call. A `peer` refers to its session through a `weak_ptr`, so a handler that keeps one does not keep the connection alive, and no cycle of `shared_ptr`s can form.
- **Write queue.** While a write is in flight, outgoing messages wait in a queue. When the write completes, everything queued goes out together in one gathering write. Messages are not copied into one buffer for that: each message's header is packed for it, and the arguments or the result follow as they were serialized.
- **Backpressure in the read loop.** A call from the other side holds its place among the calls in flight until the message that answers it leaves the write queue: the place is a small token that frees itself when destroyed, and the queued response carries it. The memory of the request is freed sooner, once the handler is done. At the limit, the read loop waits on a timer that never expires, and freeing a place cancels that wait. Because only the read loop delivers responses, it reads on while this side waits for some, and refuses the calls that find no place.
- **Handlers on other executors.** For a handler registered with an executor, the coroutine that serves the call converts the arguments on the strand, then `co_spawn`s the part that calls the handler and serializes the result onto the executor, and awaits it. When that part is done, the awaiting coroutine resumes on the strand: a coroutine always resumes on its own executor. The call's cancellation slot is not passed on, since it would be signalled on the strand while the handler runs on the executor; the handler reads the atomic flag behind `context::cancelled()` instead.
- **Graceful stop with the same parts.** A session that drains refuses every call, as if none found a place. A coroutine waits on another timer used as a signal until the last call in flight frees its place; since a place is freed only once the response has been written, every response is out by then. The connection then stops taking messages, writes what it has queued, and closes. `server::async_stop` is a coroutine spawned with the caller's completion token, so it supports every token, and cancellation through the token's cancellation slot.
- **Coroutines for the loops.** The accept loop, the read loop of each connection and each call from the other side are coroutines.
- **Calls as composed operations.** `async_call` is an operation composed with `async_compose` rather than a coroutine, so that it respects what its completion handler is associated with. Its state is allocated with the handler's associated allocator, and freed before the handler is called. The call starts on the connection's strand and waits there on a timer, which the reader cancels when the response arrives; it completes on the handler's associated executor, or the strand for a handler that has none. The operation itself runs only on that executor, since running it clears its cancellation slot, where a cancellation may arrive meanwhile; on the strand, it is carried along by handlers whose associated executor is the strand. A cancellation is forwarded to the strand, and the state is freed only once every forwarded cancellation has run there. While it waits, a call keeps the handler's executor busy. It starts right away when the caller runs on the strand already, so that a call that a handler makes goes out before what the handler sends after it.
- **Streams with credit.** A stream is registered with the session under its message ID, like a call, and the session holds the stream's state while it is registered, so that the reader can append the items as they arrive; the state refers to the session through a `weak_ptr`. `async_next` is composed like `async_call`, from the same steps: it takes the oldest item, or waits on a timer that the reader cancels when an item or the end arrives. Taking items grants credit in batches. On the other side, the coroutine that serves the call asks the generator for an item, waits until there is credit for it, and sends it as a notification. It waits on a timer too, which `remote.credit` cancels, and while it waits, the read loop does not pause at the limit of calls in flight.
- **Eager serialization.** `add(1, 2)` serializes the arguments immediately, so the arguments never need to outlive an asynchronous call.
- **Large values stay in the read buffer.** Strings, binaries and extension values of 64 KiB or more refer to the buffer they were read into; smaller ones are copied. A small value therefore never keeps a whole read buffer alive while its request is being handled.

## Documentation

`docs/` contains a system handbook and a guided tour through the code, both in German and written in [Typst](https://typst.app). They read the sources, so build them from the repository root:

```bash
typst compile --root . docs/handbuch/handbuch.typ   # architecture, design, decisions
typst compile --root . docs/tour/tour.typ           # the code, station by station
```

The tour is also available as a [CodeTour](https://marketplace.visualstudio.com/items?itemName=vsls-contrib.codetour) for VS Code in `.tours/remote.tour`. It is generated by `docs/tour/codetour.py`.

## License

MIT
