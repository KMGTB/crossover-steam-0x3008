#!/bin/bash
# run-tests.sh - stub-based tests for scripts/collect-baseline.sh
#
# No CrossOver, wine, Steam or real lsof is used: a PATH stub for lsof, a fake
# CrossOver.app with its own bin/wine, and fake Steam transport logs all live
# in a temporary directory; the real collector runs against them.
#
# Usage: ./run-tests.sh
# Result: CHECK PASS / CHECK FAIL lines + summary.  The same text is saved to
#         results/<stamp>/run.log and results/latest -> that directory.
# Exit 0 only when there are no failures.

set -u

# Harness-side grep/awk run byte-oriented; the T5c case still passes
# LANG=C.UTF-8 LC_ALL= to the script itself to reproduce the awk locale trap.
LC_ALL=C
export LC_ALL

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$ROOT/scripts/collect-baseline.sh"

STAMP="$(date +%Y%m%d-%H%M%S)"
RESULTS="$HERE/results/$STAMP"
LOG="$RESULTS/run.log"
mkdir -p "$RESULTS"
: > "$LOG"

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf 'CHECK PASS  %s\n' "$*" | tee -a "$LOG"; }
bad() { fail=$((fail + 1)); printf 'CHECK FAIL  %s\n' "$*" | tee -a "$LOG"; }
log() { printf '%s\n' "$*" | tee -a "$LOG"; }

check_eq() { # label expected actual
  if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1: expected [$2] actual [$3]"; fi
}
check_rc() { # label expected actual
  check_eq "$1 exit code" "$2" "$3"
}
check_file_has() { # label file fixed-string
  if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1: missing [$3] in $(basename "$2")"; fi
}
check_file_lacks() { # label file fixed-string
  if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1: unexpected [$3] in $(basename "$2")"; else ok "$1"; fi
}
check_file_re() { # label file regex
  if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1: regex not found [$3] in $(basename "$2")"; fi
}

# Extract just the "--- host lsof ... ---" rows of an output file.
# (The wine netstat section deliberately keeps ALL loopback rows.)
lsof_rows_only() { # $1 = output file, $2 = dest
  LC_ALL=C awk '/^--- host lsof:/ { inl = 1; next } /^--- wine netstat/ { inl = 0 } inl && NF { print }' "$1" > "$2"
}

log "collect-baseline.sh test suite - $(date '+%Y-%m-%d %H:%M:%S')"
log "script: $SCRIPT"
log ""

WORK="$(mktemp -d "${TMPDIR:-/tmp}/collect-baseline-test.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/fixtures" "$WORK/empty-logs" "$WORK/emptybin" "$WORK/no-such-app"
mkdir -p "$WORK/app/Contents/SharedSupport/CrossOver/bin"

# --- stub lsof: records argv, prints $FAKE_LSOF_FIXTURE, exits $FAKE_LSOF_RC ---
cat > "$WORK/bin/lsof" <<'STUB_LSOF'
#!/bin/bash
if [ -n "$FAKE_CALL_LOG" ]; then
  {
    printf 'lsof argv:'
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\n'
  } >> "$FAKE_CALL_LOG"
fi
if [ -n "$FAKE_LSOF_FIXTURE" ] && [ -f "$FAKE_LSOF_FIXTURE" ]; then
  cat "$FAKE_LSOF_FIXTURE"
fi
exit "$FAKE_LSOF_RC"
STUB_LSOF
chmod +x "$WORK/bin/lsof"

# --- stub CrossOver wine at <fake app>/Contents/SharedSupport/CrossOver/bin/wine ---
cat > "$WORK/app/Contents/SharedSupport/CrossOver/bin/wine" <<'STUB_WINE'
#!/bin/bash
if [ -n "$FAKE_CALL_LOG" ]; then
  {
    printf 'wine self: %s\n' "$0"
    printf 'wine argv:'
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\nCX_BOTTLE=%s\nCX_BOTTLE_PATH=%s\n' "$CX_BOTTLE" "$CX_BOTTLE_PATH"
  } >> "$FAKE_CALL_LOG"
fi
if [ -n "$FAKE_NETSTAT_FIXTURE" ] && [ -f "$FAKE_NETSTAT_FIXTURE" ]; then
  cat "$FAKE_NETSTAT_FIXTURE"
fi
exit "$FAKE_WINE_RC"
STUB_WINE
chmod +x "$WORK/app/Contents/SharedSupport/CrossOver/bin/wine"

# --- fake bottle "mybottle" with Steam transport logs -----------------------
LOGS="$WORK/bottles/mybottle/drive_c/Program Files (x86)/Steam/logs"
mkdir -p "$LOGS"
cat > "$LOGS/transport_client.txt" <<'LOG'
[2026-12-23 20:00:00] WebUITransport: Connection from: 127.0.0.1:41111
[2026-12-23 20:00:00] WebUITransport: Connection rejected
[2026-12-23 21:00:00] WebUITransport: Connection from: 127.0.0.1:41234
LOG
cat > "$LOGS/transport_steamui.txt" <<'LOG'
[2026-12-23 21:00:01] WebUITransport: Connection from: 127.0.0.1:41235
LOG
cp -R "$WORK/bottles/mybottle" "$WORK/bottles/envbottle"

# --- lsof fixtures ----------------------------------------------------------
# T4: logs name source ports 41234/41235; their loopback listener is 50000.
#     Unrelated loopback rows (43001, 45000, 45002 CLOSE_WAIT), a non-loopback
#     row, and a stale log port (41111) must all be filtered out.
cat > "$WORK/fixtures/lsof-autolog.txt" <<'EOF'
COMMAND     PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
wineserve 100 alice  10u  IPv4 0x1      0t0  TCP 127.0.0.1:50000->127.0.0.1:41234 (ESTABLISHED)
wineserve 100 alice  11u  IPv4 0x1      0t0  TCP 127.0.0.1:41234->127.0.0.1:50000 (ESTABLISHED)
wineserve 100 alice  12u  IPv4 0x1      0t0  TCP 127.0.0.1:50000 (LISTEN)
steamwebh 101 alice   5u  IPv4 0x1      0t0  TCP 127.0.0.1:41235->127.0.0.1:50000 (ESTABLISHED)
node      200 alice   1u  IPv4 0x1      0t0  TCP 127.0.0.1:43001 (LISTEN)
node      201 alice   2u  IPv4 0x1      0t0  TCP 127.0.0.1:45000->127.0.0.1:43001 (ESTABLISHED)
node      202 alice   3u  IPv4 0x1      0t0  TCP 192.168.1.5:45001->192.168.1.5:41234 (ESTABLISHED)
node      203 alice   4u  IPv4 0x1      0t0  TCP 127.0.0.1:45002->127.0.0.1:45003 (CLOSE_WAIT)
EOF

# T5: no usable logs -> steamwebh loopback LISTEN 51234 is the only candidate
#     (steamwebh *:27036 is not loopback; node 43001 is not steam/wine).
cat > "$WORK/fixtures/lsof-listener.txt" <<'EOF'
COMMAND     PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
steamwebh 101 alice   5u  IPv4 0x1      0t0  TCP 127.0.0.1:51234 (LISTEN)
steamwebh 101 alice   6u  IPv4 0x1      0t0  TCP 127.0.0.1:45000->127.0.0.1:51234 (ESTABLISHED)
wineserve 100 alice  10u  IPv4 0x1      0t0  TCP 127.0.0.1:51234->127.0.0.1:45000 (ESTABLISHED)
steamwebh 101 alice   7u  IPv4 0x1      0t0  TCP *:27036 (LISTEN)
node      200 alice   1u  IPv4 0x1      0t0  TCP 127.0.0.1:43001 (LISTEN)
node      201 alice   2u  IPv4 0x1      0t0  TCP 127.0.0.1:43002->127.0.0.1:43001 (ESTABLISHED)
EOF

# T6: no logs and no steam/wine loopback LISTEN -> detection fails -> ALL
#     loopback ESTABLISHED rows (and only those) must be collected.
cat > "$WORK/fixtures/lsof-fallback.txt" <<'EOF'
COMMAND     PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
wineserve 100 alice  10u  IPv4 0x1      0t0  TCP 127.0.0.1:45000->127.0.0.1:43001 (ESTABLISHED)
node      201 alice   2u  IPv4 0x1      0t0  TCP 127.0.0.1:45001->127.0.0.1:45002 (ESTABLISHED)
node      202 alice   3u  IPv4 0x1      0t0  TCP 192.168.1.5:45003->192.168.1.5:45004 (ESTABLISHED)
node      203 alice   4u  IPv4 0x1      0t0  TCP 127.0.0.1:45005->127.0.0.1:45006 (CLOSE_WAIT)
EOF

# T7: --port override.  Auto-detection would pick 41234/41235/50000 from the
#     logs; only 55555/55556 must be selected instead.
cat > "$WORK/fixtures/lsof-override.txt" <<'EOF'
COMMAND     PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
node      500 alice   1u  IPv4 0x1      0t0  TCP 127.0.0.1:55555->127.0.0.1:55556 (ESTABLISHED)
node      501 alice   2u  IPv4 0x1      0t0  TCP 127.0.0.1:55556->127.0.0.1:55555 (ESTABLISHED)
wineserve 100 alice  10u  IPv4 0x1      0t0  TCP 127.0.0.1:41234->127.0.0.1:50000 (ESTABLISHED)
node      502 alice   3u  IPv4 0x1      0t0  TCP 127.0.0.1:55557->127.0.0.1:55558 (ESTABLISHED)
EOF

cat > "$WORK/fixtures/netstat.txt" <<'EOF'
Active Connections

  Proto  Local Address          Foreign Address        State
  TCP    127.0.0.1:0            127.0.0.1:41234        ESTABLISHED
  TCP    127.0.0.1:41234        127.0.0.1:45000        ESTABLISHED
  TCP    127.0.0.1:45000        127.0.0.1:41234        ESTABLISHED
  TCP    127.0.0.1:45001        127.0.0.1:45002        ESTABLISHED
  TCP    192.168.1.5:45003      192.168.1.5:41234      ESTABLISHED
EOF

export FAKE_CALL_LOG="$WORK/calls.log"
export FAKE_LSOF_RC=0
export FAKE_WINE_RC=0
export FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-autolog.txt"
export FAKE_NETSTAT_FIXTURE="$WORK/fixtures/netstat.txt"
export PATH="$WORK/bin:$PATH"
: > "$FAKE_CALL_LOG"

# ===========================================================================
log "T1 - CLI: --help, unknown option, usage errors (exit 2)"
# ===========================================================================
"$SCRIPT" --help > "$WORK/t1.help" 2>&1
check_rc "T1 --help" 0 $?
check_file_has "T1 help shows Usage" "$WORK/t1.help" "Usage: collect-baseline.sh --bottle NAME"
for opt in --bottle --app --bottles-dir --logdir --out --outdir --port --samples --interval --wine-timeout --help; do
  check_file_has "T1 help documents $opt" "$WORK/t1.help" "$opt"
done
check_file_has "T1 help describes port auto-detection" "$WORK/t1.help" "Port auto-detection"

"$SCRIPT" --bogus-option > "$WORK/t1.bogus.out" 2>&1
check_rc "T1 unknown option -> 2" 2 $?
"$SCRIPT" > "$WORK/t1.nobottle.out" 2>&1
check_rc "T1 missing bottle -> 2" 2 $?
"$SCRIPT" --bottle x --samples 0 > "$WORK/t1.samples.out" 2>&1
check_rc "T1 --samples 0 -> 2" 2 $?
"$SCRIPT" --bottle x --port 0 > "$WORK/t1.port.out" 2>&1
check_rc "T1 --port 0 -> 2" 2 $?
"$SCRIPT" --bottle x --out "$WORK/a" --outdir "$WORK/b" > "$WORK/t1.both.out" 2>&1
check_rc "T1 --out with --outdir -> 2" 2 $?
"$SCRIPT" --bottle x --interval nope > "$WORK/t1.interval.out" 2>&1
check_rc "T1 --interval nope -> 2" 2 $?

# ===========================================================================
log ""
log "T2 - static checks: bash -n, executable, no hardcoded personal values"
# ===========================================================================
if bash -n "$SCRIPT" 2> "$WORK/t2.bashn.err"; then ok "T2 bash -n scripts/collect-baseline.sh clean"; else bad "T2 bash -n failed: $(cat "$WORK/t2.bashn.err")"; fi
if [ -x "$SCRIPT" ]; then ok "T2 scripts/collect-baseline.sh is executable"; else bad "T2 scripts/collect-baseline.sh is NOT executable"; fi
check_eq "T2 shebang" "#!/bin/bash" "$(head -n 1 "$SCRIPT")"
if grep -nF "/Users/" "$SCRIPT" > "$WORK/t2.users" 2>/dev/null; then bad "T2 script has no /Users/ path: $(head -n 1 "$WORK/t2.users")"; else ok "T2 script has no /Users/ path"; fi
if grep -nF "$(id -un)" "$SCRIPT" > "$WORK/t2.name" 2>/dev/null; then bad "T2 script has no personal username: $(head -n 1 "$WORK/t2.name")"; else ok "T2 script has no personal username"; fi
if grep -nF "64064" "$SCRIPT" > "$WORK/t2.port" 2>/dev/null; then bad "T2 script has no hardcoded 64064: $(head -n 1 "$WORK/t2.port")"; else ok "T2 script has no hardcoded port 64064"; fi
if grep -niE "game" "$SCRIPT" > "$WORK/t2.game" 2>/dev/null; then bad "T2 script has no hardcoded bottle 'game': $(head -n 1 "$WORK/t2.game")"; else ok "T2 script has no hardcoded bottle name"; fi
if grep -q "CX_BOTTLE_PATH" "$SCRIPT" && grep -q "export CX_BOTTLE=" "$SCRIPT"; then ok "T2 script exports CX_BOTTLE_PATH and CX_BOTTLE"; else bad "T2 script does not export CX_BOTTLE_PATH / CX_BOTTLE"; fi

# ===========================================================================
log ""
log "T3 - auto-detect from Steam logs + lsof peer; parameterized bottle/app/out"
# ===========================================================================
: > "$FAKE_CALL_LOG"
OUT3="$WORK/out3/baseline-netstat-lsof-v2.txt"
( cd "$WORK" && "$SCRIPT" \
    --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
    --out "$OUT3" --samples 2 --interval 0 ) > "$WORK/t3.stdout" 2> "$WORK/t3.stderr"
check_rc "T3 run" 0 $?
if [ -f "$OUT3" ]; then ok "T3 --out file created (parameterized path)"; else bad "T3 --out file not created: $OUT3"; fi
check_eq "T3 selected ports (log source 41234,41235 -> lsof peer 50000)" \
  "collect-baseline: selected loopback port(s): 41234,41235,50000" \
  "$(grep -m1 'selected loopback port' "$WORK/t3.stdout")"
check_file_has "T3 stdout reports detection source" "$WORK/t3.stdout" "auto: log source port(s) 41234,41235 -> lsof listener peer port(s) 50000"
check_eq "T3 two sample sections" 2 "$(grep -c '^===== sample ' "$OUT3")"
check_file_re "T3 sample 2 marker format" "$OUT3" '^===== sample 2 @ [0-9][0-9]:[0-9][0-9]:[0-9][0-9] =====$'
check_file_has "T3 output header bottle" "$OUT3" "# bottle: mybottle"
check_file_has "T3 output header app parameter" "$OUT3" "# app: $WORK/app"
check_file_has "T3 output header bottles-dir parameter" "$OUT3" "# bottles-dir: $WORK/bottles"
check_file_has "T3 output header selected ports" "$OUT3" "# selected loopback port(s): 41234,41235,50000"
check_file_has "T3 sample header names selected ports" "$OUT3" "--- host lsof: loopback ESTABLISHED, selected port(s): 41234,41235,50000 ---"

lsof_rows_only "$OUT3" "$WORK/t3.lsof-rows.txt"
check_file_has "T3 lsof keeps 41234->50000" "$WORK/t3.lsof-rows.txt" "127.0.0.1:41234->127.0.0.1:50000 (ESTABLISHED)"
check_file_has "T3 lsof keeps 50000->41234" "$WORK/t3.lsof-rows.txt" "127.0.0.1:50000->127.0.0.1:41234 (ESTABLISHED)"
check_file_has "T3 lsof keeps 41235->50000" "$WORK/t3.lsof-rows.txt" "127.0.0.1:41235->127.0.0.1:50000 (ESTABLISHED)"
check_file_lacks "T3 lsof excludes unrelated listener 43001" "$WORK/t3.lsof-rows.txt" "43001"
check_file_lacks "T3 lsof excludes unrelated node row 45000" "$WORK/t3.lsof-rows.txt" "45000"
check_file_lacks "T3 lsof excludes non-loopback row" "$WORK/t3.lsof-rows.txt" "192.168.1.5"
check_file_lacks "T3 lsof excludes CLOSE_WAIT row 45002" "$WORK/t3.lsof-rows.txt" "45002"
check_file_lacks "T3 stale log port 41111 not selected" "$WORK/t3.lsof-rows.txt" "41111"
check_eq "T3 lsof block has exactly 3 rows per sample (6 for 2 samples)" 6 "$(grep -c . "$WORK/t3.lsof-rows.txt")"

check_file_has "T3 wine netstat keeps zero-port loopback row" "$OUT3" "127.0.0.1:0            127.0.0.1:41234        ESTABLISHED"
check_file_has "T3 wine netstat keeps table header" "$OUT3" "Active Connections"
check_file_lacks "T3 wine netstat drops non-loopback row" "$OUT3" "192.168.1.5"

check_file_has "T3 stub wine invoked via custom app path" "$FAKE_CALL_LOG" "wine self: $WORK/app/Contents/SharedSupport/CrossOver/bin/wine"
check_file_has "T3 wine argv has --bottle mybottle" "$FAKE_CALL_LOG" "wine argv: [--bottle] [mybottle] [--no-update] [cmd] [/c] [netstat -ano]"
check_file_has "T3 wine child got CX_BOTTLE=mybottle" "$FAKE_CALL_LOG" "CX_BOTTLE=mybottle"
check_file_has "T3 wine child got CX_BOTTLE_PATH=custom bottles dir" "$FAKE_CALL_LOG" "CX_BOTTLE_PATH=$WORK/bottles"
check_file_has "T3 lsof invoked as -nP -iTCP" "$FAKE_CALL_LOG" "lsof argv: [-nP] [-iTCP]"
check_eq "T3 wine invoked once per sample" 2 "$(grep -c '^wine self:' "$FAKE_CALL_LOG")"
if [ "$(grep -c '^lsof argv:' "$FAKE_CALL_LOG")" -ge 2 ]; then ok "T3 lsof invoked for detection and sampling"; else bad "T3 lsof argv calls < 2"; fi
if [ -e "$WORK/baseline-netstat-lsof-v2.txt" ]; then bad "T3 default output file unexpectedly created in cwd"; else ok "T3 --out honoured, no default file in cwd"; fi

# ===========================================================================
log ""
log "T4 - listener-only detection with missing Steam logs (steamwebh LISTEN)"
# ===========================================================================
: > "$FAKE_CALL_LOG"
OUT4="$WORK/out4/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-listener.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --logdir "$WORK/empty-logs" --out "$OUT4" --samples 1 --interval 0 \
  > "$WORK/t4.stdout" 2> "$WORK/t4.stderr"
check_rc "T4 run" 0 $?
check_eq "T4 selected port from steamwebh loopback LISTEN" \
  "collect-baseline: selected loopback port(s): 51234" \
  "$(grep -m1 'selected loopback port' "$WORK/t4.stdout")"
check_file_has "T4 stdout notes missing logs" "$WORK/t4.stdout" "note: no transport logs found under:"
check_file_has "T4 detection mentions loopback LISTEN" "$WORK/t4.stdout" "steam/wine loopback LISTEN port(s) 51234"
lsof_rows_only "$OUT4" "$WORK/t4.lsof-rows.txt"
check_file_has "T4 lsof keeps 45000->51234" "$WORK/t4.lsof-rows.txt" "127.0.0.1:45000->127.0.0.1:51234 (ESTABLISHED)"
check_file_has "T4 lsof keeps 51234->45000" "$WORK/t4.lsof-rows.txt" "127.0.0.1:51234->127.0.0.1:45000 (ESTABLISHED)"
check_file_lacks "T4 lsof excludes node listener 43001" "$WORK/t4.lsof-rows.txt" "43001"
check_file_lacks "T4 lsof excludes node row 43002" "$WORK/t4.lsof-rows.txt" "43002"
check_file_lacks "T4 lsof excludes non-loopback LISTEN 27036" "$WORK/t4.lsof-rows.txt" "27036"
check_file_lacks "T4 lsof keeps only ESTABLISHED rows, not the LISTEN row" "$WORK/t4.lsof-rows.txt" "51234 (LISTEN)"
check_eq "T4 lsof block has exactly 2 rows" 2 "$(grep -c . "$WORK/t4.lsof-rows.txt")"

# ===========================================================================
log ""
log "T5 - undetectable port -> fall back to ALL loopback ESTABLISHED rows"
# ===========================================================================
: > "$FAKE_CALL_LOG"
OUT5="$WORK/out5/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-fallback.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --logdir "$WORK/empty-logs" --out "$OUT5" --samples 1 --interval 0 \
  > "$WORK/t5.stdout" 2> "$WORK/t5.stderr"
check_rc "T5 run" 0 $?
check_eq "T5 fallback selection message" \
  "collect-baseline: selected loopback port(s): none (collecting ALL loopback ESTABLISHED rows)" \
  "$(grep -m1 'selected loopback port' "$WORK/t5.stdout")"
check_file_has "T5 header says all loopback" "$OUT5" "--- host lsof: all loopback ESTABLISHED (no port filter) ---"
lsof_rows_only "$OUT5" "$WORK/t5.lsof-rows.txt"
check_file_has "T5 fallback keeps wine loopback row" "$WORK/t5.lsof-rows.txt" "127.0.0.1:45000->127.0.0.1:43001 (ESTABLISHED)"
check_file_has "T5 fallback keeps unrelated loopback row" "$WORK/t5.lsof-rows.txt" "127.0.0.1:45001->127.0.0.1:45002 (ESTABLISHED)"
check_file_lacks "T5 fallback still excludes non-loopback row" "$WORK/t5.lsof-rows.txt" "192.168.1.5"
check_file_lacks "T5 fallback still excludes CLOSE_WAIT row" "$WORK/t5.lsof-rows.txt" "45005"
check_eq "T5 fallback lsof block has exactly 2 loopback ESTABLISHED rows" 2 "$(grep -c . "$WORK/t5.lsof-rows.txt")"

# ===========================================================================
log ""
log "T5b - stale log port with no current row -> fallback to ALL loopback"
# ===========================================================================
OUT5B="$WORK/out5b/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-fallback.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --out "$OUT5B" --samples 1 --interval 0 \
  > "$WORK/t5b.stdout" 2> "$WORK/t5b.stderr"
check_rc "T5b stale-log fallback run" 0 $?
check_file_has "T5b note lists the stale candidates 41234,41235" "$WORK/t5b.stdout" "auto candidate port(s) 41234,41235 matched no current ESTABLISHED loopback row"
check_file_has "T5b note says falling back to ALL loopback" "$WORK/t5b.stdout" "falling back to ALL loopback"
check_eq "T5b fallback selection message" \
  "collect-baseline: selected loopback port(s): none (collecting ALL loopback ESTABLISHED rows)" \
  "$(grep -m1 'selected loopback port' "$WORK/t5b.stdout")"
check_file_has "T5b fallback keeps all-loopback rows" "$OUT5B" "127.0.0.1:45000->127.0.0.1:43001 (ESTABLISHED)"

# ===========================================================================
log ""
log "T5c - non-UTF-8 lsof process name under LANG=C.UTF-8 must not break awk"
# ===========================================================================
{
  cat "$WORK/fixtures/lsof-fallback.txt"
  printf 'Codex\377 999 alice 1u IPv4 0x1 0t0 TCP 127.0.0.1:45007->127.0.0.1:45008 (ESTABLISHED)\n'
} > "$WORK/fixtures/lsof-badutf8.txt"
OUT5C="$WORK/out5c/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-badutf8.txt" LANG=C.UTF-8 LC_ALL= "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --logdir "$WORK/empty-logs" --out "$OUT5C" --samples 1 --interval 0 \
  > "$WORK/t5c.stdout" 2> "$WORK/t5c.stderr"
check_rc "T5c bad-UTF-8 lsof name run" 0 $?
if grep -q 'multibyte conversion failure' "$WORK/t5c.stderr" 2>/dev/null; then bad "T5c awk multibyte error leaked to stderr"; else ok "T5c no awk multibyte conversion failure"; fi
lsof_rows_only "$OUT5C" "$WORK/t5c.lsof-rows.txt"
check_eq "T5c all 3 loopback ESTABLISHED rows collected despite bad name" 3 "$(grep -c . "$WORK/t5c.lsof-rows.txt")"
check_file_has "T5c row after the bad-name line still collected" "$WORK/t5c.lsof-rows.txt" "127.0.0.1:45007->127.0.0.1:45008 (ESTABLISHED)"

# ===========================================================================
log ""
log "T6 - --port override (skips detection), comma list and repeated --port"
# ===========================================================================
: > "$FAKE_CALL_LOG"
OUT6="$WORK/out6/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-override.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --port 55555 --out "$OUT6" --samples 1 --interval 0 \
  > "$WORK/t6.stdout" 2> "$WORK/t6.stderr"
check_rc "T6 --port 55555 run" 0 $?
check_eq "T6 override selected exactly 55555" \
  "collect-baseline: selected loopback port(s): 55555" \
  "$(grep -m1 'selected loopback port' "$WORK/t6.stdout")"
check_file_has "T6 override skips detection" "$WORK/t6.stdout" "detection: --port override (detection skipped)"
lsof_rows_only "$OUT6" "$WORK/t6.lsof-rows.txt"
check_file_has "T6 override keeps 55555->55556" "$WORK/t6.lsof-rows.txt" "127.0.0.1:55555->127.0.0.1:55556 (ESTABLISHED)"
check_file_has "T6 override keeps 55556->55555" "$WORK/t6.lsof-rows.txt" "127.0.0.1:55556->127.0.0.1:55555 (ESTABLISHED)"
check_file_lacks "T6 override lsof block excludes auto-detected 41234" "$WORK/t6.lsof-rows.txt" "41234"
check_file_lacks "T6 override excludes 55557" "$WORK/t6.lsof-rows.txt" "55557"
check_eq "T6 override lsof block has exactly 2 rows" 2 "$(grep -c . "$WORK/t6.lsof-rows.txt")"

OUT6B="$WORK/out6b/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-override.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --port 55555,55556 --out "$OUT6B" --samples 1 --interval 0 \
  > "$WORK/t6b.stdout" 2> "$WORK/t6b.stderr"
check_rc "T6 comma port list run" 0 $?
check_eq "T6 comma port list selected" \
  "collect-baseline: selected loopback port(s): 55555,55556" \
  "$(grep -m1 'selected loopback port' "$WORK/t6b.stdout")"
lsof_rows_only "$OUT6B" "$WORK/t6b.lsof-rows.txt"
check_file_has "T6 comma list keeps 55555->55556" "$WORK/t6b.lsof-rows.txt" "127.0.0.1:55555->127.0.0.1:55556 (ESTABLISHED)"
check_file_has "T6 comma list keeps 55556->55555" "$WORK/t6b.lsof-rows.txt" "127.0.0.1:55556->127.0.0.1:55555 (ESTABLISHED)"
check_file_lacks "T6 comma list excludes 55557" "$WORK/t6b.lsof-rows.txt" "55557"

OUT6C="$WORK/out6c/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-override.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --port 55555 --port 55556 --out "$OUT6C" --samples 1 --interval 0 \
  > "$WORK/t6c.stdout" 2> "$WORK/t6c.stderr"
check_rc "T6 repeated --port run" 0 $?
check_eq "T6 repeated --port merges + dedupes" \
  "collect-baseline: selected loopback port(s): 55555,55556" \
  "$(grep -m1 'selected loopback port' "$WORK/t6c.stdout")"

# ===========================================================================
log ""
log "T7 - missing wine / missing logs: graceful, no hang"
# ===========================================================================
OUT7="$WORK/out7/baseline-netstat-lsof-v2.txt"
FAKE_LSOF_FIXTURE="$WORK/fixtures/lsof-fallback.txt" "$SCRIPT" \
  --bottle mybottle --app "$WORK/no-such-app" --bottles-dir "$WORK/bottles" \
  --logdir "$WORK/empty-logs" --out "$OUT7" --samples 1 --interval 0 \
  > "$WORK/t7.stdout" 2> "$WORK/t7.stderr"
check_rc "T7 missing wine still completes with exit 1" 1 $?
check_file_has "T7 output notes wine unavailable" "$OUT7" "[wine unavailable: $WORK/no-such-app/Contents/SharedSupport/CrossOver/bin/wine]"
check_file_has "T7 lsof rows still collected without wine" "$OUT7" "127.0.0.1:45000->127.0.0.1:43001 (ESTABLISHED)"
check_file_has "T7 sample section still present" "$OUT7" "===== sample 1 @"
check_file_has "T7 stderr reports runtime failure" "$WORK/t7.stderr" "completed with runtime failures"
check_file_has "T7 missing log dir noted" "$WORK/t7.stdout" "note: no transport logs found under:"

# ===========================================================================
log ""
log "T8 - wine exits non-zero: error marker, lsof rows kept, exit 1"
# ===========================================================================
OUT8="$WORK/out8/baseline-netstat-lsof-v2.txt"
FAKE_WINE_RC=1 "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --out "$OUT8" --samples 1 --interval 0 \
  > "$WORK/t8.stdout" 2> "$WORK/t8.stderr"
check_rc "T8 wine rc=1 surfaces as exit 1" 1 $?
check_file_has "T8 output records wine netstat failure" "$OUT8" "[wine netstat failed: rc=1]"
check_file_has "T8 lsof rows still collected after wine failure" "$OUT8" "127.0.0.1:41234->127.0.0.1:50000 (ESTABLISHED)"
check_file_has "T8 stderr reports runtime failure" "$WORK/t8.stderr" "completed with runtime failures"

# ===========================================================================
log ""
log "T9 - lsof missing from PATH: wine netstat still collected, exit 1"
# ===========================================================================
OUT9="$WORK/out9/baseline-netstat-lsof-v2.txt"
PATH="$WORK/emptybin:/usr/bin:/bin" "$SCRIPT" \
  --bottle mybottle --app "$WORK/app" --bottles-dir "$WORK/bottles" \
  --out "$OUT9" --samples 1 --interval 0 \
  > "$WORK/t9.stdout" 2> "$WORK/t9.stderr"
check_rc "T9 missing lsof -> exit 1" 1 $?
check_file_has "T9 output notes lsof unavailable" "$OUT9" "[lsof unavailable: lsof not found on PATH]"
check_file_has "T9 wine netstat still collected" "$OUT9" "127.0.0.1:0            127.0.0.1:41234        ESTABLISHED"
check_file_has "T9 stderr reports runtime failure" "$WORK/t9.stderr" "completed with runtime failures"
check_eq "T9 log-derived ports still reported" \
  "collect-baseline: selected loopback port(s): 41234,41235" \
  "$(grep -m1 'selected loopback port' "$WORK/t9.stdout")"

# ===========================================================================
log ""
log "T10 - default outdir, legacy positional OUTDIR, env-var defaults"
# ===========================================================================
mkdir -p "$WORK/t10/cwd1" "$WORK/t10/cwd2" "$WORK/t10/cwd3"
( cd "$WORK/t10/cwd1" && "$SCRIPT" --bottle mybottle --app "$WORK/app" \
    --bottles-dir "$WORK/bottles" --samples 1 --interval 0 ) \
  > "$WORK/t10a.stdout" 2> "$WORK/t10a.stderr"
check_rc "T10 default outdir run" 0 $?
if [ -f "$WORK/t10/cwd1/baseline-netstat-lsof-v2.txt" ]; then ok "T10 default outdir writes baseline-netstat-lsof-v2.txt in PWD"; else bad "T10 default outdir file missing in $WORK/t10/cwd1"; fi

( cd "$WORK/t10/cwd2" && "$SCRIPT" --bottle mybottle --app "$WORK/app" \
    --bottles-dir "$WORK/bottles" "$WORK/t10/legacy-out" --samples 1 --interval 0 ) \
  > "$WORK/t10b.stdout" 2> "$WORK/t10b.stderr"
check_rc "T10 legacy positional OUTDIR run" 0 $?
if [ -f "$WORK/t10/legacy-out/baseline-netstat-lsof-v2.txt" ]; then ok "T10 legacy positional OUTDIR honoured"; else bad "T10 legacy positional OUTDIR file missing"; fi

: > "$FAKE_CALL_LOG"
( cd "$WORK/t10/cwd3" && CX_BOTTLE=envbottle CROSSOVER_APP="$WORK/app" \
    CROSSOVER_BOTTLES_DIR="$WORK/bottles" "$SCRIPT" \
    --out "$WORK/t10/env-out.txt" --samples 1 --interval 0 ) \
  > "$WORK/t10c.stdout" 2> "$WORK/t10c.stderr"
check_rc "T10 env-var defaults run" 0 $?
check_file_has "T10 CX_BOTTLE env selects envbottle" "$WORK/t10/env-out.txt" "# bottle: envbottle"
check_file_has "T10 CROSSOVER_APP env used" "$WORK/t10/env-out.txt" "# app: $WORK/app"
check_file_has "T10 CROSSOVER_BOTTLES_DIR env used" "$WORK/t10/env-out.txt" "# bottles-dir: $WORK/bottles"
check_file_has "T10 envbottle logs auto-detected" "$WORK/t10c.stdout" "selected loopback port(s): 41234,41235,50000"
check_file_has "T10 wine argv uses envbottle" "$FAKE_CALL_LOG" "wine argv: [--bottle] [envbottle] [--no-update] [cmd] [/c] [netstat -ano]"
check_file_has "T10 CX_BOTTLE_PATH exported for envbottle" "$FAKE_CALL_LOG" "CX_BOTTLE_PATH=$WORK/bottles"

# ===========================================================================
log ""
log "================ SUMMARY ================"
log "checks: pass=$pass fail=$fail"
if [ "$fail" -eq 0 ]; then
  log "OVERALL: PASS"
  ln -sfn "$STAMP" "$HERE/results/latest"
  exit 0
fi
log "OVERALL: FAIL"
ln -sfn "$STAMP" "$HERE/results/latest"
exit 1
