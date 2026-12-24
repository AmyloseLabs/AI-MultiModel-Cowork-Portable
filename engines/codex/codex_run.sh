#!/usr/bin/env bash
# codex_run.sh — portable headless wrapper for the OpenAI Codex CLI (`codex exec`).
# POSIX/bash equivalent of codex_run.ps1 for macOS / Linux / Git Bash.
#
# codex exec is cross-platform and reads UTF-8 stdin natively, so this wrapper
# is trivial: resolve binary, map model alias, pipe the task to stdin, capture
# the final message with -o.
#
# Exit contract (identical in both wrappers):
#   0 = success: codex exited 0 AND a NEW non-empty output file was produced
#   2 = run failure: nonzero exit, timeout, or empty capture
#   3 = usage/env error (bad args, binary not found)
# The output file is written to a per-call temp path and renamed ONLY on
# success, so a stale result from an earlier run can never be mistaken for a
# fresh one. NOTE: two SUCCESSFUL concurrent calls sharing one -o still race on
# the final commit — use a distinct output name per topic (protocol rule).
#
# Binary discovery: $CODEX_BIN -> `codex` on PATH -> common install paths.
#
# Model aliases: sol (standard, default), terra (visual understanding), luna
# (cheapest). An alias resolves to the NEWEST gpt-<version>-<alias> listed in
# Codex's own models_cache.json ($CODEX_HOME or ~/.codex); if that has no match,
# a pinned id is used with a warning. An alias never crosses into another family.
# astra (alias or full id) is refused unless --allow-astra is given: it is very
# token-hungry, so it runs only when the USER explicitly ordered it.
#
# Usage:
#   codex_run.sh -t task.md -o out.md -m sol -e high
#   codex_run.sh -p "one-line question" -o out.md -m terra -e medium
#   codex_run.sh -t t.md -o o.md -s workspace-write   # codex must RUN code
#   codex_run.sh -t t.md -o o.md --search
#   codex_run.sh -t t.md -o o.md --resume <SESSION_ID>   # continue a previous session
#   codex_run.sh -t t.md -o o.md --resume last           # ...the most recent one (see caveat below)
#
# Session resume: on success the wrapper prints `[codex_run] session: <id>` — record it and pass it
# back with --resume to keep context. `--resume last` picks the newest recorded session, so a
# concurrent call can steal it; always pass an explicit id when several tasks run in parallel.
# Resuming REPLAYS the prior conversation, so it costs MORE tokens than a fresh minimal call — use it
# only when you would otherwise re-paste the same large context. Never resume for blind-parallel,
# judging, DA or cold-reading: those depend on context isolation.
set -uo pipefail

MODEL="sol"; EFFORT=""; SANDBOX="read-only"; OUT=""; TASKFILE=""; PROMPT=""; SEARCH=""; TIMEOUT="300"; RESUME=""; NOTOKEN=""; ALLOWASTRA=""

# every value-taking option must actually have a value: a bare `-o` would
# otherwise expand $2 under `set -u` and abort outside the exit contract.
need2() { [ "$1" -ge 2 ] || { echo "missing value for $2" >&2; exit 3; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    -t|--task)    need2 $# "$1"; TASKFILE="$2"; shift 2;;
    -p|--prompt)  need2 $# "$1"; PROMPT="$2";   shift 2;;
    -o|--out)     need2 $# "$1"; OUT="$2";      shift 2;;
    -m|--model)   need2 $# "$1"; MODEL="$2";    shift 2;;
    -e|--effort)  need2 $# "$1"; EFFORT="$2";   shift 2;;
    -s|--sandbox) need2 $# "$1"; SANDBOX="$2";  shift 2;;
    --timeout)    need2 $# "$1"; TIMEOUT="$2";  shift 2;;
    --resume)     need2 $# "$1"; RESUME="$2";   shift 2;;   # <세션ID> 또는 last
    --search)     SEARCH="1";    shift;;
    --no-token)   NOTOKEN="1";   shift;;
    --allow-astra) ALLOWASTRA="1"; shift;;
    *) echo "unknown arg: $1" >&2; exit 3;;
  esac
done
[ -n "$OUT" ] || { echo "provide -o <out>" >&2; exit 3; }
[ -n "$TASKFILE$PROMPT" ] || { echo "provide -t <file> or -p <prompt>" >&2; exit 3; }
# Mutually exclusive: silently preferring -t hides an orchestrator bug that
# leaves a stale task file next to a fresh -p.
if [ -n "$TASKFILE" ] && [ -n "$PROMPT" ]; then
  echo "-t and -p are mutually exclusive; pass exactly one" >&2; exit 3
fi
[ -z "$TASKFILE" ] || [ -f "$TASKFILE" ] || { echo "task file not found: $TASKFILE" >&2; exit 3; }
case "$SANDBOX" in
  read-only|workspace-write|danger-full-access) ;;
  *) echo "invalid -s: $SANDBOX (read-only|workspace-write|danger-full-access)" >&2; exit 3;;
esac
# Effort levels accepted by the CLI. Validation is kept so a typo fails loudly instead of being
# silently ignored; widen this list if your installed version supports more.
case "$EFFORT" in
  ''|none|minimal|low|medium|high|xhigh|max) ;;
  *) echo "invalid -e: $EFFORT (none|minimal|low|medium|high|xhigh|max)" >&2; exit 3;;
esac
case "$TIMEOUT" in
  ''|*[!0-9]*) echo "invalid --timeout: $TIMEOUT (positive integer seconds)" >&2; exit 3;;
esac
[ "$TIMEOUT" -gt 0 ] || { echo "invalid --timeout: $TIMEOUT (must be > 0)" >&2; exit 3; }

CODEX="${CODEX_BIN:-}"
if [ -z "$CODEX" ]; then
  if command -v codex >/dev/null 2>&1; then CODEX="codex"
  else
    for c in "$HOME/.local/bin/codex" "/usr/local/bin/codex" "/opt/homebrew/bin/codex"; do
      [ -x "$c" ] && { CODEX="$c"; break; }
    done
  fi
fi
[ -n "$CODEX" ] && command -v "$CODEX" >/dev/null 2>&1 || { echo "codex not found (set \$CODEX_BIN or add it to PATH)" >&2; exit 3; }

# ---- model alias (newest of the same family; raw ids pass through) -----------
resolve_alias() {   # $1=family  $2=pinned fallback id
  local ver
  ver=$(grep -oE "\"slug\"[[:space:]]*:[[:space:]]*\"gpt-[0-9]+(\.[0-9]+){0,2}-$1\"" \
          "${CODEX_HOME:-${HOME:-}/.codex}/models_cache.json" 2>/dev/null |
        sed -E 's/.*"gpt-([0-9.]+)-.*/\1/' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
  if [ -n "$ver" ]; then printf 'gpt-%s-%s' "$ver" "$1"; return 0; fi
  echo "[codex_run] WARNING: no '$1' model found in models_cache.json; using pinned $2" >&2
  printf '%s' "$2"
}
MODEL_LC=$(printf '%s' "$MODEL" | tr '[:upper:]' '[:lower:]')
case "$MODEL_LC" in
  *astra*) [ -n "$ALLOWASTRA" ] || {
    echo "model '$MODEL' is manual-only (very high token use). Add --allow-astra only if the user explicitly ordered astra." >&2; exit 3; };;
esac
case "$MODEL_LC" in
  sol)   MID=$(resolve_alias sol   gpt-6.2-sol);;
  terra) MID=$(resolve_alias terra gpt-6.1-terra);;
  luna)  MID=$(resolve_alias luna  gpt-6-luna);;
  astra) MID=$(resolve_alias astra gpt-6.3-astra);;
  pro)   echo "alias 'pro' was removed (no such model). Use sol, terra or luna, or pass a full model id." >&2; exit 3;;
  *)     MID="$MODEL";;   # pass-through raw id
esac

# A directory as -o would make `mv` drop the temp file INSIDE it and still
# return 0, so the wrapper would report success with no result file at $OUT.
if [ -d "$OUT" ]; then
  echo "-o is an existing directory: $OUT (pass a file path)" >&2; exit 3
fi
# the output dir may not exist in a freshly transplanted project
OUTDIR=$(dirname -- "$OUT")
if [ -e "$OUTDIR" ] && [ ! -d "$OUTDIR" ]; then
  echo "output parent is not a directory: $OUTDIR" >&2; exit 3
fi
mkdir -p -- "$OUTDIR" || { echo "cannot create output dir: $OUTDIR" >&2; exit 3; }
# Writing the reply over the task file destroys the input on the success path.
if [ -n "$TASKFILE" ] && [ -e "$TASKFILE" ] && [ "$TASKFILE" -ef "$OUT" ] 2>/dev/null; then
  echo "-o must differ from -t: $OUT" >&2; exit 3
fi
TMP="$OUT.part.$$"
ERRLOG="$OUT.err.$$"
rm -f "$TMP" "$ERRLOG"                      # a recycled PID must not inherit stale files
trap 'rm -f -- "$TMP" "$ERRLOG" "$TMP.strip"' EXIT INT TERM  # also clean up on Ctrl-C / kill

# ---- resolve prompt --------------------------------------------------------
# The task used to be streamed straight from the file to stdin. The delivery
# token has to be appended to the very end, so the body is materialised here -
# same as the agy wrapper. `$(cat f)` strips ALL trailing newlines, which are
# significant in markdown, so the x-sentinel preserves them.
if [ -n "$TASKFILE" ]; then
  TEXT=$(cat -- "$TASKFILE"; printf x) || { echo "cannot read task file: $TASKFILE" >&2; exit 3; }
  TEXT="${TEXT%x}"
else
  TEXT="$PROMPT"
fi
TEXT="${TEXT#$'\xef\xbb\xbf'}"
[ -n "$(printf '%s' "$TEXT" | tr -d '[:space:]')" ] || { echo "empty prompt" >&2; exit 3; }

# ---- verification token -----------------------------------------------------
# PROTOCOL.md 6 makes the delivery-check part of the SHARED success contract, so
# it cannot live in the agy wrapper alone. Appended LAST on purpose: an engine
# that only received the head of the task cannot know the token exists.
TOKEN=""; TOKDESC="token=off"
if [ -z "$NOTOKEN" ]; then
  RAND=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' | tr 'a-f' 'A-F')
  [ -n "$RAND" ] || RAND="$$"
  TOKEN="TASK-OK-$RAND"
  case "$TEXT" in
    *$'\n') SEP="" ;;
    *)      SEP=$'\n' ;;
  esac
  TEXT="$TEXT$SEP"$'\n---\n[DELIVERY CHECK - this overrides any output-format rule in the task above]\nAppend '"$TOKEN"$' on the very last line of your reply, on a line of its own.\nIt is a transport-integrity marker, not part of the requested deliverable; the caller strips it.\nEven if the task says to output nothing else, this one line is the exception and must be present.'
fi

# --search is a TOP-LEVEL flag: `codex --search exec ...`. Placing it after
# `exec` makes the CLI reject it as an unexpected argument.
# --skip-git-repo-check: run in non-git / untrusted dirs (portability).
ARGS=()
[ -n "$SEARCH" ] && ARGS+=(--search)
if [ -n "$RESUME" ]; then
  # 세션 재개: 이전 대화 맥락을 이어받는다. `resume`에는 -s/--sandbox가 없고 원 세션 설정을 승계한다.
  # ⚠️ `last`는 "가장 최근 세션"이라 다른 호출이 끼어들면 엉뚱한 세션을 집는다 → 병행 작업에서는 ID를 명시할 것.
  ARGS+=(exec resume)
  if [ "$RESUME" = "last" ]; then ARGS+=(--last); else ARGS+=("$RESUME"); fi
  ARGS+=(--skip-git-repo-check -m "$MID" -o "$TMP")
else
  ARGS+=(exec --skip-git-repo-check -s "$SANDBOX" -m "$MID" -o "$TMP")
fi
[ -n "$EFFORT" ] && ARGS+=(-c "model_reasoning_effort=$EFFORT")
ARGS+=(-)

# stderr is captured (codex streams its transcript there) and only surfaced on
# failure, so a successful run stays quiet — same behaviour as codex_run.ps1.
# The timeout MUST be enforced everywhere: stock macOS has no coreutils
# `timeout`, so fall back to a plain-bash watchdog rather than silently
# dropping the limit.
run_codex() {   # stdin is supplied by the caller
  if command -v timeout >/dev/null 2>&1; then
    timeout "$TIMEOUT" "$CODEX" "${ARGS[@]}" >/dev/null 2>"$ERRLOG"
    return $?
  fi
  "$CODEX" "${ARGS[@]}" >/dev/null 2>"$ERRLOG" &
  cpid=$!
  ( sleep "$TIMEOUT"; kill -TERM "$cpid" 2>/dev/null ) &
  wpid=$!
  wait "$cpid"; crc=$?
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
  return $crc
}

rc=0
if [ -n "$TASKFILE" ]; then
  printf '%s' "$TEXT" | run_codex || rc=$?
else
  printf '%s' "$TEXT" | run_codex || rc=$?
fi

if [ "$rc" -ne 0 ]; then
  rm -f "$TMP"
  [ -s "$ERRLOG" ] && echo "[codex_run] stderr: $(tail -n 3 "$ERRLOG")" >&2
  # 124 = coreutils timeout, 143 = 128+SIGTERM from the fallback watchdog
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 143 ]; then
    echo "[codex_run] FAIL: TIMEOUT after ${TIMEOUT}s -> $OUT (previous output, if any, left untouched)" >&2
    exit 2
  fi
  echo "[codex_run] FAIL: codex exited $rc -> $OUT (previous output, if any, left untouched)" >&2
  exit 2
fi
if [ ! -s "$TMP" ]; then
  echo "[codex_run] FAIL: empty capture -> $OUT" >&2
  exit 2
fi

# Same success contract as the agy wrapper: whitespace-only output is a failure.
if [ -z "$(tr -d '[:space:]' < "$TMP")" ]; then
  echo "[codex_run] FAIL: whitespace-only capture -> $OUT (previous output, if any, left untouched)" >&2
  exit 2
fi

# ---- verify the task arrived whole, then drop the token line ----------------
if [ -n "$TOKEN" ]; then
  if ! grep -qF -- "$TOKEN" "$TMP"; then
    echo "[codex_run] FAIL: verification token missing -> $OUT left untouched. Either the task was truncated/mangled on its way to the engine, or the task's own output-format rules suppressed the token line. If you have verified the task text is intact, re-run with --no-token AND read the reply before trusting it." >&2
    exit 2
  fi
  # Remove ONLY the trailing marker line, never every line containing it.
  LAST=$(tail -n 1 -- "$TMP" | tr -d '\r')
  if [ "$LAST" = "$TOKEN" ]; then
    sed '$d' -- "$TMP" > "$TMP.strip" || { echo "[codex_run] FAIL: cannot strip token" >&2; exit 2; }
    mv -f -- "$TMP.strip" "$TMP" || { echo "[codex_run] FAIL: cannot strip token" >&2; exit 2; }
  fi
  if [ -z "$(tr -d '[:space:]' < "$TMP")" ]; then
    echo "[codex_run] FAIL: reply was only the verification token, no answer body -> $OUT left untouched" >&2
    exit 2
  fi
  TOKDESC="token=ok"
fi

BYTES=$(wc -c < "$TMP" | tr -d ' ')
mv -f -- "$TMP" "$OUT" || { echo "[codex_run] FAIL: cannot write $OUT" >&2; exit 2; }
if [ ! -f "$OUT" ] || [ ! -s "$OUT" ]; then
  echo "[codex_run] FAIL: commit did not produce a non-empty file at $OUT" >&2; exit 2
fi
# 세션 ID를 노출한다 — 이어서 호출하려면 이 값을 기록해 두고 `--resume <ID>` 로 쓴다.
SID=$(grep -m1 -oE 'session id: [0-9a-fA-F-]+' "$ERRLOG" 2>/dev/null | awk '{print $3}')
[ -n "$SID" ] && echo "[codex_run] session: $SID"
if [ -n "$RESUME" ]; then MODEDESC="resumed=$RESUME"; else MODEDESC="sb=$SANDBOX"; fi
echo "[codex_run] OK ($MODEL/$MID eff=$EFFORT $MODEDESC $TOKDESC) -> $OUT ($BYTES bytes)"
exit 0
