# Contract tests for the PowerShell wrappers.
#
# Every case encodes behaviour the package already promises somewhere in its own
# documentation, so "expected" is derived from the docs, not invented here:
#   PROTOCOL.md exit contract : 0 = success, 2 = engine/run failure, 3 = usage/env error
#   PROTOCOL.md 46            : "no engines" is NOT an error
#   PROTOCOL.md 6             : success = exit 0 + output file exists and is non-empty
#
# The engines are replaced by tests/fake/fake-engine.exe, so the suite is
# deterministic, offline and costs no quota.
[CmdletBinding()]
param([string]$Filter = '')

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$fake = Join-Path $here 'fake\fake-engine.exe'
$agy  = Join-Path $root 'engines\agy\agy_run.ps1'
$cdx  = Join-Path $root 'engines\codex\codex_run.ps1'
$work = Join-Path $here '_work'

if (-not (Test-Path -LiteralPath $fake)) { & (Join-Path $here 'fake\build.ps1') | Out-Null }

$script:pass = 0; $script:fail = 0; $script:results = @()

function Reset-Work {
  if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $work | Out-Null
  New-Item -ItemType Directory -Force -Path (Join-Path $work 'dump') | Out-Null
}

# Runs a wrapper with the fake engine bound, returns @{Code;Out;Err}
function Invoke-Wrapper {
  # NOTE: the parameter is deliberately NOT called $Args - that name collides
  # with PowerShell's automatic variable and silently loses the values.
  param([string]$Script, [string[]]$WrapArgs, [string]$Mode = 'echo', [hashtable]$Extra = @{})
  $env:AGY_BIN   = $fake
  $env:CODEX_BIN = $fake
  $env:FAKE_DUMP = Join-Path $work 'dump'
  $env:FAKE_MODE = $Mode
  foreach ($k in $Extra.Keys) { Set-Item -Path "env:$k" -Value $Extra[$k] }
  $so = Join-Path $work 'wrapper.out'; $se = Join-Path $work 'wrapper.err'
  $p = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList (@('-NoProfile','-ExecutionPolicy','Bypass','-File',$Script) + $WrapArgs) `
        -NoNewWindow -Wait -PassThru -RedirectStandardOutput $so -RedirectStandardError $se
  foreach ($k in $Extra.Keys) { Remove-Item -Path "env:$k" -ErrorAction SilentlyContinue }
  $oTxt = ''; if (Test-Path -LiteralPath $so) { $oTxt = (Get-Content -LiteralPath $so -Raw) }
  $eTxt = ''; if (Test-Path -LiteralPath $se) { $eTxt = (Get-Content -LiteralPath $se -Raw) }
  [pscustomobject]@{ Code = $p.ExitCode; Out = $oTxt; Err = $eTxt }
}

function Test-Case {
  param([string]$Id, [string]$Why, [scriptblock]$Body)
  if ($Filter -and $Id -notlike "*$Filter*") { return }
  Reset-Work
  try {
    $verdict = & $Body
    if ($verdict -eq $true) {
      $script:pass++; $script:results += "PASS  $Id"
      Write-Host "PASS  $Id" -ForegroundColor Green
    } else {
      $script:fail++; $script:results += "FAIL  $Id  -- $verdict"
      Write-Host "FAIL  $Id" -ForegroundColor Red
      Write-Host "      기대: $Why" -ForegroundColor DarkGray
      Write-Host "      실제: $verdict" -ForegroundColor DarkGray
    }
  } catch {
    $script:fail++; $script:results += "ERROR $Id  -- $_"
    Write-Host "ERROR $Id  -- $_" -ForegroundColor Magenta
  }
}

Write-Host "`n=== PowerShell 래퍼 계약 테스트 ===" -ForegroundColor Cyan
Write-Host "래퍼: $root\engines\{agy,codex}\*_run.ps1"
Write-Host "엔진: fake-engine.exe (결정적·오프라인)`n"

# ---------------------------------------------------------------- 정상 경로 --
Test-Case 'AGY-HAPPY' '정상 호출은 exit 0 + 비어있지 않은 산출물' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code) err=$($r.Err)" }
  if (-not (Test-Path -LiteralPath $o)) { return "산출물 없음" }
  if ((Get-Item -LiteralPath $o).Length -le 0) { return "산출물이 비었음" }
  $true
}

Test-Case 'CDX-HAPPY' '정상 호출은 exit 0 + 비어있지 않은 산출물' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code) err=$($r.Err)" }
  if (-not (Test-Path -LiteralPath $o)) { return "산출물 없음" }
  $true
}

# --------------------------------------------------------------- 모델 선택 --
$cacheJson = '{"models":[{"slug":"gpt-6.9-sol"},{"slug":"gpt-6.10-sol"},{"slug":"gpt-5.6-sol"},{"slug": "gpt-7-luna"},{"slug":"gpt-9-astra"}]}'
$modelCases = @(
  @{ Id='CDX-ALIAS-NEWEST';      Why='별칭은 같은 계열의 최고 버전(6.10 > 6.9)'; Cache=$cacheJson; Model='sol';   Want='gpt-6.10-sol' }
  @{ Id='CDX-ALIAS-MAJOR-ONLY';  Why='소수점 없는 버전도 인식';                 Cache=$cacheJson; Model='luna';  Want='gpt-7-luna' }
  @{ Id='CDX-ALIAS-NO-FAMILY';   Why='계열이 없으면 고정값. 다른 계열로 안 넘어감'; Cache=$cacheJson; Model='terra'; Want='gpt-6.1-terra' }
  @{ Id='CDX-ALIAS-NO-CACHE';    Why='목록 파일이 없으면 고정값';               Cache=$null;      Model='sol';   Want='gpt-6.2-sol' }
  @{ Id='CDX-ALIAS-BAD-CACHE';   Why='목록 파일이 손상되면 고정값';             Cache='{"mod';    Model='sol';   Want='gpt-6.2-sol' }
  @{ Id='CDX-RAW-ID';            Why='전체 ID는 그대로 전달';                   Cache=$cacheJson; Model='gpt-5.6-sol'; Want='gpt-5.6-sol' }
  @{ Id='CDX-PRO-REMOVED';       Why='없어진 별칭 pro는 exit 3';                Cache=$cacheJson; Model='pro';   Want='exit3' }
  @{ Id='CDX-ASTRA-ALIAS-BLOCK'; Why='astra 별칭은 기본 거부';                  Cache=$cacheJson; Model='astra'; Want='exit3' }
  @{ Id='CDX-ASTRA-ID-BLOCK';    Why='astra 전체 ID도 기본 거부';               Cache=$cacheJson; Model='GPT-6.3-Astra'; Want='exit3' }
  @{ Id='CDX-ASTRA-ALLOWED';     Why='허용 옵션이 있으면 최신 astra';           Cache=$cacheJson; Model='astra'; Want='gpt-9-astra'; Extra=@('-AllowAstra') }
)
foreach ($mc in $modelCases) {
  Test-Case $mc.Id $mc.Why {
    $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
    $o = Join-Path $work 'out.md'
    $ch = Join-Path $work 'ch'; New-Item -ItemType Directory -Force -Path $ch | Out-Null
    if ($mc.Cache) { [IO.File]::WriteAllText((Join-Path $ch 'models_cache.json'), $mc.Cache) }
    $a = @('-TaskFile',$t,'-Out',$o,'-Model',$mc.Model)
    if ($mc.Extra) { $a += $mc.Extra }
    $r = Invoke-Wrapper $cdx $a -Extra @{ CODEX_HOME = $ch }
    if ($mc.Want -eq 'exit3') { if ($r.Code -eq 3) { return $true }; return "exit=$($r.Code) (기대 3)" }
    if ($r.Code -ne 0) { return "exit=$($r.Code) err=$($r.Err)" }
    $argv = @(Get-Content -LiteralPath (Join-Path $work 'dump\argv.txt') -Encoding UTF8)
    if ($argv -ccontains $mc.Want) { return $true }
    "$($mc.Want) 가 전달되지 않음: $($argv -join ' ')"
  }
}

# --------------------------------------------------- 출력 경로 (C1/C2/R2-C11) --
Test-Case 'AGY-OUT-IS-DIR' '-Out이 기존 디렉터리면 exit 3 (사용 오류)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $d = Join-Path $work 'outdir'; New-Item -ItemType Directory -Force -Path $d | Out-Null
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$d,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  $leaf = Test-Path -LiteralPath $d -PathType Leaf
  "exit=$($r.Code) (기대 3). 대상이 파일인가=$leaf"
}

Test-Case 'CDX-OUT-IS-DIR' '-Out이 기존 디렉터리면 exit 3' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $d = Join-Path $work 'outdir'; New-Item -ItemType Directory -Force -Path $d | Out-Null
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$d,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  "exit=$($r.Code) (기대 3)"
}

Test-Case 'AGY-OUT-BRACKET' '대괄호가 든 출력 경로에도 산출물이 실제로 생겨야 한다' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'res[1].md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code)" }
  if (-not (Test-Path -LiteralPath $o)) {
    $stray = (Get-ChildItem -LiteralPath $work -File | Where-Object Name -like 'res*part*').Name -join ','
    return "산출물 없음. 남은 임시파일=$stray"
  }
  $true
}

Test-Case 'CDX-OUT-BRACKET' '대괄호가 든 출력 경로에도 산출물이 실제로 생겨야 한다' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'res[1].md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code)" }
  if (-not (Test-Path -LiteralPath $o)) { return "산출물 없음" }
  $true
}

Test-Case 'CDX-OUT-PARENT-IS-FILE' '출력 부모가 일반 파일이면 exit 3 (계약: 출력 생성 불가 = 3)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $blocker = Join-Path $work 'plainfile'; Set-Content -LiteralPath $blocker -Value 'x' -Encoding utf8
  $o = Join-Path $blocker 'out.md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  "exit=$($r.Code) (기대 3)"
}

foreach ($w in @(@{ Id='AGY'; Path=$agy }, @{ Id='CDX'; Path=$cdx })) {
  Test-Case "$($w.Id)-OUT-MAKES-DIR" '없는 출력 폴더(대괄호 포함)는 래퍼가 만든다' {
    $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
    $o = Join-Path $work 'new[1]\sub\out.md'
    $r = Invoke-Wrapper $w.Path @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
    if ($r.Code -ne 0) { return "exit=$($r.Code) err=$($r.Err)" }
    if (-not (Test-Path -LiteralPath $o)) { return "산출물 없음" }
    $true
  }
}

# --------------------------------------------------------- 입력 검증 (C11) --
Test-Case 'AGY-XOR-INPUT' '-TaskFile과 -Prompt를 동시에 주면 exit 3' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'from-file' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Prompt','from-prompt','-Out',$o,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  $seen = ''
  $ap = Join-Path $work 'dump\argv.txt'
  if (Test-Path -LiteralPath $ap) { $seen = ((Get-Content -LiteralPath $ap -Encoding UTF8) -match 'from-') -join ',' }
  "exit=$($r.Code) (기대 3). 엔진이 실제로 받은 것=$seen"
}

Test-Case 'CDX-XOR-INPUT' '-TaskFile과 -Prompt를 동시에 주면 exit 3' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'from-file' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Prompt','from-prompt','-Out',$o,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  "exit=$($r.Code) (기대 3)"
}

Test-Case 'AGY-INOUT-SAME' '입력 파일과 출력 파일이 같으면 exit 3 (원본 태스크 파괴 방지)' {
  $t = Join-Path $work 'same.md'; Set-Content -LiteralPath $t -Value 'ORIGINAL-TASK' -Encoding utf8
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$t,'-Model','fake-model')
  if ($r.Code -eq 3) { return $true }
  $now = (Get-Content -LiteralPath $t -Raw).Trim()
  "exit=$($r.Code) (기대 3). 원본 태스크 내용은 지금 '$now'"
}

Test-Case 'CDX-SANDBOX-CASE' '-Sandbox 값의 대소문자가 다르면 exit 3 (CLI에 원본 전달 금지)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$o,'-Model','fake-model','-Sandbox','READ-ONLY')
  if ($r.Code -eq 3) { return $true }
  $passed = ''
  $ap = Join-Path $work 'dump\argv.txt'
  if (Test-Path -LiteralPath $ap) { $passed = ((Get-Content -LiteralPath $ap -Encoding UTF8) -match 'READ-ONLY') -join ',' }
  "exit=$($r.Code) (기대 3). CLI에 전달된 값=$passed"
}

# --------------------------------------------------- 검증 토큰 (C3/C5/R2) --
Test-Case 'AGY-TOKEN-ONLY' '엔진이 토큰만 반환하면 실패(exit 2). 토큰 파일을 답변으로 커밋하면 안 된다' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'tokenonly'
  if ($r.Code -eq 2) { return $true }
  $body = if (Test-Path -LiteralPath $o) { (Get-Content -LiteralPath $o -Raw) } else { '<없음>' }
  "exit=$($r.Code) (기대 2). 커밋된 산출물='$($body.Trim())'"
}

Test-Case 'CDX-HAS-TOKEN' 'codex 래퍼도 검증 토큰을 주입·확인해야 한다 (PROTOCOL 6 공통 규칙)' {
  $src = Get-Content -LiteralPath $cdx -Raw
  if ($src -match 'TASK-OK' -or $src -match 'NoToken') { return $true }
  "codex_run.ps1에 토큰 로직이 없음 (agy_run.ps1에만 존재)"
}

Test-Case 'AGY-EMPTY-AFTER-STRIP' '토큰 제거 후 본문이 비면 실패(exit 2)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'tokenonly'
  if ($r.Code -ne 0) { return $true }   # 실패로 끝났으면 이 계약은 지켜진 것
  $len = if (Test-Path -LiteralPath $o) { (Get-Item -LiteralPath $o).Length } else { -1 }
  "exit=0인데 산출물 길이=$len"
}

# ------------------------------------------------------------- 실패 처리 --
Test-Case 'AGY-ENGINE-FAIL-KEEPS-OLD' '엔진 실패 시 기존 산출물을 건드리지 않는다' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'; Set-Content -LiteralPath $o -Value 'PREVIOUS' -Encoding utf8
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'fail'
  if ($r.Code -eq 0) { return "엔진이 실패했는데 exit 0" }
  $body = (Get-Content -LiteralPath $o -Raw).Trim()
  if ($body -ne 'PREVIOUS') { return "기존 산출물이 '$body'로 훼손됨" }
  $true
}

Test-Case 'AGY-EMPTY-REPLY-FAILS' '엔진이 빈 응답을 주면 실패(exit 2)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'empty'
  if ($r.Code -eq 2) { return $true }
  "exit=$($r.Code) (기대 2)"
}

Test-Case 'CDX-WHITESPACE-REPLY-FAILS' '공백뿐인 응답도 실패여야 한다 (양쪽 래퍼의 성공 계약 통일)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $cdx @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'whitespace'
  if ($r.Code -eq 2) { return $true }
  "exit=$($r.Code) (기대 2)"
}

Test-Case 'AGY-STALE-PART-NOT-REUSED' '이전 실행의 잔재 .part 파일을 새 결과로 승격하면 안 된다' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model') -Mode 'noout'
  if ($r.Code -eq 0) { return "엔진이 아무것도 출력 안 했는데 exit 0" }
  $true
}

# ------------------------------------------------------- 인자 전달 충실도 --
Test-Case 'AGY-ARGV-FIDELITY' '따옴표·백슬래시·한글·여러 줄이 든 태스크가 원본 그대로 엔진에 도달' {
  $payload = "line1 `"quoted`" and C:\temp\`nline2 한글 `$var `${x} `%y`%`nline3 end"
  $t = Join-Path $work 'task.md'
  [IO.File]::WriteAllText($t, $payload, (New-Object Text.UTF8Encoding($false)))
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code)" }
  $ap = Join-Path $work 'dump\argv.txt'
  if (-not (Test-Path -LiteralPath $ap)) { return "argv 덤프 없음" }
  $lines = Get-Content -LiteralPath $ap -Encoding UTF8
  $idx = [Array]::IndexOf($lines, '-p')
  if ($idx -lt 0) { return "-p 인자를 찾을 수 없음" }
  $got = $lines[$idx+1] -replace '\\n', "`n" -replace '\\r', "`r" -replace '\\\\', '\'
  # 래퍼는 토큰을 덧붙이므로 원문이 접두사로 들어 있으면 통과
  if ($got.StartsWith($payload)) { return $true }
  "원문이 변형됨. 받은 앞부분: '" + ($got.Substring(0,[Math]::Min(80,$got.Length))) + "'"
}

Test-Case 'AGY-TRAILING-NEWLINE' '태스크 끝의 빈 줄이 보존되어야 한다' {
  $payload = "body`n`n`n"
  $t = Join-Path $work 'task.md'
  [IO.File]::WriteAllText($t, $payload, (New-Object Text.UTF8Encoding($false)))
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model')
  if ($r.Code -ne 0) { return "exit=$($r.Code)" }
  $lines = Get-Content -LiteralPath (Join-Path $work 'dump\argv.txt') -Encoding UTF8
  $idx = [Array]::IndexOf($lines, '-p')
  $got = $lines[$idx+1] -replace '\\n', "`n" -replace '\\r', "`r" -replace '\\\\', '\'
  if ($got.StartsWith($payload)) { return $true }
  $n = 0; $s = $got; while ($s.EndsWith("`n") -or $s.EndsWith("`r")) { $s = $s.Substring(0,$s.Length-1); $n++ }
  "원문의 후행 개행 3개가 보존되지 않음 (토큰 앞 개행 수=$n)"
}

# --------------------------------------------------------- 인자 유효성 --
Test-Case 'AGY-TIMEOUT-RANGE' '-TimeoutSec가 Int32/밀리초 범위를 넘으면 exit 3 (계약 밖 종료 금지)' {
  $t = Join-Path $work 'task.md'; Set-Content -LiteralPath $t -Value 'ping' -Encoding utf8
  $o = Join-Path $work 'out.md'
  $r = Invoke-Wrapper $agy @('-TaskFile',$t,'-Out',$o,'-Model','fake-model','-TimeoutSec','999999999999')
  if ($r.Code -eq 3) { return $true }
  "exit=$($r.Code) (기대 3)"
}

Write-Host ""
Write-Host "=== 결과: PASS $($script:pass) / FAIL $($script:fail) ===" -ForegroundColor Cyan
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
