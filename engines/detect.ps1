<#
detect.ps1 — 협업 엔진 설치 상태 탐지 (Windows PowerShell 5.1+)

무엇을 하나
  codex / agy / claude 를 찾아 상태를 판정하고 JSON을 stdout에 출력하며 상태 파일에 기록한다.

상태 등급
  absent : 실행 파일을 못 찾음
  found  : 파일은 있으나 버전 조회 실패(실행 불가·권한 거부·손상 shim 등)
  ready  : 버전 조회 성공
  ※ 로그인·쿼터 문제는 실제 호출을 해봐야 알 수 있으므로 여기서 단정하지 않는다.

상태 파일 위치 (프로젝트 폴더 안에는 두지 않는다 — 경로 유출·캐시 변조 방지)
  $env:AICOWORK_HOME\engines-state.json  또는  $env:LOCALAPPDATA\ai-cowork\engines-state.json

주의: 상태 파일의 경로를 그대로 신뢰해 실행하지 말 것. 호출 직전에 존재·실행 가능 여부를 재확인한다.

Usage: detect.ps1 [-Out <path>] [-Quiet]
Exit : 0 = 하나 이상 ready, 1 = 전부 absent/found, 3 = 사용법/환경 오류
#>
[CmdletBinding()]
param([string]$Out, [switch]$Quiet)

$ErrorActionPreference = 'Stop'

if (-not $Out) {
  if ($env:AICOWORK_HOME) { $Out = Join-Path $env:AICOWORK_HOME 'engines-state.json' }
  else { $Out = Join-Path $env:LOCALAPPDATA 'ai-cowork\engines-state.json' }
}

# Get-Command returns an AliasInfo for `Set-Alias codex C:\...\codex.exe`, and
# AliasInfo.Source is EMPTY. Returning it verbatim made the function hand back an
# empty string and skip the known-location search, so a perfectly installed CLI
# was reported as `absent`. Resolve aliases down to the real executable.
function Resolve-CommandPath($c) {
  if (-not $c) { return $null }
  while ($c.CommandType -eq 'Alias' -and $c.ResolvedCommand) { $c = $c.ResolvedCommand }
  if ($c.Source) { return $c.Source }
  if ($c.Path)   { return $c.Path }
  if ($c.Definition -and (Test-Path -LiteralPath $c.Definition)) { return $c.Definition }
  return $null
}

function Find-Bin($name, $envValue) {
  if ($envValue) {
    $p = Resolve-CommandPath (Get-Command $envValue -ErrorAction SilentlyContinue)
    if ($p) { return $p }
    if (Test-Path -LiteralPath $envValue) { return (Resolve-Path -LiteralPath $envValue).ProviderPath }
  }
  $p = Resolve-CommandPath (Get-Command $name -ErrorAction SilentlyContinue)
  if ($p) { return $p }
  # PATH에 등록되지 않는 기본 위치에 설치되는 도구가 있다.
  $candidates = @(
    (Join-Path $env:USERPROFILE ".local\bin\$name.exe"),
    (Join-Path $env:USERPROFILE ".local\bin\$name.cmd"),
    (Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin\$name.exe"),
    (Join-Path $env:LOCALAPPDATA "$name\bin\$name.exe")
  )
  foreach ($p in $candidates) { if ($p -and (Test-Path $p)) { return $p } }
  return $null
}

function Probe-Version($bin) {
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $bin
    $psi.Arguments = '--version'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $null = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {}; return '' }
    if ($p.ExitCode -ne 0) { return '' }
    $line = ($stdout.Result -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($line) { return $line.Trim() }
    return ''
  } catch { return '' }
}

$envMap = @{ codex = $env:CODEX_BIN; agy = $env:AGY_BIN; claude = $env:CLAUDE_BIN }
$engines = [ordered]@{}
$anyReady = $false

foreach ($name in @('codex','agy','claude')) {
  $bin = Find-Bin $name $envMap[$name]
  if (-not $bin) {
    $engines[$name] = [ordered]@{ status = 'absent'; version = ''; bin = '' }
  } else {
    $ver = Probe-Version $bin
    if ($ver) { $anyReady = $true; $engines[$name] = [ordered]@{ status = 'ready';  version = $ver; bin = $bin } }
    else      {                    $engines[$name] = [ordered]@{ status = 'found';  version = '';   bin = $bin } }
  }
}

# orchestrator는 캐시하지 않는다 — 호출자가 매번 자기 자신을 알고 있다.
$state = [ordered]@{
  schema     = 1
  checked_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  engines    = $engines
}
$json = $state | ConvertTo-Json -Depth 5

$outDir = Split-Path -Parent $Out
if ($outDir -and -not (Test-Path $outDir)) {
  try { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
  catch { Write-Warning "[detect] cannot create state dir: $outDir"; exit 3 }
}
$tmp = "$Out.tmp.$PID"
try {
  # UTF-8 (BOM 없이) — 다른 도구가 그대로 읽을 수 있어야 한다.
  [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -Path $tmp -Destination $Out -Force
} catch {
  if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
  Write-Warning "[detect] cannot write state: $Out"; exit 3
}

if (-not $Quiet) { Write-Output $json; Write-Warning "[detect] state -> $Out" }
# Detection COMPLETED. Whether any engine is ready is data, not an error:
# PROTOCOL.md says "no collaboration engines" is a normal state that falls back
# to solo work. Returning 1 here made that normal path abort any caller running
# under $ErrorActionPreference = 'Stop' or `set -e`.
exit 0
