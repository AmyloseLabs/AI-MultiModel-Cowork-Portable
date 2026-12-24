#!/usr/bin/env bash
# POSIX-side stand-in for agy / codex. Mirrors tests/fake/FakeEngine.cs.
#
#   FAKE_DUMP   directory for argv.txt / stdin.txt
#   FAKE_MODE   echo | tokenonly | empty | whitespace | fail | noout
#   FAKE_EXIT   exit code when FAKE_MODE=fail (default 1)
set -u

dump="${FAKE_DUMP:-}"
mode="${FAKE_MODE:-echo}"

if [ -n "$dump" ]; then
  mkdir -p "$dump"
  : > "$dump/argv.txt"
  for a in "$@"; do
    printf '%s\n' "$a" | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g' >> "$dump/argv.txt"
  done
fi

# Shape is decided from argv FIRST. Reading stdin unconditionally would block
# forever for the agy shape, which passes the prompt in -p and never closes the
# pipe - the wrapper would then hit its own timeout instead of the test's.
prompt=""; outfile=""; has_p=""
prev=""
for a in "$@"; do
  case "$prev" in
    -p) prompt="$a"; has_p="1" ;;
    -o) outfile="$a" ;;
  esac
  prev="$a"
done

stdin=""
if [ -z "$has_p" ] && [ ! -t 0 ]; then stdin="$(cat)"; prompt="$stdin"; fi
[ -n "$dump" ] && printf '%s' "$stdin" > "$dump/stdin.txt"

case "$mode" in
  fail) printf 'fake-engine: deliberate failure\n' >&2; exit "${FAKE_EXIT:-1}" ;;
  noout) exit 0 ;;
esac

token="$(printf '%s' "$prompt" | grep -oE 'TASK-OK-[0-9a-fA-F]+' | head -n 1 || true)"

case "$mode" in
  tokenonly) reply="${token:-}" ;;
  empty)     reply="" ;;
  whitespace) reply="   " ;;
  *)         reply="REPLY-OK"; [ -n "$token" ] && reply="$reply
$token" ;;
esac

if [ -n "$outfile" ]; then printf '%s\n' "$reply" > "$outfile"
else printf '%s\n' "$reply"; fi
exit 0
