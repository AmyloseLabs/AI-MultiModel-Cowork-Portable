#!/usr/bin/env bash
# Contract tests for the POSIX wrappers. Same expectations as tests/contract.ps1
# so the two implementations are held to one contract:
#   exit 0 = success, 2 = engine/run failure, 3 = usage/env error
#   success also means: the requested -o path holds a non-empty file
set -u

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
fake="$here/fake/fake-engine.sh"
agy="$root/engines/agy/agy_run.sh"
cdx="$root/engines/codex/codex_run.sh"
work="$here/_work_sh"

chmod +x "$fake" 2>/dev/null || true
pass=0; fail=0

reset_work() { rm -rf "$work"; mkdir -p "$work/dump"; }

# run_wrapper <script> <mode> [args...]
run_wrapper() {
  local script="$1" mode="$2"; shift 2
  AGY_BIN="$fake" CODEX_BIN="$fake" FAKE_DUMP="$work/dump" FAKE_MODE="$mode" \
    bash "$script" "$@" >"$work/w.out" 2>"$work/w.err"
  echo $?
}

check() { # check <id> <why> <verdict>
  local id="$1" why="$2" verdict="$3"
  if [ "$verdict" = "OK" ]; then
    pass=$((pass+1)); printf 'PASS  %s\n' "$id"
  else
    fail=$((fail+1)); printf 'FAIL  %s\n      기대: %s\n      실제: %s\n' "$id" "$why" "$verdict"
  fi
}

printf '\n=== bash 래퍼 계약 테스트 ===\n래퍼: %s\n엔진: fake-engine.sh (결정적·오프라인)\n\n' "$root/engines/*/*_run.sh"

# ------------------------------------------------------------- 정상 경로 --
reset_work; printf 'ping\n' > "$work/task.md"
code=$(run_wrapper "$agy" echo -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"; [ "$code" = "0" ] || v="exit=$code $(head -c 200 "$work/w.err")"
[ "$v" = "OK" ] && { [ -s "$work/out.md" ] || v="산출물이 없거나 비었음"; }
check 'SH-AGY-HAPPY' '정상 호출은 exit 0 + 비어있지 않은 산출물' "$v"

reset_work; printf 'ping\n' > "$work/task.md"
code=$(run_wrapper "$cdx" echo -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"; [ "$code" = "0" ] || v="exit=$code $(head -c 200 "$work/w.err")"
[ "$v" = "OK" ] && { [ -s "$work/out.md" ] || v="산출물이 없거나 비었음"; }
check 'SH-CDX-HAPPY' '정상 호출은 exit 0 + 비어있지 않은 산출물' "$v"

# --------------------------------------------------------------- 모델 선택 --
# model_case <id> <why> <cache json | -> <model> <기대 slug | exit3> [추가 인자]
model_case() {
  local id="$1" why="$2" cache="$3" model="$4" want="$5"; shift 5
  reset_work; printf 'ping\n' > "$work/task.md"; mkdir -p "$work/ch"
  [ "$cache" = "-" ] || printf '%s' "$cache" > "$work/ch/models_cache.json"
  code=$(CODEX_HOME="$work/ch" run_wrapper "$cdx" echo -t "$work/task.md" -o "$work/out.md" -m "$model" "$@")
  v="OK"
  if [ "$want" = "exit3" ]; then
    [ "$code" = "3" ] || v="exit=$code (기대 3)"
  elif [ "$code" != "0" ]; then v="exit=$code $(head -c 200 "$work/w.err")"
  elif ! grep -qxF -- "$want" "$work/dump/argv.txt"; then v="$want 가 전달되지 않음"
  fi
  check "$id" "$why" "$v"
}
CACHE='{"models":[{"slug":"gpt-6.9-sol"},{"slug":"gpt-6.10-sol"},{"slug":"gpt-5.6-sol"},{"slug": "gpt-7-luna"},{"slug":"gpt-9-astra"}]}'
model_case 'SH-CDX-ALIAS-NEWEST'      '별칭은 같은 계열의 최고 버전(6.10 > 6.9)' "$CACHE" sol   gpt-6.10-sol
model_case 'SH-CDX-ALIAS-MAJOR-ONLY'  '소수점 없는 버전도 인식'                 "$CACHE" luna  gpt-7-luna
model_case 'SH-CDX-ALIAS-NO-FAMILY'   '계열이 없으면 고정값. 다른 계열로 안 넘어감' "$CACHE" terra gpt-6.1-terra
model_case 'SH-CDX-ALIAS-NO-CACHE'    '목록 파일이 없으면 고정값'               -        sol   gpt-6.2-sol
model_case 'SH-CDX-ALIAS-BAD-CACHE'   '목록 파일이 손상되면 고정값'             '{"mod'  sol   gpt-6.2-sol
model_case 'SH-CDX-RAW-ID'            '전체 ID는 그대로 전달'                   "$CACHE" gpt-5.6-sol gpt-5.6-sol
model_case 'SH-CDX-PRO-REMOVED'       '없어진 별칭 pro는 exit 3'                "$CACHE" pro   exit3
model_case 'SH-CDX-ASTRA-ALIAS-BLOCK' 'astra 별칭은 기본 거부'                  "$CACHE" astra exit3
model_case 'SH-CDX-ASTRA-ID-BLOCK'    'astra 전체 ID도 기본 거부'               "$CACHE" GPT-6.3-Astra exit3
model_case 'SH-CDX-ASTRA-ALLOWED'     '허용 옵션이 있으면 최신 astra'           "$CACHE" astra gpt-9-astra --allow-astra

# ------------------------------------------------------------- 출력 경로 --
reset_work; printf 'ping\n' > "$work/task.md"; mkdir -p "$work/outdir"
code=$(run_wrapper "$agy" echo -t "$work/task.md" -o "$work/outdir" -m fake-model)
v="OK"; [ "$code" = "3" ] || v="exit=$code (기대 3)"
check 'SH-AGY-OUT-IS-DIR' '-o가 기존 디렉터리면 exit 3' "$v"

reset_work; printf 'ping\n' > "$work/task.md"; mkdir -p "$work/outdir"
code=$(run_wrapper "$cdx" echo -t "$work/task.md" -o "$work/outdir" -m fake-model)
v="OK"; [ "$code" = "3" ] || v="exit=$code (기대 3)"
check 'SH-CDX-OUT-IS-DIR' '-o가 기존 디렉터리면 exit 3' "$v"

# --------------------------------------------------------------- 입력 검증 --
reset_work; printf 'from-file\n' > "$work/task.md"
code=$(run_wrapper "$agy" echo -t "$work/task.md" -p 'from-prompt' -o "$work/out.md" -m fake-model)
v="OK"; [ "$code" = "3" ] || v="exit=$code (기대 3)"
check 'SH-AGY-XOR-INPUT' '-t와 -p를 동시에 주면 exit 3' "$v"

reset_work; printf 'from-file\n' > "$work/task.md"
code=$(run_wrapper "$cdx" echo -t "$work/task.md" -p 'from-prompt' -o "$work/out.md" -m fake-model)
v="OK"; [ "$code" = "3" ] || v="exit=$code (기대 3)"
check 'SH-CDX-XOR-INPUT' '-t와 -p를 동시에 주면 exit 3' "$v"

reset_work; printf 'ORIGINAL-TASK\n' > "$work/same.md"
code=$(run_wrapper "$agy" echo -t "$work/same.md" -o "$work/same.md" -m fake-model)
v="OK"
if [ "$code" != "3" ]; then v="exit=$code (기대 3). 원본 내용은 지금 '$(head -c 40 "$work/same.md" | tr -d '\n')'"; fi
check 'SH-AGY-INOUT-SAME' '입력과 출력이 같은 파일이면 exit 3' "$v"

# ------------------------------------------------------------- 검증 토큰 --
reset_work; printf 'ping\n' > "$work/task.md"
code=$(run_wrapper "$agy" tokenonly -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"
if [ "$code" != "2" ]; then
  body="<없음>"; [ -f "$work/out.md" ] && body="$(tr -d '\n' < "$work/out.md")"
  v="exit=$code (기대 2). 커밋된 산출물='$body'"
fi
check 'SH-AGY-TOKEN-ONLY' '엔진이 토큰만 반환하면 exit 2. 토큰 파일을 답변으로 커밋 금지' "$v"

v="OK"; grep -q 'TASK-OK' "$cdx" || v="codex_run.sh에 토큰 로직이 없음"
check 'SH-CDX-HAS-TOKEN' 'codex 래퍼도 검증 토큰을 주입·확인해야 한다' "$v"

# --------------------------------------------------------------- 실패 처리 --
reset_work; printf 'ping\n' > "$work/task.md"; printf 'PREVIOUS\n' > "$work/out.md"
code=$(run_wrapper "$agy" fail -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"
[ "$code" = "0" ] && v="엔진이 실패했는데 exit 0"
if [ "$v" = "OK" ] && [ "$(tr -d '\n' < "$work/out.md")" != "PREVIOUS" ]; then v="기존 산출물이 훼손됨"; fi
check 'SH-AGY-FAIL-KEEPS-OLD' '엔진 실패 시 기존 산출물을 건드리지 않는다' "$v"

reset_work; printf 'ping\n' > "$work/task.md"
code=$(run_wrapper "$cdx" whitespace -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"; [ "$code" = "2" ] || v="exit=$code (기대 2)"
check 'SH-CDX-WHITESPACE-FAILS' '공백뿐인 응답은 실패(exit 2)' "$v"

# ----------------------------------------------------------- 입력 무손실 --
reset_work; printf 'body\n\n\n' > "$work/task.md"
code=$(run_wrapper "$agy" echo -t "$work/task.md" -o "$work/out.md" -m fake-model)
v="OK"
if [ "$code" != "0" ]; then v="exit=$code"
else
  got="$(grep -n -- '-p' "$work/dump/argv.txt" | head -n1 | cut -d: -f1)"
  if [ -z "$got" ]; then v="-p 인자를 찾을 수 없음"
  else
    line="$(sed -n "$((got+1))p" "$work/dump/argv.txt")"
    case "$line" in 'body\n\n\n'*) : ;; *) v="후행 개행이 보존되지 않음: $(printf '%s' "$line" | head -c 40)" ;; esac
  fi
fi
check 'SH-AGY-TRAILING-NEWLINE' '태스크 끝의 빈 줄이 보존되어야 한다' "$v"

# ------------------------------------------------------- 환경 변수 방어 --
reset_work; printf 'ping\n' > "$work/task.md"
# The contract here is narrow: an undefined LOCALAPPDATA must not abort the
# script with "unbound variable" before its own error handling runs. Whether a
# real agy is then found via $HOME depends on the machine, so that is not asserted.
out=$(env -u LOCALAPPDATA -u AGY_BIN PATH="/usr/bin:/bin" \
      bash "$agy" -t "$work/task.md" -o "$work/out.md" -m fake-model 2>&1); code=$?
v="OK"
case "$out" in *"unbound variable"*) v="unbound variable 로 중단됨: $(printf '%s' "$out" | head -c 120)";; esac
check 'SH-AGY-UNSET-LOCALAPPDATA' 'LOCALAPPDATA 미정의여도 unbound variable로 죽지 않는다' "$v"

printf '\n=== 결과: PASS %d / FAIL %d ===\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
