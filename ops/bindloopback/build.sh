#!/bin/bash
# Build bindloopback.dylib: universal (arm64 + x86_64) macOS DYLD interposer,
# ad-hoc signed.  No external dependencies beyond the Xcode command line tools.
#
#   ./build.sh            # build ./bindloopback.dylib next to this script
#
# Env: CC (default clang), CXBL_MIN_MACOS (default 11.0)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/bindloopback.c"
OUT="$HERE/bindloopback.dylib"
CC="${CC:-clang}"
MIN_OS="${CXBL_MIN_MACOS:-11.0}"

if [ ! -f "$SRC" ]; then
    echo "build.sh: missing $SRC" >&2
    exit 1
fi

TMPDIR_BUILD="$(mktemp -d "${TMPDIR:-/tmp}/bindloopback-build.XXXXXX")"
trap 'rm -rf "$TMPDIR_BUILD"' EXIT
TMP_OUT="$TMPDIR_BUILD/bindloopback.dylib"

echo "== compile: $CC (arm64 + x86_64, min macOS $MIN_OS) =="
"$CC" -dynamiclib -O2 -fPIC -fno-common \
    -Wall -Wextra -Werror=implicit-function-declaration \
    -mmacosx-version-min="$MIN_OS" \
    -arch arm64 -arch x86_64 \
    -Wl,-install_name,@rpath/bindloopback.dylib \
    -o "$TMP_OUT" "$SRC"

echo "== codesign (ad-hoc) =="
codesign --force --sign - --timestamp=none -i local.bindloopback "$TMP_OUT"
codesign --verify --verbose=2 "$TMP_OUT"

# Publish atomically.
mv -f "$TMP_OUT" "$OUT"
chmod 0755 "$OUT"

echo "== result =="
ls -l "$OUT"
echo -n "architectures: "; lipo -archs "$OUT"
echo -n "sha256: "; shasum -a 256 "$OUT" | awk '{print $1}'
codesign -dv --verbose=2 "$OUT" 2>&1 | sed -n '1,12p'

# The __DATA,__interpose pair must be present in both slices (2 pointers each).
echo "== __DATA,__interpose section =="
otool -l "$OUT" | grep -A4 -E 'sectname __interpose' || { echo 'ERROR: no __interpose section' >&2; exit 1; }
echo "build ok: $OUT"
