#!/bin/bash
# test-ops/run-tests.sh - run the simulated install/uninstall acceptance tests.
# Never touches the live game bottle, CrossOver.app or any backup.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${CXFIX_PYTHON:-/usr/bin/python3}"
if [ ! -x "$PY" ]; then PY="$(command -v python3 || true)"; fi
exec "$PY" "$HERE/run-tests.py" "$@"
