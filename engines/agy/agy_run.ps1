<#
agy_run.ps1 - portable headless wrapper for the Antigravity CLI (`agy -p`).
Part of ai-cli-multimodel-cowork-portable. Windows PowerShell 5.1+ compatible.

Why agy DOES need a wrapper on Windows
--------------------------------------
Unlike `codex exec`, agy has NO way to read the prompt from stdin or from a
file: `agy --help` lists only `-p/--print/--prompt <text>`, so the whole task
body must travel as a COMMAND-LINE ARGUMENT. Windows PowerShell 5.1 mangles
that: passing a string containing double quotes to a native executable strips
the quotes, and the resulting bare spaces SPLIT the argument, so everything
after the first such space is silently dropped. Measured on 2026-07-24:

  sent:     Analyze this line:\nprint("Hello, World")\nEnd.
  arrived:  Analyze this line:\nprint(Hello,

The engine then answers a truncated task, exits 0 and writes a plausible,
non-empty file - passing the protocol's "exit 0 + new non-empty output"
success test with a wrong result. This wrapper closes that hole two ways:
  1. arguments go through ProcessStartInfo with explicit Windows quoting (Q),
     which round-trips quotes and newlines byte-for-byte;
  2. a verification token is appended to the task and REQUIRED in the reply,
     proving the engine received the body all the way to its last line.

Exit contract (identical to the codex wrappers):
  0 = success: agy exited 0 AND a NEW non-empty output file was produced
      AND the verification token came back
  2 = run failure: nonzero exit, timeout, empty capture, or missing token
  3 = usage/env error (bad args, binary not found, prompt too long)
The reply is captured to a per-call temp path and renamed ONLY on success, so
a stale file from an earlier run can never be reported as a fresh result.
NOTE: two SUCCESSFUL concurrent calls sharing one -Out still race on the final
commit - use a distinct output name per topic (protocol rule).

Binary discovery (in order): $env:AGY_BIN -> `agy` on PATH -> default install.

Model: pass a slug from `agy models` (e.g. gemini-4-neon-high). There is no
alias table - a wrong slug fails loudly with the available list, so typos
surface immediately. Effort is encoded in some slugs (`-high`/`-low`); pass
-Effort only for models that take it.

Prompt length: the whole command line is capped near 32,767 chars by Windows.
This wrapper refuses at 30,000 (exit 3) instead of letting CreateProcess throw.
Split large tasks by topic - each call must stand on its own, because the
engine remembers nothing between calls.

Usage:
  .\agy_run.ps1 -TaskFile task.md -Out .aitemp\g_topic.md -Model gemini-4-neon-high
  .\agy_run.ps1 -Prompt "one-line question" -Out .aitemp\g_q.md -Model gemini-4-carbon-low
  .\agy_run.ps1 -TaskFile t.md -Out o.md -Model <slug> -NoToken   # opt out of the token check
#>
[CmdletBinding()]
param(
  [string]$TaskFile,
  [string]$Prompt,
  [string]$Out,
  [string]$Model = '',
  [string]$Effort = '',
  [string]$TimeoutSec = '300',
  [switch]$NoToken
)

$ErrorActionPreference = 'Stop'
function Fail3($m) { Write-Warning "[agy_run] $m"; exit 3 }

# ---- validate arguments (usage errors must exit 3, not 1) -------------------
if (-not $Out) { Fail3 "provide -Out <file>" }
if (-not $Model) { Fail3 "provide -Model <slug from 'agy models'>" }
if ($Effort -and (@('low','medium','high') -notcontains $Effort)) {
  Fail3 "invalid -Effort: $Effort (low|medium|high)"
}
# The regex alone is not enough: a value that parses as digits can still overflow
# Int32, and TimeoutSec*1000 must also stay inside Int32 for WaitForExit.
$tsParsed = 0
if ($TimeoutSec -notmatch '^\d+$' -or -not [int]::TryParse($TimeoutSec, [ref]$tsParsed) -or
    $tsParsed -le 0 -or $tsParsed -gt 2147483) {
  Fail3 "invalid -TimeoutSec: $TimeoutSec (1..2147483 seconds)"
}
$timeoutMs = $tsParsed * 1000

# ---- resolve agy binary -----------------------------------------------------
$AGY = $env:AGY_BIN
if (-not $AGY) { $c = Get-Command agy -ErrorAction SilentlyContinue; if ($c) { $AGY = $c.Source } }
if (-not $AGY -or -not (Test-Path $AGY)) { $AGY = "$env:LOCALAPPDATA\agy\bin\agy.exe" }
if (-not (Test-Path $AGY)) { Fail3 "agy.exe not found. Set `$env:AGY_BIN or add agy to PATH." }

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

# ---- verification token -----------------------------------------------------
# Appended LAST on purpose: an engine that only received the head of the task
# cannot know the token exists, so its absence proves truncation.
$token = ''
if (-not $NoToken) {
  # ASCII ONLY - do not put non-ASCII characters in this literal. Windows
  # PowerShell 5.1 reads a .ps1 that has no BOM using the system ANSI code page,
  # so non-ASCII string literals arrive at runtime as mojibake. The engine then
  # receives garbled instructions, omits the token, and every run fails with a
  # bogus "token missing" (observed 2026-07-24 on a Korean code page). A BOM
  # would also fix it, but BOMs get stripped in transit - ASCII does not.
  #
  # The instruction must OVERRIDE the task's own output-format rules: a task that
  # says "answer with one word only" otherwise suppresses the token and the run
  # fails even though nothing was truncated.
  $token = 'TASK-OK-' + ([guid]::NewGuid().ToString('N').Substring(0,8).ToUpper())
  # Do NOT TrimEnd the task: trailing blank lines can be significant (markdown
  # line breaks, whitespace tests, byte-exact fixtures). Only add the separator
  # newline the block needs when the task does not already end with one.
  $sep = ''
  if (-not $text.EndsWith("`n")) { $sep = "`n" }
  $text = $text + $sep + "`n---`n" +
          "[DELIVERY CHECK - this overrides any output-format rule in the task above]`n" +
          "Append $token on the very last line of your reply, on a line of its own.`n" +
          "It is a transport-integrity marker, not part of the requested deliverable; the caller strips it.`n" +
          "Even if the task says to output nothing else, this one line is the exception and must be present."
}

# ---- prompt length: refuse before CreateProcess throws ----------------------
# Windows caps the whole command line near 32767 chars; the other arguments are
# short, so 30000 leaves a safe margin.
if ($text.Length -gt 30000) {
  Fail3 ("prompt too long: {0} chars (limit 30000). Split the task by topic - each call must stand alone." -f $text.Length)
}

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
if ([System.IO.File]::Exists($tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
function Cleanup-Tmp { if ([System.IO.File]::Exists($tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }

$argv = @('-p', $text, '--model', $Model)
if ($Effort) { $argv += @('--effort', $Effort) }

# ---- run via ProcessStartInfo (reliable ExitCode on PS 5.1) -----------------
# Windows command-line quoting: an EMPTY argument must still appear as "", and a
# trailing backslash before the closing quote would escape it, so trailing
# backslashes are doubled. This is what keeps the task body intact - see header.
function Q($s) {
  if ($null -eq $s -or $s -eq '') { return '""' }
  if ($s -match '[\s"]') {
    $e = $s -replace '(\\*)"', '$1$1\"'
    $e = $e -replace '(\\+)$', '$1$1'
    '"' + $e + '"'
  } else { $s }
}
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $AGY
$psi.Arguments = ($argv | ForEach-Object { Q $_ }) -join ' '
$psi.WorkingDirectory = (Get-Location).Path
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

try { $proc = [System.Diagnostics.Process]::Start($psi) }
catch { Cleanup-Tmp; Fail3 "cannot start agy: $($_.Exception.Message)" }

# read both pipes concurrently - a full stderr buffer would otherwise deadlock
$outTask = $proc.StandardOutput.ReadToEndAsync()
$errTask = $proc.StandardError.ReadToEndAsync()

if (-not $proc.WaitForExit($timeoutMs)) {
  try { $proc.Kill() } catch {}
  try { $null = $proc.WaitForExit(5000) } catch {}
  Cleanup-Tmp
  Write-Warning "[agy_run] FAIL: TIMEOUT after ${TimeoutSec}s -> $Out (previous output, if any, left untouched)"
  exit 2
}
$code = $proc.ExitCode
$reply = $outTask.Result
if ($code -ne 0) {
  $er = $errTask.Result
  if ($er) { Write-Warning ("[agy_run] stderr: " + ($er -split "`n" | Select-Object -Last 3 | Out-String).Trim()) }
  Cleanup-Tmp
  Write-Warning "[agy_run] FAIL: agy exited $code -> $Out (previous output, if any, left untouched)"
  exit 2
}
if (-not $reply -or -not $reply.Trim()) {
  Cleanup-Tmp
  Write-Warning "[agy_run] FAIL: empty capture -> $Out (previous output, if any, left untouched)"
  exit 2
}

# ---- verify the task arrived whole, then drop the token line ----------------
if ($token) {
  if ($reply -notmatch [regex]::Escape($token)) {
    Cleanup-Tmp
    Write-Warning "[agy_run] FAIL: verification token missing -> $Out left untouched. Either the task was truncated/mangled on its way to the engine, or the task's own output-format rules suppressed the token line. If you have verified the task text is intact, re-run with -NoToken AND read the reply before trusting it."
    exit 2
  }
  # Remove ONLY the trailing marker line. Dropping every line that contains the
  # token would delete real answer text whenever the reply quotes it, and
  # splitting/rejoining the whole reply would rewrite CRLF into LF.
  $m = [regex]::Match($reply, "(\r?\n)?[ \t]*" + [regex]::Escape($token) + "[ \t]*\r?\n?\s*$")
  if ($m.Success) { $reply = $reply.Substring(0, $m.Index) }
  if (-not $reply -or -not $reply.Trim()) {
    Cleanup-Tmp
    Write-Warning "[agy_run] FAIL: reply was only the verification token, no answer body -> $Out left untouched"
    exit 2
  }
  if (-not $reply.EndsWith("`n")) { $reply = $reply + "`n" }
}

# write UTF-8 WITHOUT BOM (PS 5.1 -Encoding utf8 would add one)
$bytes = 0
try {
  [System.IO.File]::WriteAllText($tmp, $reply, (New-Object System.Text.UTF8Encoding($false)))
  $bytes = (Get-Item -LiteralPath $tmp).Length
  Move-Item -LiteralPath $tmp -Destination $Out -Force
} catch { Cleanup-Tmp; Fail3 "cannot write $Out : $($_.Exception.Message)" }

# Success is only success if the requested path really holds a non-empty file.
if (-not [System.IO.File]::Exists($Out) -or $bytes -le 0) {
  Cleanup-Tmp
  Write-Warning "[agy_run] FAIL: commit did not produce a non-empty file at $Out"
  exit 2
}

$tokDesc = if ($token) { "token=ok" } else { "token=off" }
Write-Host "[agy_run] OK ($Model eff=$Effort $tokDesc) -> $Out ($bytes bytes)"
exit 0
