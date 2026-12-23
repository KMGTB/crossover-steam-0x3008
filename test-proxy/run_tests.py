#!/usr/bin/env python3
"""run_tests.py - checks for ops/set-wine-proxy.sh and ops/unset-wine-proxy.sh.

Driven by test-proxy/run-tests.sh.  Uses test-proxy/stub (a fake CrossOver app
with a stub wine) and synthetic bottle user.reg fixtures only.  It never
touches the live bottle, the real CrossOver.app, or any real wine binary.

Every check prints CHECK PASS / CHECK FAIL.  Exit code 0 only when there are
no failures.
"""

import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SET = os.path.join(ROOT, "ops", "set-wine-proxy.sh")
UNSET = os.path.join(ROOT, "ops", "unset-wine-proxy.sh")
STUB_APP = os.path.join(HERE, "stub")
STUB_WINE = os.path.join(STUB_APP, "Contents", "SharedSupport", "CrossOver", "bin", "wine")
SNAP_NAME = "cxfix-proxy-snapshot.json"

BS = chr(92)
INTERNET = BS.join(["Software", "Microsoft", "Windows", "CurrentVersion", "Internet Settings"])
CONNECTIONS = INTERNET + BS + "Connections"
NAMES = ["ProxyEnable", "ProxyServer", "ProxyOverride", "DefaultConnectionSettings"]
REL = {n: (CONNECTIONS if n == "DefaultConnectionSettings" else INTERNET).lower() for n in NAMES}
TYPES = {
    "ProxyEnable": "REG_DWORD",
    "ProxyServer": "REG_SZ",
    "ProxyOverride": "REG_SZ",
    "DefaultConnectionSettings": "REG_BINARY",
}

# Oracle: DefaultConnectionSettings value observed in the live bottle after the
# old script set proxy=127.0.0.1:7890, bypass=<local>;127.0.0.1;localhost.
LIVE_DEFAULT_DCS = "4600000001000000030000000e0000003132372e302e302e313a373839301b0000003c6c6f63616c3e3b3132372e302e302e313b6c6f63616c686f7374000000000000000000000000000000000000000000000000000000000000000000000000000000"

# A picky all-four-present DefaultConnectionSettings fixture (deliberately not
# the default blob).
DCS_HEX_ALL4 = (b"\x46\x00\x00\x00\x07\x00\x00\x00" + b"10.1.2.3:8080" + bytes(range(20))).hex()


class Checks:
    def __init__(self):
        self.npass = 0
        self.nfail = 0
        self.nskip = 0
        self.failures = []

    def ok(self, msg):
        self.npass += 1
        print("CHECK PASS  " + msg)

    def bad(self, msg):
        self.nfail += 1
        self.failures.append(msg)
        print("CHECK FAIL  " + msg)

    def check(self, cond, msg):
        if cond:
            self.ok(msg)
        else:
            self.bad(msg)
        return bool(cond)


CH = Checks()
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "results", "manual")
TMP = os.path.join(OUT, "tmp")
ART = os.path.join(OUT, "artifacts")
os.makedirs(TMP, exist_ok=True)
os.makedirs(ART, exist_ok=True)


# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------

def write(path, text):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def read(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as f:
        return f.read()


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def esc_key(k):
    return k.replace(BS, BS * 2)


def build_blob(proxy, bypass):
    p = proxy.encode("utf-8")
    b = bypass.encode("utf-8")
    blob = (struct.pack("<III", 0x46, 1, 3) + struct.pack("<I", len(p)) + p
            + struct.pack("<I", len(b)) + b + struct.pack("<I", 0)
            + struct.pack("<I", 0) + b"\x00" * 31)
    return blob.hex()


# ---------------------------------------------------------------------------
# synthetic user.reg fixtures
# ---------------------------------------------------------------------------

def hex_value_text(name, hx, per=60):
    parts = [hx[i:i + per] for i in range(0, len(hx), per)]

    def fmt(p):
        return ",".join(p[i:i + 2] for i in range(0, len(p), 2))

    out = '"%s"=hex:%s' % (name, fmt(parts[0]))
    for p in parts[1:]:
        out += "," + BS + "\n  " + fmt(p)
    return out


def user_reg_text(kind):
    t = []
    t.append("Windows Registry Editor Version 5.00\n")
    t.append("\n[" + esc_key(BS.join(["Software", "Sentinel", "Before"])) + "] 1700000000\n")
    t.append("#time=1dd000000000001\n")
    t.append('"SentinelBefore"="keep-me-before"\n')
    t.append('"Number"=dword:0000002a\n')
    t.append("\n[" + esc_key(INTERNET) + "] 1783420817\n")
    t.append("#time=1dd0dfd004dbec8\n")
    t.append('"ProxyEnable"=dword:00000000\n')
    if kind == "all4":
        t.append('"ProxyServer"="10.1.2.3:8080"\n')
        t.append('"ProxyOverride"="*.internal;10.0.0.0/8"\n')
    t.append('"User Agent"="Mozilla/4.0 (compatible; MSIE 8.0; Win32)"\n')
    if kind == "all4":
        t.append("\n[" + esc_key(CONNECTIONS) + "] 1783420818\n")
        t.append("#time=1dd0dfd004dbec9\n")
        t.append(hex_value_text("DefaultConnectionSettings", DCS_HEX_ALL4) + "\n")
        t.append('"OtherBlob"=hex:aa,bb,cc\n')
    t.append("\n[" + esc_key(INTERNET + BS + "ZoneMap") + "] 1783420813\n")
    t.append("#time=1dd0dfcfe077956\n")
    t.append('@=""\n')
    t.append('"IntranetName"=dword:00000001\n')
    t.append('"ProxyByPass"=dword:00000001\n')
    t.append('"UNCAsIntranet"=dword:00000001\n')
    t.append("\n[" + esc_key(BS.join(["Software", "Sentinel", "After"])) + "] 1700000001\n")
    t.append("#time=1dd000000000002\n")
    t.append('"SentinelAfter"="keep-me-after"\n')
    return "".join(t)


def make_bottle(path, kind, marker=None):
    os.makedirs(path, exist_ok=True)
    write(os.path.join(path, "cxbottle.conf"), '[CrossOver]\n"Bottle" = "game"\n')
    write(os.path.join(path, "system.reg"), "Windows Registry Editor Version 5.00\n")
    text = user_reg_text(kind)
    if marker:
        text += "\n[" + esc_key(BS.join(["Software", "DecoyMarker"])) + "] 1700000002\n"
        text += '"Marker"="' + marker + '"\n'
    write(os.path.join(path, "user.reg"), text)
    return path


# ---------------------------------------------------------------------------
# independent user.reg parser for assertions (not the scripts' parser)
# ---------------------------------------------------------------------------

def _unescape(s):
    out = []
    i = 0
    while i < len(s):
        if s[i] == BS and i + 1 < len(s):
            out.append(s[i + 1])
            i += 2
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


def _parse_data(data):
    d = data.strip()
    if d.lower().startswith("dword:"):
        v = int(d[6:].strip(), 16) & 0xFFFFFFFF
        return "REG_DWORD", v, "dword:%08x" % v
    if len(d) >= 2 and d[0] == '"' and d[-1] == '"':
        return "REG_SZ", _unescape(d[1:-1]), d
    if d.lower().startswith("hex:"):
        hx = re.sub(r"[,\s]", "", d[4:]).lower()
        return "REG_BINARY", hx, "hex:" + ",".join(hx[i:i + 2] for i in range(0, len(hx), 2))
    return "OTHER", d, d


def _blocks(text):
    lines = text.splitlines(keepends=True)
    secs = []
    for i, ln in enumerate(lines):
        s = ln.rstrip("\r\n")
        if s.startswith("[") and "]" in s:
            secs.append((i, _unescape(s[1:s.rfind("]")]).lower()))
    blocks = []
    for k, (i, key) in enumerate(secs):
        end = secs[k + 1][0] if k + 1 < len(secs) else len(lines)
        p = i + 1
        while p < end:
            s = lines[p].rstrip("\r\n")
            m = re.match(r'^"((?:[^"\\]|\\.)*)"=(.*)$', s)
            if m:
                name = _unescape(m.group(1))
                data = m.group(2)
                j = p
                while data.endswith(BS) and j + 1 < end:
                    data = data[:-1] + lines[j + 1].rstrip("\r\n").lstrip()
                    j += 1
                blocks.append({"section": key, "name": name, "i": p, "j": j,
                               "data": data, "raw": "".join(lines[p:j + 1])})
                p = j + 1
                continue
            p += 1
    return blocks


def parse_state(text):
    found = {}
    for b in _blocks(text):
        for n in NAMES:
            if b["name"].lower() == n.lower() and b["section"] == REL[n]:
                typ, val, wd = _parse_data(b["data"])
                found[n] = {"present": True, "type": typ, "value": val,
                            "wine_data": wd, "raw": b["raw"]}
    out = {}
    for n in NAMES:
        if n in found:
            out[n] = found[n]
        else:
            out[n] = {"present": False, "type": TYPES[n], "value": None,
                      "wine_data": None, "raw": None}
    return out


def diff_state(state, expected):
    out = []
    for n in NAMES:
        s = state.get(n) or {}
        e = expected.get(n) or {}
        if bool(s.get("present")) != bool(e.get("present")):
            out.append("%s present %r != %r" % (n, s.get("present"), e.get("present")))
        elif s.get("present"):
            if s.get("type") != e.get("type"):
                out.append("%s type %r != %r" % (n, s.get("type"), e.get("type")))
            if s.get("value") != e.get("value"):
                out.append("%s value %r != %r" % (n, s.get("value"), e.get("value")))
    return out


def applied_expected(proxy, bypass):
    return {
        "ProxyEnable": {"present": True, "type": "REG_DWORD", "value": 1},
        "ProxyServer": {"present": True, "type": "REG_SZ", "value": proxy},
        "ProxyOverride": {"present": True, "type": "REG_SZ", "value": bypass},
        "DefaultConnectionSettings": {"present": True, "type": "REG_BINARY",
                                      "value": build_blob(proxy, bypass)},
    }


def strip_target_blocks(text):
    lines = text.splitlines(keepends=True)
    drop = set()
    for b in _blocks(text):
        for n in NAMES:
            if b["name"].lower() == n.lower() and b["section"] == REL[n]:
                drop.update(range(b["i"], b["j"] + 1))
    return "".join(ln for k, ln in enumerate(lines) if k not in drop)


def is_subsequence(needles, haystack):
    it = iter(haystack)
    return all(any(h == n for h in it) for n in needles)


# ---------------------------------------------------------------------------
# scenario / runner
# ---------------------------------------------------------------------------

class Scenario:
    def __init__(self, name, fixture="missing3", bottles_sub="bottles",
                 decoy_sub="decoy-bottles", with_other=False):
        self.name = name
        self.base = os.path.join(TMP, name)
        if os.path.exists(self.base):
            shutil.rmtree(self.base)
        os.makedirs(self.base)
        self.bottles = os.path.join(self.base, bottles_sub)
        self.target = make_bottle(os.path.join(self.bottles, "game"), fixture)
        self.decoy = make_bottle(os.path.join(self.base, decoy_sub, "game"), fixture,
                                 marker="decoy-bottle-must-not-be-touched")
        self.other = None
        if with_other:
            self.other = make_bottle(os.path.join(self.bottles, "other"), fixture)
        self.log = os.path.join(self.base, "wine-log.jsonl")
        self.counter = os.path.join(self.base, "wine-counter")
        self.user_reg = os.path.join(self.target, "user.reg")
        self.snapshot = os.path.join(self.target, SNAP_NAME)

    def env(self, **extra):
        e = dict(os.environ)
        e["CROSSOVER_APP"] = STUB_APP
        e["CROSSOVER_BOTTLES_DIR"] = self.bottles
        e["STUB_DEFAULT_BOTTLE_PATH"] = os.path.dirname(self.decoy)
        e["STUB_WINE_LOG"] = self.log
        e["STUB_WINE_COUNTER"] = self.counter
        e["CX_PROXY_VERIFY_TIMEOUT"] = "2"
        e.pop("CX_PROXY_BYPASS", None)
        e.pop("STUB_WINE_FAIL_AT", None)
        e.pop("STUB_WINE_DROP_VALUE", None)
        e.pop("STUB_WINE_FAKE_PREFIX", None)
        e.pop("STUB_WINE_FAKE_PREFIX_AT", None)
        e.update(extra)
        return e

    def reset_counter(self):
        try:
            os.unlink(self.counter)
        except OSError:
            pass

    def log_entries(self):
        if not os.path.exists(self.log):
            return []
        out = []
        for line in read(self.log).splitlines():
            if line.strip():
                out.append(json.loads(line))
        return out

    def snap(self):
        return json.loads(read(self.snapshot))


RUNS = {"n": 0}


def run_script(script, args, env, tag, timeout=180):
    RUNS["n"] += 1
    p = subprocess.run([script] + list(args), env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, timeout=timeout)
    base = os.path.join(ART, "%02d-%s" % (RUNS["n"], tag))
    write(base + ".stdout.txt", p.stdout)
    write(base + ".stderr.txt", p.stderr)
    return p


# ---------------------------------------------------------------------------
# cases
# ---------------------------------------------------------------------------

def case_snapshot_roundtrip():
    print("\n==== CASE a/b: snapshot types + missing states; apply -> unset roundtrip (3 missing) ====")
    sc = Scenario("a_snapshot_roundtrip", "missing3")
    base_text = read(sc.user_reg)
    baseline = parse_state(base_text)
    conf_sha0 = sha(os.path.join(sc.target, "cxbottle.conf"))
    sys_sha0 = sha(os.path.join(sc.target, "system.reg"))
    env = sc.env()

    p = run_script(SET, ["game"], env, "a-set-default")
    CH.check(p.returncode == 0, "a: set (default proxy) exits 0 [rc=%r stderr=%r]" % (p.returncode, p.stderr[-300:]))
    CH.check(os.path.isfile(sc.snapshot), "a: snapshot exists at $B/cxfix-proxy-snapshot.json")
    if not os.path.isfile(sc.snapshot):
        return sc
    snap = sc.snap()
    CH.check(snap.get("state") == "applied", "a: snapshot state == applied")
    CH.check(snap.get("schema") == 1 and snap.get("schema_name") == "crossover-wine-proxy-snapshot",
             "a: snapshot schema recorded")
    CH.check(bool(snap.get("created_at")), "a: snapshot created_at recorded")
    CH.check(snap.get("bottle") == "game", "a: snapshot bottle == game")
    vals = snap.get("values", {})
    pe = vals.get("ProxyEnable", {})
    CH.check(pe.get("present") is True and pe.get("type") == "REG_DWORD" and pe.get("value") == 0,
             "a: snapshot ProxyEnable: present=true type=REG_DWORD value=0")
    for n, t in (("ProxyServer", "REG_SZ"), ("ProxyOverride", "REG_SZ"),
                 ("DefaultConnectionSettings", "REG_BINARY")):
        v = vals.get(n, {})
        CH.check(v.get("present") is False and v.get("type") == t and v.get("value") is None,
                 "a: snapshot %s: present=false type=%s value=null" % (n, t))
    CH.check(diff_state(vals, baseline) == [],
             "a: snapshot values equal the state parsed before the change")

    after = parse_state(read(sc.user_reg))
    exp = applied_expected("127.0.0.1:7890", "<local>;127.0.0.1;localhost")
    CH.check(diff_state(after, exp) == [],
             "a: applied: ProxyEnable=1, ProxyServer, ProxyOverride and the binary blob all present")
    CH.check(after["DefaultConnectionSettings"]["value"] == LIVE_DEFAULT_DCS,
             "a: default DefaultConnectionSettings bytes equal the live-bottle oracle (100 bytes)")
    CH.check(sha(os.path.join(sc.target, "cxbottle.conf")) == conf_sha0
             and sha(os.path.join(sc.target, "system.reg")) == sys_sha0,
             "a: cxbottle.conf and system.reg untouched")
    CH.check(not os.path.exists(os.path.join(sc.target, "drive_c")),
             "a: snapshot works with no loopback-fix install state in the bottle (independent)")
    leftovers = [f for f in os.listdir(sc.target) if f.startswith(".cxfix-proxy-snapshot.")]
    CH.check(leftovers == [], "a: no snapshot temp files left behind (atomic tmp+rename)")
    entries = sc.log_entries()
    CH.check(len(entries) > 0
             and all(e.get("cx_bottle_path") == sc.bottles for e in entries)
             and all(e.get("cx_bottle") == "game" for e in entries),
             "a: every wine call got CX_BOTTLE_PATH=CROSSOVER_BOTTLES_DIR and CX_BOTTLE=game")
    CH.check(all("--bottle" in e["argv"] and "game" in e["argv"] and "--no-update" in e["argv"]
                 for e in entries),
             "a: every wine call used --bottle game --no-update")
    acts = [e.get("action", "") for e in entries]
    CH.check(sum(1 for a in acts if a == "query") == 4 and "cmd probe" in acts,
             "a: verification read all 4 values via wine reg query and ran the WINEPREFIX probe")

    # --- set while state=applied must refuse and change nothing ---
    snap_sha = sha(sc.snapshot)
    reg_sha = sha(sc.user_reg)
    nlog = len(entries)
    p2 = run_script(SET, ["game"], env, "a-set-while-applied")
    CH.check(p2.returncode != 0, "a: set while snapshot state=applied exits non-zero")
    CH.check("unset-wine-proxy" in p2.stderr, "a: message says to run unset-wine-proxy.sh first")
    CH.check(sha(sc.snapshot) == snap_sha and sha(sc.user_reg) == reg_sha
             and len(sc.log_entries()) == nlog,
             "a: the refused set touched neither snapshot, user.reg nor wine")

    # --- unset restores the original state exactly ---
    p3 = run_script(UNSET, ["game"], env, "a-unset")
    CH.check(p3.returncode == 0, "b: unset exits 0 [rc=%r stderr=%r]" % (p3.returncode, p3.stderr[-300:]))
    st = parse_state(read(sc.user_reg))
    CH.check(diff_state(st, baseline) == [], "b: state after unset == original four-value state")
    present_names = {b["name"].lower() for b in _blocks(read(sc.user_reg))
                     if b["section"] in (REL[n] for n in NAMES)}
    CH.check("proxyserver" not in present_names and "proxyoverride" not in present_names
             and "defaultconnectionsettings" not in present_names,
             "b: originally-missing values are deleted, not left as defaults")
    CH.check(st["ProxyEnable"].get("raw") == '"ProxyEnable"=dword:00000000\n',
             "b: ProxyEnable byte-value restored to dword:00000000 exactly")
    snap2 = sc.snap()
    CH.check(snap2.get("state") == "restored", "b: snapshot state restored")
    CH.check(diff_state(snap2["values"], baseline) == [], "b: snapshot originals unchanged by unset")
    CH.check(snap2.get("created_at") == snap.get("created_at"), "b: created_at kept by unset")
    CH.check("store" in p3.stdout.lower() and "independent" in p3.stdout.lower(),
             "b: unset prints note about store/internet access and independence from 0x3008 fix")

    # --- idempotent unset ---
    reg_sha = sha(sc.user_reg)
    snap_sha = sha(sc.snapshot)
    nlog = len(sc.log_entries())
    p4 = run_script(UNSET, ["game"], env, "a-unset-again")
    CH.check(p4.returncode == 0, "e: second unset exits 0 (idempotent)")
    CH.check("already restored" in p4.stdout.lower(), "e: second unset says already restored")
    CH.check(sha(sc.user_reg) == reg_sha and sha(sc.snapshot) == snap_sha
             and len(sc.log_entries()) == nlog,
             "e: second unset changed nothing and invoked no wine")

    # --- after a successful unset a new set may take a fresh snapshot ---
    sc.reset_counter()
    p5 = run_script(SET, ["game"], env, "a-set-after-restored")
    CH.check(p5.returncode == 0, "b: set after a successful unset is allowed (fresh snapshot)")
    CH.check(sc.snap().get("state") == "applied", "b: fresh snapshot state applied")
    p6 = run_script(UNSET, ["game"], env, "a-unset-after-reset")
    CH.check(p6.returncode == 0
             and diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "b: second round set->unset restores the original four values again")
    return sc


def case_all4_roundtrip():
    print("\n==== CASE b: all 4 originals present (custom values) -> restore exactly; fresh snapshot ====")
    sc = Scenario("b_all4_roundtrip", "all4")
    base_text = read(sc.user_reg)
    baseline = parse_state(base_text)
    CH.check(baseline["ProxyEnable"]["value"] == 0
             and baseline["ProxyServer"]["value"] == "10.1.2.3:8080"
             and baseline["ProxyOverride"]["value"] == "*.internal;10.0.0.0/8"
             and baseline["DefaultConnectionSettings"]["value"] == DCS_HEX_ALL4,
             "b2: fixture sanity: all four originals present with custom values")
    env = sc.env(CX_PROXY_BYPASS="<local>;*.corp;10.0.0.0/8")

    p = run_script(SET, ["game", "10.20.30.40:3128"], env, "b-all4-set")
    CH.check(p.returncode == 0, "b2: set custom proxy/bypass exits 0 [stderr=%r]" % p.stderr[-300:])
    snap = sc.snap()
    CH.check(diff_state(snap["values"], baseline) == [],
             "b2: snapshot recorded all four present originals (types + values)")
    CH.check(snap["values"]["ProxyServer"]["present"] is True
             and snap["values"]["ProxyServer"]["type"] == "REG_SZ"
             and snap["values"]["ProxyServer"]["value"] == "10.1.2.3:8080",
             "b2: snapshot ProxyServer original string value")
    CH.check(snap["values"]["DefaultConnectionSettings"]["value"] == DCS_HEX_ALL4,
             "b2: snapshot DefaultConnectionSettings preserves the original bytes exactly")
    after = parse_state(read(sc.user_reg))
    exp = applied_expected("10.20.30.40:3128", "<local>;*.corp;10.0.0.0/8")
    CH.check(diff_state(after, exp) == [],
             "b2: applied custom proxy: all four values set (blob follows proxy+bypass)")

    unrelated_before = strip_target_blocks(base_text)
    CH.check(strip_target_blocks(read(sc.user_reg)) == unrelated_before,
             "g: after set every unrelated user.reg line is untouched (not a whole-file rewrite)")

    p2 = run_script(UNSET, ["game"], env, "b-all4-unset")
    CH.check(p2.returncode == 0, "b2: unset exits 0 [stderr=%r]" % p2.stderr[-300:])
    final_text = read(sc.user_reg)
    final = parse_state(final_text)
    CH.check(diff_state(final, baseline) == [],
             "b2: all four originals restored exactly (types + values + bytes)")
    CH.check(final["DefaultConnectionSettings"]["value"] == DCS_HEX_ALL4,
             "b2: binary original restored byte-for-byte")
    CH.check(strip_target_blocks(final_text) == unrelated_before,
             "g: unrelated lines identical after unset (whole file minus the target blocks)")
    CH.check('"OtherBlob"=hex:aa,bb,cc\n' in final_text,
             "g: sibling value in Connections untouched")
    CH.check('"SentinelBefore"="keep-me-before"\n' in final_text
             and '"SentinelAfter"="keep-me-after"\n' in final_text,
             "g: sentinel sections before/after untouched")
    CH.check('"User Agent"="Mozilla/4.0 (compatible; MSIE 8.0; Win32)"\n' in final_text,
             "g: neighbouring User Agent value untouched")

    # --- fresh snapshot after restored: capture the NEW current value ---
    write(sc.user_reg, final_text.replace('"ProxyEnable"=dword:00000000',
                                           '"ProxyEnable"=dword:00000005', 1))
    sc.reset_counter()
    p3 = run_script(SET, ["game"], env, "b-all4-set-after-change")
    CH.check(p3.returncode == 0, "b2: set after restored with a changed ProxyEnable succeeds")
    CH.check(sc.snap()["values"]["ProxyEnable"]["value"] == 5,
             "b2: fresh snapshot captured the current ProxyEnable=5 (not the old snapshot)")
    p4 = run_script(UNSET, ["game"], env, "b-all4-unset-after-change")
    CH.check(p4.returncode == 0 and parse_state(read(sc.user_reg))["ProxyEnable"]["value"] == 5,
             "b2: unset restored the fresh original (ProxyEnable=5)")
    return sc


def case_custom_dir_decoy():
    print("\n==== CASE c: custom CROSSOVER_BOTTLES_DIR (with space) + same-named decoy ====")
    sc = Scenario("c_custom_dir_decoy", "missing3", bottles_sub="Bottles Custom",
                  decoy_sub="Decoy Bottles", with_other=True)
    baseline = parse_state(read(sc.user_reg))
    decoy_reg = os.path.join(sc.decoy, "user.reg")
    other_reg = sc.other and os.path.join(sc.other, "user.reg")
    decoy0 = sha(decoy_reg)
    other0 = sha(other_reg)
    target0 = sha(sc.user_reg)
    env = sc.env()

    p = run_script(SET, ["game"], env, "c-set")
    CH.check(p.returncode == 0, "c: set with custom CROSSOVER_BOTTLES_DIR and a same-named decoy exits 0")
    entries = sc.log_entries()
    CH.check(len(entries) > 0 and all(e.get("cx_bottle_path") == sc.bottles for e in entries),
             "c: every wine invocation received CX_BOTTLE_PATH == custom CROSSOVER_BOTTLES_DIR")
    CH.check(all(e.get("cx_bottle") == "game" for e in entries),
             "c: every wine invocation received CX_BOTTLE == game")
    CH.check(all(os.path.realpath(e.get("bottle_dir", "")) == os.path.realpath(sc.target)
                 for e in entries),
             "c: every wine invocation resolved to the custom-dir bottle (not the decoy)")
    CH.check(sha(decoy_reg) == decoy0, "c: same-named decoy bottle user.reg is unchanged")
    CH.check(sha(other_reg) == other0, "c: sibling bottle user.reg is unchanged")
    CH.check(sha(sc.user_reg) != target0, "c: the custom-dir target user.reg was the one changed")
    CH.check(os.path.isfile(sc.snapshot) and not os.path.exists(os.path.join(sc.decoy, SNAP_NAME)),
             "c: snapshot written inside the custom-dir target bottle only")
    CH.check(diff_state(parse_state(read(sc.user_reg)), applied_expected("127.0.0.1:7890", "<local>;127.0.0.1;localhost")) == [],
             "c: custom-dir target has the applied values")

    p2 = run_script(UNSET, ["game"], env, "c-unset")
    CH.check(p2.returncode == 0, "c: unset in the custom dir exits 0")
    CH.check(sha(decoy_reg) == decoy0 and sha(other_reg) == other0,
             "c: decoy and sibling still untouched after unset")
    CH.check(diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "c: custom-dir target restored to the original state")
    return sc


def case_wine_failure_rollback():
    print("\n==== CASE d: wine failure on a later apply call -> rollback + consistent snapshot ====")
    sc = Scenario("d_wine_failure", "missing3")
    baseline = parse_state(read(sc.user_reg))
    env = sc.env(STUB_WINE_FAIL_AT="4")
    sc.reset_counter()
    p = run_script(SET, ["game"], env, "d-set-fail-at-4")
    CH.check(p.returncode != 0, "d: set exits non-zero when the 4th wine call (reg import) fails")
    st = parse_state(read(sc.user_reg))
    CH.check(diff_state(st, baseline) == [],
             "d: rollback restored the previous four-value state exactly")
    CH.check(st["ProxyServer"]["present"] is False and st["ProxyOverride"]["present"] is False
             and st["DefaultConnectionSettings"]["present"] is False,
             "d: rolled-back originally-missing values are deleted again (no half-applied defaults)")
    CH.check(st["ProxyEnable"]["value"] == 0, "d: ProxyEnable rolled back to 0")
    snap = sc.snap()
    CH.check(snap.get("state") == "restored",
             "d: snapshot state is consistent: restored after a successful rollback")
    CH.check(diff_state(snap["values"], baseline) == [], "d: snapshot originals still intact")
    CH.check("roll" in p.stderr.lower(), "d: stderr explains that rollback happened")
    entries = sc.log_entries()
    failed = [e for e in entries if e.get("seq") == 4]
    CH.check(len(failed) == 1 and failed[0].get("rc") == 1,
             "d: the 4th wine call was logged with rc=1 (failure injection hit)")

    env2 = sc.env()
    sc.reset_counter()
    p2 = run_script(SET, ["game"], env2, "d-retry-set")
    CH.check(p2.returncode == 0, "d: after rollback, retrying set succeeds (state restored allows retry)")
    p3 = run_script(UNSET, ["game"], env2, "d-retry-unset")
    CH.check(p3.returncode == 0 and diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "d: retry unset restores the original state")
    return sc


def case_verification_failure_rollback():
    print("\n==== CASE d2: verification failure -> rollback ====")
    sc = Scenario("d2_query_failure", "missing3")
    baseline = parse_state(read(sc.user_reg))
    env = sc.env(STUB_WINE_FAIL_AT="5")
    sc.reset_counter()
    p = run_script(SET, ["game"], env, "d2-set-fail-at-5")
    CH.check(p.returncode != 0,
             "d2: set exits non-zero when the post-apply wine reg query fails (verification failure)")
    CH.check("readback" in p.stderr.lower(), "d2: stderr mentions the readback failure")
    CH.check(diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "d2: verification failure rolled the four values back to the original state")
    CH.check(sc.snap().get("state") == "restored",
             "d2: snapshot state restored after the verification-failure rollback")

    sc2 = Scenario("d2_drop_value", "missing3")
    base2 = parse_state(read(sc2.user_reg))
    env2 = sc2.env(STUB_WINE_DROP_VALUE="ProxyServer")
    sc2.reset_counter()
    p2 = run_script(SET, ["game"], env2, "d2-set-drop-proxyserver")
    CH.check(p2.returncode != 0,
             "d2: set exits non-zero when the ProxyServer write is silently dropped (readback mismatch)")
    CH.check("readback" in p2.stderr.lower(), "d2: stderr reports a readback mismatch")
    CH.check(diff_state(parse_state(read(sc2.user_reg)), base2) == [],
             "d2: readback-mismatch rollback restored all four originals")
    CH.check(sc2.snap().get("state") == "restored",
             "d2: snapshot state restored after the readback-mismatch rollback")

    sc3 = Scenario("d2_bad_prefix_probe", "missing3")
    base3 = parse_state(read(sc3.user_reg))
    env3 = sc3.env(STUB_WINE_FAKE_PREFIX="/nonexistent/wrong-wineprefix", STUB_WINE_FAKE_PREFIX_AT="9")
    sc3.reset_counter()
    p3 = run_script(SET, ["game"], env3, "d2-set-bad-prefix-probe")
    CH.check(p3.returncode != 0,
             "d2: set exits non-zero when the WINEPREFIX probe reports a different prefix (verification failure)")
    CH.check("wineprefix" in p3.stderr.lower(), "d2: stderr reports the WINEPREFIX probe mismatch")
    CH.check(diff_state(parse_state(read(sc3.user_reg)), base3) == [],
             "d2: WINEPREFIX-mismatch rollback restored the four originals")
    CH.check(sc3.snap().get("state") == "restored",
             "d2: snapshot state restored after the WINEPREFIX-probe rollback")
    return sc, sc2


def case_unset_failure_reverts():
    print("\n==== CASE 5b: unset failure -> reverts to the pre-restore (applied) state ====")
    sc = Scenario("e_unset_failure", "missing3")
    baseline = parse_state(read(sc.user_reg))
    env = sc.env()
    sc.reset_counter()
    p = run_script(SET, ["game"], env, "e-set")
    CH.check(p.returncode == 0, "5b: precondition: set succeeded")
    applied = parse_state(read(sc.user_reg))

    env_fail = sc.env(STUB_WINE_FAIL_AT="2")
    sc.reset_counter()
    p2 = run_script(UNSET, ["game"], env_fail, "e-unset-fail-at-2")
    CH.check(p2.returncode != 0, "5b: unset exits non-zero when a restore wine call fails")
    st = parse_state(read(sc.user_reg))
    CH.check(diff_state(st, applied) == [],
             "5b: unset failure reverted to the pre-restore (applied) state")
    s = sc.snap()
    CH.check(s.get("state") == "applied", "5b: snapshot state stays applied after the reverted failure")
    CH.check(diff_state(s["values"], baseline) == [], "5b: snapshot originals untouched")
    CH.check("revert" in p2.stderr.lower(), "5b: stderr explains the revert")
    CH.check("last_error" in s, "5b: snapshot records last_error for the failed restore")

    env2 = sc.env()
    sc.reset_counter()
    p3 = run_script(UNSET, ["game"], env2, "e-unset-retry")
    CH.check(p3.returncode == 0, "5b: retry unset succeeds")
    CH.check(diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "5b: retry restored the snapshot originals")
    CH.check(sc.snap().get("state") == "restored" and "last_error" not in sc.snap(),
             "5b: snapshot restored and last_error cleared")
    return sc


def case_missing_snapshot():
    print("\n==== CASE f: missing snapshot -> non-zero, no changes ====")
    sc = Scenario("f_missing_snapshot", "missing3")
    reg0 = sha(sc.user_reg)
    env = sc.env()

    p = run_script(UNSET, ["game"], env, "f-unset-no-snapshot")
    CH.check(p.returncode != 0, "f: unset without snapshot exits non-zero")
    CH.check("no proxy snapshot" in p.stderr.lower(),
             "f: error message says there is no proxy snapshot")
    CH.check(sha(sc.user_reg) == reg0, "f: user.reg unchanged")
    CH.check(sc.log_entries() == [], "f: no wine was invoked")
    CH.check(not os.path.exists(sc.snapshot), "f: no snapshot file created")

    write(sc.snapshot, "{ not json\n")
    p2 = run_script(UNSET, ["game"], env, "f-unset-bad-snapshot")
    CH.check(p2.returncode != 0 and "cannot read snapshot" in p2.stderr.lower(),
             "f: malformed snapshot -> non-zero clear error")
    CH.check(sha(sc.user_reg) == reg0 and sc.log_entries() == [],
             "f: malformed snapshot changed nothing and ran no wine")

    p3 = run_script(SET, ["game"], env, "f-set-bad-snapshot")
    CH.check(p3.returncode != 0 and "refusing" in p3.stderr.lower(),
             "f: set refuses an invalid existing snapshot instead of overwriting it")
    CH.check(sha(sc.user_reg) == reg0 and sc.log_entries() == [],
             "f: refused set made no change and ran no wine")
    return sc


def case_bad_inputs():
    print("\n==== CASE h: bad bottle names, missing bottle files, usage ====")
    sc = Scenario("h_bad_inputs", "missing3")
    env = sc.env()
    reg0 = sha(sc.user_reg)

    for bad in ["../evil", "a/b", "..", "."]:
        sc.reset_counter()
        p = run_script(SET, [bad], env, "h-set-" + bad.replace("/", "_"))
        CH.check(p.returncode != 0 and "invalid bottle name" in p.stderr,
                 "h: set rejects bad bottle name %r" % bad)
    for bad in ["../evil", "a/b"]:
        p = run_script(UNSET, [bad], env, "h-unset-" + bad.replace("/", "_"))
        CH.check(p.returncode != 0 and "invalid bottle name" in p.stderr,
                 "h: unset rejects bad bottle name %r" % bad)

    p = run_script(SET, [], env, "h-set-noargs")
    CH.check(p.returncode == 2 and "usage" in p.stderr.lower(),
             "h: set with no args prints usage and exits 2")
    p = run_script(UNSET, [], env, "h-unset-noargs")
    CH.check(p.returncode == 2 and "usage" in p.stderr.lower(),
             "h: unset with no args prints usage and exits 2")

    p = run_script(SET, ["nosuchbottle"], env, "h-set-nosuch")
    CH.check(p.returncode != 0 and "not found" in p.stderr.lower(),
             "h: set rejects a non-existent bottle")
    p = run_script(UNSET, ["nosuchbottle"], env, "h-unset-nosuch")
    CH.check(p.returncode != 0, "h: unset rejects a non-existent bottle")

    nb = os.path.join(sc.bottles, "notbottle")
    os.makedirs(nb, exist_ok=True)
    write(os.path.join(nb, "user.reg"), user_reg_text("missing3"))
    p = run_script(SET, ["notbottle"], env, "h-set-no-cxbottle-conf")
    CH.check(p.returncode != 0 and "cxbottle.conf" in p.stderr,
             "h: set rejects a bottle dir without cxbottle.conf")

    nb2 = os.path.join(sc.bottles, "nouserreg")
    os.makedirs(nb2, exist_ok=True)
    write(os.path.join(nb2, "cxbottle.conf"), '[CrossOver]\n"Bottle" = "nouserreg"\n')
    p = run_script(SET, ["nouserreg"], env, "h-set-no-userreg")
    CH.check(p.returncode != 0 and "user.reg" in p.stderr,
             "h: set rejects a bottle without user.reg")
    p = run_script(UNSET, ["nouserreg"], env, "h-unset-no-userreg")
    CH.check(p.returncode != 0 and "user.reg" in p.stderr,
             "h: unset rejects a bottle without user.reg")

    CH.check(sha(sc.user_reg) == reg0, "h: rejected calls left the target user.reg unchanged")
    CH.check(sc.log_entries() == [], "h: rejected calls never invoked wine")
    CH.check(not os.path.exists(sc.snapshot), "h: rejected calls created no snapshot")
    return sc


def case_custom_proxy_args():
    print("\n==== CASE i: custom [host:port] and CX_PROXY_BYPASS ====")
    sc = Scenario("i_custom_proxy_args", "missing3")
    baseline = parse_state(read(sc.user_reg))
    env = sc.env(CX_PROXY_BYPASS="<local>;*.corp;10.0.0.0/8")
    p = run_script(SET, ["game", "10.20.30.40:3128"], env, "i-set-custom")
    CH.check(p.returncode == 0, "i: set with custom [host:port] and CX_PROXY_BYPASS exits 0")
    st = parse_state(read(sc.user_reg))
    exp = applied_expected("10.20.30.40:3128", "<local>;*.corp;10.0.0.0/8")
    CH.check(diff_state(st, exp) == [],
             "i: ProxyServer/ProxyOverride use the custom port and CX_PROXY_BYPASS")
    CH.check(st["DefaultConnectionSettings"]["value"]
             == build_blob("10.20.30.40:3128", "<local>;*.corp;10.0.0.0/8"),
             "i: DefaultConnectionSettings blob encodes the custom proxy+bypass")
    p2 = run_script(UNSET, ["game"], env, "i-unset")
    CH.check(p2.returncode == 0 and diff_state(parse_state(read(sc.user_reg)), baseline) == [],
             "i: unset restores the missing-3 original state again")
    return sc


def main():
    print("test-proxy - ops/set-wine-proxy.sh + ops/unset-wine-proxy.sh")
    print("host: %s %s" % (os.uname().sysname, os.uname().release))
    print("python: %s" % sys.version.split()[0])
    print("set:    %s" % SET)
    print("unset:  %s" % UNSET)
    print("stub:   %s" % STUB_WINE)
    print("out:    %s" % OUT)

    CH.check(os.path.isfile(SET) and os.access(SET, os.X_OK), "precheck: ops/set-wine-proxy.sh exists and is executable")
    CH.check(os.path.isfile(UNSET) and os.access(UNSET, os.X_OK), "precheck: ops/unset-wine-proxy.sh exists and is executable")
    CH.check(os.path.isfile(STUB_WINE) and os.access(STUB_WINE, os.X_OK), "precheck: stub wine exists and is executable")
    CH.check(len(LIVE_DEFAULT_DCS) == 200, "precheck: live-bottle DefaultConnectionSettings oracle is 100 bytes")
    CH.check(len(DCS_HEX_ALL4) % 2 == 0 and DCS_HEX_ALL4.lower() != LIVE_DEFAULT_DCS,
             "precheck: all4 DCS fixture is valid hex distinct from the default blob")

    case_snapshot_roundtrip()
    case_all4_roundtrip()
    case_custom_dir_decoy()
    case_wine_failure_rollback()
    case_verification_failure_rollback()
    case_unset_failure_reverts()
    case_missing_snapshot()
    case_bad_inputs()
    case_custom_proxy_args()

    print()
    print("SUMMARY pass=%d fail=%d skip=%d" % (CH.npass, CH.nfail, CH.nskip))
    if CH.failures:
        print("FAILED CHECKS:")
        for f in CH.failures:
            print("  - " + f)
    print("OVERALL: %s" % ("PASS" if CH.nfail == 0 else "FAIL"))
    return 0 if CH.nfail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
