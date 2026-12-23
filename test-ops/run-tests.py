#!/usr/bin/env python3
"""test-ops/run-tests.py - simulated acceptance tests for the schema-2 cxfix manager.

These tests never touch a real CrossOver bottle, the live game bottle,
CrossOver.app or any backup.  They build a temporary fake CrossOver app
(compiled Mach-O stub binaries + a minimal lib/wine tree + Info.plist) and
throw-away bottles under a temp dir, then exercise ops/install-bottle-fix.sh
and ops/uninstall-bottle-fix.sh via CROSSOVER_APP / CROSSOVER_BOTTLES_DIR.

Run:  ./test-ops/run-tests.sh        (or: python3 test-ops/run-tests.py -v)
Keep the fixture dir: CXFIX_TEST_KEEP=1 ./test-ops/run-tests.sh
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
INSTALL = str(ROOT / "ops" / "install-bottle-fix.sh")
UNINSTALL = str(ROOT / "ops" / "uninstall-bottle-fix.sh")
CXFIX_PY = [sys.executable, str(ROOT / "ops" / "cxfix.py")]

BLOCK_HEAD = ";;--- cxfix CrossOver Steam 0x3008 loopback-prebind fix (bottle-local) ---"

CONF = (
    '[Bottle]\n'
    '"Name" = "fixture"\n'
    '"WineArch" = "win64"\n'
    '"Timestamp" = "0"\n'
    '\n'
    '[EnvironmentVariables]\n'
    '"WINEMSYNC" = "1"\n'
)

STUB_C = (
    '#include <stdio.h>\n'
    'int main(int argc, char **argv) { (void)argc; (void)argv; return 0; }\n'
)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def snapshot(root):
    """A comparable dict of everything under root (lstat based, no symlink follow)."""
    out = {}

    def rec(d, rel):
        for e in sorted(os.scandir(d), key=lambda x: x.name):
            r = (rel + "/" + e.name) if rel else e.name
            st = os.lstat(e.path)
            if stat.S_ISLNK(st.st_mode):
                out[r] = ("L", os.readlink(e.path))
            elif stat.S_ISDIR(st.st_mode):
                out[r] = ("D",)
                rec(e.path, r)
            elif stat.S_ISREG(st.st_mode):
                out[r] = ("F", st.st_mode & 0o777, sha256_file(e.path))
            else:
                out[r] = ("O", st.st_mode)
    rec(str(root), "")
    return out


def build_app(tmp):
    app = Path(tmp) / "app"
    cx = app / "Contents" / "SharedSupport" / "CrossOver"
    cxb = cx / "CrossOver-Hosted Application"
    cxb.mkdir(parents=True)
    stub = Path(tmp) / "stub.c"
    stub.write_text(STUB_C)
    for name in ("wineloader", "wineserver"):
        subprocess.run(["clang", "-O0", "-o", str(cxb / name), str(stub)], check=True)
    (cx / "lib" / "wine" / "x86_64-unix").mkdir(parents=True)
    (cx / "lib" / "wine" / "x86_64-windows").mkdir(parents=True)
    (cx / "lib" / "wine" / "x86_64-unix" / "ntdll.so").write_bytes(b"fake ntdll\n")
    (cx / "lib" / "wine" / "x86_64-windows" / "kernel32.dll").write_bytes(b"fake kernel32\n")
    (cx / "lib" / "wine" / "x86_64-windows" / "cxdummy.exe").write_bytes(b"dummy\n")
    os.symlink("cxdummy.exe", cx / "lib" / "wine" / "x86_64-windows" / "findfast.exe")
    (cx / "lib64").mkdir()
    (cx / "lib64" / "libfoo.dylib").write_bytes(b"fake lib64\n")
    (cx / "share" / "wine").mkdir(parents=True)
    (cx / "share" / "wine" / "l_intl.nls").write_bytes(b"fake nls\n")
    (app / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '<key>CFBundleShortVersionString</key><string>26.2</string>\n'
        '<key>CFBundleVersion</key><string>26.2.0.39821</string>\n'
        '</dict></plist>\n'
    )
    return app


class CxfixOpsTests(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="cxfix-ops-tests-"))
        cls.app = build_app(cls.tmp)
        cls.app2 = build_app(cls.tmp / "app2")
        cls.bottles = cls.tmp / "bottles"
        cls.bottles.mkdir()
        cls.env = dict(os.environ)
        cls.env["CROSSOVER_APP"] = str(cls.app)
        cls.env["CROSSOVER_BOTTLES_DIR"] = str(cls.bottles)
        cls.env.pop("CXFIX_TEST_FAULT", None)

    @classmethod
    def tearDownClass(cls):
        if not os.environ.get("CXFIX_TEST_KEEP"):
            shutil.rmtree(cls.tmp, ignore_errors=True)
        else:
            print("fixture kept at", cls.tmp)

    # ---- helpers ---------------------------------------------------------

    def new_bottle(self, name, conf=CONF):
        d = self.bottles / name
        (d / "drive_c" / "windows").mkdir(parents=True)
        (d / "drive_c" / "users" / "test").mkdir(parents=True)
        (d / "cxbottle.conf").write_text(conf)
        (d / "drive_c" / "windows" / "kernel32.dll").write_bytes(b"original kernel32\n")
        (d / "drive_c" / "users" / "test" / "keep.txt").write_bytes(b"user data\n")
        return d

    def run_script(self, script, bottle, env=None, timeout=180):
        e = dict(self.env)
        if env:
            e.update(env)
        return subprocess.run(
            [script, bottle], env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, timeout=timeout,
        )

    def install(self, bottle, env=None):
        return self.run_script(INSTALL, bottle, env)

    def uninstall(self, bottle, env=None):
        return self.run_script(UNINSTALL, bottle, env)

    def cxfix(self, args, timeout=120):
        e = dict(self.env)
        return subprocess.run(CXFIX_PY + args, env=e, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, timeout=timeout)

    def assertRc(self, proc, expected, what=""):
        self.assertEqual(
            proc.returncode, expected,
            "%s: expected rc=%s got %s\nstdout: %s\nstderr: %s"
            % (what, expected, proc.returncode, proc.stdout[-1600:], proc.stderr[-1600:]),
        )

    def state(self, bottle):
        return json.loads((bottle / "drive_c" / "cxfix" / "state.json").read_text())

    def manifest(self, bottle):
        return json.loads((bottle / "drive_c" / "cxfix" / "manifest.json").read_text())

    def current_target(self, bottle):
        cur = bottle / "drive_c" / "cxfix" / "current"
        self.assertTrue(cur.is_symlink(), "current is not a symlink")
        return os.readlink(cur)

    def strip_dynamic(self, snap):
        """Paths that install is allowed to change (cxfix subtree + cxbottle.conf)."""
        return {k: v for k, v in snap.items() if not (k == "cxbottle.conf" or k == "drive_c/cxfix" or k.startswith("drive_c/cxfix/"))}

    # ---- tests -----------------------------------------------------------

    def test_01_install_uninstall_roundtrip(self):
        b = self.new_bottle("t01")
        before = snapshot(b)
        orig_conf = (b / "cxbottle.conf").read_bytes()

        p = self.install("t01")
        self.assertRc(p, 0, "install")
        self.assertIn("installed", p.stdout)

        st = self.state(b)
        self.assertEqual(st["phase"], "installed")
        self.assertEqual(st["cross_over_build"], "26.2.0.39821")
        self.assertEqual(st["cross_over_version"], "26.2")
        rid = st["runtime_id"]
        self.assertTrue(rid.startswith("26.2.0.39821-"))
        self.assertEqual(st["runtime_dir_rel"], "drive_c/cxfix/versions/" + os.path.basename(st["runtime_dir_rel"]))

        tgt = self.current_target(b)
        self.assertEqual(tgt, "versions/" + os.path.basename(st["runtime_dir_rel"]))

        conf = (b / "cxbottle.conf").read_text()
        self.assertEqual(conf.count(BLOCK_HEAD), 1)
        self.assertTrue(conf.startswith(orig_conf.decode()))
        self.assertIn("drive_c/cxfix/current/cxbin", conf)

        for doomed in ("drive_c/cxbin", "drive_c/bin", "drive_c/lib/wine", "drive_c/lib64", "drive_c/share"):
            self.assertFalse(os.path.lexists(b / doomed), "legacy path created: " + doomed)
        self.assertFalse(os.path.lexists(b / "drive_c" / "lib"))

        # manifest covers every file/symlink/dir of the runtime (+ the top dirs)
        man = self.manifest(b)
        mpaths = {e["path"] for e in man["entries"]}
        actual = snapshot(b / "drive_c" / "cxfix")
        state_only = {"state.json", "manifest.json", "config-block.txt", "journal.log"}
        actual_paths = {"drive_c/cxfix/" + k for k in actual if k not in state_only}
        actual_paths.discard("drive_c/cxfix")
        self.assertEqual(actual_paths - mpaths, set(), "files missing from manifest")
        self.assertEqual(mpaths - actual_paths - {"drive_c/cxfix"}, set(), "manifest points at missing paths")

        # staged wineservers are ad-hoc signed and verify
        for sub in ("bin", "cxbin"):
            w = b / st["runtime_dir_rel"] / sub / "wineserver.real"
            q = subprocess.run(["/usr/bin/codesign", "--verify", str(w)], capture_output=True)
            self.assertEqual(q.returncode, 0, q.stderr)

        # pre-existing files untouched
        after = snapshot(b)
        self.assertEqual(self.strip_dynamic(before), self.strip_dynamic(after))

        # verify subcommand
        v = self.cxfix(["verify", "t01"])
        self.assertRc(v, 0, "verify")

        # uninstall → config back to exact original, cxfix tree gone
        p = self.uninstall("t01")
        self.assertRc(p, 0, "uninstall")
        self.assertEqual((b / "cxbottle.conf").read_bytes(), orig_conf)
        self.assertFalse((b / "drive_c" / "cxfix").exists())
        self.assertEqual(snapshot(b), before)

        # second uninstall is an idempotent success
        p = self.uninstall("t01")
        self.assertRc(p, 0, "uninstall again")
        self.assertIn("already uninstalled", p.stdout)

    def test_02_preexisting_dirs_not_deleted(self):
        # The exact pre-audit repro: drive_c/lib/wine/keep and drive_c/bin/keep.
        b = self.new_bottle("t02")
        (b / "drive_c" / "lib" / "wine").mkdir(parents=True)
        (b / "drive_c" / "lib" / "wine" / "keep").write_text("keep-lib\n")
        (b / "drive_c" / "bin").mkdir(parents=True)
        (b / "drive_c" / "bin" / "keep").write_text("keep-bin\n")

        before = snapshot(b)
        p = self.install("t02")
        self.assertRc(p, 3, "install must refuse a pre-existing legacy-style conflict")
        self.assertEqual(snapshot(b), before, "conflict preflight must not write anything")
        self.assertEqual((b / "drive_c" / "lib" / "wine" / "keep").read_text(), "keep-lib\n")
        self.assertEqual((b / "drive_c" / "bin" / "keep").read_text(), "keep-bin\n")
        self.assertFalse((b / "drive_c" / "cxfix").exists())

        # Remove the conflicts, then the same bottle installs and uninstalls cleanly.
        shutil.rmtree(b / "drive_c" / "lib")
        shutil.rmtree(b / "drive_c" / "bin")
        self.assertRc(self.install("t02"), 0, "install after conflict removed")
        self.assertRc(self.uninstall("t02"), 0, "uninstall")
        self.assertFalse((b / "drive_c" / "cxfix").exists())

    def test_03_existing_wine_section_conflict(self):
        b = self.new_bottle("t03", CONF + '\n[Wine]\n"Other" = "1"\n')
        before = snapshot(b)
        p = self.install("t03")
        self.assertRc(p, 3, "existing [Wine] must be a conflict")
        self.assertEqual(snapshot(b), before)
        self.assertNotIn("cxfix", (b / "cxbottle.conf").read_text())

    def test_04_comment_only_wine_is_not_a_section(self):
        conf = CONF + '\n;[Wine]\n;"BinPath" = "${WINEPREFIX}/drive_c/cxbin:${CX_ROOT}/bin"\n'
        b = self.new_bottle("t04", conf)
        self.assertRc(self.install("t04"), 0, "commented [Wine] must not block install")
        text = (b / "cxbottle.conf").read_text()
        self.assertEqual(text.count(BLOCK_HEAD), 1)
        self.assertIn('"BinPath" = "${WINEPREFIX}/drive_c/cxfix/current/cxbin:${CX_ROOT}/bin"', text)
        self.assertRc(self.uninstall("t04"), 0, "uninstall")
        self.assertEqual((b / "cxbottle.conf").read_text(), conf)

    def test_05_path_conflicts_and_bad_names(self):
        # cxfix as a regular file
        b = self.new_bottle("t05a")
        (b / "drive_c" / "cxfix").write_text("junk\n")
        before = snapshot(b)
        self.assertRc(self.install("t05a"), 3, "cxfix file conflict")
        self.assertEqual(snapshot(b), before)

        # cxfix as a symlink to an outside directory
        b2 = self.new_bottle("t05b")
        outside = self.tmp / "outside-target"
        outside.mkdir()
        (outside / "sentinel").write_text("do not touch\n")
        os.symlink(str(outside), b2 / "drive_c" / "cxfix")
        before = snapshot(b2)
        self.assertRc(self.install("t05b"), 3, "cxfix symlink conflict")
        self.assertEqual(snapshot(b2), before)
        self.assertEqual((outside / "sentinel").read_text(), "do not touch\n")

        # drive_c itself is a symlink
        b3 = self.bottles / "t05c"
        b3.mkdir()
        (b3 / "cxbottle.conf").write_text(CONF)
        ext = self.tmp / "ext-drivec"
        (ext / "windows").mkdir(parents=True)
        os.symlink(str(ext), b3 / "drive_c")
        self.assertRc(self.install("t05c"), 3, "drive_c symlink conflict")

        # state.json pre-created as symlink
        b4 = self.new_bottle("t05d")
        (b4 / "drive_c" / "cxfix").mkdir()
        os.symlink("/etc/hosts", b4 / "drive_c" / "cxfix" / "state.json")
        self.assertRc(self.install("t05d"), 3, "state symlink conflict")

        # cxbottle.conf symlink
        b5 = self.bottles / "t05e"
        (b5 / "drive_c" / "windows").mkdir(parents=True)
        real = self.tmp / "real-conf.txt"
        real.write_text(CONF)
        os.symlink(str(real), b5 / "cxbottle.conf")
        self.assertRc(self.install("t05e"), 3, "conf symlink conflict")

        # bad bottle names are usage errors
        self.assertEqual(self.install("../evil").returncode, 2)
        self.assertEqual(self.install("a/b").returncode, 2)

    def test_06_uninstall_preserves_user_config_added_after_install(self):
        b = self.new_bottle("t06")
        self.assertRc(self.install("t06"), 0)
        user = '\n[UserAddedLater]\n"KeepMe" = "yes"\n'
        with open(b / "cxbottle.conf", "a") as f:
            f.write(user)
        self.assertRc(self.uninstall("t06"), 0, "uninstall with extra user config")
        text = (b / "cxbottle.conf").read_text()
        self.assertNotIn(BLOCK_HEAD, text)
        self.assertNotIn("cxfix", text, "successful uninstall must not leave a dangling path")
        self.assertIn('[UserAddedLater]\n"KeepMe" = "yes"', text)
        self.assertFalse((b / "drive_c" / "cxfix").exists())

    def test_07_modified_block_keeps_runtime_and_fails(self):
        b = self.new_bottle("t07")
        self.assertRc(self.install("t07"), 0)
        conf = b / "cxbottle.conf"
        good = conf.read_text()
        conf.write_text(good.replace("current/cxbin", "current/cxbin-MODIFIED", 1))
        modified = conf.read_text()

        p = self.uninstall("t07")
        self.assertNotEqual(p.returncode, 0, "modified block must yield non-zero")
        self.assertIn("modified", (p.stdout + p.stderr).lower())
        self.assertTrue((b / "drive_c" / "cxfix" / "state.json").exists(), "runtime must be kept")
        self.assertEqual(self.state(b)["phase"], "installed")
        self.assertTrue((b / "drive_c" / "cxfix" / "current").is_symlink())
        self.assertEqual(conf.read_text(), modified)

        # retry after restoring the block: succeeds
        conf.write_text(good)
        self.assertRc(self.uninstall("t07"), 0, "retry after restoring block")
        self.assertFalse((b / "drive_c" / "cxfix").exists())

    def test_08_missing_snapshot_keeps_runtime_nonzero(self):
        b = self.new_bottle("t08")
        self.assertRc(self.install("t08"), 0)
        (b / "drive_c" / "cxfix" / "config-block.txt").unlink()
        conf_before = (b / "cxbottle.conf").read_bytes()
        p = self.uninstall("t08")
        self.assertEqual(p.returncode, 6, p.stdout + p.stderr)
        self.assertTrue((b / "drive_c" / "cxfix" / "current").is_symlink())
        self.assertEqual(self.state(b)["phase"], "installed")
        self.assertEqual((b / "cxbottle.conf").read_bytes(), conf_before)

    def test_09_added_file_preserved_and_uninstall_succeeds(self):
        b = self.new_bottle("t09")
        self.assertRc(self.install("t09"), 0)
        tgt = b / "drive_c" / "cxfix" / self.current_target(b)
        extra1 = tgt / "lib" / "wine" / "USER-KEEP"
        extra1.write_text("new after install\n")
        extra2 = b / "drive_c" / "cxfix" / "USER-NOTE.txt"
        extra2.write_text("also kept\n")

        p = self.uninstall("t09")
        self.assertRc(p, 0, "uninstall keeps user-added files")
        self.assertTrue(extra1.exists())
        self.assertTrue(extra2.exists())
        self.assertEqual(extra1.read_text(), "new after install\n")
        self.assertNotIn("cxfix", (b / "cxbottle.conf").read_text())
        self.assertFalse((b / "drive_c" / "cxfix" / "manifest.json").exists())
        st = self.state(b)
        self.assertEqual(st["phase"], "uninstalled")
        self.assertTrue(any("USER-KEEP" in x for x in st["preserved_paths"]))
        # state still says uninstalled → second run is a success/no-op
        self.assertRc(self.uninstall("t09"), 0, "uninstall again with leftovers")
        # reinstall on top of leftovers still works (fresh runtime dir chosen)
        self.assertRc(self.install("t09"), 0, "reinstall after leftovers")
        self.assertEqual(self.state(b)["phase"], "installed")
        self.assertTrue(extra1.exists(), "leftover must survive reinstall")
        self.assertRc(self.uninstall("t09"), 0, "final uninstall")
        self.assertTrue(extra1.exists())

    def test_10_reinstall_is_idempotent(self):
        b = self.new_bottle("t10")
        self.assertRc(self.install("t10"), 0)
        st1 = (b / "drive_c" / "cxfix" / "state.json").read_bytes()
        man1 = (b / "drive_c" / "cxfix" / "manifest.json").read_bytes()
        conf1 = (b / "cxbottle.conf").read_bytes()
        p = self.install("t10")
        self.assertRc(p, 0, "second install")
        self.assertIn("already installed", p.stdout)
        self.assertEqual((b / "cxbottle.conf").read_bytes(), conf1)
        self.assertEqual((b / "drive_c" / "cxfix" / "manifest.json").read_bytes(), man1)
        self.assertEqual((b / "drive_c" / "cxfix" / "state.json").read_bytes(), st1)
        self.assertEqual((b / "cxbottle.conf").read_text().count(BLOCK_HEAD), 1)
        self.assertRc(self.uninstall("t10"), 0)

    def test_11_fault_injection_rolls_back_fresh_install(self):
        for i, fault in enumerate(("copy", "sign", "verify")):
            name = "t11" + fault
            b = self.new_bottle(name)
            before = snapshot(b)
            p = self.install(name, env={"CXFIX_TEST_FAULT": fault})
            self.assertNotEqual(p.returncode, 0, "fault %s must fail" % fault)
            self.assertEqual(snapshot(b), before, "fault %s must roll back completely" % fault)
            self.assertFalse((b / "drive_c" / "cxfix").exists())
            self.assertFalse((b / ".cxfix.lock").exists())
            # after the failed attempt, a normal install still works
            self.assertRc(self.install(name), 0, "install after fault " + fault)
            self.assertRc(self.uninstall(name), 0, "uninstall after fault " + fault)

    def test_13_upgrade_with_new_build_value(self):
        # copy app2 and change its build so runtime_id differs
        app3 = self.tmp / "app3"
        shutil.copytree(self.app2, app3, symlinks=True)
        plist = app3 / "Contents" / "Info.plist"
        plist.write_text(plist.read_text().replace("26.2.0.39821", "26.2.0.49999"))
        b = self.new_bottle("t13")
        self.assertRc(self.install("t13"), 0)
        old_rid = self.state(b)["runtime_id"]
        old_target = self.current_target(b)
        old_dir = b / "drive_c" / "cxfix" / old_target

        env3 = {"CROSSOVER_APP": str(app3)}
        p = self.install("t13", env={**env3, "CXFIX_TEST_FAULT": "sign"})
        self.assertNotEqual(p.returncode, 0, "failed upgrade must return non-zero")
        self.assertEqual(self.state(b)["runtime_id"], old_rid)
        self.assertEqual(self.current_target(b), old_target)
        self.assertFalse(any(x.name.startswith(".staging-") for x in (b / "drive_c" / "cxfix" / "versions").iterdir()))
        self.assertEqual((b / "cxbottle.conf").read_text().count(BLOCK_HEAD), 1)

        p = self.install("t13", env=env3)
        self.assertRc(p, 0, "upgrade to distinct build")
        st = self.state(b)
        self.assertEqual(st["cross_over_build"], "26.2.0.49999")
        self.assertNotEqual(st["runtime_id"], old_rid)
        self.assertIn(old_rid, st["previous_runtime_ids"])
        self.assertNotEqual(self.current_target(b), old_target)
        self.assertTrue(old_dir.is_dir(), "previous runtime must be kept")
        self.assertRc(self.cxfix(["verify", "t13"]), 0, "verify after upgrade")

        self.assertRc(self.uninstall("t13"), 0, "uninstall after upgrade")
        self.assertFalse((b / "drive_c" / "cxfix").exists())

    def test_14_running_bottle_is_refused(self):
        b = self.new_bottle("t14")
        before = snapshot(b)
        proc = subprocess.Popen(["/bin/sh", "-c", 'cd "$1" && exec sleep 30', "_", str(b)])
        try:
            for _ in range(50):
                if subprocess.run(["/usr/sbin/lsof", "-t", str(b)], capture_output=True).stdout.strip():
                    break
                time.sleep(0.1)
            p = self.install("t14")
            self.assertEqual(p.returncode, 4, p.stdout + p.stderr)
            self.assertEqual(snapshot(b), before)
            self.assertFalse((b / "drive_c" / "cxfix").exists())
        finally:
            proc.kill()
            proc.wait()

        self.assertRc(self.install("t14"), 0)
        proc = subprocess.Popen(["/bin/sh", "-c", 'cd "$1" && exec sleep 30', "_", str(b)])
        try:
            for _ in range(50):
                if subprocess.run(["/usr/sbin/lsof", "-t", str(b)], capture_output=True).stdout.strip():
                    break
                time.sleep(0.1)
            self.assertEqual(self.uninstall("t14").returncode, 4)
            self.assertTrue((b / "drive_c" / "cxfix" / "current").is_symlink())
        finally:
            proc.kill()
            proc.wait()
        self.assertRc(self.uninstall("t14"), 0)

    def test_15_lock_blocks_concurrent_operation(self):
        b = self.new_bottle("t15")
        holder = subprocess.Popen(
            [sys.executable, "-c",
             "import fcntl,sys,time; f=open(sys.argv[1],'a+'); "
             "fcntl.flock(f, fcntl.LOCK_EX); print('locked', flush=True); time.sleep(30)",
             str(b / ".cxfix.lock")],
            stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(holder.stdout.readline().strip(), "locked")
            p = self.install("t15")
            self.assertEqual(p.returncode, 5, p.stdout + p.stderr)
            self.assertIn("already running", p.stderr)
            self.assertFalse((b / "drive_c" / "cxfix").exists())
        finally:
            holder.kill()
            holder.wait()
            holder.stdout.close()
        # stale lock file (no holder) must not block
        self.assertRc(self.install("t15"), 0, "install after lock released")
        self.assertRc(self.uninstall("t15"), 0)

    def test_16_legacy_layout_detected_and_untouched(self):
        b = self.new_bottle("t16")
        legacy = b / "drive_c" / "cxbin"
        legacy.mkdir()
        (legacy / "cxfix-installed.txt").write_text("installed=x\n")
        (legacy / "wineserver").write_text("legacy wrapper\n")
        before = snapshot(b)
        p = self.install("t16")
        self.assertEqual(p.returncode, 8, p.stdout + p.stderr)
        self.assertEqual(snapshot(b), before)
        p = self.uninstall("t16")
        self.assertEqual(p.returncode, 8, p.stdout + p.stderr)
        self.assertEqual(snapshot(b), before)

    def test_17_modified_manifest_object_refuses_uninstall(self):
        b = self.new_bottle("t17")
        self.assertRc(self.install("t17"), 0)
        st = self.state(b)
        target = b / st["runtime_dir_rel"] / "cxbin" / "wineloader"
        target.write_bytes(target.read_bytes() + b"X")
        conf_before = (b / "cxbottle.conf").read_bytes()
        p = self.uninstall("t17")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn("changed", (p.stdout + p.stderr).lower())
        self.assertEqual((b / "cxbottle.conf").read_bytes(), conf_before)
        self.assertTrue((b / "drive_c" / "cxfix" / "state.json").exists())
        # restore and retry
        target.write_bytes(target.read_bytes()[:-1])
        self.assertRc(self.uninstall("t17"), 0, "retry after restoring modified object")

    def test_19_unsafe_manifest_path_rejected(self):
        b = self.new_bottle("t19")
        self.assertRc(self.install("t19"), 0)
        man_path = b / "drive_c" / "cxfix" / "manifest.json"
        st_path = b / "drive_c" / "cxfix" / "state.json"
        man = json.loads(man_path.read_text())
        for e in man["entries"]:
            if e["kind"] == "file":
                e["path"] = "drive_c/../outside-target/sentinel"
                break
        raw = (json.dumps(man, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode()
        man_path.write_bytes(raw)
        st = json.loads(st_path.read_text())
        st["manifest_sha256"] = hashlib.sha256(raw).hexdigest()
        st_path.write_text(json.dumps(st, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
        p = self.uninstall("t19")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn("unsafe manifest path", p.stdout + p.stderr)
        self.assertTrue((b / "drive_c" / "cxfix" / "current").is_symlink())

    def test_18_help_and_status(self):
        p = subprocess.run([INSTALL, "--help"], env=self.env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0)
        self.assertIn("install", p.stdout)
        b = self.new_bottle("t18")
        s = self.cxfix(["status", "t18"])
        self.assertEqual(s.returncode, 0)
        self.assertIn("not installed", s.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
