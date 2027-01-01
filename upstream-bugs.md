# Bugs found in dependencies

Problems this project found in pg.zig, http.zig and Zig's standard library while building and attacking the site. None has been reported upstream: the owner decided on 2027-01-01 to post nothing until the site is finished, and to review this list first. No dependency is patched or forked; each entry says what the project does instead.

Each entry says how it was found. **Reproduced** means a test or an attack set it off against a build of this project. **By reading** means the source shows it and nothing here triggered it. Line numbers are at the pinned versions: pg.zig `e3e9bed61e`, http.zig `a62b4fcc57`, Zig 0.17.1.

## pg.zig

### A database error can end the process

- **Reproduced**, on ReleaseSafe. `Conn.peekForError` (`src/conn.zig:636-640`) keeps a slice of the read buffer that holds the ErrorResponse, calls `readyForQuery()`, and only then `setErr(data)`. When Postgres sends another message before ReadyForQuery, the read reuses the buffer, `setErr` parses overwritten bytes, and `src/proto/Error.zig:64` reaches `else => unreachable`.
- Set off with lock timeouts while `alter system set timezone` and `pg_reload_conf()` ran every 0.5 s: 5 panics. Without reloads, 281 lock timeouts and no panic. A NOTICE in the same place should do the same and was not tried.
- Fix, verified by the audit with 414 lock timeouts under reloads and no panic: call `setErr(data)` first, keep its result, call `readyForQuery()`, then return the result.
- Here: a known limit. The process restarts in 61 to 215 ms with the open transaction rolled back, and no database parameter is changed while guests use the site.

### A new connection's connect and TLS handshake cannot be bounded

- **Reproduced.** `AuthOpts.timeout` and `QueryOpts.timeout` do nothing. A connection the pool opens while the database does not answer waits as long as the kernel lets it: about 127 seconds for a host that is gone, without limit for a server that accepts and never answers.
- Here: open connections get socket timeouts from `db/connect.zig`; the connect and handshake stay unbounded. See Hosting > Database in `design.md`.

### The pool hands out a connection the server already closed

- **Reproduced.** After the database restarts, the first request on each pooled connection fails, and only then does the pool replace it.
- Here: that request answers 500.

### `Conn.rollback` and failed reads leave a connection out of step

- **Reproduced.** `Conn.rollback` runs in any state and returns at the first ReadyForQuery it reads, which after a failed read is the late answer of the statement that failed. `Conn.peekForError` does not mark the connection failed when its own read fails.
- Here: only `db/connect.zig`'s `rollback` calls it, and it sends nothing after any error but a server error. The lint enforces that.

### A server that breaks the protocol can panic the client

- **By reading.** `src/conn.zig:652-656`, `src/proto/_proto.zig:76` and `src/types.zig:112, 145, 186, 279` reach `unreachable` on bytes the server chooses. An allocation failure inside `setErr` (`src/conn.zig:684-690`) leaves a dangling pointer that `deinit` frees again.
- Here: nothing; the database is our own.

## http.zig

### A request line over 8 KB burns CPU and gets no 431

- **Reproduced.** `GET /` followed by 9,000 bytes kept the single event-loop thread busy for 9.9 seconds, then the connection was reset with no response.
- Here: Caddy's header limit, set below 8 KB in package 7.

### A connection that dribbles bytes outlives the request timeout

- **Reproduced.** A connection that sends nothing is closed at about 11 seconds; one that keeps sending a byte at a time is not. With `max_conn` at 256, 300 held connections made `/healthz` take 10 seconds.
- Here: Caddy's read timeouts and request buffering in package 7, and the port reachable only from Caddy.

### Three paths that need the kernel to refuse memory

- **By reading.** A failed `epoll_ctl(ADD)` runs three cleanups that close the socket twice and reach `posix.zig:209` `unreachable` (`worker.zig:762-801`). An allocation failure in `http_mem_pool.create` returns with a mutex locked, which stops the event loop for good (`worker.zig:1689-1691`). A failed `fcntl` reaches `.keepalive => unreachable` (`worker.zig:898`).
- Here: nothing.

## Zig standard library, 0.17.1

### `std.http.Client` puts a dead connection back in its pool

- **Reproduced.** `Request.deinit` (`http/Client.zig:890-908`) marks a connection closing only once a head was received or `receiveHead` failed. When the write of the request fails first, the connection returns to the pool open, and `keep_alive = false` does not prevent it, since it is read only in `receiveHead`. Every later request to that host reuses it and fails: 320 sends, 0 accepted, against a server that reset one connection and would have answered the rest.
- Here: `connection_pool.free_size = 0` in `server/mailer.zig`, so no connection is kept.

### `std.http.Client` never writes `privileged_headers`

- **Reproduced.** `sendHead` (`http/Client.zig:989-1086`) writes `extra_headers` and the `headers` fields only, so a header given in `RequestOptions.privileged_headers` is never sent.
- Here: the API key goes in `headers.authorization`, and no redirect is followed.

### `Certificate.Bundle.rescan` succeeds with no certificates

- **Reproduced.** On Linux it returns no error when it finds no bundle file (`Certificate/Bundle.zig:96-136`), so a client starts and then fails every TLS handshake.
- Here: the server refuses to start when the bundle is empty.

### A socket read timeout panics in a Debug build

- **Reproduced.** `netReadPosix` (`Io/Threaded.zig`, near line 13078) maps the `EAGAIN` of `recvmsg` to `errnoBug`, which panics in Debug (`programmer bug caused syscall error: AGAIN`) and returns `error.Unexpected` otherwise. A blocking socket with `SO_RCVTIMEO` set returns `EAGAIN` when the timeout passes, which Linux documents. Connect a `std.Io.net.Stream`, set `SO_RCVTIMEO` to 1 second, and read from a peer that sends nothing.
- Here: `wedding-release activate` reads its health check with `poll` against one deadline and sets no socket timeout.

### `Child.kill` sends SIGTERM and then waits with no bound

- **Reproduced.** `childKillPosix` (`Io/Threaded.zig`, near line 15854) sends `SIGTERM` and calls `wait4` with no timeout, so a child that ignores `SIGTERM`, or is stopped, holds its parent for good. `std.process.run`'s timeout ends in the same call. Its name and `run`'s timeout read as a bound; whether this is a bug or the intended meaning is upstream's to say.
- Here: `aws.runBounded` polls `waitpid` against one deadline, sends `SIGKILL` at it, and never calls `Child.kill`.

### The compiler has crashed at random on the development machine

- **Seen, cause unknown.** SEGV or a heap-corruption abort inside `zig` a few times in several hundred builds, and once a cached `translate-c` binary that died with `Illegal instruction` until `.zig-cache` was removed. On one day four of five ReleaseSafe builds from an empty cache crashed, each in a different step, and the kernel log held 22 `zig` segfaults in six days across at least 10 CPUs; five more such builds an hour later all passed. CI has never shown either, and the machine may have a memory fault, so this may not be Zig's.
- Here: run the build again; clear `.zig-cache` if it repeats.
