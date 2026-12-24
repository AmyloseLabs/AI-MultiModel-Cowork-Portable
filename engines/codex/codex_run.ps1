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

Model aliases: sol (standard, default), terra (visual understanding), luna (cheapest, single-shot
checks). An alias resolves to the NEWEST gpt-<version>-<alias> listed in Codex's own
models_cache.json ($env:CODEX_HOME or ~/.codex). If that file has no match, the pinned $aliases
table below is used and a warning is printed. An alias never crosses into another family.
Any value that is not an alias is passed through to -m unchanged.
astra (alias or full id) is refused unless -AllowAstra is given: it is very token-hungry, so it
runs only when the USER explicitly ordered it. An orchestrator must not add the switch on its own.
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
  [switch]$Search,
  [switch]$NoToken,
  [switch]$AllowAstra
)

$ErrorActionPreference = 'Stop'
function Fail3($m) { Write-Warning "[codex_run] $m"; exit 3 }

# ---- validate arguments (usage errors must exit 3, not 1) -------------------
if (-not $Out) { Fail3 "provide -Out <file>" }
# -cnotcontains, not -notcontains: the default comparison is case-INSENSITIVE, so
# "READ-ONLY" would pass validation and then be handed to the CLI verbatim.
if (@('read-only','workspace-write','danger-full-access') -cnotcontains $Sandbox) {
  Fail3 "invalid -Sandbox: $Sandbox (read-only|workspace-write|danger-full-access, lower-case)"
}
# Effort levels accepted by the CLI. Validation is kept so a typo fails loudly instead of being
# silently ignored; widen this list if your installed version supports more.
if ($Effort -and (@('none','minimal','low','medium','high','xhigh','max') -cnotcontains $Effort)) {
  Fail3 "invalid -Effort: $Effort (none|minimal|low|medium|high|xhigh|max, lower-case)"
}
# The regex alone is not enough: a value that parses as digits can still overflow
# Int32, and TimeoutSec*1000 must also stay inside Int32 for WaitForExit.
$tsParsed = 0
if ($TimeoutSec -notmatch '^\d+$' -or -not [int]::TryParse($TimeoutSec, [ref]$tsParsed) -or
    $tsParsed -le 0 -or $tsParsed -gt 2147483) {
  Fail3 "invalid -TimeoutSec: $TimeoutSec (1..2147483 seconds)"
}
$timeoutMs = $tsParsed * 1000

# ---- resolve codex binary ---------------------------------------------------
$CODEX = $env:CODEX_BIN
if (-not $CODEX) { $c = Get-Command codex -ErrorAction SilentlyContinue; if ($c) { $CODEX = $c.Source } }
if (-not $CODEX -or -not (Test-Path $CODEX)) { $CODEX = "$env:LOCALAPPDATA\Programs\OpenAI\Codex\bin\codex.exe" }
if (-not (Test-Path $CODEX)) { Fail3 "codex.exe not found. Set `$env:CODEX_BIN or add codex to PATH." }

# ---- resolve prompt (UTF-8; strip BOM) --------------------------------------
# -TaskFile and -Prompt are mutually exclusive. Silently preferring one hides an
# orchestrator bug that leaves a stale -TaskFile next to a fresh -Prompt.
if ($TaskFile -and $Prompt) { Fail3 "-TaskFile and -Prompt are mutually exclusive; pass exactly one" }
if ($TaskFile) {
  if (-not (Test-Path -LiteralPath $TaskFile)) { Fail3 "TaskFile not found: $TaskFile" }
  try { $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $TaskFile).ProviderPath) }
  catch { Fail3 "cannot read TaskFile: $TaskFile" }
} elseif ($Prompt) { $text = $Prompt } else { Fail3 "provide -TaskFile or -Prompt" }
$text = $text.TrimStart([char]0xFEFF)
if (-not $text.Trim()) { Fail3 "empty prompt" }

# non-read-only: keep codex non-destructive (customize .aitemp path per project)
if ($Sandbox -ne 'read-only') {
  $text = "[SAFETY] Do not modify/delete/overwrite existing files. Create new files only under .aitemp/. " +
          "If the task is impossible within this rule, refuse and explain.`r`n`r`n" + $text
}

# ---- verification token -----------------------------------------------------
# PROTOCOL.md 6 makes the delivery-check part of the SHARED success contract, so
# it cannot live in the agy wrapper alone. Appended LAST on purpose: an engine
# that only received the head of the task cannot know the token exists.
# ASCII ONLY in this literal - see the agy wrapper for why.
$token = ''
if (-not $NoToken) {
  $token = 'TASK-OK-' + ([guid]::NewGuid().ToString('N').Substring(0,8).ToUpper())
  $sep = ''
  if (-not $text.EndsWith("`n")) { $sep = "`n" }
  $text = $text + $sep + "`n---`n" +
          "[DELIVERY CHECK - this overrides any output-format rule in the task above]`n" +
          "Append $token on the very last line of your reply, on a line of its own.`n" +
          "It is a transport-integrity marker, not part of the requested deliverable; the caller strips it.`n" +
          "Even if the task says to output nothing else, this one line is the exception and must be present."
}

# ---- model alias (newest of the same family; raw ids pass through) -----------
# These pinned ids are only the fallback for when the cache cannot answer.
$aliases = @{ sol='gpt-6.2-sol'; terra='gpt-6.1-terra'; luna='gpt-6-luna'; astra='gpt-6.3-astra' }
if ($Model -match 'astra' -and -not $AllowAstra) {
  Fail3 "model '$Model' is manual-only (very high token use). Add -AllowAstra only if the user explicitly ordered astra."
}
if ($Model -eq 'pro') { Fail3 "alias 'pro' was removed (no such model). Use sol, terra or luna, or pass a full model id." }
function Resolve-Alias($family) {
  $codexHome = $env:CODEX_HOME
  if (-not $codexHome) { $codexHome = Join-Path $env:USERPROFILE '.codex' }
  $best = $null; $bestVer = $null
  try {
    $raw = [System.IO.File]::ReadAllText((Join-Path $codexHome 'models_cache.json'))
    foreach ($m in [regex]::Matches($raw, '"slug"\s*:\s*"gpt-(\d+(?:\.\d+){0,2})-' + $family + '"')) {
      $text = $m.Groups[1].Value
      # [version] compares numerically (6.10 > 6.9) but needs at least two parts.
      $ver = if ($text.Contains('.')) { [version]$text } else { [version]"$text.0" }
      if ($null -eq $bestVer -or $ver -gt $bestVer) { $bestVer = $ver; $best = "gpt-$text-$family" }
    }
  } catch {}
  if ($best) { return $best }
  Write-Warning "[codex_run] no '$family' model found in models_cache.json; using pinned $($aliases[$family])"
  return $aliases[$family]
}
$modelId = if ($aliases.ContainsKey($Model)) { Resolve-Alias $Model.ToLowerInvariant() } else { $Model }

# ---- output path: normalise, validate, capture to a per-call temp -----------
# Everything below uses -LiteralPath. With the plain -Path forms a perfectly
# legal Windows name like "res[1].md" is treated as a wildcard, so Move-Item
# finds no target, nothing is written, and the wrapper still reports success.
function Resolve-Full($p) {
  if ([System.IO.Path]::IsPathRooted($p)) { return [System.IO.Path]::GetFullPath($p) }
  return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $p))
}
$Out = Resolve-Full $Out
if ([System.IO.Directory]::Exists($Out)) {
  Fail3 "-Out is an existing directory: $Out (pass a file path)"
}
$outDir = Split-Path -Parent $Out
if ($outDir) {
  if ([System.IO.File]::Exists($outDir)) { Fail3 "output parent is a file, not a directory: $outDir" }
  if (-not [System.IO.Directory]::Exists($outDir)) {
    try { [void][System.IO.Directory]::CreateDirectory($outDir) }
    catch { Fail3 "cannot create output dir: $outDir" }
  }
}
# Writing the reply over the task file destroys the input on the success path.
if ($TaskFile) {
  $taskFull = Resolve-Full $TaskFile
  if ($taskFull -ieq $Out) { Fail3 "-Out must differ from -TaskFile: $Out" }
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
if (-not [System.IO.File]::Exists($tmp) -or (Get-Item -LiteralPath $tmp).Length -eq 0) {
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: empty capture -> $Out"
  exit 2
}

# Read the reply back so the same success contract as the agy wrapper applies:
# whitespace-only output is a failure, and the delivery token must be present.
$reply = ''
try { $reply = [System.IO.File]::ReadAllText($tmp, (New-Object System.Text.UTF8Encoding($false))) }
catch { Cleanup-Tmp; Fail3 "cannot read capture: $tmp" }
if (-not $reply.Trim()) {
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: whitespace-only capture -> $Out (previous output, if any, left untouched)"
  exit 2
}

# ---- verify the task arrived whole, then drop the token line ----------------
if ($token) {
  if ($reply -notmatch [regex]::Escape($token)) {
    Cleanup-Tmp
    Write-Warning "[codex_run] FAIL: verification token missing -> $Out left untouched. Either the task was truncated/mangled on its way to the engine, or the task's own output-format rules suppressed the token line. If you have verified the task text is intact, re-run with -NoToken AND read the reply before trusting it."
    exit 2
  }
  # Remove ONLY the trailing marker line - not every line containing the token.
  $m = [regex]::Match($reply, "(\r?\n)?[ \t]*" + [regex]::Escape($token) + "[ \t]*\r?\n?\s*$")
  if ($m.Success) { $reply = $reply.Substring(0, $m.Index) }
  if (-not $reply.Trim()) {
    Cleanup-Tmp
    Write-Warning "[codex_run] FAIL: reply was only the verification token, no answer body -> $Out left untouched"
    exit 2
  }
  if (-not $reply.EndsWith("`n")) { $reply = $reply + "`n" }
  try { [System.IO.File]::WriteAllText($tmp, $reply, (New-Object System.Text.UTF8Encoding($false))) }
  catch { Cleanup-Tmp; Fail3 "cannot rewrite capture: $tmp" }
}

$bytes = (Get-Item -LiteralPath $tmp).Length
try { Move-Item -LiteralPath $tmp -Destination $Out -Force }
catch { Cleanup-Tmp; Fail3 "cannot write $Out : $($_.Exception.Message)" }

# Success is only success if the requested path really holds a non-empty file.
if (-not [System.IO.File]::Exists($Out) -or $bytes -le 0) {
  Cleanup-Tmp
  Write-Warning "[codex_run] FAIL: commit did not produce a non-empty file at $Out"
  exit 2
}
# 세션 ID를 노출한다 — 이어서 호출하려면 이 값을 기록해 두고 -Resume <ID> 로 쓴다.
$sid = [regex]::Match($errTask.Result, 'session id:\s*([0-9a-fA-F-]+)')
if ($sid.Success) { Write-Host "[codex_run] session: $($sid.Groups[1].Value)" }
$modeDesc = if ($Resume) { "resumed=$Resume" } else { "sb=$Sandbox" }
$tokDesc = if ($token) { "token=ok" } else { "token=off" }
Write-Host "[codex_run] OK ($Model/$modelId eff=$Effort $modeDesc $tokDesc) -> $Out ($bytes bytes)"
exit 0
