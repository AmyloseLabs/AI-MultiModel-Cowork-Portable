#!/usr/bin/env bash
# detect.sh — 협업 엔진 설치 상태 탐지 (POSIX / macOS / Linux / Git Bash)
#
# 무엇을 하나
#   codex / agy / claude 를 찾아 상태를 판정하고 JSON을 stdout에 출력하며 상태 파일에 기록한다.
#
# 상태 등급
#   absent : 실행 파일을 못 찾음
#   found  : 파일은 있으나 버전 조회 실패(실행 불가·권한 거부·손상 shim 등)
#   ready  : 버전 조회 성공
#   ※ 로그인·쿼터 문제는 실제 호출을 해봐야 알 수 있으므로 여기서 단정하지 않는다.
#
# 상태 파일 위치 (프로젝트 폴더 안에는 두지 않는다 — 경로 유출·캐시 변조 방지)
#   $AICOWORK_HOME/engines-state.json  또는  ${XDG_CACHE_HOME:-~/.cache}/ai-cowork/engines-state.json
#
# 주의: 상태 파일의 경로를 **그대로 신뢰해 실행하지 말 것.** 호출 직전에 존재·실행 가능 여부를 재확인한다.
#
# Usage: detect.sh [--out <path>] [--quiet]
# Exit : 0 = 탐지 완료(ready가 없어도 정상), 3 = 사용법 오류 또는 상태 파일 기록 불가
set -uo pipefail

OUT=""; QUIET=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out)   [ $# -ge 2 ] || { echo "missing value for --out" >&2; exit 3; }; OUT="$2"; shift 2;;
    --quiet) QUIET=1; shift;;
    *) echo "unknown arg: $1" >&2; exit 3;;
  esac
done

if [ -z "$OUT" ]; then
  if [ -n "${AICOWORK_HOME:-}" ]; then OUT="$AICOWORK_HOME/engines-state.json"
  else OUT="${XDG_CACHE_HOME:-$HOME/.cache}/ai-cowork/engines-state.json"; fi
fi

esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

find_bin() {   # $1=이름  $2=환경변수 값
  local name="$1" envv="${2:-}"
  if [ -n "$envv" ]; then
    command -v "$envv" >/dev/null 2>&1 && { command -v "$envv"; return 0; }
    [ -x "$envv" ] && { printf '%s' "$envv"; return 0; }
  fi
  command -v "$name" >/dev/null 2>&1 && { command -v "$name"; return 0; }
  local c
  for c in "$HOME/.local/bin/$name" "/usr/local/bin/$name" "/opt/homebrew/bin/$name" \
           "$HOME/.local/bin/$name.exe"; do
    [ -x "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

probe() {      # $1=경로 → 버전 문자열(첫 줄) 또는 빈 문자열
  local bin="$1" v=""
  if command -v timeout >/dev/null 2>&1; then
    v=$(timeout 15 "$bin" --version 2>/dev/null | head -n 1)
  else
    v=$("$bin" --version 2>/dev/null | head -n 1)
  fi
  printf '%s' "$(printf '%s' "$v" | tr -d '\r')"
}

ENGINES="codex agy claude"
ANY_READY=0
BODY=""
for e in $ENGINES; do
  case "$e" in
    codex)  envv="${CODEX_BIN:-}";;
    agy)    envv="${AGY_BIN:-}";;
    claude) envv="${CLAUDE_BIN:-}";;
  esac
  bin=$(find_bin "$e" "$envv") || bin=""
  if [ -z "$bin" ]; then
    status="absent"; version=""
  else
    version=$(probe "$bin")
    if [ -n "$version" ]; then status="ready"; ANY_READY=1; else status="found"; fi
  fi
  [ -n "$BODY" ] && BODY="$BODY,"
  BODY="$BODY
    \"$e\": {\"status\": \"$status\", \"version\": \"$(esc "$version")\", \"bin\": \"$(esc "$bin")\"}"
done

# orchestrator는 캐시하지 않는다 — 호출자가 매번 자기 자신을 알고 있다.
JSON="{
  \"schema\": 1,
  \"checked_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",
  \"engines\": {$BODY
  }
}"

mkdir -p "$(dirname "$OUT")" 2>/dev/null || { echo "cannot create state dir: $(dirname "$OUT")" >&2; exit 3; }
TMP="$OUT.tmp.$$"
printf '%s\n' "$JSON" > "$TMP" && mv -f "$TMP" "$OUT" || { rm -f "$TMP"; echo "cannot write state: $OUT" >&2; exit 3; }

[ -n "$QUIET" ] || printf '%s\n' "$JSON"
[ -n "$QUIET" ] || echo "[detect] state -> $OUT" >&2
# Detection COMPLETED. Whether any engine is ready is data, not an error:
# PROTOCOL.md says "no collaboration engines" is a normal state that falls back
# to solo work. Returning 1 here made that normal path abort any caller running
# under `set -e`.
exit 0
