#!/usr/bin/env python3
"""cxfix.py - bottle-local CrossOver Steam 0x3008 loopback-prebind fix manager.

Schema 2 ("post-audit") layout and safety model
===============================================

Everything this tool owns lives under  <bottle>/drive_c/cxfix/  :

    drive_c/cxfix/
      state.json          install state: phase, build, runtime id, hashes
      manifest.json       every file / symlink / directory we created
      config-block.txt    exact text appended to cxbottle.conf (for revert)
      journal.log         install/uninstall stage log
      versions/<id>/      one immutable runtime tree per CrossOver build:
          cxbin/wineloader, wineserver, wineserver.real, bindloopback.dylib
          bin/wineserver, wineserver.real, bindloopback.dylib
          lib/wine/...    APFS clone of $CX_ROOT/lib/wine
          lib64 -> $CX_ROOT/lib64
          share -> $CX_ROOT/share
      current -> versions/<id>       (atomic switch; previous version kept)

The only fixed path preflight-checked in the bottle is drive_c/cxfix (plus
the one line block appended to cxbottle.conf).  We never touch the pre-audit
fixed paths (drive_c/cxbin, drive_c/bin, drive_c/lib/wine, ...).  If any of
those exists we refuse before writing anything.

Safety rules:
  * conflicts (unexpected path types, symlinks, ownership, an unrelated
    [Wine] section, legacy install layout) abort BEFORE the first write;
  * install stages a complete runtime, verifies it, then atomically switches
    the 'current' symlink and finally appends the config block; on any error
    the previous state / config / current pointer is restored;
  * uninstall only removes manifest objects whose content still matches
    (files: sha256; symlinks: target).  Files added after install are kept
    and only empty directories are removed.  The config block is reverted by
    exact-text removal - never by restoring a whole-file snapshot - and only
    if it is byte-identical to what we appended.  A missing snapshot or a
    modified block keeps the runtime and exits non-zero;
  * a per-bottle flock serialises concurrent operations and a running bottle
    is detected (processes with the bottle path / an open cwd there).

Exit codes: 0 ok, 1 general failure, 2 usage, 3 conflict/preflight refusal,
4 bottle appears to be running, 5 lock held, 6 state/snapshot missing or
corrupt, 7 verification failed, 8 legacy (pre-audit) layout detected.

Test-only fault injection: CXFIX_TEST_FAULT=copy|sign|verify makes the
corresponding staging phase fail after partial work (used by test-ops).
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from datetime import datetime

SCHEMA = 2
TOOL_VERSION = "2.0.0"

CXFIX_REL = "drive_c/cxfix"
LOCK_REL = ".cxfix.lock"
CONF_NAME = "cxbottle.conf"

BLOCK_HEAD = ";;--- cxfix CrossOver Steam 0x3008 loopback-prebind fix (bottle-local) ---"
BLOCK_BODY = (
    BLOCK_HEAD + "\n"
    ";; managed by ops/install-bottle-fix.sh; do not edit this block\n"
    "[Wine]\n"
    '"BinPath" = "${WINEPREFIX}/drive_c/cxfix/current/cxbin:${CX_ROOT}/bin"\n'
)

# Legacy (pre-audit, schema 1) paths we refuse to touch.
LEGACY_PATHS = [
    "drive_c/cxbin",
    "drive_c/bin",
    "drive_c/lib/wine",
    "drive_c/lib64",
    "drive_c/share",
]

EX_OK = 0
EX_FAIL = 1
EX_USAGE = 2
EX_CONFLICT = 3
EX_RUNNING = 4
EX_LOCKED = 5
EX_STATE = 6
EX_VERIFY = 7
EX_LEGACY = 8


class CxError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


def now_local():
    return datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S %z")


def now_iso():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    fd = os.open(path, os.O_RDONLY)
    try:
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    finally:
        os.close(fd)
    return h.hexdigest()


def sha256_text(text):
    return sha256_bytes(text.encode("utf-8"))


def _lstat(path):
    try:
        return os.lstat(path)
    except (FileNotFoundError, NotADirectoryError):
        return None


def atomic_write(path, data, mode=None):
    """Write data to path via a same-directory temp file + os.replace."""
    if isinstance(data, str):
        data = data.encode("utf-8")
    d = os.path.dirname(path) or "."
    base = os.path.basename(path)
    tmp = os.path.join(d, "." + base + ".cxfix-tmp." + str(os.getpid()) + "." + os.urandom(4).hex())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        off = 0
        while off < len(data):
            off += os.write(fd, data[off:])
        os.fsync(fd)
    finally:
        os.close(fd)
    if mode is not None:
        os.chmod(tmp, mode)
    os.replace(tmp, path)
    return tmp


def read_text(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", errors="surrogateescape")


def write_json_atomic(path, obj):
    text = json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
    atomic_write(path, text)


def read_json(path):
    with open(path, "rb") as f:
        return json.loads(f.read().decode("utf-8"))


def is_within(child, parent):
    try:
        c = os.path.realpath(child)
        p = os.path.realpath(parent)
        return os.path.commonpath([c, p]) == p
    except ValueError:
        return False


# --------------------------------------------------------------------------
# context
# --------------------------------------------------------------------------

def make_ctx(bottle):
    if not bottle:
        raise CxError(EX_USAGE, "missing bottle name")
    if "/" in bottle or "\x00" in bottle or bottle in (".", ".."):
        raise CxError(EX_USAGE, "invalid bottle name (must not contain '/'): %r" % bottle)

    home = os.path.expanduser("~")
    app = os.environ.get("CROSSOVER_APP") or os.path.join(home, "Applications", "CrossOver.app")
    bottles = os.environ.get("CROSSOVER_BOTTLES_DIR") or os.path.join(
        home, "Library", "Application Support", "CrossOver", "Bottles"
    )
    app = os.path.abspath(os.path.expanduser(app))
    bottles = os.path.abspath(os.path.expanduser(bottles))
    bottles_real = os.path.realpath(bottles)
    bottle_dir = os.path.join(bottles_real, bottle)

    cx_root = os.path.join(app, "Contents", "SharedSupport", "CrossOver")
    cx_bin = os.path.join(cx_root, "CrossOver-Hosted Application")
    here = os.path.dirname(os.path.abspath(__file__))
    return {
        "bottle": bottle,
        "app": app,
        "bottles": bottles_real,
        "bottle_dir": bottle_dir,
        "cx_root": cx_root,
        "cx_bin": cx_bin,
        "dylib": os.path.join(here, "bindloopback", "bindloopback.dylib"),
        "dylib_src": os.path.join(here, "bindloopback", "bindloopback.c"),
        "wrapper": os.path.join(here, "wineserver-wrapper"),
        "cxfix_dir": os.path.join(bottle_dir, CXFIX_REL),
        "conf": os.path.join(bottle_dir, CONF_NAME),
        "lock": os.path.join(bottle_dir, LOCK_REL),
        "state": os.path.join(bottle_dir, CXFIX_REL, "state.json"),
        "manifest": os.path.join(bottle_dir, CXFIX_REL, "manifest.json"),
        "config_block": os.path.join(bottle_dir, CXFIX_REL, "config-block.txt"),
        "journal": os.path.join(bottle_dir, CXFIX_REL, "journal.log"),
        "versions": os.path.join(bottle_dir, CXFIX_REL, "versions"),
        "current": os.path.join(bottle_dir, CXFIX_REL, "current"),
        "uid": os.geteuid(),
    }


# --------------------------------------------------------------------------
# checks
# --------------------------------------------------------------------------

def _need_owner(ctx, path, st=None):
    if st is None:
        st = _lstat(path)
    if st is None:
        raise CxError(EX_CONFLICT, "missing path: %s" % path)
    if st.st_uid != ctx["uid"]:
        raise CxError(
            EX_CONFLICT,
            "path is not owned by the current user (uid %d != %d): %s"
            % (st.st_uid, ctx["uid"], path),
        )


def preflight_common(ctx):
    """Read-only checks of the bottle path chain.  No writes."""
    if not os.path.isdir(ctx["bottles"]):
        raise CxError(EX_CONFLICT, "bottles directory not found: %s" % ctx["bottles"])

    b = ctx["bottle_dir"]
    st = _lstat(b)
    if st is None:
        raise CxError(EX_CONFLICT, "bottle not found: %s" % b)
    if stat.S_ISLNK(st.st_mode):
        raise CxError(EX_CONFLICT, "refusing symlinked bottle directory: %s" % b)
    if not stat.S_ISDIR(st.st_mode):
        raise CxError(EX_CONFLICT, "bottle is not a directory: %s" % b)
    _need_owner(ctx, b, st)
    if not is_within(b, ctx["bottles"]):
        raise CxError(EX_CONFLICT, "bottle path escapes the bottles directory: %s" % b)

    conf = ctx["conf"]
    st = _lstat(conf)
    if st is None or not stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
        raise CxError(EX_CONFLICT, "bottle config missing or not a regular file: %s" % conf)
    _need_owner(ctx, conf, st)
    if not os.access(conf, os.R_OK | os.W_OK):
        raise CxError(EX_CONFLICT, "bottle config not readable/writable: %s" % conf)

    drive_c = os.path.join(b, "drive_c")
    st = _lstat(drive_c)
    if st is None or stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise CxError(EX_CONFLICT, "drive_c missing, symlinked or not a directory: %s" % drive_c)
    _need_owner(ctx, drive_c, st)
    if not is_within(drive_c, b):
        raise CxError(EX_CONFLICT, "drive_c escapes the bottle: %s" % drive_c)

    # A path component between the bottle and a fixed target must never be a
    # symlink we did not create.
    for rel in ("drive_c/cxfix", "drive_c/cxfix/state.json", "drive_c/cxfix/manifest.json"):
        p = os.path.join(b, rel)
        if os.path.lexists(p):
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                raise CxError(EX_CONFLICT, "refusing unexpected symlink: %s" % p)
            _need_owner(ctx, p, st)

    return True


def preflight_app(ctx):
    app = ctx["app"]
    cx_root = ctx["cx_root"]
    cx_bin = ctx["cx_bin"]
    if not os.path.isdir(app):
        raise CxError(EX_CONFLICT, "CrossOver app not found: %s" % app)
    if not os.path.isdir(cx_root):
        raise CxError(EX_CONFLICT, "CrossOver root not found: %s" % cx_root)
    for p in (
        os.path.join(cx_bin, "wineloader"),
        os.path.join(cx_bin, "wineserver"),
        os.path.join(cx_root, "lib", "wine"),
        os.path.join(cx_root, "lib64"),
        os.path.join(cx_root, "share"),
    ):
        if not os.path.lexists(p):
            raise CxError(EX_CONFLICT, "missing CrossOver runtime input: %s" % p)
    for p in (ctx["dylib"], ctx["wrapper"]):
        if not os.path.isfile(p):
            raise CxError(EX_CONFLICT, "missing fix input: %s" % p)
    for p in (os.path.join(cx_bin, "wineloader"), os.path.join(cx_bin, "wineserver")):
        try:
            out = subprocess.run(
                ["/usr/bin/file", "-b", p], stdout=subprocess.PIPE, stderr=subprocess.PIPE
            )
            if b"Mach-O" not in out.stdout:
                raise CxError(EX_CONFLICT, "CrossOver binary is not Mach-O (unexpected): %s" % p)
        except FileNotFoundError:
            pass
    if shutil.which("codesign") is None:
        raise CxError(EX_CONFLICT, "codesign not found in PATH")
    return True


def legacy_detected(ctx):
    """True when the pre-audit schema-1 installation fingerprint is present."""
    b = ctx["bottle_dir"]
    marker = os.path.join(b, "drive_c", "cxbin", "cxfix-installed.txt")
    if os.path.isfile(marker):
        return "drive_c/cxbin/cxfix-installed.txt"
    cxbin = os.path.join(b, "drive_c", "cxbin")
    binp = os.path.join(b, "drive_c", "bin")
    libwine = os.path.join(b, "drive_c", "lib", "wine")
    if os.path.isdir(cxbin) and os.path.isdir(binp) and os.path.isdir(libwine):
        return "drive_c/cxbin + drive_c/bin + drive_c/lib/wine"
    return None


def conflicting_legacy_paths(ctx):
    """Pre-audit reserved paths that exist without a legacy-install fingerprint."""
    b = ctx["bottle_dir"]
    return [rel for rel in LEGACY_PATHS if os.path.lexists(os.path.join(b, rel))]


def _read_config_block_file(ctx):
    try:
        with open(ctx["config_block"], "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


def active_wine_sections(text):
    """[Wine] section headers that CXConfig would actually parse (comments excluded)."""
    out = []
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith(";"):
            continue
        if re.match(r"^\[Wine\]\s*(?:;.*)?$", line):
            out.append(line)
    return out


def running_processes(ctx):
    """Return a list of (pid, command) that show the bottle is in use."""
    got = {}
    needle = ctx["bottle_dir"] + "/"
    try:
        out = subprocess.run(
            ["/usr/bin/pgrep", "-f", "-l", needle],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ).stdout.decode(errors="replace")
        for line in out.splitlines():
            parts = line.strip().split(None, 1)
            if parts and parts[0].isdigit():
                got[int(parts[0])] = parts[1] if len(parts) > 1 else ""
    except FileNotFoundError:
        pass
    try:
        out = subprocess.run(
            ["/usr/sbin/lsof", "-t", ctx["bottle_dir"]],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ).stdout.decode(errors="replace")
        for line in out.splitlines():
            if line.strip().isdigit():
                got.setdefault(int(line.strip()), "")
    except FileNotFoundError:
        pass
    # never count ourselves
    got.pop(os.getpid(), None)
    return got


def check_not_running(ctx):
    procs = running_processes(ctx)
    if procs:
        desc = ", ".join("%d" % p for p in sorted(procs)[:8])
        raise CxError(
            EX_RUNNING,
            "bottle appears to be running (pid %s). Quit Steam and all programs in bottle '%s' first."
            % (desc, ctx["bottle"]),
        )


# --------------------------------------------------------------------------
# lock
# --------------------------------------------------------------------------

class BottleLock:
    """Per-bottle exclusive flock, non-blocking (gives a clear error if busy)."""

    def __init__(self, ctx):
        self.ctx = ctx
        self.fd = None

    def __enter__(self):
        path = self.ctx["lock"]
        st = _lstat(path)
        if st is not None and (stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode)):
            raise CxError(EX_CONFLICT, "refusing unexpected lock path: %s" % path)
        self.fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(self.fd)
            self.fd = None
            raise CxError(
                EX_LOCKED,
                "another cxfix operation is already running for this bottle (lock: %s)" % path,
            )
        os.ftruncate(self.fd, 0)
        os.write(self.fd, ("pid=%d time=%s\n" % (os.getpid(), now_local())).encode())
        return self

    def __exit__(self, exc_type, exc, tb):
        if self.fd is not None:
            try:
                os.close(self.fd)
            finally:
                self.fd = None
        try:
            os.unlink(self.ctx["lock"])
        except FileNotFoundError:
            pass
        return False


# --------------------------------------------------------------------------
# state / manifest / journal
# --------------------------------------------------------------------------

def load_state(ctx):
    p = ctx["state"]
    st = _lstat(p)
    if st is None:
        return None
    if stat.S_ISLNK(st.st_mode):
        raise CxError(EX_CONFLICT, "refusing symlinked state file: %s" % p)
    try:
        data = read_json(p)
    except Exception as e:  # noqa: BLE001
        raise CxError(EX_STATE, "cannot read state file %s: %s" % (p, e))
    if not isinstance(data, dict) or data.get("schema") != SCHEMA:
        raise CxError(EX_STATE, "unsupported state schema in %s" % p)
    if data.get("bottle") != ctx["bottle"]:
        raise CxError(
            EX_STATE,
            "state belongs to bottle %r, not %r" % (data.get("bottle"), ctx["bottle"]),
        )
    return data


def save_state(ctx, state):
    write_json_atomic(ctx["state"], state)


def load_manifest(ctx):
    p = ctx["manifest"]
    st = _lstat(p)
    if st is None:
        return None
    if stat.S_ISLNK(st.st_mode):
        raise CxError(EX_CONFLICT, "refusing symlinked manifest: %s" % p)
    try:
        data = read_json(p)
    except Exception as e:  # noqa: BLE001
        raise CxError(EX_STATE, "cannot read manifest %s: %s" % (p, e))
    if not isinstance(data, dict) or data.get("schema") != SCHEMA or not isinstance(data.get("entries"), list):
        raise CxError(EX_STATE, "unsupported manifest format in %s" % p)
    return data


def manifest_bytes(manifest):
    return (json.dumps(manifest, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")


def save_manifest(ctx, manifest):
    data = manifest_bytes(manifest)
    atomic_write(ctx["manifest"], data)
    return sha256_bytes(data)


def add_journal(ctx, msg):
    try:
        os.makedirs(ctx["cxfix_dir"], exist_ok=True)
        line = "%s %s\n" % (now_local(), msg)
        with open(ctx["journal"], "a", encoding="utf-8") as f:
            f.write(line)
    except OSError:
        pass


# --------------------------------------------------------------------------
# build info / runtime identity
# --------------------------------------------------------------------------

def cross_over_build(ctx):
    plist = os.path.join(ctx["app"], "Contents", "Info.plist")
    if not os.path.isfile(plist):
        raise CxError(EX_STATE, "CrossOver Info.plist not found: %s" % plist)

    def extract(key):
        p = subprocess.run(
            ["/usr/bin/plutil", "-extract", key, "raw", "-o", "-", plist],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if p.returncode != 0:
            raise CxError(EX_STATE, "cannot read %s from %s" % (key, plist))
        return p.stdout.decode().strip()

    build = extract("CFBundleVersion")
    short = extract("CFBundleShortVersionString")
    if not build:
        raise CxError(EX_STATE, "empty CFBundleVersion in %s" % plist)
    return short, build


def _tree_listing_digest(root):
    h = hashlib.sha256()

    def rec(absdir, rel):
        with os.scandir(absdir) as it:
            entries = sorted(it, key=lambda e: e.name)
        for e in entries:
            relp = rel + "/" + e.name
            st = os.lstat(e.path)
            if stat.S_ISLNK(st.st_mode):
                h.update(("L\0" + relp + "\0" + os.readlink(e.path) + "\0").encode("utf-8", "surrogateescape"))
            elif stat.S_ISDIR(st.st_mode):
                h.update(("D\0" + relp + "\0").encode("utf-8", "surrogateescape"))
                rec(e.path, relp)
            elif stat.S_ISREG(st.st_mode):
                h.update(("F\0" + relp + "\0%d\0" % st.st_size).encode("utf-8", "surrogateescape"))
            else:
                h.update(("O\0" + relp + "\0").encode("utf-8", "surrogateescape"))

    rec(root, "")
    return h.hexdigest()


def compute_runtime_identity(ctx):
    """Return (runtime_id, meta).  Deterministic for the same CrossOver app + fix sources."""
    short, build = cross_over_build(ctx)
    wineloader = os.path.join(ctx["cx_bin"], "wineloader")
    wineserver = os.path.join(ctx["cx_bin"], "wineserver")
    libwine = os.path.join(ctx["cx_root"], "lib", "wine")
    parts = [
        "build=" + build,
        "short=" + short,
        "wineloader=" + sha256_file(wineloader),
        "wineserver=" + sha256_file(wineserver),
        "dylib=" + sha256_file(ctx["dylib"]),
        "wrapper=" + sha256_file(ctx["wrapper"]),
        "libwine=" + _tree_listing_digest(libwine),
    ]
    digest = sha256_text("\n".join(parts))
    safe_build = re.sub(r"[^A-Za-z0-9._-]", "_", build)
    rid = "%s-%s" % (safe_build, digest[:12])
    meta = {
        "cross_over_build": build,
        "cross_over_version": short,
        "runtime_id": rid,
        "input_digest": digest,
    }
    return rid, meta


# --------------------------------------------------------------------------
# staging / copying / signing / verification
# --------------------------------------------------------------------------

def _run(argv, what=None):
    p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise CxError(
            EX_FAIL,
            "%s failed (rc=%d): %s"
            % (what or os.path.basename(argv[0]), p.returncode,
               p.stderr.decode(errors="replace").strip()[:600]),
        )
    return p


def _sign_wineserver(path):
    subprocess.run(["/usr/bin/codesign", "--remove-signature", path],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    _run(["/usr/bin/codesign", "--force", "--sign", "-", path], "codesign --sign")
    _run(["/usr/bin/codesign", "--verify", "--verbose=2", path], "codesign --verify")


def _copy_libwine(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    p = subprocess.run(["/bin/cp", "-cR", src, dst],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        # non-APFS fallback
        shutil.copytree(src, dst, symlinks=True)


def _populate_staging(ctx, staging):
    """Copy the CrossOver runtime into a new (inactive) staging directory."""
    fault = os.environ.get("CXFIX_TEST_FAULT", "")
    os.makedirs(os.path.join(staging, "cxbin"), exist_ok=True)
    os.makedirs(os.path.join(staging, "bin"), exist_ok=True)

    shutil.copy2(os.path.join(ctx["cx_bin"], "wineloader"), os.path.join(staging, "cxbin", "wineloader"))
    _copy_libwine(os.path.join(ctx["cx_root"], "lib", "wine"), os.path.join(staging, "lib", "wine"))
    os.symlink(os.path.join(ctx["cx_root"], "lib64"), os.path.join(staging, "lib64"))
    os.symlink(os.path.join(ctx["cx_root"], "share"), os.path.join(staging, "share"))

    if fault == "copy":
        raise CxError(EX_FAIL, "test fault injected: copy")

    dylib = ctx["dylib"]
    wrapper = ctx["wrapper"]
    src_ws = os.path.join(ctx["cx_bin"], "wineserver")
    for d in ("cxbin", "bin"):
        dd = os.path.join(staging, d)
        shutil.copy2(dylib, os.path.join(dd, "bindloopback.dylib"))
        shutil.copy2(wrapper, os.path.join(dd, "wineserver"))
        os.chmod(os.path.join(dd, "wineserver"), 0o755)
        shutil.copy2(src_ws, os.path.join(dd, "wineserver.real"))
        os.chmod(os.path.join(dd, "wineserver.real"), 0o755)

    if fault == "sign":
        raise CxError(EX_FAIL, "test fault injected: sign")

    for d in ("cxbin", "bin"):
        _sign_wineserver(os.path.join(staging, d, "wineserver.real"))

    if fault == "verify":
        raise CxError(EX_FAIL, "test fault injected: verify")


def _verify_staging(ctx, staging):
    """Post-copy verification: required files, symlinks, signatures, hashes."""
    required = [
        "cxbin/wineloader", "cxbin/wineserver", "cxbin/wineserver.real",
        "cxbin/bindloopback.dylib", "bin/wineserver", "bin/wineserver.real",
        "bin/bindloopback.dylib", "lib/wine/x86_64-unix/ntdll.so",
    ]
    for rel in required:
        p = os.path.join(staging, rel)
        if not os.path.isfile(p):
            raise CxError(EX_VERIFY, "staged runtime missing: %s" % rel)

    for rel, target in (
        ("lib64", os.path.join(ctx["cx_root"], "lib64")),
        ("share", os.path.join(ctx["cx_root"], "share")),
    ):
        p = os.path.join(staging, rel)
        if not os.path.islink(p) or os.readlink(p) != target:
            raise CxError(EX_VERIFY, "staged symlink wrong: %s" % rel)

    if sha256_file(os.path.join(staging, "cxbin", "wineloader")) != sha256_file(
        os.path.join(ctx["cx_bin"], "wineloader")
    ):
        raise CxError(EX_VERIFY, "staged wineloader differs from CrossOver's")
    if sha256_file(os.path.join(staging, "cxbin", "bindloopback.dylib")) != sha256_file(ctx["dylib"]):
        raise CxError(EX_VERIFY, "staged dylib differs from ops copy")
    if sha256_file(os.path.join(staging, "cxbin", "wineserver")) != sha256_file(ctx["wrapper"]):
        raise CxError(EX_VERIFY, "staged wrapper differs from template")

    for d in ("cxbin", "bin"):
        _run(["/usr/bin/codesign", "--verify", "--verbose=2",
              os.path.join(staging, d, "wineserver.real")], "codesign verify")

    return True


def scan_tree_entries(root_abs, rel_base):
    """Return manifest entries for a tree rooted at root_abs (paths rel_base/...)."""
    entries = []

    def rec(absdir, rel):
        entries.append({"kind": "dir", "path": rel})
        with os.scandir(absdir) as it:
            items = sorted(it, key=lambda e: e.name)
        for e in items:
            p = e.path
            relp = rel + "/" + e.name
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                entries.append({"kind": "symlink", "path": relp, "target": os.readlink(p)})
            elif stat.S_ISDIR(st.st_mode):
                rec(p, relp)
            elif stat.S_ISREG(st.st_mode):
                entries.append({
                    "kind": "file", "path": relp,
                    "sha256": sha256_file(p), "size": st.st_size,
                })
            else:
                raise CxError(EX_VERIFY, "unexpected special file in runtime: %s" % relp)

    rec(root_abs, rel_base)
    return entries


def _rel(ctx, abs_path):
    return os.path.relpath(abs_path, ctx["bottle_dir"]).replace(os.sep, "/")


# --------------------------------------------------------------------------
# config block helpers
# --------------------------------------------------------------------------

def _append_recipe(text):
    """Return (appended_bytes, new_text) that appends our block to text."""
    sep = "" if text.endswith("\n") else "\n"
    appended = (sep + "\n" + BLOCK_BODY).encode("utf-8")
    return appended, text + appended.decode("utf-8")


# --------------------------------------------------------------------------
# install
# --------------------------------------------------------------------------

def _preflight_install(ctx, state):
    preflight_common(ctx)
    preflight_app(ctx)

    legacy = legacy_detected(ctx)
    if legacy:
        raise CxError(
            EX_LEGACY,
            "conflict: a pre-audit schema-1 install was detected (%s). This release only manages "
            "the schema-2 layout under drive_c/cxfix and refuses to write while legacy paths exist. "
            "Keep the current working install, or remove the legacy files with the pre-audit "
            "uninstall before installing this release." % legacy,
        )
    reserved = conflicting_legacy_paths(ctx)
    if reserved:
        raise CxError(
            EX_CONFLICT,
            "conflict: reserved pre-audit path(s) already exist: %s. "
            "Refusing to write (nothing was modified)." % ", ".join(reserved),
        )

    cxf = ctx["cxfix_dir"]
    if os.path.lexists(cxf):
        st = os.lstat(cxf)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise CxError(EX_CONFLICT, "conflict: %s exists and is not a plain directory" % cxf)
        _need_owner(ctx, cxf, st)
        if state is None:
            raise CxError(
                EX_CONFLICT,
                "conflict: %s exists but has no cxfix state.json; refusing to adopt an "
                "unknown directory. Move it away or inspect it first." % cxf,
            )

    conf_text = read_text(ctx["conf"])
    has_mark = BLOCK_HEAD in conf_text
    if has_mark:
        if state is None:
            raise CxError(
                EX_CONFLICT,
                "conflict: %s contains a cxfix block but no state.json exists; "
                "refusing to guess ownership." % ctx["conf"],
            )
        block = _read_config_block_file(ctx)
        if block is None:
            raise CxError(
                EX_STATE,
                "state exists but config block snapshot is missing: %s" % ctx["config_block"],
            )
        if block.decode("utf-8", "surrogateescape") not in conf_text:
            raise CxError(
                EX_CONFLICT,
                "conflict: the cxfix block in %s was modified; refusing to overwrite it. "
                "Restore the block by hand or revert the file." % ctx["conf"],
            )
    else:
        wine_sections = active_wine_sections(conf_text)
        if wine_sections:
            raise CxError(
                EX_CONFLICT,
                "conflict: %s already has a [Wine] section that is not ours; merge "
                "BinPath by hand or remove that section before installing." % ctx["conf"],
            )

    if state is not None:
        phase = state.get("phase")
        if phase not in ("installed", "staging", "switching", "failed", "uninstalled"):
            raise CxError(EX_STATE, "unknown state phase: %r" % (phase,))

    check_not_running(ctx)
    return True


def _manifest_rel_ok(rel):
    """Manifest paths must stay inside drive_c/cxfix (no absolute, no '..')."""
    if not isinstance(rel, str) or not rel or rel.startswith("/"):
        return False
    parts = rel.split("/")
    if any(part in ("", ".", "..") for part in parts):
        return False
    return rel == CXFIX_REL or rel.startswith(CXFIX_REL + "/")


def _verify_manifest(ctx, manifest, only_under=None):
    """Return (conflicts, missing).  Does not modify anything."""
    conflicts = []
    missing = []
    for e in manifest["entries"]:
        rel = e.get("path", "")
        if not _manifest_rel_ok(rel):
            conflicts.append("%r: unsafe manifest path (outside drive_c/cxfix)" % (rel,))
            continue
        p = os.path.join(ctx["bottle_dir"], rel)
        st = _lstat(p)
        if e["kind"] == "dir":
            if st is None:
                missing.append(rel)
            elif not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):
                conflicts.append("%s: not a plain directory" % rel)
            continue
        if st is None:
            missing.append(rel)
            continue
        if e["kind"] == "file":
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                conflicts.append("%s: changed type" % rel)
                continue
            try:
                got = sha256_file(p)
            except OSError as ex:
                conflicts.append("%s: unreadable (%s)" % (rel, ex))
                continue
            if got != e.get("sha256"):
                conflicts.append("%s: content modified (sha256 %s != %s)" % (rel, got[:12], e.get("sha256", "")[:12]))
        elif e["kind"] == "symlink":
            if not stat.S_ISLNK(st.st_mode):
                conflicts.append("%s: not a symlink anymore" % rel)
                continue
            if os.readlink(p) != e.get("target"):
                conflicts.append("%s: symlink target changed" % rel)
        else:
            conflicts.append("%s: unknown manifest entry kind %r" % (rel, e.get("kind")))
    return conflicts, missing


def _installed_ok(ctx, state):
    """For an installed state: does the on-disk runtime still match?"""
    try:
        manifest = load_manifest(ctx)
    except CxError:
        return False
    if manifest is None:
        return False
    if state.get("manifest_sha256"):
        if sha256_bytes(manifest_bytes(manifest)) != state["manifest_sha256"]:
            return False
    if not os.path.islink(ctx["current"]):
        return False
    try:
        target = os.readlink(ctx["current"])
    except OSError:
        return False
    exp = state.get("runtime_dir_rel")
    if exp:
        exp = "versions/" + os.path.basename(exp)
        if target != exp:
            return False
    conflicts, missing = _verify_manifest(ctx, manifest)
    return not conflicts and not missing


def _choose_runtime_dir(ctx, rid):
    """Pick a non-conflicting version directory name."""
    versions = ctx["versions"]
    for i in range(1, 1000):
        name = rid if i == 1 else "%s-%d" % (rid, i)
        cand = os.path.join(versions, name)
        if not os.path.lexists(cand):
            return name
    raise CxError(EX_CONFLICT, "cannot find a free runtime directory name for %s" % rid)


def _rollback_install(ctx, before, created_dirs, created_version_dirs, staging_dirs):
    """Best-effort rollback after a failed install attempt."""
    for p in staging_dirs:
        shutil.rmtree(p, ignore_errors=True)
    for p in created_version_dirs:
        shutil.rmtree(p, ignore_errors=True)
    if before["existed_cxfix"]:
        if before["state"] is not None:
            atomic_write(ctx["state"], before["state"])
        else:
            try:
                os.unlink(ctx["state"])
            except FileNotFoundError:
                pass
        if before["manifest"] is not None:
            atomic_write(ctx["manifest"], before["manifest"])
        else:
            try:
                os.unlink(ctx["manifest"])
            except FileNotFoundError:
                pass
        if before["config_block"] is not None:
            atomic_write(ctx["config_block"], before["config_block"])
        else:
            try:
                os.unlink(ctx["config_block"])
            except FileNotFoundError:
                pass
        # restore current symlink
        if before["current"] is None:
            try:
                os.unlink(ctx["current"])
            except FileNotFoundError:
                pass
        else:
            tmp = ctx["current"] + ".rollback.tmp"
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass
            os.symlink(before["current"], tmp)
            os.replace(tmp, ctx["current"])
        if before["config"] is not None:
            atomic_write(ctx["conf"], before["config"], before.get("config_mode"))
    else:
        # We created drive_c/cxfix ourselves; nothing in it predates this attempt.
        shutil.rmtree(ctx["cxfix_dir"], ignore_errors=True)
        for p in sorted(created_dirs, key=len, reverse=True):
            try:
                os.rmdir(p)
            except OSError:
                pass
        if before["config"] is not None:
            atomic_write(ctx["conf"], before["config"], before.get("config_mode"))
        try:
            os.unlink(ctx["lock"])
        except FileNotFoundError:
            pass


def cmd_install(args):
    ctx = make_ctx(args.bottle)
    preflight_common(ctx)
    preflight_app(ctx)

    with BottleLock(ctx):
        state = load_state(ctx)
        _preflight_install(ctx, state)

        try:
            return _do_install(ctx, state, quiet=args.quiet)
        except CxError as e:
            print("install-bottle-fix: error: %s" % e.message, file=sys.stderr)
            return e.code


def _do_install(ctx, state, quiet=False):
    """Run the install transaction.  Preconditions already validated."""
    rid, meta = compute_runtime_identity(ctx)

    if state is not None and state.get("phase") == "installed" and state.get("runtime_id") == rid:
        if _installed_ok(ctx, state):
            if not quiet:
                print("already installed (runtime %s) in bottle '%s'; nothing to do." % (rid, ctx["bottle"]))
            return EX_OK
        raise CxError(
            EX_VERIFY,
            "installed runtime %s does not match its manifest (run 'cxfix.py verify %s' for details). "
            "Refusing to silently repair; uninstall or re-run after inspecting." % (rid, ctx["bottle"]),
        )

    before = {
        "existed_cxfix": os.path.lexists(ctx["cxfix_dir"]),
        "state": None,
        "manifest": None,
        "config_block": None,
        "config": None,
        "config_mode": None,
        "current": None,
    }
    if os.path.exists(ctx["state"]):
        with open(ctx["state"], "rb") as f:
            before["state"] = f.read()
    if os.path.exists(ctx["manifest"]):
        with open(ctx["manifest"], "rb") as f:
            before["manifest"] = f.read()
    if os.path.exists(ctx["config_block"]):
        with open(ctx["config_block"], "rb") as f:
            before["config_block"] = f.read()
    if os.path.exists(ctx["conf"]):
        before["config"] = open(ctx["conf"], "rb").read()
        before["config_mode"] = stat.S_IMODE(os.stat(ctx["conf"]).st_mode)
    if os.path.islink(ctx["current"]):
        before["current"] = os.readlink(ctx["current"])

    created_dirs = []
    created_version_dirs = []
    staging_dirs = []
    state_started = False
    try:
        # --- make directories (remember which ones are new for rollback)
        for d in (ctx["cxfix_dir"], ctx["versions"]):
            if not os.path.isdir(d):
                os.makedirs(d, exist_ok=True)
                created_dirs.append(d)
        state_started = True

        st = {
            "schema": SCHEMA,
            "tool_version": TOOL_VERSION,
            "bottle": ctx["bottle"],
            "phase": "staging",
            "runtime_id": rid,
            "runtime_dir_rel": None,
            "cross_over_build": meta["cross_over_build"],
            "cross_over_version": meta["cross_over_version"],
            "input_digest": meta["input_digest"],
            "installed_at": (state or {}).get("installed_at"),
            "updated_at": now_iso(),
            "config_block_sha256": (state or {}).get("config_block_sha256"),
            "manifest_sha256": (state or {}).get("manifest_sha256"),
            "previous_runtime_ids": (state or {}).get("previous_runtime_ids", []),
        }
        save_state(ctx, st)
        add_journal(ctx, "install: begin build=%s runtime=%s phase=staging" % (meta["cross_over_build"], rid))

        # --- stage + verify (inactive: config still points at the old/stock runtime)
        os.makedirs(ctx["versions"], exist_ok=True)
        staging = tempfile.mkdtemp(prefix=".staging-", dir=ctx["versions"])
        staging_dirs.append(staging)
        _populate_staging(ctx, staging)
        _verify_staging(ctx, staging)
        add_journal(ctx, "install: stage copied/signed/verified phase=staged")

        # --- publish the staged runtime (rename to its final, inert version dir)
        rid_dirname = _choose_runtime_dir(ctx, rid)
        final_dir = os.path.join(ctx["versions"], rid_dirname)
        os.replace(staging, final_dir)
        staging_dirs.remove(staging)
        created_version_dirs.append(final_dir)
        runtime_rel = CXFIX_REL + "/versions/" + rid_dirname
        new_entries = scan_tree_entries(final_dir, runtime_rel)
        add_journal(ctx, "install: switched runtime dir -> %s" % runtime_rel)

        # --- switch the 'current' pointer atomically (this is the activation point)
        st["runtime_dir_rel"] = runtime_rel
        st["phase"] = "switching"
        st["updated_at"] = now_iso()
        save_state(ctx, st)
        tmp_link = ctx["current"] + ".new.tmp"
        try:
            os.unlink(tmp_link)
        except FileNotFoundError:
            pass
        os.symlink("versions/" + rid_dirname, tmp_link)
        os.replace(tmp_link, ctx["current"])
        add_journal(ctx, "install: switched current -> versions/%s phase=switching" % rid_dirname)

        # --- config block: append atomically only after the runtime is verified
        conf_text = read_text(ctx["conf"])
        if BLOCK_HEAD in conf_text:
            block = _read_config_block_file(ctx)
            if block is None or block.decode("utf-8", "surrogateescape") not in conf_text:
                raise CxError(EX_CONFLICT, "config block changed during install; aborting")
        else:
            appended, new_text = _append_recipe(conf_text)
            atomic_write(ctx["conf"], new_text, before["config_mode"] or 0o644)
            atomic_write(ctx["config_block"], appended, 0o644)
            conf_text = read_text(ctx["conf"])
            if conf_text != new_text or conf_text.count(BLOCK_HEAD) != 1:
                raise CxError(EX_VERIFY, "config block verification failed")
            st["config_block_sha256"] = sha256_bytes(appended)

        # --- merge manifest (old versions stay owned), add current pointer entry
        old_manifest = None
        if before["manifest"] is not None:
            old_manifest = json.loads(before["manifest"].decode("utf-8"))
            old_manifest["entries"] = [
                e for e in old_manifest.get("entries", []) if e.get("path") != CXFIX_REL + "/current"
            ]
        entries = (old_manifest or {}).get("entries", []) + new_entries
        for drel in (CXFIX_REL, CXFIX_REL + "/versions"):
            if not any(e.get("kind") == "dir" and e.get("path") == drel for e in entries):
                entries.insert(0, {"kind": "dir", "path": drel})
        entries.append({"kind": "symlink", "path": CXFIX_REL + "/current", "target": "versions/" + rid_dirname})
        manifest = {"schema": SCHEMA, "entries": entries}
        st["manifest_sha256"] = save_manifest(ctx, manifest)

        # --- finalise state
        prev = list(st.get("previous_runtime_ids", []))
        if state is not None and state.get("phase") == "installed" and state.get("runtime_id") != rid:
            if state["runtime_id"] not in prev:
                prev.append(state["runtime_id"])
        st["previous_runtime_ids"] = prev
        st["phase"] = "installed"
        st["installed_at"] = st.get("installed_at") or now_iso()
        st["updated_at"] = now_iso()
        save_state(ctx, st)
        add_journal(ctx, "install: complete phase=installed runtime=%s" % rid)

        if not quiet:
            print("installed bottle-local loopback-prebind fix into: %s" % ctx["bottle_dir"])
            print("  runtime: %s (CrossOver %s)" % (runtime_rel, meta["cross_over_build"]))
            print("  config:  %s [Wine] BinPath -> drive_c/cxfix/current/cxbin" % ctx["conf"])
            print("  state:   %s" % ctx["state"])
            if prev:
                print("  previous runtime(s) kept: %s" % ", ".join(prev))
        return EX_OK

    except Exception as e:  # noqa: BLE001
        code = e.code if isinstance(e, CxError) else EX_FAIL
        msg = e.message if isinstance(e, CxError) else str(e)
        if state_started:
            add_journal(ctx, "install: FAILED during staging/switching: %s (rolling back)" % msg)
        try:
            _rollback_install(ctx, before, created_dirs, created_version_dirs, staging_dirs)
        except Exception as re:  # noqa: BLE001
            print("install-bottle-fix: rollback encountered an error: %s" % re, file=sys.stderr)
        raise CxError(code, msg)


# --------------------------------------------------------------------------
# uninstall
# --------------------------------------------------------------------------

def cmd_uninstall(args):
    ctx = make_ctx(args.bottle)
    preflight_common(ctx)

    with BottleLock(ctx):
        state = load_state(ctx)

        # Legacy installs are never touched.
        legacy = legacy_detected(ctx)
        if state is None:
            if legacy:
                raise CxError(
                    EX_LEGACY,
                    "a pre-audit schema-1 install was detected (%s): this release only uninstalls "
                    "the schema-2 layout. The current install was left untouched." % legacy,
                )
            reserved = conflicting_legacy_paths(ctx)
            if reserved:
                raise CxError(
                    EX_CONFLICT,
                    "reserved pre-audit path(s) exist without a schema-2 state: %s. "
                    "Nothing was modified." % ", ".join(reserved),
                )
            if os.path.lexists(ctx["cxfix_dir"]) and not os.path.exists(ctx["state"]):
                raise CxError(
                    EX_CONFLICT,
                    "conflict: %s exists but state.json is missing; refusing to touch an unknown "
                    "directory." % ctx["cxfix_dir"],
                )
            conf_text = read_text(ctx["conf"])
            if BLOCK_HEAD in conf_text:
                raise CxError(
                    EX_STATE,
                    "%s contains a cxfix block but state.json is missing; refusing to touch it."
                    % ctx["conf"],
                )
            print("already uninstalled: %s (nothing to do)" % ctx["bottle_dir"])
            return EX_OK

        if state.get("phase") == "uninstalled":
            print("already uninstalled: %s (nothing to do)" % ctx["bottle_dir"])
            return EX_OK

        reserved = conflicting_legacy_paths(ctx)
        if legacy or reserved:
            raise CxError(
                EX_CONFLICT,
                "reserved pre-audit path(s) exist alongside the schema-2 state: %s. "
                "Refusing to touch them." % ", ".join(([legacy] if legacy else []) + reserved),
            )

        check_not_running(ctx)

        # ---- validate state snapshot + config before mutating anything
        block = _read_config_block_file(ctx)
        if block is None:
            raise CxError(
                EX_STATE,
                "config block snapshot is missing: %s. Runtime kept; exiting non-zero." % ctx["config_block"],
            )
        want_sha = state.get("config_block_sha256")
        if not want_sha or sha256_bytes(block) != want_sha:
            raise CxError(
                EX_STATE,
                "config block snapshot checksum mismatch (%s). Runtime kept; exiting non-zero."
                % ctx["config_block"],
            )
        block_text = block.decode("utf-8", "surrogateescape")
        conf_text = read_text(ctx["conf"])
        has_mark = BLOCK_HEAD in conf_text
        if has_mark:
            n = conf_text.count(block_text)
            if n != 1 or conf_text.count(BLOCK_HEAD) != 1:
                raise CxError(
                    EX_CONFLICT,
                    "the cxfix block in %s was modified (exact block not found once). "
                    "Runtime and config kept; exiting non-zero." % ctx["conf"],
                )
        # else: block already absent - treat as already-reverted config.

        manifest = load_manifest(ctx)
        if manifest is None:
            raise CxError(
                EX_STATE,
                "state exists but manifest.json is missing: %s. Runtime kept; exiting non-zero."
                % ctx["manifest"],
            )
        if state.get("manifest_sha256") and sha256_bytes(manifest_bytes(manifest)) != state["manifest_sha256"]:
            raise CxError(
                EX_STATE,
                "manifest checksum mismatch (state says %s). Runtime kept; exiting non-zero."
                % state["manifest_sha256"][:12],
            )

        conflicts, missing = _verify_manifest(ctx, manifest)
        if conflicts:
            raise CxError(
                EX_CONFLICT,
                "refusing to uninstall: %d manifest object(s) changed, e.g. %s. "
                "Runtime and config kept; exiting non-zero."
                % (len(conflicts), "; ".join(conflicts[:5])),
            )

        # ---- mutate: remove config block first (atomic), then owned files
        old_conf = open(ctx["conf"], "rb").read()
        try:
            if has_mark:
                new_text = conf_text.replace(block_text, "", 1)
                atomic_write(ctx["conf"], new_text, before_mode(ctx["conf"]))
            add_journal(ctx, "uninstall: config block removed")

            entries = manifest["entries"]
            files = [e for e in entries if e["kind"] in ("file", "symlink")]
            dirs = [e for e in entries if e["kind"] == "dir"]
            for e in files:
                p = os.path.join(ctx["bottle_dir"], e["path"])
                try:
                    os.unlink(p)
                except FileNotFoundError:
                    pass
            for e in sorted(dirs, key=lambda x: len(x["path"]), reverse=True):
                p = os.path.join(ctx["bottle_dir"], e["path"])
                try:
                    os.rmdir(p)
                except OSError:
                    pass  # non-empty (user content) or already gone: keep

            cxf = ctx["cxfix_dir"]
            # state-only files are ours: always remove them
            for name in ("manifest.json", "config-block.txt", "journal.log", "state.json"):
                try:
                    os.unlink(os.path.join(cxf, name))
                except FileNotFoundError:
                    pass

            # Anything still under drive_c/cxfix is user-added content: keep it.
            leftovers = []
            if os.path.isdir(cxf):
                for dp, dn, fn in os.walk(cxf):
                    for f in fn:
                        leftovers.append(_rel(ctx, os.path.join(dp, f)))
                    for d in dn:
                        leftovers.append(_rel(ctx, os.path.join(dp, d)))

            if leftovers:
                st2 = {
                    "schema": SCHEMA,
                    "tool_version": TOOL_VERSION,
                    "bottle": ctx["bottle"],
                    "phase": "uninstalled",
                    "uninstalled_at": now_iso(),
                    "preserved_paths": sorted(leftovers),
                    "notes": "user-added files preserved by uninstall; only empty dirs removed",
                }
                save_state(ctx, st2)
                print("uninstalled loopback-prebind fix from: %s" % ctx["bottle_dir"])
                print("  preserved %d user-added path(s) under %s:" % (len(leftovers), cxf))
                for l in sorted(leftovers)[:20]:
                    print("    %s" % l)
                if len(leftovers) > 20:
                    print("    ... (%d more)" % (len(leftovers) - 20))
                return EX_OK

            try:
                os.rmdir(cxf)
            except OSError:
                pass
            print("uninstalled loopback-prebind fix from: %s" % ctx["bottle_dir"])
            return EX_OK
        except Exception as ex:  # noqa: BLE001
            # best effort: put the config back so a retry is possible
            try:
                atomic_write(ctx["conf"], old_conf, before_mode(ctx["conf"]))
            except Exception:  # noqa: BLE001
                pass
            if isinstance(ex, CxError):
                raise
            raise CxError(EX_FAIL, "uninstall failed: %s" % ex)


def before_mode(path):
    try:
        return stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        return 0o644


# --------------------------------------------------------------------------
# status / verify
# --------------------------------------------------------------------------

def cmd_status(args):
    ctx = make_ctx(args.bottle)
    preflight_common(ctx)
    state = load_state(ctx)
    legacy = legacy_detected(ctx)
    if state is None:
        if legacy:
            print("state: none (legacy/pre-audit layout detected at %s)" % legacy)
            print("this release does not manage that layout")
            return EX_LEGACY
        conf_text = read_text(ctx["conf"])
        if BLOCK_HEAD in conf_text:
            print("state: none, but a cxfix block is present in %s" % ctx["conf"])
            return EX_STATE
        print("state: none (not installed)")
        return EX_OK
    print("bottle:              %s" % ctx["bottle"])
    print("phase:               %s" % state.get("phase"))
    print("runtime_id:          %s" % state.get("runtime_id"))
    print("runtime_dir:         %s" % state.get("runtime_dir_rel"))
    print("cross_over_build:    %s" % state.get("cross_over_build"))
    print("cross_over_version:  %s" % state.get("cross_over_version"))
    print("installed_at:        %s" % state.get("installed_at"))
    print("updated_at:          %s" % state.get("updated_at"))
    print("previous_runtime_ids: %s" % (state.get("previous_runtime_ids") or []))
    return EX_OK


def cmd_verify(args):
    ctx = make_ctx(args.bottle)
    preflight_common(ctx)
    state = load_state(ctx)
    if state is None or state.get("phase") != "installed":
        print("verify: no installed state in bottle '%s'" % ctx["bottle"], file=sys.stderr)
        return EX_STATE
    manifest = load_manifest(ctx)
    if manifest is None:
        print("verify: manifest missing", file=sys.stderr)
        return EX_STATE
    if state.get("manifest_sha256") and sha256_bytes(manifest_bytes(manifest)) != state["manifest_sha256"]:
        print("verify: manifest checksum mismatch", file=sys.stderr)
        return EX_STATE
    conflicts, missing = _verify_manifest(ctx, manifest)
    if conflicts or missing:
        print("verify: FAIL (%d changed, %d missing)" % (len(conflicts), len(missing)), file=sys.stderr)
        for c in conflicts[:20]:
            print("  changed: " + c, file=sys.stderr)
        for m in missing[:20]:
            print("  missing: " + m, file=sys.stderr)
        return EX_VERIFY
    print("verify: OK (%d manifest entries, runtime %s)" % (len(manifest["entries"]), state.get("runtime_id")))
    return EX_OK


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def build_parser():
    ap = argparse.ArgumentParser(
        prog="cxfix",
        description="CrossOver Steam 0x3008 loopback-prebind fix manager (schema 2).",
    )
    sub = ap.add_subparsers(dest="cmd")

    p = sub.add_parser("install", help="install or upgrade the bottle-local fix")
    p.add_argument("bottle")
    p.add_argument("--quiet", action="store_true")
    p.set_defaults(func=cmd_install)

    p = sub.add_parser("uninstall", help="revert the bottle-local fix (manifest-verified)")
    p.add_argument("bottle")
    p.set_defaults(func=cmd_uninstall)

    p = sub.add_parser("status", help="show cxfix state for a bottle")
    p.add_argument("bottle")
    p.set_defaults(func=cmd_status)

    p = sub.add_parser("verify", help="verify the installed runtime against the manifest")
    p.add_argument("bottle")
    p.set_defaults(func=cmd_verify)

    return ap


def main(argv=None):
    ap = build_parser()
    args = ap.parse_args(argv)
    if not getattr(args, "cmd", None):
        ap.print_help()
        return EX_USAGE
    try:
        return args.func(args)
    except CxError as e:
        print("cxfix: error: %s" % e.message, file=sys.stderr)
        return e.code
    except KeyboardInterrupt:
        print("cxfix: interrupted", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
