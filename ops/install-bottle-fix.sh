#!/bin/bash
# install-bottle-fix.sh - install/upgrade the bottle-local CrossOver Steam 0x3008 fix.
#
# Usage:  install-bottle-fix.sh <bottle-name>
#         install-bottle-fix.sh --help
#
# Schema 2 (post-audit) design - see cxfix.py for the full description:
#   * the runtime is staged and verified in drive_c/cxfix/versions/<id>/,
#     then atomically activated through drive_c/cxfix/current and a single
#     [Wine] BinPath block appended to cxbottle.conf;
#   * conflicts (legacy pre-audit paths, unexpected files/symlinks, an
#     unrelated [Wine] section, a running bottle, another cxfix lock) abort
#     before any persistent write;
#   * uninstall only removes manifest objects that are still unchanged and
#     reverts only the exact config block this project appended.
#
# Environment:
#   CROSSOVER_APP           CrossOver.app path (default ~/Applications/CrossOver.app)
#   CROSSOVER_BOTTLES_DIR   bottles directory (default ~/Library/Application Support/CrossOver/Bottles)
#
# Quit Steam and all programs in the bottle first.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${CXFIX_PYTHON:-/usr/bin/python3}"
if [ ! -x "$PY" ]; then
  PY="$(command -v python3 || true)"
fi
if [ -z "$PY" ]; then
  echo "install-bottle-fix: python3 is required" >&2
  exit 1
fi

exec "$PY" "$HERE/cxfix.py" install "$@"
