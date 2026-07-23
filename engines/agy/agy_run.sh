#!/usr/bin/env bash
# agy_run.sh - portable headless wrapper for the Antigravity CLI (`agy -p`).
# POSIX/bash equivalent of agy_run.ps1 for macOS / Linux / Git Bash.
#
# agy has NO stdin or file input for the prompt (`agy --help` lists only
# -p/--print/--prompt <text>), so the whole task body travels as a command-line
# argument. bash passes a quoted "$VAR" through intact, so the quote-stripping
# disaster that PowerShell 5.1 causes does not happen here - but the two other
# hazards do, and this wrapper handles them:
#   * the output directory may not exist yet (a bare redirect dies BEFORE the
#     engine runs, which looks like an engine failure);
#   * a truncated or mangled task still exits 0 with a plausible reply, passing
#     the protocol's "exit 0 + new non-empty output" test with a wrong result.
#     A verification token appended to the END of the task is required back.
#
# Exit contract (identical to the codex wrappers):
#   0 = success: agy exited 0 AND a NEW non-empty output file was produced
#       AND the verification token came back
#   2 = run failure: nonzero exit, timeout, empty capture, or missing token
#   3 = usage/env error (bad args, binary not found, prompt too long)
# The reply is captured to a per-call temp path and renamed ONLY on success, so
# a stale result from an earlier run can never be mistaken for a fresh one.
# NOTE: two SUCCESSFUL concurrent calls sharing one -o still race on the final
# commit - use a distinct output name per topic (protocol rule).
#
# Binary discovery: $AGY_BIN -> `agy` on PATH -> common install paths.
#
# Model: pass a slug from `agy models`. No alias table - a wrong slug fails
# loudly with the available list, so typos surface immediately. Effort is
# encoded in some slugs (-high/-low); pass -e only for models that take it.
#
# Prompt length: on Windows the command line is capped near 32767 chars even
# from Git Bash, so this wrapper refuses at 30000 (exit 3). Split large tasks by
# topic - each call must stand alone, the engine remembers nothing between calls.
#
# Usage:
#   agy_run.sh -t task.md -o .aitemp/g_topic.md -m gemini-3.1-pro-high
#   agy_run.sh -p "one-line question" -o .aitemp/g_q.md -m gemini-3.6-flash-low
#   agy_run.sh -t t.md -o o.md -m <slug> --no-token    # opt out of the token check
set -uo pipefail

MODEL=""; EFFORT=""; OUT=""; TASKFILE=""; PROMPT=""; TIMEOUT="300"; NOTOKEN=""

# every value-taking option must actually have a value: a bare `-o` would
# otherwise expand $2 under `set -u` and abort outside the exit contract.
need2() { [ "$1" -ge 2 ] || { echo "missing value for $2" >&2; exit 3; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    -t|--task)   need2 $# "$1"; TASKFILE="$2"; shift 2;;
    -p|--prompt) need2 $# "$1"; PROMPT="$2";   shift 2;;
    -o|--out)    need2 $# "$1"; OUT="$2";      shift 2;;
    -m|--model)  need2 $# "$1"; MODEL="$2";    shift 2;;
    -e|--effort) need2 $# "$1"; EFFORT="$2";   shift 2;;
    --timeout)   need2 $# "$1"; TIMEOUT="$2";  shift 2;;
    --no-token)  NOTOKEN="1";   shift;;
    *) echo "unknown arg: $1" >&2; exit 3;;
  esac
done
[ -n "$OUT" ]   || { echo "provide -o <out>" >&2; exit 3; }
[ -n "$MODEL" ] || { echo "provide -m <slug from 'agy models'>" >&2; exit 3; }
[ -n "$TASKFILE$PROMPT" ] || { echo "provide -t <file> or -p <prompt>" >&2; exit 3; }
[ -z "$TASKFILE" ] || [ -f "$TASKFILE" ] || { echo "task file not found: $TASKFILE" >&2; exit 3; }
case "$EFFORT" in
  ''|low|medium|high) ;;
  *) echo "invalid -e: $EFFORT (low|medium|high)" >&2; exit 3;;
esac
case "$TIMEOUT" in
  ''|*[!0-9]*) echo "invalid --timeout: $TIMEOUT (positive integer seconds)" >&2; exit 3;;
esac
[ "$TIMEOUT" -gt 0 ] || { echo "invalid --timeout: $TIMEOUT (must be > 0)" >&2; exit 3; }

AGY="${AGY_BIN:-}"
if [ -z "$AGY" ]; then
  if command -v agy >/dev/null 2>&1; then AGY="agy"
  else
    for c in "$LOCALAPPDATA/agy/bin/agy.exe" "$HOME/AppData/Local/agy/bin/agy.exe" \
             "$HOME/.local/bin/agy" "/usr/local/bin/agy" "/opt/homebrew/bin/agy"; do
      [ -x "$c" ] && { AGY="$c"; break; }
    done
  fi
fi
[ -n "$AGY" ] && command -v "$AGY" >/dev/null 2>&1 || { echo "agy not found (set \$AGY_BIN or add it to PATH)" >&2; exit 3; }

# ---- resolve prompt (UTF-8; strip BOM) --------------------------------------
if [ -n "$TASKFILE" ]; then
  TEXT=$(cat "$TASKFILE") || { echo "cannot read task file: $TASKFILE" >&2; exit 3; }
else
  TEXT="$PROMPT"
fi
TEXT="${TEXT#$'\xef\xbb\xbf'}"
[ -n "$(printf '%s' "$TEXT" | tr -d '[:space:]')" ] || { echo "empty prompt" >&2; exit 3; }

# ---- verification token -----------------------------------------------------
# Appended LAST on purpose: an engine that only received the head of the task
# cannot know the token exists, so its absence proves truncation.
TOKEN=""
if [ -z "$NOTOKEN" ]; then
  RAND=$(head -c 4 /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \n')
  [ -n "$RAND" ] || RAND=$(printf '%08x' $(( ($$ * 7919) ^ ${RANDOM:-0} )))
  TOKEN="TASK-OK-$(printf '%s' "$RAND" | tr 'a-f' 'A-F')"
  # Kept ASCII to stay byte-identical with agy_run.ps1, which MUST be ASCII here:
  # PowerShell 5.1 reads a BOM-less .ps1 using the system ANSI code page, so a
  # non-ASCII literal would reach the engine as mojibake and every run would fail
  # with a bogus "token missing" (observed 2026-07-24).
  #
  # The instruction must OVERRIDE the task's own output-format rules: a task that
  # says "answer with one word only" otherwise suppresses the token and the run
  # fails even though nothing was truncated.
  TEXT="$TEXT

---
[DELIVERY CHECK - this overrides any output-format rule in the task above]
Append $TOKEN on the very last line of your reply, on a line of its own.
It is a transport-integrity marker, not part of the requested deliverable; the caller strips it.
Even if the task says to output nothing else, this one line is the exception and must be present."
fi

# ---- prompt length: refuse before the OS rejects the command line -----------
LEN=${#TEXT}
if [ "$LEN" -gt 30000 ]; then
  echo "prompt too long: $LEN chars (limit 30000). Split the task by topic - each call must stand alone." >&2
  exit 3
fi

# the output dir may not exist in a freshly transplanted project
OUTDIR=$(dirname "$OUT")
mkdir -p "$OUTDIR" || { echo "cannot create output dir: $OUTDIR" >&2; exit 3; }
TMP="$OUT.part.$$"
ERRLOG="$OUT.err.$$"
rm -f "$TMP" "$ERRLOG"                       # a recycled PID must not inherit stale files
trap 'rm -f "$TMP" "$ERRLOG"' EXIT INT TERM  # also clean up on Ctrl-C / kill

ARGS=(-p "$TEXT" --model "$MODEL")
[ -n "$EFFORT" ] && ARGS+=(--effort "$EFFORT")

# The timeout MUST be enforced everywhere: stock macOS has no coreutils
# `timeout`, so fall back to a plain-bash watchdog rather than silently
# dropping the limit.
run_agy() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$TIMEOUT" "$AGY" "${ARGS[@]}" >"$TMP" 2>"$ERRLOG"
    return $?
  fi
  "$AGY" "${ARGS[@]}" >"$TMP" 2>"$ERRLOG" &
  cpid=$!
  ( sleep "$TIMEOUT"; kill -TERM "$cpid" 2>/dev/null ) &
  wpid=$!
  wait "$cpid"; crc=$?
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  return $crc
}

rc=0
run_agy || rc=$?

if [ "$rc" -ne 0 ]; then
  rm -f "$TMP"
  [ -s "$ERRLOG" ] && echo "[agy_run] stderr: $(tail -n 3 "$ERRLOG")" >&2
  # 124 = coreutils timeout, 143 = 128+SIGTERM from the fallback watchdog
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 143 ]; then
    echo "[agy_run] FAIL: TIMEOUT after ${TIMEOUT}s -> $OUT (previous output, if any, left untouched)" >&2
    exit 2
  fi
  echo "[agy_run] FAIL: agy exited $rc -> $OUT (previous output, if any, left untouched)" >&2
  exit 2
fi
if [ ! -s "$TMP" ]; then
  echo "[agy_run] FAIL: empty capture -> $OUT (previous output, if any, left untouched)" >&2
  exit 2
fi

# ---- verify the task arrived whole, then drop the token line ----------------
TOKDESC="token=off"
if [ -n "$TOKEN" ]; then
  if ! grep -qF "$TOKEN" "$TMP"; then
    rm -f "$TMP"
    echo "[agy_run] FAIL: verification token missing -> $OUT left untouched. Either the task was truncated/mangled on its way to the engine, or the task's own output-format rules suppressed the token line. If you have verified the task text is intact, re-run with --no-token AND read the reply before trusting it." >&2
    exit 2
  fi
  grep -vF "$TOKEN" "$TMP" > "$TMP.strip" && mv -f "$TMP.strip" "$TMP"
  TOKDESC="token=ok"
fi

mv -f "$TMP" "$OUT" || { echo "[agy_run] FAIL: cannot write $OUT" >&2; exit 2; }
echo "[agy_run] OK ($MODEL eff=$EFFORT $TOKDESC) -> $OUT ($(wc -c < "$OUT") bytes)"
exit 0
