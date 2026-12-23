# test-proxy results

Latest run: **2026-12-23 21:42:51 CST**, Darwin 27.3.0, Python 3.9.23.

**Result: 131 CHECK PASS / 0 CHECK FAIL / 0 CHECK SKIP — OVERALL: PASS** (exit code 0).

- Full transcript: `results/latest/run.log` (symlink -> `results/20261223-214251/`).
- Per-run stdout/stderr: `results/latest/artifacts/` (78 files).
- Synthetic bottles, wine logs and counters: `results/latest/tmp/`.
- Exit code file: `results/latest/exit_code` = 0.
- Reproduce: `cd test-proxy && ./run-tests.sh` (rerun takes ~4 s).

Nothing here ran real wine/Steam or touched the live bottle: `CROSSOVER_APP` points at
`test-proxy/stub`, `CROSSOVER_BOTTLES_DIR` at synthetic bottles under the results dir, and
the stub wine only edits synthetic `user.reg` fixtures.  The real `CROSSOVER_APP`,
`CROSSOVER_BOTTLES_DIR` and live `game` bottle were only read (never written).

## Harness

- `run-tests.sh` — bash wrapper: creates the result dir, runs `run_tests.py`, tees `run.log`,
  writes `exit_code`, updates `results/latest`.
- `run_tests.py` — Python driver + an independent user.reg parser used only for assertions.
- `stub/Contents/SharedSupport/CrossOver/bin/wine` — stub CrossOver `wine`; parses
  `--bottle`, `--no-update`, `reg add|delete|import|query`, and `cmd /c echo %WINEPREFIX%`.
  It resolves the bottle exactly like CXBottle.pm `find_bottle()` (CX_BOTTLE_PATH searched
  for `<dir>/<bottle>/system.reg`; when CX_BOTTLE_PATH is absent it falls back to
  `STUB_DEFAULT_BOTTLE_PATH`, the decoy dir).  Edits are line-targeted (only the named
  value block is replaced/inserted/deleted; all other bytes preserved).  Logs one JSON line
  per invocation (argv + CX_BOTTLE_PATH + CX_BOTTLE + resolved bottle dir + rc).
  Test knobs: `STUB_WINE_FAIL_AT` (1-based call number), `STUB_WINE_DROP_VALUE` (silent
  write drop), `STUB_WINE_LOG`, `STUB_WINE_COUNTER`.
- Fixtures (built by `run_tests.py`): `missing3` = backup-like (ProxyEnable=0 only, the other
  three values missing, no Connections key) and `all4` = all four present with custom values
  (multiline hex DefaultConnectionSettings, a sibling value in Connections, sentinel keys).
  The default DCS bytes are checked against the 100-byte value observed in the live bottle;
  the same value is also recomputed from the proxy/bypass encoding.

## Requirement -> checks

| Requirement | Checks in run.log |
|---|---|
| (a) snapshot records type + present/missing + value | `a: snapshot state == applied`, `schema`, `created_at`, `bottle`; `a: snapshot ProxyEnable: present=true type=REG_DWORD value=0`; `a: snapshot ProxyServer/ProxyOverride/DefaultConnectionSettings: present=false ...`; `a: snapshot values equal the state parsed before the change` |
| (b) apply -> unset restores exactly | `a: applied: ...`; `b: state after unset == original four-value state`; `b: originally-missing values are deleted, not left as defaults`; `b: ProxyEnable byte-value restored to dword:00000000 exactly`; `b2: all four originals restored exactly (types + values + bytes)`; `b2: binary original restored byte-for-byte` |
| (c) custom CROSSOVER_BOTTLES_DIR + decoy | `c: every wine invocation received CX_BOTTLE_PATH == custom CROSSOVER_BOTTLES_DIR`; `c: every wine invocation received CX_BOTTLE == game`; `c: every wine invocation resolved to the custom-dir bottle (not the decoy)`; `c: same-named decoy bottle user.reg is unchanged`; `c: sibling bottle user.reg is unchanged`; `c: snapshot written inside the custom-dir target bottle only` (dir name contains a space) |
| (d) wine failure on a later call -> rollback | `d: set exits non-zero when the 4th wine call (reg import) fails`; `d: rollback restored the previous four-value state exactly`; `d: snapshot state is consistent: restored ...`; `d: after rollback, retrying set succeeds`; d2: failed `reg query` readback, silently dropped write, and WINEPREFIX probe mismatch each roll back |
| verification path itself | `a: verification read all 4 values via wine reg query and ran the WINEPREFIX probe`; `d2: stderr reports the WINEPREFIX probe mismatch`; `d2: stderr reports a readback mismatch` |
| (e) idempotent unset | `e: second unset exits 0 (idempotent)`; `e: second unset says already restored`; `e: second unset changed nothing and invoked no wine` |
| (f) missing snapshot | `f: unset without snapshot exits non-zero`; `f: error message says there is no proxy snapshot`; `f: user.reg unchanged`; `f: no wine was invoked`; malformed snapshot -> non-zero clear error, no change; set refuses an invalid snapshot |
| (g) unrelated user.reg lines untouched | `g: after set every unrelated user.reg line is untouched (not a whole-file rewrite)`; `g: unrelated lines identical after unset (whole file minus the target blocks)`; `g: sibling value in Connections untouched`; `g: sentinel sections before/after untouched`; `g: neighbouring User Agent value untouched` |
| (h) bad bottle name rejected | `h: set rejects bad bottle name '../evil'`, `'a/b'`, `'..'`, `'.'`; unset likewise; no args -> usage exit 2; non-existent bottle; no cxbottle.conf; no user.reg; `h: rejected calls never invoked wine` |
| extra | custom `[host:port]` + `CX_PROXY_BYPASS` (i); `a: set while snapshot state=applied exits non-zero` and touches nothing; `a: set after a successful unset is allowed (fresh snapshot)`; `b2: fresh snapshot captured the current ProxyEnable=5`; unset failure -> revert to pre-restore applied state, snapshot stays applied, retry succeeds (5b) |

## Notes / limits

- No real Wine integration was run here (and none was allowed): real `wine reg query` output
  parsing and the real WINEPREFIX probe were written against Wine's reg/query.c format but
  are only exercised through the stub.  A live run on a clone bottle is still the final
  integration check.
- Wine flushes the registry lazily; both scripts poll the on-disk user.reg up to
  `CX_PROXY_VERIFY_TIMEOUT` (default 60 s; tests set 2 s).  Immediate readback comes from
  `wine reg query`; the disk re-parse follows after the flush.
- In the missing3 scenario, after unset the created empty
  `.../Internet Settings/Connections` key remains in user.reg (Wine reg delete removes the
  value; the key had been created by reg import).  The four values are exact, all original
  lines are preserved; the all4 scenario strip-compare is byte-identical.
- Snapshot state transitions: (none|restored) --set--> applied --unset--> restored; a failed
  apply rolls back and marks restored; a failed unset reverts to the applied state and keeps
  state=applied (last_error recorded); retry is safe.

## Files

- `ops/set-wine-proxy.sh` (rewritten)
- `ops/unset-wine-proxy.sh` (new)
- `test-proxy/run-tests.sh`, `test-proxy/run_tests.py`, `test-proxy/stub/.../bin/wine`, `test-proxy/RESULTS.md`
- `test-proxy/results/latest/` (transcript + artifacts + tmp bottles)
