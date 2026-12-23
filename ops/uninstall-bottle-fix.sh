#!/bin/bash
# uninstall-bottle-fix.sh - revert the bottle-local CrossOver Steam 0x3008 fix.
#
# Usage:  uninstall-bottle-fix.sh <bottle-name>
#         uninstall-bottle-fix.sh --help
#
# Schema 2 (post-audit) semantics:
#   * only objects listed in drive_c/cxfix/manifest.json and still identical
#     to their recorded content are removed; files added after install are
#     kept, and only empty directories are removed;
#   * only the exact [Wine] BinPath block appended by install is removed
#     (never a whole-file snapshot restore); if the block was modified or the
#     saved block snapshot is missing, the runtime is kept and exit is non-zero;
#   * the pre-audit (schema 1) layout is detected and left untouched with a
#     clear error - this release only uninstalls its own schema-2 layout.
#
# The Wine proxy configuration is an independent optional feature: this
# uninstall does not revert it (use ops/unset-wine-proxy.sh for that).
#
# Quit Steam and all programs in the bottle first.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${CXFIX_PYTHON:-/usr/bin/python3}"
if [ ! -x "$PY" ]; then
  PY="$(command -v python3 || true)"
fi
if [ -z "$PY" ]; then
  echo "uninstall-bottle-fix: python3 is required" >&2
  exit 1
fi

exec "$PY" "$HERE/cxfix.py" uninstall "$@"
