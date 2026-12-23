#!/bin/bash
# collect-baseline.sh - collect loopback TCP evidence: host lsof vs Wine netstat.
#
# Context: for the CrossOver Steam 0x3008 investigation, Wine's "netstat -ano"
# can report a loopback connection with local port 0 while the macOS host lsof
# shows the real source port.  This script samples both views for ONE bottle
# and writes a plain-text evidence file.
#
# This file used to hardcode the app path, one bottle name and one port.  It is
# now parameterized and auto-detects the Steam WebUITransport loopback port(s).
# Run with --help for the option list and the detection rules.
#
# Exit codes: 0 = all samples collected; 1 = lsof/wine missing or wine failed
# (output is still written); 2 = usage error.

set -u

# lsof prints escaped / non-UTF-8 process names; byte-oriented awk avoids
# "towc: multibyte conversion failure" on macOS awk under LANG=C.UTF-8.
LC_ALL=C
export LC_ALL

PROG="${0##*/}"
PROG="${PROG%.sh}"

usage() {
  cat <<'EOF'
Usage: collect-baseline.sh --bottle NAME [options]
       collect-baseline.sh --bottle NAME OUTDIR        (legacy positional OUTDIR)

Collect loopback TCP evidence for one CrossOver bottle: macOS host `lsof -nP`
plus `wine --bottle NAME --no-update cmd /c 'netstat -ano'`.  Repeats every
--interval seconds for --samples samples and appends plain-text sections
"===== sample i @ HH:MM:SS =====" to the output file.

Options:
  --bottle NAME         CrossOver bottle name (required; or env CX_BOTTLE).
  --app PATH            CrossOver.app bundle. Default: $CROSSOVER_APP or
                        $HOME/Applications/CrossOver.app
  --bottles-dir DIR     Bottles directory. Default: $CROSSOVER_BOTTLES_DIR or
                        $HOME/Library/Application Support/CrossOver/Bottles
  --logdir DIR          Steam logs directory. Default:
                        <bottle>/drive_c/Program Files (x86)/Steam/logs
  --out FILE            Output file. Default: <outdir>/baseline-netstat-lsof-v2.txt
  --outdir DIR          Output directory (created if missing). Default: $PWD
  --port LIST           Comma-separated loopback port(s) to select instead of
                        auto-detection (repeatable). e.g. --port 51869,51899
  --samples N           Number of samples (default: 6).
  --interval SECS       Seconds between samples (default: 1).
  --wine-timeout SECS   Per-sample wine timeout, 0 disables it (default: 30).
  -h, --help            Show this help.

Port auto-detection (when --port is not given):
  1. latest "WebUITransport: Connection from: 127.0.0.1:PORT" line in
     transport_client.txt / transport_steamui.txt -> source ports;
  2. the loopback peer that those source ports are connected to in
     `lsof -nP -iTCP` (ESTABLISHED rows) -> listener ports;
  3. if no log source is available: loopback LISTEN ports of steam*/wine*
     processes seen by lsof.
  Selected = union of the above.  If nothing is found, or the auto candidates
  match no current ESTABLISHED loopback row, ALL loopback ESTABLISHED rows are
  collected instead.  --port skips all detection.

What is written per sample:
  --- host lsof: ... ---       ESTABLISHED loopback rows for the selected port(s)
                               (or all loopback rows when none was selected)
  --- wine netstat -ano @ ... ---
                               loopback rows from Wine's netstat -ano

Environment:
  CX_BOTTLE, CROSSOVER_APP, CROSSOVER_BOTTLES_DIR
      Defaults for --bottle, --app, --bottles-dir.
  CX_BOTTLE_PATH and CX_BOTTLE are exported to the wine child, so a custom
  --bottles-dir actually selects that bottle (CXBottle.pm uses CX_BOTTLE_PATH).

Exit status: 0 success; 1 runtime failure (lsof/wine missing or wine failed,
output still written); 2 usage error.
EOF
}

die_usage() {
  printf '%s: %s\n' "$PROG" "$*" >&2
  printf 'Try "%s --help".\n' "$PROG" >&2
  exit 2
}

warn() { printf '%s: %s\n' "$PROG" "$*" >&2; }

is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# Normalize a comma separated port list: validate 1..65535, drop duplicates.
# Prints the normalized list (or dies with usage exit 2 inside the subshell;
# callers use: X="$(normalize_ports "$raw")" || exit 2 ).
normalize_ports() {
  local raw="$1" out="" item num oldifs
  oldifs="$IFS"
  IFS=','
  for item in $raw; do
    item="$(printf '%s' "$item" | tr -d '[:space:]')"
    if ! is_uint "$item"; then
      IFS="$oldifs"
      die_usage "invalid port: '$item' (expected an integer 1-65535)"
    fi
    num=$((10#$item))
    if [ "$num" -lt 1 ] || [ "$num" -gt 65535 ]; then
      IFS="$oldifs"
      die_usage "port out of range: $item (expected 1-65535)"
    fi
    case ",$out," in
      *",$num,"*) : ;;
      *) out="${out:+$out,}$num" ;;
    esac
  done
  IFS="$oldifs"
  printf '%s' "$out"
}

# Sort + de-duplicate a comma separated integer list.
csv_sorted_unique() {
  local raw="$1"
  [ -n "$raw" ] || return 0
  printf '%s\n' "$raw" | tr ',' '\n' | sed '/^[[:space:]]*$/d' \
    | sort -n -u | tr '\n' ',' | sed 's/,$//'
}

# Latest "WebUITransport: Connection from: 127.0.0.1:PORT" in one Steam log.
latest_log_port() {
  local f="$1" p
  [ -f "$f" ] || return 0
  p="$(tr -d '\r' < "$f" 2>/dev/null \
        | sed -nE 's/.*Connection from: 127\.0\.0\.1:([0-9]+).*/\1/p' \
        | tail -n 1)"
  case "$p" in
    ''|*[!0-9]*) return 0 ;;
  esac
  printf '%s' "$p"
}

# stdin: lsof -nP -iTCP snapshot.  $1: comma separated candidate ports.
# Print loopback ESTABLISHED rows that involve at least one candidate port.
# With an empty $1 print ALL loopback ESTABLISHED rows.
filter_host_lsof() {
  awk -v want="${1:-}" '
    BEGIN {
      wc = 0
      if (want != "") { n = split(want, a, ","); for (i = 1; i <= n; i++) w[a[i]] = 1; wc = n }
    }
    {
      if ($0 !~ /TCP/ || $0 !~ /ESTABLISHED/ || $0 !~ /->/) next
      if ($0 !~ /127\.0\.0\.1|\[::1\]|localhost/) next
      if (wc == 0) { print; next }
      np = split($0, sides, "->")
      if (np < 2) next
      p1 = sides[1]; sub(/^.*:/, "", p1); sub(/[^0-9].*$/, "", p1)
      p2 = sides[2]; sub(/^.*:/, "", p2); sub(/[^0-9].*$/, "", p2)
      if ((p1 in w) || (p2 in w)) print
    }'
}

# stdin: lsof -nP -iTCP snapshot.  $1: comma separated log source ports.
# Print the loopback peer port of every ESTABLISHED loopback row that has one
# of those source ports on either side (i.e. the listener the log port talks to).
resolve_peers_from_lsof() {
  awk -v want="$1" '
    BEGIN { n = split(want, a, ","); for (i = 1; i <= n; i++) w[a[i]] = 1 }
    /ESTABLISHED/ && /->/ && /127\.0\.0\.1|\[::1\]|localhost/ {
      np = split($0, sides, "->")
      if (np < 2) next
      l = sides[1]; r = sides[2]
      sub(/^.*:/, "", l); sub(/[^0-9].*$/, "", l)
      sub(/^.*:/, "", r); sub(/[^0-9].*$/, "", r)
      if (l == "" || r == "") next
      if ((l in w) && !(r in w)) print r
      if ((r in w) && !(l in w)) print l
    }'
}

# stdin: lsof -nP -iTCP snapshot.  Print loopback LISTEN ports owned by
# steam*/wine*/CrossOver processes (COMMAND column is 9 chars in lsof).
listener_ports_from_lsof() {
  awk '
    /\(LISTEN\)/ && /127\.0\.0\.1:|\[::1\]:|localhost:/ {
      cmd = tolower($1)
      if (cmd !~ /steam|wine|crossover/) next
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^(127\.0\.0\.1|\[::1\]|localhost):[0-9]+$/) {
          p = $i
          sub(/^.*:/, "", p)
          print p
        }
      }
    }'
}

# stdin: raw "netstat -ano" output from Wine.  Keep loopback rows + table header.
filter_netstat_loopback() {
  awk '
    /^[[:space:]]*Active Connections/ { print; next }
    /^[[:space:]]*Proto[[:space:]]/ { print; next }
    /127\.0\.0\.1/ || /\[::1\]/ { print }
  '
}

# Run wine netstat -ano (stdout+stderr combined) in an optional timeout.
run_wine_netstat() {
  if [ "$WINE_OK" -ne 1 ]; then
    printf 'wine executable not found: %s\n' "$WINE"
    return 127
  fi
  if [ "$WINE_TIMEOUT" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout "$WINE_TIMEOUT" "$WINE" --bottle "$BOTTLE" --no-update cmd /c 'netstat -ano' 2>&1
    return $?
  fi
  "$WINE" --bottle "$BOTTLE" --no-update cmd /c 'netstat -ano' 2>&1
  return $?
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------
BOTTLE="${CX_BOTTLE:-}"
APP="${CROSSOVER_APP:-$HOME/Applications/CrossOver.app}"
BOTTLES="${CROSSOVER_BOTTLES_DIR:-$HOME/Library/Application Support/CrossOver/Bottles}"
LOGDIR=""
OUT=""
OUTDIR=""
PORT_OPT=""
PORT_SET=0
SAMPLES=6
INTERVAL=1
WINE_TIMEOUT=30
POSITIONAL=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h)
      usage; exit 0 ;;
    --bottle)
      [ "$#" -ge 2 ] || die_usage "--bottle requires a value"
      BOTTLE="$2"; shift 2 ;;
    --bottle=*)
      BOTTLE="${1#*=}"; shift ;;
    --app)
      [ "$#" -ge 2 ] || die_usage "--app requires a value"
      APP="$2"; shift 2 ;;
    --app=*)
      APP="${1#*=}"; shift ;;
    --bottles-dir)
      [ "$#" -ge 2 ] || die_usage "--bottles-dir requires a value"
      BOTTLES="$2"; shift 2 ;;
    --bottles-dir=*)
      BOTTLES="${1#*=}"; shift ;;
    --logdir)
      [ "$#" -ge 2 ] || die_usage "--logdir requires a value"
      LOGDIR="$2"; shift 2 ;;
    --logdir=*)
      LOGDIR="${1#*=}"; shift ;;
    --out)
      [ "$#" -ge 2 ] || die_usage "--out requires a value"
      OUT="$2"; shift 2 ;;
    --out=*)
      OUT="${1#*=}"; shift ;;
    --outdir)
      [ "$#" -ge 2 ] || die_usage "--outdir requires a value"
      OUTDIR="$2"; shift 2 ;;
    --outdir=*)
      OUTDIR="${1#*=}"; shift ;;
    --port)
      [ "$#" -ge 2 ] || die_usage "--port requires a value"
      PORT_OPT="${PORT_OPT:+$PORT_OPT,}$2"; PORT_SET=1; shift 2 ;;
    --port=*)
      PORT_OPT="${PORT_OPT:+$PORT_OPT,}${1#*=}"; PORT_SET=1; shift ;;
    --samples)
      [ "$#" -ge 2 ] || die_usage "--samples requires a value"
      SAMPLES="$2"; shift 2 ;;
    --samples=*)
      SAMPLES="${1#*=}"; shift ;;
    --interval)
      [ "$#" -ge 2 ] || die_usage "--interval requires a value"
      INTERVAL="$2"; shift 2 ;;
    --interval=*)
      INTERVAL="${1#*=}"; shift ;;
    --wine-timeout)
      [ "$#" -ge 2 ] || die_usage "--wine-timeout requires a value"
      WINE_TIMEOUT="$2"; shift 2 ;;
    --wine-timeout=*)
      WINE_TIMEOUT="${1#*=}"; shift ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        [ -z "$POSITIONAL" ] || die_usage "unexpected extra argument: $1"
        POSITIONAL="$1"; shift
      done ;;
    -*)
      die_usage "unknown option: $1" ;;
    *)
      [ -z "$POSITIONAL" ] || die_usage "unexpected extra argument: $1"
      POSITIONAL="$1"; shift ;;
  esac
done

# ---------------------------------------------------------------------------
# Validate / derive paths
# ---------------------------------------------------------------------------
if [ -z "$BOTTLE" ]; then
  die_usage "no bottle given; pass --bottle NAME or set CX_BOTTLE"
fi
case "$BOTTLE" in
  */*|.|..) die_usage "invalid bottle name: $BOTTLE" ;;
esac

is_uint "$SAMPLES" || die_usage "--samples expects a positive integer (got: $SAMPLES)"
[ "$SAMPLES" -ge 1 ] || die_usage "--samples must be >= 1"
case "$INTERVAL" in
  ''|.*|*.|*.*.*|*[!0-9.]*) die_usage "--interval expects a number of seconds (got: $INTERVAL)" ;;
esac
is_uint "$WINE_TIMEOUT" || die_usage "--wine-timeout expects a non-negative integer (got: $WINE_TIMEOUT)"

if [ "$PORT_SET" -eq 1 ]; then
  PORT_OPT="$(normalize_ports "$PORT_OPT")" || exit 2
  [ -n "$PORT_OPT" ] || die_usage "--port requires at least one port number"
fi

if [ -n "$OUT" ] && [ -n "$OUTDIR" ]; then
  die_usage "use either --out FILE or --outdir DIR, not both"
fi
if [ -n "$POSITIONAL" ]; then
  if [ -n "$OUT" ] || [ -n "$OUTDIR" ]; then
    die_usage "unexpected positional argument: $POSITIONAL (use --out or --outdir)"
  fi
  OUTDIR="$POSITIONAL"
fi
if [ -z "$OUT" ]; then
  [ -n "$OUTDIR" ] || OUTDIR="$PWD"
  OUT="$OUTDIR/baseline-netstat-lsof-v2.txt"
fi

if [ -d "$OUT" ]; then
  warn "--out points to a directory: $OUT"
  exit 1
fi
if ! mkdir -p "$(dirname "$OUT")" 2>/dev/null; then
  warn "cannot create output directory: $(dirname "$OUT")"
  exit 1
fi

if [ -z "$LOGDIR" ]; then
  _logs_x86="$BOTTLES/$BOTTLE/drive_c/Program Files (x86)/Steam/logs"
  _logs_plain="$BOTTLES/$BOTTLE/drive_c/Program Files/Steam/logs"
  if [ -d "$_logs_x86" ] || [ ! -d "$_logs_plain" ]; then
    LOGDIR="$_logs_x86"
  else
    LOGDIR="$_logs_plain"
  fi
fi

WINE="$APP/Contents/SharedSupport/CrossOver/bin/wine"
WINE_OK=1
if [ ! -x "$WINE" ]; then WINE_OK=0; fi
LSOF_BIN=""
if command -v lsof >/dev/null 2>&1; then LSOF_BIN="$(command -v lsof)"; fi
LSOF_OK=1
[ -n "$LSOF_BIN" ] || LSOF_OK=0

# Make --bottles-dir / --bottle actually select the bottle for the wine child.
export CX_BOTTLE="$BOTTLE"
export CX_BOTTLE_PATH="$BOTTLES"

# ---------------------------------------------------------------------------
# Port auto-detection
# ---------------------------------------------------------------------------
LSOF_SNAPSHOT=""
if [ "$LSOF_OK" -eq 1 ]; then
  LSOF_SNAPSHOT="$(lsof -nP -iTCP 2>/dev/null)"
fi

LOG_PORTS=""
LOGS_FOUND=0
for _f in "$LOGDIR/transport_client.txt" "$LOGDIR/transport_steamui.txt"; do
  if [ -f "$_f" ]; then
    LOGS_FOUND=1
    _p="$(latest_log_port "$_f")"
    if [ -n "$_p" ]; then
      LOG_PORTS="${LOG_PORTS:+$LOG_PORTS,}$_p"
    fi
  fi
done
LOG_PORTS="$(csv_sorted_unique "$LOG_PORTS")"

CANDIDATES=""
DETECT_SOURCE=""
DETECT_NOTE=""
if [ "$LOGS_FOUND" -eq 0 ]; then
  DETECT_NOTE="no transport logs found under: $LOGDIR"
fi

if [ "$PORT_SET" -eq 1 ]; then
  CANDIDATES="$PORT_OPT"
  DETECT_SOURCE="--port override (detection skipped)"
else
  LISTENERS=""
  if [ "$LSOF_OK" -eq 1 ]; then
    LISTENERS="$(printf '%s\n' "$LSOF_SNAPSHOT" | listener_ports_from_lsof | tr '\n' ',' | sed 's/,$//')"
    LISTENERS="$(csv_sorted_unique "$LISTENERS")"
  fi

  if [ -n "$LOG_PORTS" ]; then
    PEERS=""
    if [ "$LSOF_OK" -eq 1 ]; then
      PEERS="$(printf '%s\n' "$LSOF_SNAPSHOT" | resolve_peers_from_lsof "$LOG_PORTS" | tr '\n' ',' | sed 's/,$//')"
      PEERS="$(csv_sorted_unique "$PEERS")"
    fi
    if [ -n "$PEERS" ]; then
      CANDIDATES="$(csv_sorted_unique "$LOG_PORTS,$PEERS")"
      DETECT_SOURCE="auto: log source port(s) $LOG_PORTS -> lsof listener peer port(s) $PEERS"
    else
      CANDIDATES="$(csv_sorted_unique "$LOG_PORTS,$LISTENERS")"
      if [ -n "$LISTENERS" ]; then
        DETECT_SOURCE="auto: log source port(s) $LOG_PORTS; no active lsof peer; steam/wine loopback LISTEN port(s) $LISTENERS"
      else
        DETECT_SOURCE="auto: log source port(s) $LOG_PORTS only (no lsof peer or listener found)"
      fi
    fi
  else
    CANDIDATES="$LISTENERS"
    if [ -n "$LISTENERS" ]; then
      DETECT_SOURCE="auto: steam/wine loopback LISTEN port(s) $LISTENERS (from lsof)"
    else
      DETECT_SOURCE="auto: no candidate port found"
    fi
  fi

  # A stale log can name a port that has no connection right now.  Rather than
  # writing an empty (useless) selection, fall back to ALL loopback rows.
  if [ -n "$CANDIDATES" ] && [ "$LSOF_OK" -eq 1 ]; then
    _matched="$(printf '%s\n' "$LSOF_SNAPSHOT" | filter_host_lsof "$CANDIDATES" | awk 'NF { n++ } END { print n + 0 }')"
    if [ "$_matched" -eq 0 ]; then
      DETECT_NOTE="${DETECT_NOTE:+$DETECT_NOTE; }auto candidate port(s) $CANDIDATES matched no current ESTABLISHED loopback row; falling back to ALL loopback"
      CANDIDATES=""
      DETECT_SOURCE="auto candidates discarded (no matching ESTABLISHED row); all loopback selected"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Header + status
# ---------------------------------------------------------------------------
printf '%s: bottle=%s\n' "$PROG" "$BOTTLE"
printf '%s: app=%s\n' "$PROG" "$APP"
printf '%s: bottles-dir=%s\n' "$PROG" "$BOTTLES"
printf '%s: logdir=%s%s\n' "$PROG" "$LOGDIR" "$([ -d "$LOGDIR" ] && printf '' || printf ' (missing)')"
if [ -n "$CANDIDATES" ]; then
  printf '%s: selected loopback port(s): %s\n' "$PROG" "$CANDIDATES"
else
  printf '%s: selected loopback port(s): none (collecting ALL loopback ESTABLISHED rows)\n' "$PROG"
fi
printf '%s: detection: %s\n' "$PROG" "$DETECT_SOURCE"
[ -z "$DETECT_NOTE" ] || printf '%s: note: %s\n' "$PROG" "$DETECT_NOTE"
printf '%s: output=%s samples=%s interval=%ss\n' "$PROG" "$OUT" "$SAMPLES" "$INTERVAL"

if ! : > "$OUT" 2>/dev/null; then
  warn "cannot write output file: $OUT"
  exit 1
fi

{
  echo "# collect-baseline v2"
  echo "# bottle: $BOTTLE"
  echo "# app: $APP"
  echo "# bottles-dir: $BOTTLES"
  echo "# logdir: $LOGDIR"
  echo "# started: $(date '+%Y-%m-%dT%H:%M:%S%z')"
  echo "# samples: $SAMPLES  interval: ${INTERVAL}s"
  if [ -n "$CANDIDATES" ]; then
    echo "# selected loopback port(s): $CANDIDATES"
  else
    echo "# selected loopback port(s): none (all loopback)"
  fi
  echo "# detection: $DETECT_SOURCE"
  [ -z "$DETECT_NOTE" ] || echo "# note: $DETECT_NOTE"
  echo
} >> "$OUT"

# ---------------------------------------------------------------------------
# Sampling loop
# ---------------------------------------------------------------------------
FAILED=0

for i in $(seq 1 "$SAMPLES"); do
  ts="$(date '+%H:%M:%S')"
  if [ -n "$CANDIDATES" ]; then
    printf '===== sample %s @ %s =====\n--- host lsof: loopback ESTABLISHED, selected port(s): %s ---\n' "$i" "$ts" "$CANDIDATES" >> "$OUT"
  else
    printf '===== sample %s @ %s =====\n--- host lsof: all loopback ESTABLISHED (no port filter) ---\n' "$i" "$ts" >> "$OUT"
  fi
  printf '%s: sample %s/%s @ %s\n' "$PROG" "$i" "$SAMPLES" "$ts"

  # --- host lsof ---
  if [ "$LSOF_OK" -eq 1 ]; then
    _raw="$(lsof -nP -iTCP 2>/dev/null)"
    _rc=$?
    if [ "$_rc" -ne 0 ] && [ -z "$_raw" ]; then
      printf '[lsof failed: rc=%s]\n' "$_rc" >> "$OUT"
      FAILED=1
    else
      _filtered="$(printf '%s\n' "$_raw" | filter_host_lsof "$CANDIDATES")"
      if [ -n "$_filtered" ]; then
        printf '%s\n' "$_filtered" >> "$OUT"
      else
        echo "(no matching loopback ESTABLISHED rows)" >> "$OUT"
      fi
    fi
  else
    echo "[lsof unavailable: lsof not found on PATH]" >> "$OUT"
    FAILED=1
  fi

  # --- wine netstat -ano ---
  printf -- '--- wine netstat -ano @ %s ---\n' "$(date '+%H:%M:%S')" >> "$OUT"
  if [ "$WINE_OK" -eq 1 ]; then
    _wn="$(run_wine_netstat)"
    _wrc=$?
    if [ "$_wrc" -eq 0 ]; then
      _loop="$(printf '%s\n' "$_wn" | filter_netstat_loopback)"
      if [ -n "$_loop" ]; then
        printf '%s\n' "$_loop" >> "$OUT"
      else
        echo "(wine netstat returned no loopback rows)" >> "$OUT"
      fi
    else
      if [ "$_wrc" -eq 124 ] || [ "$_wrc" -eq 142 ]; then
        printf '[wine netstat failed: rc=%s (timed out after %ss)]\n' "$_wrc" "$WINE_TIMEOUT" >> "$OUT"
      else
        printf '[wine netstat failed: rc=%s]\n' "$_wrc" >> "$OUT"
      fi
      printf '%s\n' "$_wn" | sed -n '1,8p' | sed 's/^/[wine] /' >> "$OUT"
      FAILED=1
    fi
  else
    printf '[wine unavailable: %s]\n' "$WINE" >> "$OUT"
    FAILED=1
  fi

  if [ "$i" -lt "$SAMPLES" ]; then
    sleep "$INTERVAL"
  fi
done

printf '%s: wrote %s sample(s) to %s\n' "$PROG" "$SAMPLES" "$OUT"
if [ "$FAILED" -ne 0 ]; then
  warn "completed with runtime failures (see markers in $OUT); exit 1"
  exit 1
fi
exit 0
