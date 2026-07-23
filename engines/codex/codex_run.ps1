<#
codex_run.ps1 — portable headless wrapper for the OpenAI Codex CLI (`codex exec`).
Part of ai-cli-multimodel-cowork-portable. Windows PowerShell 5.1+ compatible.

Why codex needs almost no wrapper
---------------------------------
`codex exec` is a proper headless CLI: reads the prompt from stdin, writes ONLY
the final assistant message to `-o <file>`, and `-s read-only` PHYSICALLY
sandboxes it (cannot modify files). No ConPTY, no stdout-drop bug. This thin
wrapper only: resolves the binary, picks a model alias, feeds UTF-8 stdin
(no BOM), enforces a timeout, and applies the shared exit contract.

Exit contract (identical in both wrappers):
  0 = success: codex exited 0 AND a NEW non-empty output file was produced
  2 = run failure: nonzero exit, timeout, or empty capture
  3 = usage/env error (bad args, binary not found, cannot create/commit output)
Arguments are validated by hand rather than with Mandatory/ValidateSet, because
a PowerShell parameter-binding failure exits 1 and would break that contract.
The result is captured to a per-call temp path and renamed ONLY on success, so
a stale file from an earlier run can never be reported as a fresh result.
NOTE: two SUCCESSFUL concurrent calls sharing one -Out still race on the final
commit — use a distinct output name per topic (protocol rule).

Binary discovery (in order): $env:CODEX_BIN -> `codex` on PATH -> default install.
UTF-8: bytes are written straight to stdin's BaseStream, so no chcp ceremony —
works on any console code page.

Model aliases: sol (deepest analysis / execution judge), terra (standard workhorse, default first
choice), luna (cheapest, single-shot checks), pro. The alias -> real model id map lives in the
$aliases table below — edit it for your account/tier. Any value that is not an alias is passed
through to -m unchanged.
Reasoning effort is passed as a bareword: -c model_reasoning_effort=<level>.

Usage:
  .\codex_run.ps1 -TaskFile task.md -Out out.md -Model sol -Effort high
  .\codex_run.ps1 -Prompt "one-line question" -Out out.md -Model terra -Effort medium
  .\codex_run.ps1 -TaskFile t.md -Out o.md -Sandbox workspace-write   # codex must RUN code
  .\codex_run.ps1 -TaskFile t.md -Out o.md -Search                    # allow live web search
  .\codex_run.ps1 -TaskFile t.md -Out o.md -Resume <SESSION_ID>       # continue a previous session
  .\codex_run.ps1 -TaskFile t.md -Out o.md -Resume last               # ...the most recent one

Session resume: on success the wrapper prints `[codex_run] session: <id>` — record it and pass it
back with -Resume to keep context. `-Resume last` picks the newest recorded session, so a concurrent
call can steal it; always pass an explicit id when several tasks run in parallel. Resuming REPLAYS
the prior conversation, so it costs MORE tokens than a fresh minimal call — use it only when you
would otherwise re-paste the same large context. Never resume for blind-parallel, judging, DA or
cold-reading: those depend on context isolation.
#>
[CmdletBinding()]
param(
  [string]$TaskFile,
  [string]$Prompt,
  [string]$Out,
  [string]$Model = 'sol',
  [string]$Effort = '',
  [string]$Sandbox = 'read-only',
  [string]$TimeoutSec = '300',
  [string]$Resume,
  [switch]$Search
)

$ErrorActionPreference = 'Stop'
function Fail3($m) { Write-Warning "[codex_run] $m"; exit 3 }

# ---- validate arguments (usage errors must exit 3, not 1) -------------------
if (-not $Out) { Fail3 "provide -Out <file>" }
if (@('read-only','workspace-write','danger-full-access') -notcontains $Sandbox) {
  Fail3 "invalid -Sandbox: $Sandbox (read-only|workspace-write|danger-full-access)"
}
# Effort levels accepted by the CLI. Validation is kept so a typo fails loudly instead of being
# silently ignored; widen this list if your installed version supports more.
if ($Effort -and (@('none','minimal','low','medium','high','xhigh','max') -notcontains $Effort)) {
  Fail3 "invalid -Effort: $Effort (none|minimal|low|medium|high|xhigh|max)"
}
if ($TimeoutSec -notmatch '^\d+$' -or [int]$TimeoutSec -le 0) {
  Fail3 "invalid -TimeoutSec: $TimeoutSec (positive integer seconds)"
}
$timeoutMs = [int]$TimeoutSec * 1000

# ---- resolve codex binary ---------------------------------------------------
$CODEX = $env:CODEX_BIN
if (-not $CODEX) { $c = Get-Command codex -ErrorAction SilentlyContinue; if ($c) { $CODEX = $c.Source } }
if (-not $CODEX -or -not (Test-Path $CODEX)) { $CODEX = "$env:LOCALAPPDATA\Programs\OpenAI\Codex\bin\codex.exe" }
if (-not (Test-Path $CODEX)) { Fail3 "codex.exe not found. Set `$env:CODEX_BIN or add codex to PATH." }

# ---- resolve prompt (UTF-8; strip BOM) --------------------------------------
if ($TaskFile) {
  if (-not (Test-Path $TaskFile)) { Fail3 "TaskFile not found: $TaskFile" }
  try { $text = [System.IO.File]::ReadAllText((Resolve-Path $TaskFile).Path) }
  catch { Fail3 "cannot read TaskFile: $TaskFile" }
} elseif ($Prompt) { $text = $Prompt } else { Fail3 "provide -TaskFile or -Prompt" }
$text = $text.TrimStart([char]0xFEFF)
if (-not $text.Trim()) { Fail3 "empty prompt" }

# non-read-only: keep codex non-destructive (customize .aitemp path per project)
if ($Sandbox -ne 'read-only') {
  $text = "[SAFETY] Do not modify/delete/overwrite existing files. Create new files only under .aitemp/. " +
          "If the task is impossible within this rule, refuse and explain.`r`n`r`n" + $text
}

# ---- model alias (edit this map for your account/tier; raw ids pass through) --
$aliases = @{ sol='gpt-5.6-sol'; terra='gpt-5.6-terra'; luna='gpt-5.6-luna'; pro='gpt-5.6-pro' }
$modelId = if ($aliases.ContainsKey($Model)) { $aliases[$Model] } else { $Model }   # pass-through raw id too

# ---- output path: create parent, capture to a per-call temp -----------------
$outDir = Split-Path -Parent $Out
if ($outDir -and -not (Test-Path $outDir)) {
  try { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
  catch { Fail3 "cannot create output dir: $outDir" }
}
$tmp = "$Out.part.$PID"
if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }  # recycled PID
function Cleanup-Tmp { if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue } }

# --search is a TOP-LEVEL flag: `codex --search exec ...`. After `exec` the CLI
# rejects it as an unexpected argument.
# --skip-git-repo-check: run in non-git / untrusted dirs (portability). Headless
# codex ERRORS (not prompts) in an untrusted, non-git workspace without it.
$argv = @()
if ($Search) { $argv += '--search' }
if ($Resume) {
  # 세션 재개: `resume`에는 -s/--sandbox가 없고 원 세션 설정을 승계한다.
  # ⚠️ 'last'는 "가장 최근 세션"이라 다른 호출이 끼어들면 엉뚱한 세션을 집는다 → 병행 시 ID를 명시할 것.
  $argv += @('exec','resume')
  if ($Resume -eq 'last') { $argv += '--last' } else { $argv += $Resume }
  $argv += @('--skip-git-repo-check','-m',$modelId,'-o',$tmp)
} else {
  $argv += @('exec','--skip-git-repo-check','-s',$Sandbox,'-m',$modelId,'-o',$tmp)
}
if ($Effort) { $argv += @('-c', "model_reasoning_effort=$Effort") }
$argv += '-'

# ---- run via ProcessStartInfo (reliable ExitCode on PS 5.1) + UTF-8 stdin ----
# Windows command-line quoting: an EMPTY argument must still appear as "", and a
# trailing backslash before the closing quote would escape it, so trailing
# backslashes are doubled.
function Q($s) {
  if ($null -eq $s -or $s -eq '') { return '""' }
  if ($s -match '[\s"]') {
    $e = $s -replace '(\\*)"', '$1$1\"'
    $e = $e -replace '(\\+)$', '$1$1'
    '"' + $e + '"'
  } else { $s }
}
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $CODEX
$psi.Arguments = ($argv | ForEach-Object { Q $_ }) -join ' '
$psi.WorkingDirectory = (Get-Location).Path
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true

try {
  $proc = [System.Diagnostics.Process]::Start($psi)
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
  $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
  $proc.StandardInput.BaseStream.Flush()
  $proc.StandardInput.Close()
} catch {
  Cleanup-Tmp
  Fail3 "cannot start codex: $($_.Exception.Message)"
}
$null = $proc.StandardOutput.ReadToEndAsync()
$errTask = $proc.StandardError.ReadToEndAsync()

if (-not $proc.WaitForExit($timeoutMs)) {
  try { $proc.Kill() } catch {}
  try { $null = $proc.WaitForExit(5000) } catch {}   # best-effort reap so the temp file is released
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: TIMEOUT after ${TimeoutSec}s -> $Out (previous output, if any, left untouched)"
  exit 2
}
$code = $proc.ExitCode
if ($code -ne 0) {
  $er = $errTask.Result
  if ($er) { Write-Warning ("[codex_run] stderr: " + ($er -split "`n" | Select-Object -Last 3 | Out-String).Trim()) }
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: codex exited $code -> $Out (previous output, if any, left untouched)"
  exit 2
}
if (-not (Test-Path $tmp) -or (Get-Item $tmp).Length -eq 0) {
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: empty capture -> $Out"
  exit 2
}

try { Move-Item -Path $tmp -Destination $Out -Force }
catch { Cleanup-Tmp; Fail3 "cannot write $Out : $($_.Exception.Message)" }
# 세션 ID를 노출한다 — 이어서 호출하려면 이 값을 기록해 두고 -Resume <ID> 로 쓴다.
$sid = [regex]::Match($errTask.Result, 'session id:\s*([0-9a-fA-F-]+)')
if ($sid.Success) { Write-Host "[codex_run] session: $($sid.Groups[1].Value)" }
$modeDesc = if ($Resume) { "resumed=$Resume" } else { "sb=$Sandbox" }
Write-Host "[codex_run] OK ($Model/$modelId eff=$Effort $modeDesc) -> $Out ($((Get-Item $Out).Length) bytes)"
exit 0
