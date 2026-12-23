# bindloopback — constrained loopback pre-bind for macOS `connect(2)`

`bindloopback.dylib` is a small DYLD interposer for `connect(2)` that works around
the macOS 27.3 behaviour where a non-blocking loopback `connect()` returns
`EINPROGRESS` before the kernel assigns an ephemeral local port: a caller that
reads `getsockname()` immediately after `connect()` sees port `0`.  For
wineserver this becomes a `127.0.0.1:0 -> 127.0.0.1:64064` TCP entry, which
Steam's WebUITransport rejects (`0x3008`).

The fix is a single pre-bind: for an **unbound** `SOCK_STREAM` socket whose
destination is **loopback**, call `bind(fd, wildcard same family, port 0)` first,
then call the real `connect()` exactly once with the caller's original
`addr`/`len`.  Nothing else is changed, and every condition is required (fail
closed).

This directory only builds and documents the dylib; it does not touch the
bottle, CrossOver.app, or any live process.  Injection is done by the wrapper
outside this directory (DYLD_INSERT_LIBRARIES, wineserver only).

**Scope.**  The interposer is loaded only into this bottle's wineserver, and it
applies to **all eligible loopback `SOCK_STREAM` connections of that
wineserver** — not only Steam's connections (the `0x3008` symptom was observed
on Steam's WebUITransport), and never to any other process.

## Files

| file | purpose |
|---|---|
| `bindloopback.c` | interposer source (single translation unit, no deps) |
| `build.sh` | builds `bindloopback.dylib` with clang (arm64 + x86_64), ad-hoc codesigns |
| `bindloopback.dylib` | built artifact; `sha256 0fe69dd2…f32b88732`, `lipo -archs` = `x86_64 arm64` |
| `README.md` | this file |

Tests live in `../test-bindloopback/` (`run-tests.sh`, `bltest.c`, captured
`results/latest/`).

## Build

```sh
cd ops/bindloopback
./build.sh
```

`build.sh` runs, with no external dependencies beyond the Xcode command line
tools:

```sh
clang -dynamiclib -O2 -fPIC -fno-common -Wall -Wextra \
    -mmacosx-version-min=11.0 -arch arm64 -arch x86_64 \
    -Wl,-install_name,@rpath/bindloopback.dylib \
    -o bindloopback.dylib bindloopback.c
codesign --force --sign - --timestamp=none -i local.bindloopback bindloopback.dylib
```

Result: a universal Mach-O (`x86_64 arm64`), ad-hoc signed, linking only
`/usr/lib/libSystem.B.dylib`, with one 16-byte `__DATA,__interpose` record per
slice.  `nm -gU` is empty: the dylib exports no `connect` symbol and only
interposes via the `__interpose` section.  The build is reproducible; the
built artifact has the sha256 shown above.

## Intended loading (done by the bottle-local wrapper, not here)

Inject only into the wineserver child, never globally:

```sh
DYLD_INSERT_LIBRARIES=/abs/path/ops/bindloopback/bindloopback.dylib \
CX_BINDFIX_LOG=/abs/path/logs/bindloopback.log \
/path/to/wineserver.real "$@"
```

The target image must allow dyld environment insertion (no hardened runtime /
library-validation block; the bottle-local wrapper over a re-signed copy exists
for this).  Do not export `DYLD_INSERT_LIBRARIES` in the bottle or user
environment.  Do not set `CX_BINDFIX_TEST_FAIL_BIND` outside the test harness.

The bottle-local wrapper (`../wineserver-wrapper`) does exactly this.  It leaves
diagnostics off by default; see “Wrapper diagnostics” below.

## Eligibility — pre-bind only when ALL of these hold

1. `addr != NULL` and `len >= offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t)`
   (2 on Darwin, where `sa_len` precedes `sa_family`) so the family field is
   safe to read; `sa_family` is `AF_INET` or `AF_INET6`; and `len` is at least
   the size of the matching `sockaddr_in` / `sockaddr_in6`.  Otherwise the
   call is left to the real `connect` (`invalid-address` for `len < 2`,
   `address-too-short` for a truncated IP address).
2. destination is loopback:
   - IPv4: `127.0.0.0/8` (first octet 127),
   - IPv6: `::1` (`IN6_IS_ADDR_LOOPBACK`),
   - IPv6 IPv4-mapped: `::ffff:127.0.0.0/8`.
3. `getsockopt(fd, SOL_SOCKET, SO_TYPE)` succeeds and equals `SOCK_STREAM`.
4. `getsockname(fd)` succeeds, its family equals the destination family, its
   port is `0`, and its address is the wildcard address for that family
   (`0.0.0.0` or `::`).

All reads of a caller-supplied sockaddr go through one helper,
`cxbl_sa_family(sa, len)`, which returns `-1` unless `len` covers the family
field; no field is read before its length check.  `cxbl_log_dst` and
`cxbl_format_sa` follow the same rule and print `dst=` only when the full
address size is present.

If any probe fails or any condition is false, the wrapper logs the skip reason
(if logging is on), restores the entry errno, and calls the untouched original
`connect(fd, addr, len)` — zero `bind()` calls.

Non-loopback, already-bound, UDP (and any non-stream socket), and non-IP
(`AF_UNIX` etc.) destinations therefore never reach `bind()`.

## What happens on the eligible path

```text
entry_errno = errno
probe SO_TYPE, getsockname, loopback classification ...   (all errno-neutral)
bind(fd, wildcard-of-family : 0)
    on failure: log bind-failed (errno), errno = entry_errno,
                rc = connect(fd, addr, len)  <-- exactly once, original args
                log bind-failed-result, errno = rc's errno, return rc
    on success: log action=prebind local=<chosen addr:port>
                errno = entry_errno
                rc = connect(fd, addr, len)  <-- exactly once, original args
                log action=prebind-result rc=... errno=...
                errno = rc's errno, return rc
```

The return value is exactly the real `connect()` return value, and the errno
seen by the caller is exactly the real `connect()` errno (for skipped paths the
entry errno is restored before calling it; for the pre-bind path any errno left
by probes/logging is overwritten before the call).  There is no retry, no
second `connect`, and the caller's `addr`/`len` are never modified.

### Why there is no recursion

The interpose record is the standard dyld pair:

```c
__attribute__((used)) static struct { const void *replacement; const void *replacee; }
    _cxbl_interpose_connect __attribute__((section("__DATA,__interpose"))) =
        { (const void *)&cxbl_connect, (const void *)&connect };
```

dyld interposes the `connect` references of *other* images; a `connect()` call
made from inside the interposing image itself is not interposed and reaches
libSystem's original `connect`.  That is the standard dyld interposer pattern.
The tests confirm it empirically: each connect produces one `prebind` (or
`skip`) decision and, for prebound sockets, exactly one `prebind-result`, not a
recursion.  The dylib also exports no `connect` symbol, so it cannot shadow or
replace libc beyond the section mechanism.

## Safety properties

- **Narrow predicate.** `bind()` is reachable only when all four eligibility
  checks above pass.  Loopback + stream + unbound only.
- **Length-checked sockaddr reads.**  The family field is read only after
  checking `len` against `offsetof(struct sockaddr, sa_family) +
  sizeof(sa_family_t)`; full-address fields only after the full `sockaddr_in`
  / `sockaddr_in6` size check.  The same rule applies in every log helper.
- **Exactly one bind, at most.**  A single `bind(fd, wildcard, port 0)` for the
  destination's family; no retries and no alternative addresses/ports.
- **Original result authoritative.**  `connect()` is always called exactly once
  with the caller's original `(fd, addr, len)`; its return value and errno are
  returned to the caller unchanged.  Even when the loopback connect is refused
  after a successful pre-bind, the caller still gets `-1/ECONNREFUSED`.
- **Fail closed.**  Any failed probe (`getsockopt`, `getsockname`, unparsable
  local address, family mismatch) or a failed `bind` falls back to the original
  connect path; no error is invented or swallowed.
- **errno neutral probes.**  Entry errno is saved once and restored before the
  original call; after the call, the connect result's errno is restored around
  logging.
- **No stdio / no allocator in the interposed path.**  Log lines are assembled
  in a fixed 1 KiB stack buffer; there is no `printf`/`fopen`/`malloc` (not even
  `snprintf`) on this path.  Logging is a raw
  `open(O_WRONLY|O_CREAT|O_APPEND|O_CLOEXEC, 0644)` + `flock` + `write` +
  `close`; failures are ignored.
- **Opt-in only, capped.**  No logging work (no file creation, no open) unless
  `CX_BINDFIX_LOG` is set and non-empty.  No crash when it is unset, or when
  the path cannot be opened.  Appends stop at `CX_BINDFIX_LOG_MAX_BYTES`
  (default 1 MiB): a line is written only if the whole line fits below the
  cap, so the file never exceeds it and never ends with a partial line.
- **Thread safe.**  No shared mutable state on the decision path; each log line
  is written through its own O_APPEND fd under `flock`, so concurrent connects
  do not interleave lines.  Tested with 8 threads x 20 connects: 320/320 lines
  intact, all ports bound.
- **No process/global state changes.**  No signals, no fds left open, no
  environment or socket-option changes; it does not touch listeners, UDP
  sockets, already-bound sockets, or non-loopback traffic.

## Logging — opt-in via `CX_BINDFIX_LOG` (capped, sensitive)

```sh
CX_BINDFIX_LOG=/abs/path/bindfix.log   # append-only audit log
CX_BINDFIX_LOG_MAX_BYTES=1048576        # optional size cap (default 1 MiB)
```

Unset or empty -> no logging at all.  Every decision is one newline-terminated
line; `ts_ms` is epoch milliseconds, `tid` is from `pthread_threadid_np`.

The file is capped at `CX_BINDFIX_LOG_MAX_BYTES` (positive decimal byte count;
defined default `1048576` = 1 MiB; unset, empty, invalid or 0 -> default).
The current size is checked under the `flock` before each append, and a line is
written only when the **whole** line fits below the cap.  Once the cap is
reached, nothing more is appended (no partial line, no crash).  A `prebind`
line can be kept without its following `prebind-result` line when the cap is
hit between the two.

**Privacy.**  The log contains destination addresses (loopback `dst=`/`local=`
endpoints, and also non-loopback destinations in `action=skip
reason=non-loopback` lines), plus PID/TID.  Treat it as sensitive: enable only
for short-term diagnostics and delete it afterwards.  The bottle-local wrapper
keeps logging off by default; `CXFIX_LOG=1` is the short-term opt-in (see
“Wrapper diagnostics” below).

Actions and fields (fields appear in this order where present):

| action | meaning | extra fields |
|---|---|---|
| `prebind` | all conditions met; `bind()` succeeded, about to call real connect | `socktype=stream`, `local=<addr>:<port>` (chosen port) |
| `prebind-result` | result of the real `connect()` after a prebind | `rc=`, `errno=` |
| `skip` | no bind; original connect untouched | `reason=`, optional `socktype=`, `local=`, `probe_errno=` |
| `bind-failed` | `bind()` failed; falls back to original connect | `stage=bind errno=`, optional `trigger=test-hook` |
| `bind-failed-result` | result of the original connect after that failure | `rc=`, `errno=` |

`reason=` values for `skip`: `invalid-address`, `non-ip`, `address-too-short`,
`non-loopback`, `getsockopt-failed`, `not-stream`, `getsockname-failed`,
`local-family-mismatch`, `local-address-too-short`, `local-unparsed`,
`already-bound`, `bound-local-address`.

`family=-1` in a skip line means the length was too short to carry a family
field, so `sa_family` was not read and no `dst=` is printed (`invalid-address`).
Truncated IP addresses print their family (`AF_INET`/`AF_INET6`) with reason
`address-too-short` and also no `dst=`.

Examples from the captured test run:

```text
ts_ms=1798027176508 pid=9683 tid=6634238 fd=4 dst=127.0.0.1:55904 family=AF_INET socktype=stream action=prebind local=0.0.0.0:55905
ts_ms=1798027176508 pid=9683 tid=6634238 fd=4 dst=127.0.0.1:55904 family=AF_INET action=prebind-result rc=-1 errno=36
ts_ms=1798027176589 pid=9730 tid=6634327 fd=4 dst=[::1]:55937 family=AF_INET6 socktype=stream action=prebind local=[::]:55938
ts_ms=1798027176637 pid=9757 tid=6634377 fd=3 dst=203.0.113.1:9 family=AF_INET action=skip reason=non-loopback
ts_ms=1798027176675 pid=9766 tid=6634395 fd=4 dst=127.0.0.1:55941 family=AF_INET socktype=stream action=skip reason=already-bound local=127.0.0.1:55942
ts_ms=1798027176697 pid=9775 tid=6634414 fd=4 dst=127.0.0.1:57383 family=AF_INET socktype=dgram action=skip reason=not-stream
ts_ms=1798027176714 pid=9780 tid=6634424 fd=4 family=AF_UNIX action=skip reason=non-ip
ts_ms=1798027176721 pid=9784 tid=6634432 fd=-1 dst=127.0.0.1:9 family=AF_INET action=skip reason=getsockopt-failed probe_errno=9
ts_ms=1798027176746 pid=9792 tid=6634448 fd=4 dst=127.0.0.1:55945 family=AF_INET socktype=stream action=bind-failed stage=bind errno=13 trigger=test-hook
```

Useful readings:

```sh
grep -c ' action=prebind ' "$LOG"            # how many sockets got a pre-bound port
grep ' action=prebind ' "$LOG" | tail        # chosen local ports (local=0.0.0.0:PORT / [::]:PORT)
grep ' action=skip ' "$LOG" | sed -E 's/.*reason=([a-z-]+).*/\1/' | sort | uniq -c   # skip reasons
grep ' action=bind-failed ' "$LOG"          # fallbacks; trigger=test-hook means the test hook fired
```

Reading notes:

- `local=` in a `prebind` line is `getsockname()` right after our `bind()`, i.e.
  the wildcard address with the chosen non-zero port (`0.0.0.0:55905` for IPv4,
  `[::]:55938` for IPv6 and the v4-mapped case).  After `connect()` returns, the
  local address becomes `127.0.0.1:55905` / `[::1]:55938`; the test driver checks
  that the non-zero port equals the one logged here.
- `prebind-result` carries the real `connect()` result: for non-blocking
  loopback connects expect `rc=-1 errno=36` (EINPROGRESS); a blocking connect
  expects `rc=0 errno=0`; refused loopback expects `rc=-1 errno=61`.
- A `skip` with `reason=already-bound local=...` shows a non-zero port was
  already present and was left alone.
- If `CX_BINDFIX_LOG` is not set there are no lines — that is expected.

## Wrapper diagnostics — off by default, short-term opt-in

`../wineserver-wrapper` does **not** set `CX_BINDFIX_LOG` and does **not**
append `wrapper-invocations.log` by default.  To turn diagnostics on for a
short debugging session:

```sh
CXFIX_LOG=1 <how you launch Steam>       # wrapper sets CX_BINDFIX_LOG=$here/bindfix.log
                                         # and enables wrapper-invocations.log
CX_BINDFIX_LOG=/abs/path/bindfix.log     # explicit path: still honored, also
                                         # enables the invocation log
```

- `CXFIX_LOG=1` (any value other than empty/`0`) sets
  `CX_BINDFIX_LOG=$here/bindfix.log` and enables the wrapper invocation log.
- An explicit non-empty `CX_BINDFIX_LOG` is never overwritten; it also enables
  the invocation log.
- Both logs are capped by `CX_BINDFIX_LOG_MAX_BYTES` (default `1048576`).  The
  wrapper appends an invocation line only if the whole line fits below the cap.
- With neither variable set, the wrapper creates neither log file.

`wrapper-invocations.log` lines are
`YYYY-MM-DD HH:MM:SS args=<wineserver arguments>` (no destination addresses,
but the interposer log does contain them).  Delete both logs after use.

## Test-only hook

`CX_BINDFIX_TEST_FAIL_BIND=1` makes the pre-bind path behave as if `bind()`
had failed with `EACCES` (13) **without calling bind**, logging
`action=bind-failed stage=bind errno=13 trigger=test-hook`, and then calling the
original `connect()` once.  It exists only to exercise the bind-failure fallback
and must never be set in normal use (unset/empty/`0` = off).  In the test suite
the hook case confirms: blocking connect still succeeds and is accepted;
non-blocking connect still returns EINPROGRESS with port 0 and then completes;
`ECONNREFUSED` is still returned by the original connect.  It never changes the
other skip paths.

## Tests

```sh
cd ../test-bindloopback
./run-tests.sh                                  # writes results/<stamp>/
```

The latest captured run: **142 CHECK PASS, 0 CHECK FAIL, 0 CHECK SKIP**
(`test-bindloopback/results/20261223-213522/run.log`, symlinked as
`results/latest`; the earlier 93-check run is kept in
`results/20261223-195935/`).  See `../test-bindloopback/RESULTS.md` for the
numbers and raw artifacts.  Key outcomes:

- baseline (no interposer), 30 iterations: 30/30 `connect` -> `EINPROGRESS`, and
  immediate `getsockname()` port was **0 in 30/30**; after wait, non-zero in
  30/30 (deterministic in this run).
- with interposer, 30 iterations: 30/30 `EINPROGRESS`, port **non-zero in 30/30**
  before wait, and every value equals the `local=` port logged at prebind.
- IPv4 loopback, IPv6 `::1`, IPv4-mapped `::ffff:127.0.0.1`: pre-bind, connect
  succeeds, accepted; post-connect local port non-zero and matches the log.
- non-loopback (`203.0.113.1:9`, `[2001:db8::1]:9`): `action=skip reason=non-loopback`,
  zero prebind lines.
- already-bound: skip, bound port unchanged (55942 -> 55942).
- UDP: skip `not-stream`/`dgram`, datagram round-trip still works; AF_UNIX: skip
  `non-ip`, connect still works.
- bind-failure hook and probe-failure fallback: original connect runs, its
  return/errno preserved; no crash/hang.
- Rosetta x86_64 (`arch -x86_64`, `translated=1`): baseline 10/10 port 0,
  interposer 10/10 non-zero; IPv4 loopback and non-loopback skip verified.
- sockaddr bounds (`bltest badaddr`, logging ON and OFF): 8 sub-minimal
  addresses (`len` 0, 1, NULL+0, `AF_INET` 2/8/15, `AF_INET6` 8/27) all return
  rc=-1 without crashing; with logging on there are 3 `invalid-address`
  (`family=-1`) and 5 `address-too-short` skip lines, no `dst=`, 0 prebind, 0
  malformed lines; with logging off the log stays 0 bytes.
- log cap (`CX_BINDFIX_LOG_MAX_BYTES=2048`, 80 connects): 2035-byte log, 16
  whole lines (10 prebind + 6 prebind-result), 0 malformed; 10 more connects
  append 0 bytes; cap 16 -> 0 bytes (no partial line); invalid value -> default.
- wrapper: default leaves `CX_BINDFIX_LOG` unset and creates neither log;
  `CXFIX_LOG=1` sets `$here/bindfix.log` and writes the invocation log; an
  explicit `CX_BINDFIX_LOG` is preserved; invocation log capped at 256 bytes
  (248 bytes / 8 lines after 30 calls; one more call appends 0).

## Known limits / caveats

- This is deliberately only a workaround for the loopback ephemeral-port race;
  it does not change other networking behaviour and cannot fix other causes of
  `0x3008`.
- The log cap is a hard stop, not rotation: after reaching
  `CX_BINDFIX_LOG_MAX_BYTES` the file stops growing until it is deleted or
  truncated.  Remove logs after a short debugging session.
- Only IPv4 / IPv6 loopback destinations on an unbound stream socket are
  pre-bound.  Loopback-like addresses not covered: IPv4-compatible `::127.0.0.1`
  (not treated as loopback), NAT64 etc. — those keep the original path.
- The "unbound" test is exactly the agreed definition (`getsockname`: port 0 +
  wildcard).  A second `connect()` on a socket that is still in progress and
  still reports port 0 would look unbound; in that rare case the bind may fail
  (then this returns to the original path) or bind a fresh port.  wineserver's
  one-shot connect flow does not do this.
- `DYLD_INSERT_LIBRARIES` is only honoured by targets that allow dyld env
  insertion (no hardened runtime / library-validation block).  The planned
  bottle-local wrapper re-signs its own wineserver copy ad-hoc for that reason;
  this directory does not modify CrossOver.app or the bottle.
- Built with `-mmacosx-version-min=11.0`.  Tested on macOS 27.3 (26C62) arm64
  and Rosetta 2 x86_64.  Not tested on other OS versions; slices are arm64 and
  x86_64 only.
- Non-loopback cases were tested against TEST-NET/documentation addresses, so
  only the skip path and the original connect's immediate error/EINPROGRESS
  were observed; no real remote peer was contacted.
