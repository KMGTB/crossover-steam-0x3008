# bindloopback test results

Latest captured run: **2026-12-23 21:35:22 CST**, macOS 27.3 (build 26C62),
Apple Silicon (arm64) + Rosetta 2 (x86_64), Apple clang 21.0.0.

**Result: 142 CHECK PASS / 0 CHECK FAIL / 0 CHECK SKIP — OVERALL: PASS**

- Full transcript: `results/latest/run.log` (symlink -> `results/20261223-213522/run.log`)
- Per-test stdout: `results/latest/out/`
- Per-test audit logs: `results/latest/logs/`
- Exit code file: `results/latest/exit_code` = 0
- Previous run kept: `results/20261223-195935/` (93 PASS) — do not delete

Reproduce with:

```sh
cd test-bindloopback
./run-tests.sh
```

(The script rebuilds `../ops/bindloopback/bindloopback.dylib` via its `build.sh`,
recompiles `bltest` universal and `wrapper-stub.c`, then runs the checks below.)

## Baseline vs interposer — non-blocking loopback connect

`bltest nonblock 30 baseline` (no `DYLD_INSERT_LIBRARIES`) vs
`DYLD_INSERT_LIBRARIES=.../bindloopback.dylib bltest nonblock 30 expect`.
For each iteration: create an AF_INET SOCK_STREAM socket, set O_NONBLOCK,
`connect()` to a 127.0.0.1 listener, read `getsockname()` **immediately** after
`connect()` returns (before poll), then poll/complete/accept.

| measurement | baseline (no dylib) | with interposer |
|---|---|---|
| iterations | 30 | 30 |
| `connect` -> -1/EINPROGRESS (errno 36) | 30 / 30 | 30 / 30 |
| `getsockname()` port == 0 right after connect | **30 / 30** | **0 / 30** |
| `getsockname()` port != 0 right after connect | 0 / 30 | **30 / 30** |
| port != 0 after poll/wait (both) | 30 / 30 | 30 / 30 |
| connections established | 30 / 30 | 30 / 30 |

Baseline was **deterministic in this run: 30/30 immediate port 0** (not a
mixed/nondeterministic sample).  Ports with the interposer were 53560..53589;
every `port_now` value equals the `local=` port on its `action=prebind` log
line (cross-check in the harness: `cmp` of sorted lists passed).

Rosetta x86_64 baseline (10 iterations): 10/10 EINPROGRESS, 10/10 port 0;
interposer (10 iterations): 10/10 EINPROGRESS, port non-zero in 10/10.

## Per-case outcomes (this run)

| case | observation |
|---|---|
| IPv4 loopback, blocking | pre_port=0 -> post_port=53591 (listener 53590), local_addr=127.0.0.1, accepted; log `action=prebind local=0.0.0.0:53591` + `prebind-result rc=0 errno=0` |
| IPv6 `::1` | pre_port=0 -> post_port=53593 (listener 53592), local_addr=::1, accepted; log `dst=[::1]:53592 family=AF_INET6 ... local=[::]:53593` |
| IPv4-mapped `::ffff:127.0.0.1` | pre_port=0 -> post_port=53595 (listener 53594), local_addr=::ffff:127.0.0.1, accepted; log prebind family=AF_INET6 |
| non-loopback `203.0.113.1:9` (nonblock) | rc=-1 errno=36, port stays 0; log `action=skip reason=non-loopback`; **0 prebind lines** |
| non-loopback `[2001:db8::1]:9` (nonblock) | rc=-1 errno=65 (EHOSTUNREACH); log skip reason=non-loopback; 0 prebind lines |
| already-bound (bound 127.0.0.1:53597) | connect rc=0; post_port=53597 **unchanged**; log `skip reason=already-bound local=127.0.0.1:53597`; 0 prebind lines |
| UDP (datagram) | pre_port=0, post_port=50079, 1-byte send/recv OK; log `socktype=dgram action=skip reason=not-stream`; 0 prebind lines |
| AF_UNIX | connect + accept OK; log `family=AF_UNIX action=skip reason=non-ip`; 0 prebind lines |
| probe failure: `connect(-1, loopback)` | rc=-1 errno=9 (EBADF) preserved; log `action=skip reason=getsockopt-failed probe_errno=9` |
| original error preserved | connect to a closed loopback port: prebind happens, connect -> rc=-1 errno=61 (ECONNREFUSED); log `prebind-result rc=-1 errno=61` |
| bind-failure fallback (`CX_BINDFIX_TEST_FAIL_BIND=1`) | 3 simulated bind failures (errno=13 EACCES, `trigger=test-hook`): blocking connect still succeeded+accepted (post_port=53601); nonblock `port_now=0` (no bind) then completed; refused still errno=61. 3 `bind-failed` + 3 `bind-failed-result`, **0 prebind**. |
| concurrency | 8 threads x 20 blocking loopback connects: 160/160 OK; log = exactly 320 lines = 160 prebind + 160 prebind-result; **0 malformed/interleaved lines** |
| `CX_BINDFIX_LOG` unset | interposer still works (ipv4-loopback PASS); log file stays 0 bytes |
| `CX_BINDFIX_LOG` unwritable path | connect still works (ipv4-loopback PASS), no crash |
| Rosetta x86_64 (`arch -x86_64`) | `bltest arch=x86_64 translated=1`; nonblock 10/10 non-zero before wait; ipv4 loopback PASS; non-loopback skip; 10 prebind lines |
| dylib artifact | universal x86_64+arm64; ad-hoc signed (`codesign --verify` OK); 2 x 16-byte `__DATA,__interpose`; only libSystem dep; `nm -gU` empty |

### P2 hardening cases added in this run

| case (section) | observation |
|---|---|
| 18 `badaddr`, logging ON | 8 sub-minimal addresses: `len=0`, `len=1`, `len=0` with NULL, `AF_INET` with len 2/8/15, `AF_INET6` with len 8/27.  All 8 `connect()` calls return rc=-1 without crashing (errno=22 observed; errno is NOT asserted).  Log has 8 skip lines: 3 `reason=invalid-address` with `family=-1` (family field not read when len<2), 5 `reason=address-too-short` with `family=AF_INET`/`family=AF_INET6`; **no `dst=` field** for any truncated address; 0 prebind; 0 malformed lines. |
| 18 `badaddr`, logging OFF (`CX_BINDFIX_LOG` unset) | same 8 rc=-1 results, no crash; audit log stays 0 bytes. |
| 19a `log-cap` (`CX_BINDFIX_LOG_MAX_BYTES=2048`, `threads 4 20`) | 80/80 connects OK; final log **2035 bytes <= 2048**, 16 lines (10 prebind + 6 prebind-result), 0 malformed, ends with newline; 10 more connects append 0 bytes; the cap cuts between a prebind and its prebind-result line. |
| 19b `log-cap-tiny` (`=16`, `loopback4`) | connect still prebound/PASS; log is 0 bytes — a line that cannot fit is not partially written. |
| 19c `log-cap-invalid` (`=not-a-number`) | falls back to default cap; `loopback4` logs the usual 2 lines. |
| 20a `wrapper-default-off` | wrapper (with compiled stub `wineserver.real`) leaves `CX_BINDFIX_LOG` unset, still injects `DYLD_INSERT_LIBRARIES=.../bindloopback.dylib`, and creates neither `bindfix.log` nor `wrapper-invocations.log`. |
| 20b `wrapper-cxfix-log-optin` | `CXFIX_LOG=1` -> wrapper sets `CX_BINDFIX_LOG=$here/bindfix.log`; 1 invocation-log line with `args=optin-arg`. |
| 20c `wrapper-explicit-log-honored` | explicit `CX_BINDFIX_LOG=/path` preserved (not replaced); invocation log records the call. |
| 20d `wrapper-explicit-log-with-optin` | `CXFIX_LOG=1` + explicit `CX_BINDFIX_LOG` -> explicit path still wins. |
| 20e `wrapper-invocation-log-cap` (`=256`, 30 calls) | invocation log 248 bytes <= 256, 8 of 30 lines, all parseable, newline-terminated; 1 extra call appends 0 bytes. |

Dylib sha256: `0fe69dd235d6e5612c9c72822dd1c59cf8ba0312402382d0ac16485f32b88732`
(build is reproducible; same hash as `build.sh` output).  Previous dylib sha256 was
`8b994e660f777a134745e5d368479afa43b7f9be6170e1a59b94dd0ac81b0ac2`.

## Audit log totals for this run (all `logs/*.log`)

```text
action=prebind            216
action=prebind-result     212
action=skip                15
action=bind-failed          3
action=bind-failed-result   3
total lines               449
```

216 vs 212 is expected: the 19a capped log kept 10 `prebind` lines but only 6
`prebind-result` lines before hitting its 2048-byte cap.  Excluding that capped
log, prebind/prebind-result are 206/206.  All 449 lines parse with
`count_bad_lines` (0 malformed / interleaved / partial).

skip reasons: `non-loopback` x3 (IPv4, IPv6, Rosetta IPv4), `already-bound`,
`not-stream`, `non-ip`, `getsockopt-failed`, `invalid-address` x3,
`address-too-short` x5.

## Notes / caveats

- These are observations on macOS 27.3 (26C62), Apple Silicon; behavior on other
  OS versions is not claimed.
- Baseline was deterministic in this run (30/30 zero).  The harness tolerates a
  mixed baseline (it reports the distribution instead of failing), because the
  claim under test is only that the interposer makes the port non-zero.
- Non-loopback targets were TEST-NET / documentation ranges, so no real remote
  peer was contacted; only the skip path and the original connect's immediate
  error/EINPROGRESS were observed.
- A repeated `connect()` on an in-progress socket that still reports port 0
  would be classified as unbound (same definition as the agreed spec); see the
  README's known limits.
- The `CX_BINDFIX_TEST_FAIL_BIND=1` hook fires only in the bind-failure test and
  is absent from every other run.
- `badaddr` only requires rc == -1 and no crash; errno is deliberately not
  constrained (observed EINVAL=22 on this host).  Lengths below
  `offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t)` (2 on Darwin)
  must never read `sa_family`; the log then says `family=-1`.
- Log cap semantics: a line is appended only when the whole line fits below
  the cap.  When the cap is reached logging stops; a `prebind` line can remain
  without its following `prebind-result` line.  The default cap (1048576) is
  not exhausted by this suite; the mechanism is exercised with 2048/16-byte
  caps, and 19c checks that an invalid value falls back to the default.
- Wrapper checks use a compiled stub as `wineserver.real` (it only prints the
  environment); they do not run Wine.  The 1 MiB wrapper default is not
  exhausted; the cap logic is exercised with a 256-byte cap.
- The wrapper test's `DYLD_INSERT_LIBRARIES` line is verified in the stub's
  environment; actual dyld insertion is covered by the bltest cases above.
