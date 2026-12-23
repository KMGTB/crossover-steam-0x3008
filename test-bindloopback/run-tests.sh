#!/bin/bash
# run-tests.sh - build bindloopback.dylib + bltest, then run the full verification suite.
#
#   ./run-tests.sh                # results -> ./results/<YYYYmmdd-HHMMSS>/
#   OUT=/path/to/dir ./run-tests.sh
#
# Requirements: macOS (this was written for macOS 27.3 / 26C62), Xcode command line
# tools (clang, lipo, codesign, otool), and Rosetta 2 for the x86_64 section.
# The script only writes inside ./results/<stamp>/ and ./bltest (rebuilt) plus,
# where bltest itself does, transient /tmp/cxbl-unix-<pid>.sock sockets.
#
# Every check prints CHECK PASS / CHECK FAIL / CHECK SKIP.  Exit code 0 only if
# there are no failures.  Raw per-test output goes to out/, audit logs to logs/.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OPS="$ROOT/ops/bindloopback"
DYLIB="$OPS/bindloopback.dylib"
BLTEST="$HERE/bltest"
BLTEST_SRC="$HERE/bltest.c"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OUT:-$HERE/results/$STAMP}"
LOGS="$OUT/logs"
OUTD="$OUT/out"
TMP="$OUT/tmp"
mkdir -p "$LOGS" "$OUTD" "$TMP"

pass=0
fail=0
skip=0

ok()  { pass=$((pass+1)); printf 'CHECK PASS  %s\n' "$*"; }
bad() { fail=$((fail+1)); printf 'CHECK FAIL  %s\n' "$*"; }
skipped() { skip=$((skip+1)); printf 'CHECK SKIP  %s\n' "$*"; }

check_eq() { # label expected actual
    if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 expected=$2 actual=$3"; fi
}

check_grep() { # label file regex
    if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 [regex not found in $(basename "$2"): $3]"; fi
}

check_nogrep() { # label file regex
    if grep -qE -- "$3" "$2" 2>/dev/null; then bad "$1 [unexpected match: $3]"; else ok "$1"; fi
}

summary_val() { # file key -> value from the SUMMARY nonblock line
    grep '^SUMMARY nonblock ' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1
}

count_bad_lines() { # file -> number of malformed audit-log lines
    awk '
        BEGIN { bad = 0 }
        $0 !~ /^ts_ms=[0-9]+ pid=[0-9]+ tid=[0-9]+ fd=-?[0-9]+ / { bad++ }
        $0 !~ / action=(prebind|prebind-result|skip|bind-failed|bind-failed-result)( |$)/ { bad++ }
        END { print bad + 0 }
    ' "$1"
}

# begin <name>: sets NAME, LOG, OUTT and truncates the per-test audit log.
begin() {
    NAME="$1"
    LOG="$LOGS/$NAME.log"
    OUTT="$OUTD/$NAME.txt"
    : > "$LOG"
    printf '\n==== %s ====\n' "$NAME"
}

run_all() {
    printf 'bindloopback test run - %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf 'host: %s\n' "$(uname -a)"
    printf 'macOS: %s\n' "$(sw_vers | tr '\n' ' ')"
    printf 'clang: %s\n' "$(clang --version | head -1)"
    printf 'dylib: %s\n' "$DYLIB"
    printf 'results: %s\n' "$OUT"

    # ------------------------------------------------------------------
    printf '\n==== 01 build dylib (build.sh) ====\n'
    echo "\$ $OPS/build.sh"
    "$OPS/build.sh" > "$OUTD/01-build.txt" 2>&1
    rc=$?
    cat "$OUTD/01-build.txt"
    check_eq 'build.sh exit code' 0 "$rc"
    if [ -f "$DYLIB" ]; then ok 'bindloopback.dylib exists'; else bad 'bindloopback.dylib missing'; fi
    archs="$(lipo -archs "$DYLIB" 2>/dev/null)"
    case " $archs " in *' arm64 '*) ok 'dylib slice arm64 present';; *) bad "dylib slice arm64 missing ($archs)";; esac
    case " $archs " in *' x86_64 '*) ok 'dylib slice x86_64 present';; *) bad "dylib slice x86_64 missing ($archs)";; esac
    if codesign --verify --verbose=2 "$DYLIB" > "$TMP/codesign-verify.txt" 2>&1; then ok 'codesign --verify'; else bad 'codesign --verify'; fi
    if codesign -dv --verbose=2 "$DYLIB" 2> "$TMP/codesign-dv.txt" && grep -q 'Signature=adhoc' "$TMP/codesign-dv.txt"; then ok 'ad-hoc signature'; else bad 'ad-hoc signature not found'; fi
    check_eq 'two __DATA,__interpose sections (one per arch)' 2 "$(otool -l "$DYLIB" | grep -c 'sectname __interpose')"
    libsystem_refs="$(otool -L "$DYLIB" | grep -c '/usr/lib/libSystem.B.dylib')"
    check_eq 'only libSystem + self reference in otool -L' 2 "$libsystem_refs"
    echo '--- otool -L ---'; otool -L "$DYLIB"
    echo '--- nm -gU (expected: empty; no exported connect symbol, only __DATA,__interpose) ---'
    nm -gU "$DYLIB" 2>/dev/null | head -20

    # ------------------------------------------------------------------
    printf '\n==== 02 compile bltest (universal) ====\n'
    echo "\$ clang -O2 -Wall -Wextra -mmacosx-version-min=11.0 -arch arm64 -arch x86_64 -o bltest bltest.c"
    clang -O2 -Wall -Wextra -mmacosx-version-min=11.0 -arch arm64 -arch x86_64 -o "$BLTEST" "$BLTEST_SRC" > "$OUTD/02-compile-bltest.txt" 2>&1
    rc=$?
    cat "$OUTD/02-compile-bltest.txt"
    check_eq 'bltest compile exit code' 0 "$rc"
    barchs="$(lipo -archs "$BLTEST" 2>/dev/null)"
    case " $barchs " in *' arm64 '*) ok 'bltest slice arm64 present';; *) bad "bltest slice arm64 missing ($barchs)";; esac
    case " $barchs " in *' x86_64 '*) ok 'bltest slice x86_64 present';; *) bad "bltest slice x86_64 missing ($barchs)";; esac

    # ------------------------------------------------------------------
    printf '\n==== 03 baseline nonblocking loopback (no interposer) ====\n'
    echo "\$ $BLTEST nonblock 30 baseline   # DYLD_INSERT_LIBRARIES unset"
    env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG -u CX_BINDFIX_TEST_FAIL_BIND "$BLTEST" nonblock 30 baseline > "$OUTD/03-baseline-nonblock.txt" 2>&1
    rc=$?
    cat "$OUTD/03-baseline-nonblock.txt"
    check_eq 'baseline nonblock exit code' 0 "$rc"
    b_ep=$(summary_val "$OUTD/03-baseline-nonblock.txt" einprogress)
    b_ep0=$(summary_val "$OUTD/03-baseline-nonblock.txt" einprogress_port_zero)
    b_epnz=$(summary_val "$OUTD/03-baseline-nonblock.txt" einprogress_port_nonzero)
    b_est=$(summary_val "$OUTD/03-baseline-nonblock.txt" established)
    b_other=$(summary_val "$OUTD/03-baseline-nonblock.txt" other_error)
    check_eq 'baseline: 30/30 connections established' 30 "${b_est:-x}"
    check_eq 'baseline: no other connect errors' 0 "${b_other:-x}"
    if [ "${b_ep:-0}" -gt 0 ] && [ "${b_ep0:-0}" = "${b_ep:-0}" ]; then
        ok "baseline observed: all ${b_ep} EINPROGRESS sockets had getsockname port 0 before wait (deterministic in this run)"
    elif [ "${b_ep0:-0}" -gt 0 ] && [ "${b_epnz:-0}" -gt 0 ]; then
        printf 'NOTE baseline was nondeterministic: einprogress_port_zero=%s einprogress_port_nonzero=%s\n' "$b_ep0" "$b_epnz"
    else
        printf 'NOTE baseline distribution: einprogress=%s port_zero=%s port_nonzero=%s\n' "$b_ep" "$b_ep0" "$b_epnz"
    fi

    # ------------------------------------------------------------------
    printf '\n==== 04 interposer nonblocking loopback ====\n'
    begin 04-interposer-nonblock
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST nonblock 30 expect"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" nonblock 30 expect > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'interposer nonblock exit code' 0 "$rc"
    i_ep=$(summary_val "$OUTT" einprogress)
    i_ep0=$(summary_val "$OUTT" einprogress_port_zero)
    i_epnz=$(summary_val "$OUTT" einprogress_port_nonzero)
    i_est=$(summary_val "$OUTT" established)
    check_eq 'interposer: 30/30 connections established' 30 "${i_est:-x}"
    check_eq 'interposer: EINPROGRESS sockets with port 0 before wait' 0 "${i_ep0:-x}"
    check_eq 'interposer: every EINPROGRESS socket has non-zero port before wait' 30 "${i_epnz:-x}"
    check_eq 'interposer: prebind decision lines' 30 "$(grep -c ' action=prebind ' "$LOG")"
    check_eq 'interposer: prebind-result lines' 30 "$(grep -c ' action=prebind-result ' "$LOG")"
    grep -o 'port_now=[0-9]*' "$OUTT" | cut -d= -f2 | grep -v '^0$' | sort -n > "$TMP/04-port-now.txt"
    grep -o ' action=prebind local=0\.0\.0\.0:[0-9]*' "$LOG" | sed 's/.*://' | sort -n > "$TMP/04-port-log.txt"
    if cmp -s "$TMP/04-port-now.txt" "$TMP/04-port-log.txt"; then
        ok 'all 30 getsockname port_now values equal the local port logged at prebind'
    else
        bad 'logged prebind local ports differ from getsockname port_now values'; diff -u "$TMP/04-port-now.txt" "$TMP/04-port-log.txt" | head -20
    fi
    check_grep 'prebind line includes family=AF_INET socktype=stream dst=127.0.0.1' "$LOG" 'dst=127\.0\.0\.1:[0-9]+ family=AF_INET socktype=stream action=prebind local=0\.0\.0\.0:[0-9]+'

    # ------------------------------------------------------------------
    printf '\n==== 05 IPv4 loopback blocking connect ====\n'
    begin 05-ipv4-loopback
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST loopback4"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" loopback4 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'ipv4-loopback exit code' 0 "$rc"
    check_grep 'ipv4-loopback result PASS' "$OUTT" '^RESULT ipv4-loopback status=PASS'
    lport=$(grep -o 'listener_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
    pport=$(grep -o 'post_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
    check_grep 'ipv4-loopback pre_port=0' "$OUTT" ' pre_port=0 '
    if [ -n "$pport" ] && [ "${pport:-0}" -gt 0 ]; then ok "ipv4-loopback post_port is non-zero ($pport)"; else bad "ipv4-loopback post_port zero/empty"; fi
    check_grep 'audit log shows prebind for the IPv4 loopback destination' "$LOG" "dst=127\\.0\\.0\\.1:${lport} family=AF_INET socktype=stream action=prebind local=0\\.0\\.0\\.0:${pport}"
    check_grep 'audit log shows prebind-result rc=0' "$LOG" 'action=prebind-result rc=0 errno=0'

    # ------------------------------------------------------------------
    printf '\n==== 06 IPv6 ::1 loopback ====\n'
    begin 06-ipv6-loopback
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST loopback6"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" loopback6 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    if [ "$rc" -eq 77 ]; then
        skipped 'ipv6-loopback unavailable on this host (bltest returned 77)'
    else
        check_eq 'ipv6-loopback exit code' 0 "$rc"
        check_grep 'ipv6-loopback result PASS' "$OUTT" '^RESULT ipv6-loopback status=PASS'
        lport=$(grep -o 'listener_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
        pport=$(grep -o 'post_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
        check_grep 'ipv6-loopback pre_port=0' "$OUTT" ' pre_port=0 '
        check_grep 'ipv6-loopback local_addr=::1' "$OUTT" ' local_addr=::1 '
        check_grep 'audit log shows prebind for the IPv6 loopback destination' "$LOG" "dst=\\[::1\\]:${lport} family=AF_INET6 socktype=stream action=prebind local=\\[::\\]:${pport}"
    fi

    # ------------------------------------------------------------------
    printf '\n==== 07 IPv4-mapped IPv6 loopback ::ffff:127.0.0.1 ====\n'
    begin 07-ipv4-mapped
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST mapped"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" mapped > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    if [ "$rc" -eq 77 ]; then
        skipped 'ipv4-mapped loopback unavailable on this host (bltest returned 77)'
    else
        check_eq 'ipv4-mapped exit code' 0 "$rc"
        check_grep 'ipv4-mapped result PASS' "$OUTT" '^RESULT ipv4-mapped status=PASS'
        lport=$(grep -o 'listener_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
        pport=$(grep -o 'post_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
        check_grep 'ipv4-mapped local_addr=::ffff:127.0.0.1' "$OUTT" ' local_addr=::ffff:127\.0\.0\.1 '
        check_grep 'audit log shows prebind for ::ffff:127.0.0.1' "$LOG" "dst=\\[::ffff:127\\.0\\.0\\.1\\]:${lport} family=AF_INET6 socktype=stream action=prebind local=\\[::\\]:${pport}"
    fi

    # ------------------------------------------------------------------
    printf '\n==== 08 non-loopback destinations (must be skipped) ====\n'
    begin 08a-non-loopback
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST nonloopback"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" nonloopback > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'non-loopback exit code' 0 "$rc"
    check_grep 'audit log shows skip reason=non-loopback for 203.0.113.1:9' "$LOG" 'dst=203\.0\.113\.1:9 family=AF_INET action=skip reason=non-loopback'
    check_eq 'non-loopback: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"
    check_nogrep 'non-loopback: no prebind for TEST-NET destination' "$LOG" 'dst=203\.0\.113\.1:9 .*action=prebind'
    begin 08b-non-loopback6
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST nonloopback6"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" nonloopback6 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'non-loopback6 exit code' 0 "$rc"
    check_grep 'audit log shows skip reason=non-loopback for [2001:db8::1]:9' "$LOG" 'dst=\[2001:db8::1\]:9 family=AF_INET6 action=skip reason=non-loopback'
    check_eq 'non-loopback6: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"

    # ------------------------------------------------------------------
    printf '\n==== 09 already-bound socket (must be skipped, port unchanged) ====\n'
    begin 09-already-bound
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST already-bound"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" already-bound > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'already-bound exit code' 0 "$rc"
    check_grep 'already-bound result PASS (bound port unchanged after connect)' "$OUTT" '^RESULT already-bound status=PASS'
    bport=$(grep -o 'bound_port=[0-9]*' "$OUTT" | head -1 | cut -d= -f2)
    check_grep 'audit log shows skip reason=already-bound with the bound port' "$LOG" "action=skip reason=already-bound local=127\\.0\\.0\\.1:${bport}"
    check_eq 'already-bound: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"

    # ------------------------------------------------------------------
    printf '\n==== 10 UDP (must be skipped) ====\n'
    begin 10-udp
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST udp"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" udp > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'udp exit code' 0 "$rc"
    check_grep 'udp result PASS (datagram round-trip still works)' "$OUTT" '^RESULT udp status=PASS'
    check_grep 'audit log shows skip reason=not-stream socktype=dgram' "$LOG" 'socktype=dgram action=skip reason=not-stream'
    check_eq 'udp: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"

    # ------------------------------------------------------------------
    printf '\n==== 11 AF_UNIX (non-IP, must be skipped) ====\n'
    begin 11-af-unix
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST unix"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" unix > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'af-unix exit code' 0 "$rc"
    check_grep 'audit log shows skip reason=non-ip for AF_UNIX' "$LOG" 'family=AF_UNIX action=skip reason=non-ip'
    check_eq 'af-unix: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"

    # ------------------------------------------------------------------
    printf '\n==== 12 probe-failure fallback (bad fd) ====\n'
    begin 12-probe-failure
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST probefail"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" probefail > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'probe-failure exit code' 0 "$rc"
    check_grep 'probe failure: getsockopt-failed logged and original EBADF returned' "$LOG" 'action=skip reason=getsockopt-failed probe_errno=9'
    check_grep 'probe-failure result PASS errno=9' "$OUTT" '^RESULT probe-failure status=PASS rc=-1 errno=9'

    # ------------------------------------------------------------------
    printf '\n==== 13 original connect error preserved (ECONNREFUSED) ====\n'
    begin 13-refused
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST refused"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" refused > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'refused exit code' 0 "$rc"
    check_grep 'refused result PASS (rc=-1 errno=61)' "$OUTT" '^RESULT refused status=PASS rc=-1 errno=61'
    check_grep 'refused: prebind happened then original connect returned ECONNREFUSED' "$LOG" 'action=prebind-result rc=-1 errno=61'

    # ------------------------------------------------------------------
    printf '\n==== 14 bind-failure fallback (CX_BINDFIX_TEST_FAIL_BIND=1) ====\n'
    begin 14-bind-failure-hook
    echo "\$ CX_BINDFIX_TEST_FAIL_BIND=1 DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST bindfail"
    CX_BINDFIX_TEST_FAIL_BIND=1 DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" bindfail > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'bindfail exit code' 0 "$rc"
    check_grep 'bindfail result PASS blocking_ok=1 nonblock_ok=1 refused_ok=1' "$OUTT" '^RESULT bindfail status=PASS blocking_ok=1 nonblock_ok=1 refused_ok=1'
    check_eq 'bind-failed decision lines (3 prebind attempts)' 3 "$(grep -c ' action=bind-failed ' "$LOG")"
    check_eq 'bind-failed-result lines (original connect ran 3 times)' 3 "$(grep -c ' action=bind-failed-result ' "$LOG")"
    check_eq 'bind-failure hook: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"
    check_grep 'bind-failed line: stage=bind errno=13 trigger=test-hook' "$LOG" 'action=bind-failed stage=bind errno=13 trigger=test-hook'
    check_grep 'hook: nonblocking connect had port_now=0 (no bind) yet completed' "$OUTT" 'bindfail-nonblock rc=-1 errno=36 port_now=0 .* accepted=1 ok=1'
    check_grep 'hook: ECONNREFUSED still returned by original connect' "$OUTT" 'bindfail-refused rc=-1 errno=61 expected_errno=61 ok=1'

    # ------------------------------------------------------------------
    printf '\n==== 15 concurrency / thread-safety of logging ====\n'
    begin 15-threads
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST threads 8 20"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" threads 8 20 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'threads exit code' 0 "$rc"
    check_grep 'threads result PASS fails=0' "$OUTT" '^RESULT threads status=PASS .* fails=0'
    check_eq 'threads log: 320 lines for 8 threads x 20 connects x 2' 320 "$(wc -l < "$LOG" | tr -d ' ')"
    check_eq 'threads log: 160 prebind decision lines' 160 "$(grep -c ' action=prebind ' "$LOG")"
    check_eq 'threads log: 160 prebind-result lines' 160 "$(grep -c ' action=prebind-result ' "$LOG")"
    check_eq 'threads log: 0 malformed/interleaved lines' 0 "$(count_bad_lines "$LOG")"
    printf 'distinct tids in threads log: %s\n' "$(awk '{for(i=1;i<=NF;i++) if($i ~ /^tid=/) print $i}' "$LOG" | sort -u | wc -l | tr -d ' ')"

    # ------------------------------------------------------------------
    printf '\n==== 16 logging disabled / unwritable log path (no crash) ====\n'
    begin 16a-logging-unset
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB $BLTEST loopback4   # CX_BINDFIX_LOG unset"
    env -u CX_BINDFIX_LOG DYLD_INSERT_LIBRARIES="$DYLIB" "$BLTEST" loopback4 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'logging unset: exit code 0' 0 "$rc"
    check_grep 'logging unset: interposer still prebind (post_port non-zero, RESULT PASS)' "$OUTT" '^RESULT ipv4-loopback status=PASS'
    check_eq 'logging unset: audit log stays empty (0 bytes)' 0 "$(wc -c < "$LOG" | tr -d ' ')"
    begin 16b-logpath-unwritable
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=/nonexistent-cxbl-dir/x.log $BLTEST loopback4"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="/nonexistent-cxbl-dir-$$/x.log" "$BLTEST" loopback4 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'unwritable log path: exit code 0 (no crash)' 0 "$rc"
    check_grep 'unwritable log path: connect still prebound and succeeded' "$OUTT" '^RESULT ipv4-loopback status=PASS'

    # ------------------------------------------------------------------
    printf '\n==== 17 x86_64 Rosetta ====\n'
    if arch -x86_64 /usr/bin/true 2>/dev/null; then
        begin 17a-rosetta-baseline-nonblock
        echo "\$ arch -x86_64 $BLTEST nonblock 10 baseline"
        arch -x86_64 env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG -u CX_BINDFIX_TEST_FAIL_BIND "$BLTEST" nonblock 10 baseline > "$OUTT" 2>&1
        rc=$?
        cat "$OUTT"
        check_eq 'rosetta baseline nonblock exit code' 0 "$rc"
        check_grep 'rosetta: test binary is x86_64 translated=1' "$OUTT" '^bltest arch=x86_64 translated=1 '
        printf 'NOTE rosetta baseline: einprogress_port_zero=%s einprogress_port_nonzero=%s\n' "$(summary_val "$OUTT" einprogress_port_zero)" "$(summary_val "$OUTT" einprogress_port_nonzero)"

        begin 17b-rosetta-interposer-nonblock
        echo "\$ arch -x86_64 env DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST nonblock 10 expect"
        arch -x86_64 env DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" nonblock 10 expect > "$OUTT" 2>&1
        rc=$?
        cat "$OUTT"
        check_eq 'rosetta interposer nonblock exit code' 0 "$rc"
        check_grep 'rosetta: interposer gives non-zero port before wait for all 10' "$OUTT" '^SUMMARY nonblock mode=expect iterations=10 einprogress=10 einprogress_port_zero=0 einprogress_port_nonzero=10 '
        check_eq 'rosetta: 10 prebind decision lines' 10 "$(grep -c ' action=prebind ' "$LOG")"

        begin 17c-rosetta-ipv4-loopback
        echo "\$ arch -x86_64 env DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST loopback4"
        arch -x86_64 env DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" loopback4 > "$OUTT" 2>&1
        rc=$?
        cat "$OUTT"
        check_eq 'rosetta ipv4-loopback exit code' 0 "$rc"
        check_grep 'rosetta ipv4-loopback result PASS' "$OUTT" '^RESULT ipv4-loopback status=PASS'
        check_eq 'rosetta ipv4: 1 prebind line' 1 "$(grep -c ' action=prebind ' "$LOG")"

        begin 17d-rosetta-nonloopback
        echo "\$ arch -x86_64 env DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST nonloopback"
        arch -x86_64 env DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" nonloopback > "$OUTT" 2>&1
        rc=$?
        cat "$OUTT"
        check_eq 'rosetta non-loopback exit code' 0 "$rc"
        check_grep 'rosetta non-loopback skipped (reason=non-loopback)' "$LOG" 'action=skip reason=non-loopback'
        check_eq 'rosetta non-loopback: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"
    else
        skipped 'Rosetta 2 not available (arch -x86_64 /usr/bin/true failed)'
    fi

    # ------------------------------------------------------------------
    printf '\n==== 18 sockaddr length bounds: 0 / 1 / truncated (logging on + off) ====\n'
    begin 18a-badaddr-logging-on
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST badaddr"
    DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" badaddr > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'badaddr logging-on exit code' 0 "$rc"
    check_grep 'badaddr logging-on result PASS' "$OUTT" '^RESULT badaddr status=PASS cases=8 rc_minus1=8 fails=0'
    check_eq 'badaddr logging-on: 8 skip lines, zero prebind' 8 "$(grep -c ' action=skip ' "$LOG")"
    check_eq 'badaddr logging-on: zero prebind lines' 0 "$(grep -c ' action=prebind ' "$LOG")"
    check_eq 'badaddr: 3 invalid-address skip lines (len 0, len 1, null)' 3 "$(grep -c ' action=skip reason=invalid-address$' "$LOG")"
    check_eq 'badaddr: 5 address-too-short skip lines' 5 "$(grep -c ' action=skip reason=address-too-short$' "$LOG")"
    check_grep 'badaddr: len<2 line prints family=-1, no dst field' "$LOG" ' fd=[0-9]+ family=-1 action=skip reason=invalid-address$'
    check_grep 'badaddr: truncated AF_INET line keeps family=AF_INET' "$LOG" ' family=AF_INET action=skip reason=address-too-short$'
    check_grep 'badaddr: truncated AF_INET6 line keeps family=AF_INET6' "$LOG" ' family=AF_INET6 action=skip reason=address-too-short$'
    check_eq 'badaddr logging-on: no dst= field read for truncated addresses' 0 "$(grep -c ' dst=' "$LOG")"
    check_eq 'badaddr logging-on: 0 malformed log lines' 0 "$(count_bad_lines "$LOG")"

    begin 18b-badaddr-logging-off
    echo "\$ DYLD_INSERT_LIBRARIES=$DYLIB (CX_BINDFIX_LOG unset) $BLTEST badaddr"
    env -u CX_BINDFIX_LOG DYLD_INSERT_LIBRARIES="$DYLIB" "$BLTEST" badaddr > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'badaddr logging-off exit code' 0 "$rc"
    check_grep 'badaddr logging-off result PASS (all rc=-1, errno not constrained)' "$OUTT" '^RESULT badaddr status=PASS cases=8 rc_minus1=8 fails=0'
    check_eq 'badaddr logging-off: log stays empty (0 bytes)' 0 "$(wc -c < "$LOG" | tr -d ' ')"

    # ------------------------------------------------------------------
    printf '\n==== 19 audit log size cap (CX_BINDFIX_LOG_MAX_BYTES) ====\n'
    begin 19a-log-cap
    CAP=2048
    echo "\$ CX_BINDFIX_LOG_MAX_BYTES=$CAP DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST threads 4 20"
    CX_BINDFIX_LOG_MAX_BYTES="$CAP" DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" threads 4 20 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'log-cap: threads exit code 0' 0 "$rc"
    check_grep 'log-cap: all 80 connects succeeded' "$OUTT" '^RESULT threads status=PASS .* fails=0'
    cap_size=$(wc -c < "$LOG" | tr -d ' ')
    if [ "$cap_size" -le "$CAP" ]; then ok "log-cap: final size $cap_size <= cap $CAP"; else bad "log-cap: size $cap_size exceeds cap $CAP"; fi
    if [ "$cap_size" -gt 0 ]; then ok "log-cap: log is non-empty ($cap_size bytes)"; else bad 'log-cap: log is empty'; fi
    check_eq 'log-cap: all retained lines parse cleanly' 0 "$(count_bad_lines "$LOG")"
    cap_lines=$(wc -l < "$LOG" | tr -d ' ')
    if [ "$cap_lines" -gt 0 ] && [ "$cap_lines" -lt 160 ]; then ok "log-cap: stopped early ($cap_lines of 160 possible lines)"; else bad "log-cap: expected 0 < lines < 160, got $cap_lines"; fi
    check_eq 'log-cap: ends with a newline (no partial line)' '0a' "$(tail -c 1 "$LOG" | od -An -tx1 | tr -d ' \n')"
    check_grep 'log-cap: retained lines include prebind decisions' "$LOG" ' action=prebind '
    cap_before=$cap_size
    CX_BINDFIX_LOG_MAX_BYTES="$CAP" DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" threads 2 5 > "$TMP/19-log-cap-again.txt" 2>&1
    check_grep 'log-cap: post-cap connects still succeed' "$TMP/19-log-cap-again.txt" '^RESULT threads status=PASS .* fails=0'
    cap_after=$(wc -c < "$LOG" | tr -d ' ')
    check_eq 'log-cap: further connects append nothing once capped' "$cap_before" "$cap_after"

    begin 19b-log-cap-tiny
    echo "\$ CX_BINDFIX_LOG_MAX_BYTES=16 DYLD_INSERT_LIBRARIES=$DYLIB CX_BINDFIX_LOG=$LOG $BLTEST loopback4"
    CX_BINDFIX_LOG_MAX_BYTES=16 DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" loopback4 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'log-cap-tiny: exit code 0' 0 "$rc"
    check_grep 'log-cap-tiny: connect still prebound/succeeded' "$OUTT" '^RESULT ipv4-loopback status=PASS'
    check_eq 'log-cap-tiny: cap below one line writes 0 bytes (no partial line)' 0 "$(wc -c < "$LOG" | tr -d ' ')"

    begin 19c-log-cap-invalid
    echo "\$ CX_BINDFIX_LOG_MAX_BYTES=not-a-number ... $BLTEST loopback4"
    CX_BINDFIX_LOG_MAX_BYTES=not-a-number DYLD_INSERT_LIBRARIES="$DYLIB" CX_BINDFIX_LOG="$LOG" "$BLTEST" loopback4 > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'log-cap-invalid: exit code 0' 0 "$rc"
    check_eq 'log-cap-invalid: falls back to default (2 lines logged for loopback4)' 2 "$(wc -l < "$LOG" | tr -d ' ')"

    # ------------------------------------------------------------------
    printf '\n==== 20 wrapper logging defaults, opt-in and invocation-log cap ====\n'
    WT="$TMP/wrapper-test"
    rm -rf "$WT"
    mkdir -p "$WT"
    cp "$ROOT/ops/wineserver-wrapper" "$WT/wineserver" && chmod 0755 "$WT/wineserver"
    cp "$DYLIB" "$WT/bindloopback.dylib"
    clang -O2 -Wall -Wextra -o "$WT/wineserver.real" "$HERE/wrapper-stub.c" > "$OUTD/20-compile-wrapper-stub.txt" 2>&1
    rc=$?
    cat "$OUTD/20-compile-wrapper-stub.txt"
    check_eq 'wrapper test stub compile exit code' 0 "$rc"

    begin 20a-wrapper-default-off
    echo "\$ env -u DYLD_INSERT_LIBRARIES -u CXFIX_LOG -u CX_BINDFIX_LOG -u CX_BINDFIX_LOG_MAX_BYTES $WT/wineserver default-arg"
    env -u DYLD_INSERT_LIBRARIES -u CXFIX_LOG -u CX_BINDFIX_LOG -u CX_BINDFIX_LOG_MAX_BYTES "$WT/wineserver" default-arg > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'wrapper default: exit code 0' 0 "$rc"
    check_grep 'wrapper default: CX_BINDFIX_LOG is not set' "$OUTT" '^CX_BINDFIX_LOG=<unset>$'
    if grep -qxF "DYLD_INSERT_LIBRARIES=$WT/bindloopback.dylib" "$OUTT"; then ok 'wrapper default: DYLD_INSERT_LIBRARIES points at the adjacent dylib'; else bad 'wrapper default: DYLD_INSERT_LIBRARIES missing/wrong'; fi
    check_eq 'wrapper default: no bindfix.log created' absent "$([ -e "$WT/bindfix.log" ] && echo present || echo absent)"
    check_eq 'wrapper default: no wrapper-invocations.log created' absent "$([ -e "$WT/wrapper-invocations.log" ] && echo present || echo absent)"

    begin 20b-wrapper-cxfix-log-optin
    echo "\$ env ... CXFIX_LOG=1 $WT/wineserver optin-arg"
    env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG -u CX_BINDFIX_LOG_MAX_BYTES CXFIX_LOG=1 "$WT/wineserver" optin-arg > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'wrapper CXFIX_LOG=1: exit code 0' 0 "$rc"
    if grep -qxF "CX_BINDFIX_LOG=$WT/bindfix.log" "$OUTT"; then ok 'wrapper CXFIX_LOG=1: sets CX_BINDFIX_LOG=\$here/bindfix.log'; else bad 'wrapper CXFIX_LOG=1: default CX_BINDFIX_LOG path missing'; fi
    check_eq 'wrapper CXFIX_LOG=1: invocation log has 1 line' 1 "$(wc -l < "$WT/wrapper-invocations.log" | tr -d ' ')"
    check_grep 'wrapper CXFIX_LOG=1: invocation line records args' "$WT/wrapper-invocations.log" ' args=optin-arg$'

    begin 20c-wrapper-explicit-log-honored
    EXPLICIT="$WT/explicit.log"
    echo "\$ env ... CX_BINDFIX_LOG=$EXPLICIT $WT/wineserver explicit-arg"
    env -u DYLD_INSERT_LIBRARIES -u CXFIX_LOG -u CX_BINDFIX_LOG_MAX_BYTES CX_BINDFIX_LOG="$EXPLICIT" "$WT/wineserver" explicit-arg > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'wrapper explicit CX_BINDFIX_LOG: exit code 0' 0 "$rc"
    if grep -qxF "CX_BINDFIX_LOG=$EXPLICIT" "$OUTT"; then ok 'wrapper explicit CX_BINDFIX_LOG: path preserved (not replaced)'; else bad 'wrapper explicit CX_BINDFIX_LOG: path not honored'; fi
    check_grep 'wrapper explicit CX_BINDFIX_LOG: invocation log records the call' "$WT/wrapper-invocations.log" ' args=explicit-arg$'

    begin 20d-wrapper-explicit-log-with-optin
    echo "\$ env ... CXFIX_LOG=1 CX_BINDFIX_LOG=$EXPLICIT $WT/wineserver explicit2-arg"
    env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG_MAX_BYTES CXFIX_LOG=1 CX_BINDFIX_LOG="$EXPLICIT" "$WT/wineserver" explicit2-arg > "$OUTT" 2>&1
    rc=$?
    cat "$OUTT"
    check_eq 'wrapper CXFIX_LOG=1 + explicit path: exit code 0' 0 "$rc"
    if grep -qxF "CX_BINDFIX_LOG=$EXPLICIT" "$OUTT"; then ok 'wrapper CXFIX_LOG=1 + explicit path: explicit path still wins'; else bad 'wrapper CXFIX_LOG=1 + explicit path: explicit path overwritten'; fi

    begin 20e-wrapper-invocation-log-cap
    rm -f "$WT/wrapper-invocations.log"
    WCAP=256
    i=0
    while [ "$i" -lt 30 ]; do
        env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG CXFIX_LOG=1 CX_BINDFIX_LOG_MAX_BYTES="$WCAP" "$WT/wineserver" "cap-$i" > /dev/null 2>&1
        i=$((i + 1))
    done
    wsize=$(wc -c < "$WT/wrapper-invocations.log" | tr -d ' ')
    wlines=$(wc -l < "$WT/wrapper-invocations.log" | tr -d ' ')
    cat "$WT/wrapper-invocations.log"
    if [ "$wsize" -le "$WCAP" ]; then ok "wrapper cap: final invocation log size $wsize <= cap $WCAP"; else bad "wrapper cap: size $wsize exceeds cap $WCAP"; fi
    if [ "$wlines" -gt 0 ] && [ "$wlines" -lt 30 ]; then ok "wrapper cap: stopped early ($wlines of 30 invocation lines)"; else bad "wrapper cap: expected 0 < lines < 30, got $wlines"; fi
    check_eq 'wrapper cap: all retained invocation lines parseable' "$wlines" "$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} args=cap-[0-9]+$' "$WT/wrapper-invocations.log")"
    check_eq 'wrapper cap: ends with a newline (no partial line)' '0a' "$(tail -c 1 "$WT/wrapper-invocations.log" | od -An -tx1 | tr -d ' \n')"
    env -u DYLD_INSERT_LIBRARIES -u CX_BINDFIX_LOG CXFIX_LOG=1 CX_BINDFIX_LOG_MAX_BYTES="$WCAP" "$WT/wineserver" "cap-extra" > /dev/null 2>&1
    wsize_after=$(wc -c < "$WT/wrapper-invocations.log" | tr -d ' ')
    check_eq 'wrapper cap: further invocations append nothing once capped' "$wsize" "$wsize_after"

    # ------------------------------------------------------------------
    printf '\n==== 21 audit log integrity (all logs from this run) ====\n'
    total_bad=0
    for f in "$LOGS"/*.log; do
        [ -f "$f" ] || continue
        [ -s "$f" ] || continue
        n=$(count_bad_lines "$f")
        total_bad=$((total_bad + n))
        if [ "$n" -ne 0 ]; then bad "malformed log lines in $(basename "$f"): $n"; fi
    done
    check_eq 'all audit logs parse cleanly (ts_ms/pid/tid/fd prefix + action=...)' 0 "$total_bad"

    # ------------------------------------------------------------------
    printf '\n================ SUMMARY ================\n'
    printf 'checks: pass=%d fail=%d skip=%d\n' "$pass" "$fail" "$skip"
    if [ "$fail" -eq 0 ]; then
        echo 'OVERALL: PASS'
        return 0
    fi
    echo 'OVERALL: FAIL'
    return 1
}

run_all 2>&1 | tee "$OUT/run.log"
rc=${PIPESTATUS[0]}
printf '%s\n' "$rc" > "$OUT/exit_code"
ln -sfn "$(basename "$OUT")" "$HERE/results/latest"
printf '\nresults dir: %s\n' "$OUT"
printf 'run-tests.sh exit: %s\n' "$rc"
exit "$rc"
