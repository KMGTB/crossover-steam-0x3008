#!/bin/bash
# set-wine-proxy.sh - OPTIONAL per-bottle Wine/Steam HTTP proxy, with its own
# snapshot and restore.  This feature is INDEPENDENT from the 0x3008
# loopback-prebind fix (install-bottle-fix.sh / uninstall-bottle-fix.sh).
#
# Why: on macOS the host system proxy only affects macOS apps. Wine/Steam (CEF)
# reads the Windows proxy settings. Wine's WinHTTP implementation reads the
# binary blob DefaultConnectionSettings (magic 0x46) under
#   HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections
# as well as ProxyEnable/ProxyServer/ProxyOverride under the parent key.
# Setting only ProxyEnable/ProxyServer was not enough in testing.
#
# Usage:
#   ops/set-wine-proxy.sh <bottle> [host:port]     (default 127.0.0.1:7890)
#
# Environment:
#   CROSSOVER_APP            default $HOME/Applications/CrossOver.app
#   CROSSOVER_BOTTLES_DIR     default $HOME/Library/Application Support/CrossOver/Bottles
#   CX_PROXY_BYPASS           default '<local>;127.0.0.1;localhost'
#   CX_PROXY_VERIFY_TIMEOUT   seconds to wait for Wine to flush user.reg (default 60)
#
# Behaviour:
#   1. Reads the four ORIGINAL values (type, present/missing, value) from
#      $B/user.reg BEFORE changing anything and writes them atomically to
#      $B/cxfix-proxy-snapshot.json (state=applied).  Missing values are
#      recorded as present:false and are restored later by DELETING the value
#      (never by writing a default).
#   2. Applies the proxy through CrossOver's wine with CX_BOTTLE_PATH and
#      CX_BOTTLE exported, so a custom CROSSOVER_BOTTLES_DIR selects the same
#      bottle CXBottle.pm's find_bottle() uses.
#   3. Verifies the write: 'wine reg query' readback of all four values, a
#      WINEPREFIX probe, and a post-change re-parse of $B/user.reg (Wine can
#      lag up to ~30 s flushing the registry; we poll up to the timeout).
#   4. On ANY failure (wine command, readback mismatch, timeout) it restores
#      the snapshot originals (missing => wine reg delete), verifies, sets the
#      snapshot state to 'restored', and exits non-zero.  No half-applied state
#      is left behind when rollback succeeds.  If a run is interrupted, the
#      snapshot stays state=applied and ops/unset-wine-proxy.sh restores the
#      recorded originals.
#
# Re-running set while the snapshot state is 'applied' is refused (run
# ops/unset-wine-proxy.sh <bottle> first).  After a successful unset a new set
# takes a fresh snapshot.  Nothing here edits user.reg directly; only Wine's
# own reg add/reg import/reg delete touch it, value by value.
#
# Quit Steam / all programs of the bottle first, then restart Steam afterwards.
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: ops/set-wine-proxy.sh <bottle> [host:port]" >&2
  exit 2
fi

BOTTLE="$1"
PROXY="${2:-127.0.0.1:7890}"
BYPASS="${CX_PROXY_BYPASS:-<local>;127.0.0.1;localhost}"
APP="${CROSSOVER_APP:-$HOME/Applications/CrossOver.app}"
BOTTLES="${CROSSOVER_BOTTLES_DIR:-$HOME/Library/Application Support/CrossOver/Bottles}"
WINE="$APP/Contents/SharedSupport/CrossOver/bin/wine"
B="$BOTTLES/$BOTTLE"
SNAP="$B/cxfix-proxy-snapshot.json"

die() { printf 'set-wine-proxy: %s\n' "$*" >&2; exit 1; }

case "$BOTTLE" in
  ""|.|..|*/*) die "invalid bottle name: '$BOTTLE' (must be a plain name without '/')" ;;
esac
case "$BOTTLE" in
  *$'\n'*|*$'\r'*) die "invalid bottle name: '$BOTTLE' (contains a newline)" ;;
esac

[ -d "$B" ] || die "bottle not found: $B"
[ -f "$B/cxbottle.conf" ] || die "not a CrossOver bottle (no cxbottle.conf): $B"
[ -f "$B/user.reg" ] || die "bottle has no user.reg: $B/user.reg"
[ -x "$WINE" ] || die "CrossOver wine launcher not found or not executable: $WINE"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

exec python3 - "$BOTTLE" "$PROXY" "$BYPASS" "$BOTTLES" "$B" "$WINE" "$SNAP" <<'PY'
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
from datetime import datetime

BOTTLE, PROXY, BYPASS, BOTTLES, B, WINE, SNAP = sys.argv[1:8]
USER_REG = os.path.join(B, "user.reg")

SCHEMA = 1
SCHEMA_NAME = "crossover-wine-proxy-snapshot"
NAMES = ["ProxyEnable", "ProxyServer", "ProxyOverride", "DefaultConnectionSettings"]
KEY_BASE = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
KEY_CONN = KEY_BASE + r"\Connections"
KEYS = {
    "ProxyEnable": KEY_BASE,
    "ProxyServer": KEY_BASE,
    "ProxyOverride": KEY_BASE,
    "DefaultConnectionSettings": KEY_CONN,
}
TYPES = {
    "ProxyEnable": "REG_DWORD",
    "ProxyServer": "REG_SZ",
    "ProxyOverride": "REG_SZ",
    "DefaultConnectionSettings": "REG_BINARY",
}
REL = {n: KEYS[n].split("\\", 1)[1].lower() for n in NAMES}
LOWER = {n.lower(): n for n in NAMES}


class WineError(RuntimeError):
    pass


class VerifyError(RuntimeError):
    pass


def now_iso():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def read_timeout():
    raw = os.environ.get("CX_PROXY_VERIFY_TIMEOUT", "60")
    try:
        v = float(raw)
        if v >= 0:
            return v
    except ValueError:
        pass
    return 60.0


# ---------------------------------------------------------------------------
# Wine registry text (.reg / user.reg) helpers
# ---------------------------------------------------------------------------


def _unescape(s):
    out = []
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c == "\\" and i + 1 < n:
            out.append(s[i + 1])
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _escape_value_name(s):
    return s.replace("\\", "\\\\").replace('"', '\\"')


def parse_wine_data(data):
    """Parse the text after '=' in a Wine .reg / user.reg value line."""
    d = data.strip()
    if d.lower().startswith("dword:"):
        v = int(d[6:].strip(), 16) & 0xFFFFFFFF
        return {"type": "REG_DWORD", "value": v, "wine_data": "dword:%08x" % v}
    if len(d) >= 2 and d[0] == '"' and d[-1] == '"':
        return {"type": "REG_SZ", "value": _unescape(d[1:-1]), "wine_data": d}
    m = re.match(r"^str\((\d+)\):(.*)$", d, re.S)
    if m:
        t = {"2": "REG_EXPAND_SZ", "7": "REG_MULTI_SZ"}.get(m.group(1), "REG_SZ")
        inner = m.group(2).strip()
        if len(inner) >= 2 and inner[0] == '"' and inner[-1] == '"':
            val = _unescape(inner[1:-1])
        else:
            val = inner
        return {"type": t, "value": val, "wine_data": d}
    m = re.match(r"^hex(?:\((\d+)\))?:(.*)$", d, re.S | re.I)
    if m:
        kind = m.group(1)
        hx = re.sub(r"[,\s]", "", m.group(2))
        try:
            b = bytes.fromhex(hx)
        except ValueError:
            b = b""
        tmap = {None: "REG_BINARY", "0": "REG_NONE", "2": "REG_EXPAND_SZ",
                "4": "REG_DWORD_BIG_ENDIAN", "7": "REG_MULTI_SZ"}
        t = tmap.get(kind, "REG_BINARY")
        body = ",".join("%02x" % x for x in b)
        canonical = ("hex:" + body) if kind is None else ("hex(%s):" % kind + body)
        return {"type": t, "value": b.hex(), "wine_data": canonical}
    return {"type": "REG_UNKNOWN", "value": d, "wine_data": d}


def read_state(path):
    """Parse the four proxy values out of a Wine user.reg text file."""
    with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as f:
        text = f.read()
    lines = text.splitlines(keepends=True)
    found = {}
    section = None
    i = 0
    while i < len(lines):
        line = lines[i].rstrip("\r\n").lstrip()
        if line.startswith("["):
            j = line.rfind("]")
            section = _unescape(line[1:j]).lower() if j > 0 else None
            i += 1
            continue
        if section is not None and (line.startswith('"') or line.startswith("@")):
            m = re.match(r'^(?:"((?:[^"\\]|\\.)*)"|(@))=(.*)$', line)
            if m:
                name = "" if m.group(2) else _unescape(m.group(1))
                data = m.group(3)
                j = i
                while data.endswith("\\") and j + 1 < len(lines):
                    data = data[:-1] + lines[j + 1].rstrip("\r\n").lstrip()
                    j += 1
                nm = LOWER.get(name.lower())
                if nm is not None and section == REL[nm]:
                    info = parse_wine_data(data)
                    found[nm] = {
                        "key": KEYS[nm],
                        "present": True,
                        "type": info["type"],
                        "value": info["value"],
                        "wine_data": info["wine_data"],
                    }
                i = j + 1
                continue
        i += 1
    state = {}
    for n in NAMES:
        if n in found:
            state[n] = found[n]
        else:
            state[n] = {"key": KEYS[n], "present": False, "type": TYPES[n],
                        "value": None, "wine_data": None}
    return state


def states_equal(a, b):
    for n in NAMES:
        x = a.get(n) or {}
        y = b.get(n) or {}
        if bool(x.get("present")) != bool(y.get("present")):
            return False
        if x.get("present"):
            if x.get("type") != y.get("type") or x.get("value") != y.get("value"):
                return False
    return True


# ---------------------------------------------------------------------------
# wine invocation (always with CX_BOTTLE_PATH + CX_BOTTLE exported)
# ---------------------------------------------------------------------------


def wine_env():
    env = dict(os.environ)
    env["CX_BOTTLE_PATH"] = BOTTLES
    env["CX_BOTTLE"] = BOTTLE
    return env


def wine(args):
    cmd = [WINE, "--bottle", BOTTLE, "--no-update"] + list(args)
    try:
        p = subprocess.run(cmd, env=wine_env(), stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           text=True, errors="replace")
    except OSError as e:
        raise WineError("could not run wine: %s" % e)
    return p


def _tail(p):
    raw = (p.stderr or p.stdout or "").strip()
    if not raw:
        return ""
    return " | ".join(raw.splitlines()[-3:])


def wine_ok(args, what):
    p = wine(args)
    if p.returncode != 0:
        raise WineError("%s: wine exited %d%s" % (what, p.returncode, (" - " + _tail(p)) if _tail(p) else ""))
    return p


# ---------------------------------------------------------------------------
# write / verify helpers
# ---------------------------------------------------------------------------


def build_blob_hex(proxy, bypass):
    p = proxy.encode("utf-8")
    b = bypass.encode("utf-8")
    blob = (struct.pack("<III", 0x46, 1, 3)
            + struct.pack("<I", len(p)) + p
            + struct.pack("<I", len(b)) + b
            + struct.pack("<I", 0) + struct.pack("<I", 0) + b"\x00" * 31)
    return blob.hex()


def expected_applied(proxy, bypass):
    return {
        "ProxyEnable": {"present": True, "type": "REG_DWORD", "value": 1},
        "ProxyServer": {"present": True, "type": "REG_SZ", "value": proxy},
        "ProxyOverride": {"present": True, "type": "REG_SZ", "value": bypass},
        "DefaultConnectionSettings": {"present": True, "type": "REG_BINARY",
                                         "value": build_blob_hex(proxy, bypass)},
    }


def _import_key(key):
    k = key
    if k.startswith("HKCU\\"):
        k = "HKEY_CURRENT_USER\\" + k[5:]
    return k.replace("\\", "\\\\")


def _write_temp_reg(entries):
    """entries: list of (import_key, name, wine_data).  Returns a temp file path."""
    by_key = {}
    order = []
    for key, name, data in entries:
        if key not in by_key:
            by_key[key] = []
            order.append(key)
        by_key[key].append((name, data))
    out = ["Windows Registry Editor Version 5.00\r\n\r\n"]
    for key in order:
        out.append("[" + _import_key(key) + "]\r\n")
        for name, data in by_key[key]:
            out.append('"' + _escape_value_name(name) + '"=' + data + "\r\n")
        out.append("\r\n")
    fd, path = tempfile.mkstemp(prefix="cx-proxy-", suffix=".reg", dir="/tmp")
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
        f.write("".join(out))
    return path


def run_import(entries, what):
    path = _write_temp_reg(entries)
    try:
        wine_ok(["reg", "import", path], what)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def delete_value(key, name):
    """Delete a registry value; succeed when it is already absent (idempotent)."""
    p = wine(["reg", "delete", key, "/v", name, "/f"])
    if p.returncode == 0:
        return
    q = wine(["reg", "query", key, "/v", name])
    if q.returncode != 0:
        return  # already absent
    raise WineError("delete %s failed: wine exited %d%s" % (name, p.returncode, (" - " + _tail(p)) if _tail(p) else ""))


def apply_writes(proxy, bypass):
    wine_ok(["reg", "add", KEY_BASE, "/v", "ProxyEnable", "/t", "REG_DWORD", "/d", "1", "/f"],
            "set ProxyEnable")
    wine_ok(["reg", "add", KEY_BASE, "/v", "ProxyServer", "/t", "REG_SZ", "/d", proxy, "/f"],
            "set ProxyServer")
    wine_ok(["reg", "add", KEY_BASE, "/v", "ProxyOverride", "/t", "REG_SZ", "/d", bypass, "/f"],
            "set ProxyOverride")
    blob = build_blob_hex(proxy, bypass)
    hexdata = "hex:" + ",".join(blob[i:i + 2] for i in range(0, len(blob), 2))
    run_import([(KEY_CONN, "DefaultConnectionSettings", hexdata)], "set DefaultConnectionSettings")


def restore_state(orig_state):
    """Put the four recorded originals back: present => import wine_data,
       missing => wine reg delete.  Only these four values are touched."""
    entries = []
    for n in NAMES:
        v = orig_state[n]
        if v.get("present"):
            wd = v.get("wine_data")
            if not wd:
                raise WineError("snapshot value for %s is present but has no wine_data" % n)
            entries.append((KEYS[n], n, wd))
    if entries:
        run_import(entries, "restore original proxy values")
    for n in NAMES:
        if not orig_state[n].get("present"):
            delete_value(KEYS[n], n)


def _norm_query_value(t, data):
    if t == "REG_DWORD":
        try:
            return int(data, 0)
        except ValueError:
            return data
    if t == "REG_BINARY":
        return re.sub(r"[\s,]", "", data).lower()
    return data


def _query_one(key, name):
    p = wine(["reg", "query", key, "/v", name])
    if p.returncode != 0:
        return None
    for line in p.stdout.splitlines():
        m = re.match(r"^\s+(.+?)\s+(REG_[A-Z_]+)\s+(.*)$", line)
        if m and m.group(1).strip().lower() == name.lower():
            return m.group(2), m.group(3).strip()
    return "PARSE_ERROR", p.stdout.strip()[:300]


def verify_query(expected):
    """Read the four values back through wine reg query and compare."""
    for n in NAMES:
        e = expected[n]
        r = _query_one(KEYS[n], n)
        if e.get("present"):
            if r is None:
                raise VerifyError("readback (wine reg query): %s is missing after write" % n)
            t, data = r
            if t == "PARSE_ERROR":
                raise VerifyError("readback (wine reg query): could not parse %s output: %s" % (n, data))
            v = _norm_query_value(t, data)
            if t != e["type"] or v != e["value"]:
                raise VerifyError("readback (wine reg query) mismatch for %s: got %s %r, expected %s %r"
                                  % (n, t, v, e["type"], e["value"]))
        else:
            if r is not None:
                raise VerifyError("readback (wine reg query): %s should be missing but is still present" % n)


def probe_wineprefix():
    """Cheap probe: ask wine itself which WINEPREFIX it selected."""
    p = wine(["cmd", "/c", "echo", "%WINEPREFIX%"])
    if p.returncode != 0:
        print("set-wine-proxy: warning: WINEPREFIX probe failed (wine exit %d); relying on user.reg readback" % p.returncode,
              file=sys.stderr)
        return
    out = [ln.strip() for ln in p.stdout.splitlines() if ln.strip()]
    if not out:
        print("set-wine-proxy: warning: WINEPREFIX probe printed nothing; relying on user.reg readback",
              file=sys.stderr)
        return
    got = out[-1].strip().strip('"')
    want = os.path.realpath(B)
    if os.path.realpath(got) != want:
        raise VerifyError("WINEPREFIX probe mismatch: wine selected %r, expected %r" % (got, want))


def wait_for_disk(expected, label, timeout):
    """Wine flushes the registry from wineserver lazily (every ~30 s while a
       server is alive, or when the last wine process exits).  Poll user.reg."""
    deadline = time.monotonic() + timeout
    warned = False
    while True:
        try:
            cur = read_state(USER_REG)
            if states_equal(cur, expected):
                return
        except Exception:
            pass
        if time.monotonic() >= deadline:
            raise VerifyError("%s: on-disk %s did not reach the expected four-value state within %gs"
                              % (label, USER_REG, timeout))
        if not warned:
            print("set-wine-proxy: waiting up to %gs for Wine to flush %s ..." % (timeout, USER_REG),
                  file=sys.stderr)
            warned = True
        time.sleep(0.5)


def verify_after_change(expected, label, timeout):
    verify_query(expected)
    probe_wineprefix()
    wait_for_disk(expected, label, timeout)


# ---------------------------------------------------------------------------
# snapshot file
# ---------------------------------------------------------------------------


def snapshot_state():
    if not os.path.exists(SNAP):
        return "missing"
    try:
        with open(SNAP, "r", encoding="utf-8") as f:
            d = json.load(f)
    except Exception:
        return "invalid"
    if not isinstance(d, dict):
        return "invalid"
    st = d.get("state")
    return st if st in ("applied", "restored") else "invalid"


def atomic_write_json(path, obj):
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".cxfix-proxy-snapshot.", suffix=".tmp", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        try:
            dfd = os.open(d, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError:
            pass
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    st = snapshot_state()
    if st == "applied":
        print("set-wine-proxy: snapshot %s says the proxy is already applied (state=applied)." % SNAP,
              file=sys.stderr)
        print("set-wine-proxy: run ops/unset-wine-proxy.sh %s first (the original snapshot will not be overwritten)." % BOTTLE,
              file=sys.stderr)
        return 1
    if st == "invalid":
        print("set-wine-proxy: snapshot %s exists but is unreadable/invalid; refusing to overwrite it." % SNAP,
              file=sys.stderr)
        return 1
    if st == "restored":
        print("note: snapshot state is 'restored'; taking a fresh snapshot of the current four values.")

    timeout = read_timeout()
    try:
        orig = read_state(USER_REG)
    except Exception as e:
        print("set-wine-proxy: could not parse %s: %s" % (USER_REG, e), file=sys.stderr)
        return 1

    created = now_iso()
    snap = {
        "schema": SCHEMA,
        "schema_name": SCHEMA_NAME,
        "feature": "wine-proxy",
        "bottle": BOTTLE,
        "user_reg": USER_REG,
        "state": "applied",
        "created_at": created,
        "updated_at": created,
        "proxy": PROXY,
        "bypass": BYPASS,
        "values": orig,
    }
    atomic_write_json(SNAP, snap)
    print("snapshot saved: %s (state=applied; original types + present/missing recorded)" % SNAP)

    expected = expected_applied(PROXY, BYPASS)
    try:
        apply_writes(PROXY, BYPASS)
        verify_after_change(expected, "apply", timeout)
    except Exception as e:
        print("set-wine-proxy: ERROR: apply failed: %s" % e, file=sys.stderr)
        print("set-wine-proxy: rolling back to the snapshot originals ...", file=sys.stderr)
        try:
            restore_state(orig)
            verify_after_change(orig, "rollback", timeout)
        except Exception as e2:
            snap2 = json.load(open(SNAP, "r", encoding="utf-8"))
            snap2["updated_at"] = now_iso()
            snap2["last_error"] = "apply failed (%s); rollback also failed: %s" % (e, e2)
            atomic_write_json(SNAP, snap2)
            print("set-wine-proxy: ERROR: rollback FAILED: %s" % e2, file=sys.stderr)
            print("set-wine-proxy: snapshot state stays 'applied'; retry with ops/unset-wine-proxy.sh %s" % BOTTLE,
                  file=sys.stderr)
            return 1
        snap["state"] = "restored"
        snap["updated_at"] = now_iso()
        snap["restored_at"] = snap["updated_at"]
        snap["last_error"] = str(e)
        atomic_write_json(SNAP, snap)
        print("set-wine-proxy: rolled back: the four proxy values match the snapshot originals again; snapshot state=restored.",
              file=sys.stderr)
        print("set-wine-proxy: failed (exit non-zero); fix the cause and retry set-wine-proxy.sh.", file=sys.stderr)
        return 1

    print("wine proxy set for bottle %s: %s (bypass: %s)" % (BOTTLE, PROXY, BYPASS))
    print("note: this Wine proxy setting affects Steam store/internet access; it is independent of the 0x3008 loopback-prebind fix.")
    print("restore with: ops/unset-wine-proxy.sh %s   (quit Steam / all programs of the bottle first)" % BOTTLE)
    print("then quit Steam completely and start it again so it re-reads the proxy settings.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
