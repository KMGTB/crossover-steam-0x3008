#!/bin/bash
# run-tests.sh - checks for ops/set-wine-proxy.sh and ops/unset-wine-proxy.sh.
#
#   ./run-tests.sh                   # results -> ./results/<YYYYmmdd-HHMMSS>/
#   OUT=/path/to/dir ./run-tests.sh
#
# Uses test-proxy/stub (a fake CrossOver app with a stub wine) and synthetic
# bottle user.reg fixtures only.  No real wine, no real CrossOver.app and no
# live bottle is touched: CROSSOVER_APP points at ./stub and
# CROSSOVER_BOTTLES_DIR at synthetic bottles under the results directory.
#
# Every check prints CHECK PASS / CHECK FAIL.  Exit code 0 only when there are
# no failures.  Raw transcript: <OUT>/run.log; per-run stdout/stderr under
# <OUT>/artifacts/; synthetic bottles and wine logs under <OUT>/tmp/.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OUT:-$HERE/results/$STAMP}"
mkdir -p "$OUT"

case "$OUT" in
  "$HERE/results/"*) ln -sfn "$(basename "$OUT")" "$HERE/results/latest" ;;
esac

set +e
python3 "$HERE/run_tests.py" "$OUT" 2>&1 | tee "$OUT/run.log"
rc=${PIPESTATUS[0]}
set -e

printf '%s\n' "$rc" > "$OUT/exit_code"
printf 'exit_code=%s\n' "$rc"
printf 'run log: %s\n' "$OUT/run.log"
exit "$rc"
