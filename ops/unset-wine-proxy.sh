#!/bin/bash
# unset-wine-proxy.sh - restore the four Wine proxy values recorded by
# set-wine-proxy.sh (and only those four).  Independent from the 0x3008
# loopback-prebind fix: this script never touches the cxbin/bin/lib/wine
# mirror, cxbottle.conf, or any other registry value.
#
# Usage:
#   ops/unset-wine-proxy.sh <bottle>
#
# Environment:
#   CROSSOVER_APP            default $HOME/Applications/CrossOver.app
#   CROSSOVER_BOTTLES_DIR     default $HOME/Library/Application Support/CrossOver/Bottles
#   CX_PROXY_VERIFY_TIMEOUT   seconds to wait for Wine to flush user.reg (default 60)
#
# Behaviour:
#   - Reads $B/cxfix-proxy-snapshot.json (written by set-wine-proxy.sh).
#     Missing snapshot => clear error, non-zero exit, nothing changed.
#   - Snapshot state 'restored' => prints already restored and exits 0.
#   - For each recorded original: present => restore its type/value; missing =>
#     delete the value with 'wine reg delete' (no defaults are written).
#   - Verifies with wine reg query, a WINEPREFIX probe and a re-parse of
#     $B/user.reg.  On failure it reverts to the pre-restore state, leaves the
#     snapshot state 'applied', and exits non-zero.
#   - On success marks the snapshot state 'restored' (a later set-wine-proxy.sh
#     may then take a fresh snapshot).
#   - If a run is interrupted mid-restore the snapshot stays state=applied;
#     re-running unset-wine-proxy.sh restores the recorded originals again.
#
# Quit Steam / all programs of the bottle first.
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: ops/unset-wine-proxy.sh <bottle>" >&2
  exit 2
fi

BOTTLE="$1"
APP="${CROSSOVER_APP:-$HOME/Applications/CrossOver.app}"
BOTTLES="${CROSSOVER_BOTTLES_DIR:-$HOME/Library/Application Support/CrossOver/Bottles}"
WINE="$APP/Contents/SharedSupport/CrossOver/bin/wine"
B="$BOTTLES/$BOTTLE"
SNAP="$B/cxfix-proxy-snapshot.json"

die() { printf 'unset-wine-proxy: %s\n' "$*" >&2; exit 1; }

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

exec python3 - "$BOTTLE" "$BOTTLES" "$B" "$WINE" "$SNAP" <<'PY'
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime

BOTTLE, BOTTLES, B, WINE, SNAP = sys.argv[1:6]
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


class SnapshotError(RuntimeError):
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


def note():
    print("note: this Wine proxy setting affects Steam store/internet access (store pages need a reachable proxy).")
    print("note: the proxy is independent of the 0x3008 loopback-prebind fix; this script does not uninstall or change that fix.")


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
# restore / verify helpers
# ---------------------------------------------------------------------------


def _import_key(key):
    k = key
    if k.startswith("HKCU\\"):
        k = "HKEY_CURRENT_USER\\" + k[5:]
    return k.replace("\\", "\\\\")


def _write_temp_reg(entries):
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
        return
    raise WineError("delete %s failed: wine exited %d%s" % (name, p.returncode, (" - " + _tail(p)) if _tail(p) else ""))


def restore_state(orig_state):
    """Put the four recorded values back: present => import wine_data,
       missing => wine reg delete.  Only these four values are touched."""
    entries = []
    for n in NAMES:
        v = orig_state[n]
        if v.get("present"):
            wd = v.get("wine_data")
            if not wd:
                raise WineError("recorded value for %s is present but has no wine_data" % n)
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
    for n in NAMES:
        e = expected[n]
        r = _query_one(KEYS[n], n)
        if e.get("present"):
            if r is None:
                raise VerifyError("readback (wine reg query): %s is missing after restore" % n)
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
    p = wine(["cmd", "/c", "echo", "%WINEPREFIX%"])
    if p.returncode != 0:
        print("unset-wine-proxy: warning: WINEPREFIX probe failed (wine exit %d); relying on user.reg readback" % p.returncode,
              file=sys.stderr)
        return
    out = [ln.strip() for ln in p.stdout.splitlines() if ln.strip()]
    if not out:
        print("unset-wine-proxy: warning: WINEPREFIX probe printed nothing; relying on user.reg readback",
              file=sys.stderr)
        return
    got = out[-1].strip().strip('"')
    want = os.path.realpath(B)
    if os.path.realpath(got) != want:
        raise VerifyError("WINEPREFIX probe mismatch: wine selected %r, expected %r" % (got, want))


def wait_for_disk(expected, label, timeout):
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
            print("unset-wine-proxy: waiting up to %gs for Wine to flush %s ..." % (timeout, USER_REG),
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


def load_snapshot():
    if not os.path.exists(SNAP):
        raise SnapshotError("no proxy snapshot at %s - nothing to restore (run set-wine-proxy.sh %s first)"
                            % (SNAP, BOTTLE))
    try:
        with open(SNAP, "r", encoding="utf-8") as f:
            snap = json.load(f)
    except Exception as e:
        raise SnapshotError("cannot read snapshot %s: %s" % (SNAP, e))
    if not isinstance(snap, dict):
        raise SnapshotError("snapshot %s is not a JSON object" % SNAP)
    if snap.get("schema") != SCHEMA or snap.get("schema_name") != SCHEMA_NAME:
        raise SnapshotError("snapshot %s has an unknown schema; refusing to guess" % SNAP)
    if snap.get("bottle") != BOTTLE:
        raise SnapshotError("snapshot %s belongs to bottle %r, not %r" % (SNAP, snap.get("bottle"), BOTTLE))
    if snap.get("state") not in ("applied", "restored"):
        raise SnapshotError("snapshot %s has invalid state %r" % (SNAP, snap.get("state")))
    vals = snap.get("values")
    if not isinstance(vals, dict):
        raise SnapshotError("snapshot %s has no values object" % SNAP)
    for n in NAMES:
        v = vals.get(n)
        if not isinstance(v, dict) or not isinstance(v.get("present"), bool) or not isinstance(v.get("type"), str):
            raise SnapshotError("snapshot %s is missing a valid entry for %s" % (SNAP, n))
        if v.get("present") and not (isinstance(v.get("wine_data"), str) and v["wine_data"]):
            raise SnapshotError("snapshot %s: %s is marked present but has no wine_data" % (SNAP, n))
    return snap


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
    try:
        snap = load_snapshot()
    except SnapshotError as e:
        print("unset-wine-proxy: %s" % e, file=sys.stderr)
        return 1

    if snap["state"] == "restored":
        print("unset-wine-proxy: snapshot state is already 'restored' (%s) - already restored; no changes made." % SNAP)
        note()
        return 0

    timeout = read_timeout()
    orig = snap["values"]
    try:
        pre = read_state(USER_REG)
    except Exception as e:
        print("unset-wine-proxy: could not parse %s: %s" % (USER_REG, e), file=sys.stderr)
        return 1

    try:
        restore_state(orig)
        verify_after_change(orig, "restore", timeout)
    except Exception as e:
        print("unset-wine-proxy: ERROR: restore failed: %s" % e, file=sys.stderr)
        print("unset-wine-proxy: reverting to the pre-restore state ...", file=sys.stderr)
        try:
            restore_state(pre)
            verify_after_change(pre, "revert", timeout)
        except Exception as e2:
            snap["updated_at"] = now_iso()
            snap["last_error"] = "restore failed (%s); revert also failed: %s" % (e, e2)
            atomic_write_json(SNAP, snap)
            print("unset-wine-proxy: ERROR: revert FAILED: %s" % e2, file=sys.stderr)
            print("unset-wine-proxy: snapshot state stays 'applied'; retry ops/unset-wine-proxy.sh %s" % BOTTLE,
                  file=sys.stderr)
            return 1
        snap["updated_at"] = now_iso()
        snap["last_error"] = "restore failed (%s); reverted to the pre-restore state" % e
        atomic_write_json(SNAP, snap)
        print("unset-wine-proxy: reverted to the pre-restore state; snapshot state stays 'applied'; retry unset-wine-proxy.sh.",
              file=sys.stderr)
        return 1

    snap["state"] = "restored"
    snap["updated_at"] = now_iso()
    snap["restored_at"] = snap["updated_at"]
    snap.pop("last_error", None)
    atomic_write_json(SNAP, snap)
    print("wine proxy restored for bottle %s: the four values match the snapshot originals (missing values deleted)." % BOTTLE)
    print("snapshot state=restored: %s" % SNAP)
    note()
    print("restart Steam after quitting it completely so it re-reads the settings.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
