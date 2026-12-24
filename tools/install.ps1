# install.ps1 - deterministic installer for ai-cli-multimodel-cowork-portable.
#
# WHY A SCRIPT: the previous procedure lived in INSTALL.md as natural language for
# an AI agent to carry out. That is non-deterministic - on a file lock or a missing
# path an agent may skip a step, or move staging early, and the design collapses.
# Everything destructive now happens here, in one place, the same way every time.
#
# LAYOUT
#   <Home>/engines/      stable entry points (launchers). The global instruction file
#                        points HERE and nowhere else, so switching versions is one
#                        file write. This is the path the brief template already
#                        names, which is why there is no separate bin/ indirection:
#                        an extra layer meant every substituted path pointed at
#                        nothing.
#   <Home>/PROTOCOL.md   the protocol document at a stable path. It is read, not
#                        executed, so no launcher can stand in for it.
#   <Home>/current       one line: the active release id
#   <Home>/releases/<id> immutable release (payload + engines + MANIFEST.json)
#   <Home>/user/         user-owned overrides. Never written by update/uninstall.
#   <Home>/.lock         exclusive lock while a command mutates the home
#   <Home>/state.json    last durable step, so another session can see where a run
#                        stopped. It is a CLUE, not a recipe - `recover` is what acts
#                        on it.
#
# WHY RELEASES: the old procedure staged into <Home>/.staging, a CHILD of the tree it
# was replacing. Renaming the parent to a backup moved the staging with it; copying the
# child over the parent degraded to a file-by-file merge that leaves a half-updated
# install if it stops midway. A sibling release directory plus a single pointer makes
# activation one atomic write and rollback the same write in reverse.
#
# COMMANDS
#   install   -Home <dir> -Source <repo>     first install (refuses if already installed)
#   update    -Home <dir> -Source <repo>     new release, verify it, then switch
#   verify    -Home <dir> [-Release <id>]    run the smoke checks against a release
#   rollback  -Home <dir> [-Release <id>]    point back at the previous release
#   status    -Home <dir>                    what is installed and active
#   uninstall -Home <dir>                    remove managed files (keeps user/)
#   recover   -Home <dir>                    clean up after a run that stopped midway
#   configure   -Home <dir> -Brief <file>    write the marker block into a global
#                                            instruction file (backs it up first)
#   unconfigure -Brief <file>                remove that block again. uninstall used
#                                            to just tell the user to do this by hand,
#                                            which is not an executable instruction.
#
# Exit codes: 0 ok / 2 operation failed / 3 usage or environment error
[CmdletBinding()]
param(
  [Parameter(Position=0)][string]$Command = 'status',
  [string]$Home_,
  [string]$Source,
  [string]$Release,
  [string]$Brief,
  [switch]$Yes,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- helpers ----
function Say($m)  { Write-Host "[install] $m" }
function Warn($m) { Write-Warning "[install] $m" }
function Fail2($m){ Write-Warning "[install] FAIL: $m"; exit 2 }
function Fail3($m){ Write-Warning "[install] $m"; exit 3 }

function Full($p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return $null }
  if ([System.IO.Path]::IsPathRooted($p)) { return [System.IO.Path]::GetFullPath($p) }
  return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $p))
}
function Utf8NoBom { New-Object System.Text.UTF8Encoding($false) }
function WriteText($path, $text) { [System.IO.File]::WriteAllText($path, $text, (Utf8NoBom)) }
function ReadText($path) { [System.IO.File]::ReadAllText($path, (New-Object System.Text.UTF8Encoding($false))) }

# Write via a sibling temp file, then replace. A reader must never observe a
# half-written pointer or manifest.
function WriteAtomic($path, $text) {
  $tmp = "$path.tmp.$PID"
  WriteText $tmp $text
  Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Sha256($path) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $fs = [System.IO.File]::OpenRead($path)
    try { ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) -join '' }
    finally { $fs.Dispose() }
  } finally { $sha.Dispose() }
}

function NowUtc { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function NewReleaseId { (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0,4)) }

# ------------------------------------------------------------------ lock ----
# Two agents installing into the same home would otherwise interleave releases,
# backups and the pointer. CreateNew fails if the file exists, which is the lock.
$script:LockPath = $null
function AcquireLock($hm) {
  $lock = Join-Path $hm '.lock'
  if ([System.IO.File]::Exists($lock)) {
    $who = ''
    try { $who = (ReadText $lock).Trim() } catch {}
    Fail3 "another install/update is holding the lock: $lock`n  $who`n  If you are sure no other session is running, delete that file and retry."
  }
  $fs = $null
  try { $fs = [System.IO.File]::Open($lock, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write) }
  catch { Fail3 "cannot acquire lock: $lock ($($_.Exception.Message))" }
  $bytes = (Utf8NoBom).GetBytes("pid=$PID`nhost=$env:COMPUTERNAME`nuser=$env:USERNAME`nstarted=$(NowUtc)`ncommand=$Command`n")
  $fs.Write($bytes,0,$bytes.Length); $fs.Flush(); $fs.Dispose()
  $script:LockPath = $lock
}
function ReleaseLock {
  if ($script:LockPath -and [System.IO.File]::Exists($script:LockPath)) {
    Remove-Item -LiteralPath $script:LockPath -Force -ErrorAction SilentlyContinue
  }
  $script:LockPath = $null
}

# ----------------------------------------------------------------- state ----
# Recorded so a DIFFERENT session can see where a failed run stopped and finish or
# undo it. Written after each durable step, never only at the end.
function SetState($hm, $phase, $extra) {
  $o = [ordered]@{
    schema = 1; phase = $phase; at = NowUtc; pid = $PID; command = $Command
  }
  if ($extra) { foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] } }
  WriteAtomic (Join-Path $hm 'state.json') (($o | ConvertTo-Json -Depth 5))
}
function GetState($hm) {
  $p = Join-Path $hm 'state.json'
  if (-not [System.IO.File]::Exists($p)) { return $null }
  try { return (ReadText $p | ConvertFrom-Json) } catch { return $null }
}

# --------------------------------------------------------------- pointer ----
# A release id only. Never a path: a path in this file would let a corrupted or
# hand-edited pointer aim anywhere on disk.
function ReadCurrent($hm) {
  $p = Join-Path $hm 'current'
  if (-not [System.IO.File]::Exists($p)) { return $null }
  $id = (ReadText $p).Trim()
  if ($id -notmatch '^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$') { return $null }
  return $id
}
function SetCurrent($hm, $id) {
  # PROTOCOL.md is read, not executed, so no launcher can stand in for it; it is
  # copied to a stable path. Order matters: the document goes FIRST, the pointer
  # LAST. If the copy fails, `current` still names the old release and the install
  # stays internally consistent instead of half-switched.
  $src = Join-Path (ReleaseDir $hm $id) 'PROTOCOL.md'
  if ([System.IO.File]::Exists($src)) {
    $dst = Join-Path $hm 'PROTOCOL.md'
    $tmp = "$dst.tmp.$PID"                     # a reader holding the old file must
    Copy-Item -LiteralPath $src -Destination $tmp -Force   # not block the write
    Move-Item -LiteralPath $tmp -Destination $dst -Force
  }
  WriteAtomic (Join-Path $hm 'current') ($id + "`n")
}
function ReleaseDir($hm, $id) { Join-Path (Join-Path $hm 'releases') $id }
function ListReleases($hm) {
  $rd = Join-Path $hm 'releases'
  if (-not [System.IO.Directory]::Exists($rd)) { return @() }
  Get-ChildItem -LiteralPath $rd -Directory |
    Where-Object { $_.Name -match '^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$' } |
    Sort-Object Name | Select-Object -ExpandProperty Name
}

# -------------------------------------------------------------- manifest ----
# relative path + sha256 for every shipped file. Without this an update cannot tell
# "the old vendor file" from "a file the user edited", so it either clobbers user
# work or never updates anything.
#
# `Required` marks what the installed home cannot work without. Skipping one of these
# with a warning produced a release that verified and activated while missing the very
# document the brief points at, so a missing required source is now a hard stop.
$script:PayloadMap = @(
  @{ From = 'payload/PROTOCOL.md';     To = 'PROTOCOL.md';     Required = $true  }
  @{ From = 'payload/roles';           To = 'roles';           Required = $true  }
  @{ From = 'payload/global-brief.md'; To = 'global-brief.md'; Required = $true  }
  @{ From = 'engines';                 To = 'engines';         Required = $true  }
  @{ From = 'docs';                    To = 'docs';            Required = $false }
  @{ From = 'README.md';               To = 'README.md';       Required = $false }
  @{ From = 'INSTALL.md';              To = 'INSTALL.md';      Required = $false }
)

# Every file the home needs at runtime, checked by VerifyRelease regardless of which
# platform is running. Both sets are listed on purpose: a home built on one OS must
# stay usable from the other (this package shipped a POSIX/Windows split before).
$script:RequiredInRelease = @(
  'PROTOCOL.md'
  'global-brief.md'
  'engines\agy\agy_run.ps1'
  'engines\codex\codex_run.ps1'
  'engines\detect.ps1'
  'engines\agy\agy_run.sh'
  'engines\codex\codex_run.sh'
  'engines\detect.sh'
)

function CopyTree($src, $dst) {
  if ([System.IO.File]::Exists($src)) {
    $parent = Split-Path -Parent $dst
    if ($parent -and -not [System.IO.Directory]::Exists($parent)) { [void][System.IO.Directory]::CreateDirectory($parent) }
    Copy-Item -LiteralPath $src -Destination $dst -Force
  } elseif ([System.IO.Directory]::Exists($src)) {
    [void][System.IO.Directory]::CreateDirectory($dst)
    Get-ChildItem -LiteralPath $src -Recurse -File | ForEach-Object {
      $rel = $_.FullName.Substring($src.Length).TrimStart('\','/')
      $target = Join-Path $dst $rel
      $tp = Split-Path -Parent $target
      if ($tp -and -not [System.IO.Directory]::Exists($tp)) { [void][System.IO.Directory]::CreateDirectory($tp) }
      Copy-Item -LiteralPath $_.FullName -Destination $target -Force
    }
  } else {
    Fail3 "source not found: $src"
  }
}

function BuildRelease($hm, $source, $id) {
  $rd = ReleaseDir $hm $id
  if ([System.IO.Directory]::Exists($rd)) { Fail3 "release already exists: $rd" }
  [void][System.IO.Directory]::CreateDirectory($rd)

  foreach ($m in $script:PayloadMap) {
    $src = Join-Path $source ($m.From -replace '/','\')
    if (-not (Test-Path -LiteralPath $src)) {
      if ($m.Required) {
        Remove-Item -LiteralPath $rd -Recurse -Force -ErrorAction SilentlyContinue
        Fail3 "source tree is incomplete: $($m.From) is missing under $source. Nothing was written."
      }
      Warn "optional source missing, skipped: $($m.From)"
      continue
    }
    CopyTree $src (Join-Path $rd $m.To)
  }

  # manifest AFTER the copy so it describes what is actually on disk
  $files = @()
  Get-ChildItem -LiteralPath $rd -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($rd.Length).TrimStart('\','/') -replace '\\','/'
    if ($rel -eq 'MANIFEST.json') { return }
    # roles/ is the template users are expected to edit; everything else is vendor
    $kind = if ($rel -like 'roles/*') { 'user-editable' } else { 'vendor' }
    $files += [ordered]@{ path = $rel; sha256 = (Sha256 $_.FullName); kind = $kind }
  }
  $man = [ordered]@{
    schema = 1; release = $id; created = NowUtc
    source = $source
    files = $files
  }
  WriteAtomic (Join-Path $rd 'MANIFEST.json') (($man | ConvertTo-Json -Depth 6))
  Say "release built: $id ($($files.Count) files)"
  return $rd
}

# ------------------------------------------------------------ launchers ----
# The launchers are the ONLY stable paths. They resolve `current` at start and hand
# the real work to that release, so a call that begins before an update finishes
# keeps using the release it started with (no mixed generations mid-call).
#
# $onlyMissing is what update passes. A launcher's content depends on the LAYOUT, not
# on the release, so rewriting all six on every update is pure risk: it can only fail
# (a file lock, a half-written launcher) and can never produce anything different.
# Install writes them once; update just fills in anything that went missing.
function WriteLaunchers($hm, $onlyMissing = $false) {
  # Launchers go where the brief template already points: <Home>/engines/...
  # A separate bin/ layer meant every substituted path pointed at nothing.
  $root = $hm

  $psBody = @'
# Stable entry point. Resolves the active release ONCE, then delegates.
# Generated by install.ps1 - do not edit; edit the release instead.
# No param block and no [CmdletBinding()] on purpose. Either one makes PowerShell
# add the common parameters to this launcher, and then a caller passing -Out is
# rejected as ambiguous against -OutVariable / -OutBuffer. The automatic $args
# forwards every argument through untouched.
$ErrorActionPreference = 'Stop'
# Fixed relative depth, not an upward search for `current`: this launcher's own
# position in the tree is known at generation time, and searching upward could latch
# onto an unrelated file of the same name somewhere above the home.
$home_ = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '__UP__'))
$cur = Join-Path $home_ 'current'
if (-not (Test-Path -LiteralPath $cur)) { Write-Warning "[launcher] no active release: $cur"; exit 3 }
$id = (Get-Content -LiteralPath $cur -Raw).Trim()
if ($id -notmatch '^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$') { Write-Warning "[launcher] malformed release id in $cur"; exit 3 }
$real = Join-Path $home_ ("releases\{0}\__REL__" -f $id)
if (-not (Test-Path -LiteralPath $real)) { Write-Warning "[launcher] release file missing: $real"; exit 3 }
# $LASTEXITCODE is only refreshed when the child actually calls `exit`. If it dies
# on a terminating error the previous value survives, and the launcher would report
# whatever ran before this - measured: exit 7 propagates, a throw leaves 99 in place.
$global:LASTEXITCODE = 0
try { & $real @args }
catch {
  Write-Warning "[launcher] $($_.Exception.Message)"
  exit 2
}
exit $LASTEXITCODE
'@

  $shBody = @'
#!/usr/bin/env bash
# Stable entry point. Resolves the active release ONCE, then delegates.
# Generated by install.ps1 - do not edit; edit the release instead.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
home_="$(cd "$here/__UP__" && pwd)"
cur="$home_/current"
[ -f "$cur" ] || { echo "[launcher] no active release: $cur" >&2; exit 3; }
id="$(tr -d ' \t\r\n' < "$cur")"
case "$id" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *) echo "[launcher] malformed release id in $cur" >&2; exit 3;;
esac
real="$home_/releases/$id/__REL__"
[ -f "$real" ] || { echo "[launcher] release file missing: $real" >&2; exit 3; }
exec bash "$real" "$@"
'@

  $targets = @(
    @{ Name='engines\agy\agy_run.ps1';     Rel='engines\agy\agy_run.ps1';     Kind='ps'; Up='..\..' }
    @{ Name='engines\codex\codex_run.ps1'; Rel='engines\codex\codex_run.ps1'; Kind='ps'; Up='..\..' }
    @{ Name='engines\detect.ps1';          Rel='engines\detect.ps1';          Kind='ps'; Up='..'    }
    @{ Name='engines\agy\agy_run.sh';      Rel='engines/agy/agy_run.sh';      Kind='sh'; Up='../..' }
    @{ Name='engines\codex\codex_run.sh';  Rel='engines/codex/codex_run.sh';  Kind='sh'; Up='../..' }
    @{ Name='engines\detect.sh';           Rel='engines/detect.sh';           Kind='sh'; Up='..'    }
  )
  $written = 0
  foreach ($t in $targets) {
    $path = Join-Path $root $t.Name
    if ($onlyMissing -and [System.IO.File]::Exists($path)) { continue }
    $dir = Split-Path -Parent $path
    if ($dir) { [void][System.IO.Directory]::CreateDirectory($dir) }
    $body = if ($t.Kind -eq 'ps') { $psBody } else { $shBody }
    # String.Replace, not -replace: the value is a path, and the regex engine would
    # treat its dots and backslashes as syntax (that produced agy_run\.ps1).
    WriteAtomic $path ($body.Replace('__REL__', $t.Rel).Replace('__UP__', $t.Up))
    $written++
  }
  if ($written -gt 0) { Say "launchers written ($written): $root" }
  elseif ($onlyMissing) { Say "launchers already in place: $root" }
}

# ----------------------------------------------------------- retention ----
# Keep exactly two: what is active now, and the last release that was proven good
# (the rollback target). Everything older is dead weight - and a stale release that
# still looks installable is a trap for whoever reads the directory later.
#
# Pruning runs ONLY after a successful activation. A failed update must never be
# able to delete the thing you would roll back to.
function PruneReleases($hm, [string[]]$keep) {
  $removed = @()
  foreach ($r in (ListReleases $hm)) {
    if ($keep -contains $r) { continue }
    $p = ReleaseDir $hm $r
    try { Remove-Item -LiteralPath $p -Recurse -Force; $removed += $r }
    catch { Warn "could not prune $r ($($_.Exception.Message)) - left in place" }
  }
  if ($removed.Count -gt 0) { Say "pruned old releases: $($removed -join ', ')" }
  # Known gap: a call that started on a release older than the two kept would lose
  # its files mid-flight. That needs two updates inside one call, so it is accepted
  # rather than solved with reference counting.
}

# ------------------------------------------------------- orphan cleanup ----
# A run killed between "release built" and "activated" leaves a directory that is
# neither active nor a rollback target. Only directories with no MANIFEST.json are
# swept: the manifest is written last, so its absence is what proves the build never
# finished. install.sh has done this from the start; this side had not, which is
# exactly the kind of drift this package has been bitten by before.
function SweepOrphans($hm) {
  $cur = ReadCurrent $hm
  $st  = GetState $hm
  $prev = $null
  if ($st -and ($st.PSObject.Properties.Name -contains 'previous')) { $prev = $st.previous }
  foreach ($r in (ListReleases $hm)) {
    if ($r -eq $cur -or $r -eq $prev) { continue }
    if ([System.IO.File]::Exists((Join-Path (ReleaseDir $hm $r) 'MANIFEST.json'))) { continue }
    Warn "sweeping incomplete release: $r"
    Remove-Item -LiteralPath (ReleaseDir $hm $r) -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# ---------------------------------------------------------------- verify ----
# Runs against the RELEASE being installed, never against whatever happens to be
# active. The old procedure verified <Home>/engines while the new files sat in
# <Home>/.staging, so an upgrade validated the version it was about to discard.
function VerifyRelease($hm, $id) {
  $rd = ReleaseDir $hm $id
  if (-not [System.IO.Directory]::Exists($rd)) { Fail2 "release not found: $rd" }
  $problems = @()

  $man = Join-Path $rd 'MANIFEST.json'
  if (-not [System.IO.File]::Exists($man)) { $problems += "MANIFEST.json missing" }
  else {
    $m = ReadText $man | ConvertFrom-Json
    foreach ($f in $m.files) {
      $p = Join-Path $rd ($f.path -replace '/','\')
      if (-not [System.IO.File]::Exists($p)) { $problems += "missing: $($f.path)"; continue }
      if ((Sha256 $p) -ne $f.sha256) { $problems += "hash mismatch: $($f.path)" }
    }
  }

  # Presence first, for EVERY file the home needs - including the POSIX scripts this
  # platform cannot parse and PROTOCOL.md, which nothing executes. Checking only the
  # three PowerShell engines let a release without PROTOCOL.md verify and activate,
  # leaving the brief pointing at a document that was never installed.
  foreach ($rel in $script:RequiredInRelease) {
    if (-not [System.IO.File]::Exists((Join-Path $rd $rel))) { $problems += "missing: $rel" }
  }

  # Then syntax, but only for what this platform can actually parse.
  foreach ($rel in @('engines\agy\agy_run.ps1','engines\codex\codex_run.ps1','engines\detect.ps1')) {
    $p = Join-Path $rd $rel
    if (-not [System.IO.File]::Exists($p)) { continue }   # already reported above
    $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) { $problems += "parse error in ${rel}: $($errs[0].Message)" }
  }

  # Usage errors must exit 3 - that check needs no engine and no quota.
  $probe = Join-Path $rd 'engines\agy\agy_run.ps1'
  if ([System.IO.File]::Exists($probe)) {
    $so = Join-Path $env:TEMP "aicw-verify-$PID.out"
    # The probe path is QUOTED. -ArgumentList joins its items with spaces and hands the
    # result to the child as one command line, so an unquoted path split at every space:
    # installing into "C:\...\ai cowork test\" failed verification with exit -196608,
    # which reads as a broken release rather than as a broken command line.
    $p = Start-Process powershell.exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $probe + '"')) `
         -NoNewWindow -Wait -PassThru -RedirectStandardOutput $so -RedirectStandardError "$so.err"
    if ($p.ExitCode -ne 3) { $problems += "agy_run.ps1 with no args returned $($p.ExitCode), expected 3 (usage error)" }
    Remove-Item -LiteralPath $so,"$so.err" -Force -ErrorAction SilentlyContinue
  }

  if ($problems.Count -gt 0) {
    Warn "verification failed for release ${id}:"
    # Unique: a file that is both recorded in the manifest and on the required list
    # is reported by each check, and "missing: PROTOCOL.md" twice reads like two
    # different faults.
    $problems | Select-Object -Unique | ForEach-Object { Warn "  - $_" }
    return $false
  }
  Say "verification passed: $id"
  return $true
}

# ------------------------------------------------------------- commands ----
function Cmd-Install($hm, $source) {
  # -DryRun answers a question; it must not leave a trace. It used to take the lock
  # and write state.json 'preparing' before returning, so a plain "what would this
  # do?" left the home looking like an install that had been abandoned midway - and
  # the next real run refused to start because the lock was still there.
  if ($DryRun) {
    if (ReadCurrent $hm) { Fail3 "already installed (current release exists). Use -Command update." }
    Say "dry-run: would build a release in $hm and activate it (no lock taken, nothing written)"
    return
  }
  [void][System.IO.Directory]::CreateDirectory($hm)
  AcquireLock $hm
  try {
    # Re-read under the lock. The check above the lock is a courtesy for the common
    # case; this one is the one that decides.
    if (ReadCurrent $hm) { Fail3 "already installed (current release exists). Use -Command update." }
    SweepOrphans $hm
    $id = NewReleaseId
    SetState $hm 'preparing' @{ release = $id }
    BuildRelease $hm $source $id | Out-Null
    SetState $hm 'validating' @{ release = $id }
    if (-not (VerifyRelease $hm $id)) {
      Remove-Item -LiteralPath (ReleaseDir $hm $id) -Recurse -Force -ErrorAction SilentlyContinue
      SetState $hm 'failed' @{ release = $id; reason = 'verification' }
      Fail2 "verification failed; release discarded, nothing activated"
    }
    [void][System.IO.Directory]::CreateDirectory((Join-Path $hm 'user'))
    WriteLaunchers $hm
    SetCurrent $hm $id
    SetState $hm 'active' @{ release = $id }
    Say "installed and active: $id"
    Say "point your global instruction file at: $hm  (see -Command configure)"
  } finally { ReleaseLock }
}

function Cmd-Update($hm, $source) {
  if ($DryRun) {
    $p = ReadCurrent $hm
    if (-not $p) { Fail3 "no active release. Use -Command install (or migrate for an old layout)." }
    Say "dry-run: would build a new release and switch from $p (no lock taken, nothing written)"
    return
  }
  AcquireLock $hm
  try {
    # `previous` is read INSIDE the lock. Read before it, two overlapping updates both
    # see the same old id, and the second one prunes on a stale pair - deleting the
    # release the first one just made the rollback target.
    $prev = ReadCurrent $hm
    if (-not $prev) { Fail3 "no active release. Use -Command install (or migrate for an old layout)." }
    SweepOrphans $hm
    $id = NewReleaseId
    SetState $hm 'preparing' @{ release = $id; previous = $prev }
    BuildRelease $hm $source $id | Out-Null
    SetState $hm 'validating' @{ release = $id; previous = $prev }
    if (-not (VerifyRelease $hm $id)) {
      Remove-Item -LiteralPath (ReleaseDir $hm $id) -Recurse -Force -ErrorAction SilentlyContinue
      SetState $hm 'active' @{ release = $prev; note = 'update aborted at verification' }
      Fail2 "verification failed; release discarded, $prev still active"
    }
    WriteLaunchers $hm $true                 # fill gaps only; see WriteLaunchers
    SetCurrent $hm $id                       # the switch: one file write
    SetState $hm 'active' @{ release = $id; previous = $prev; last_good = $prev }
    Say "updated: $prev -> $id"
    Say "rollback with: -Command rollback -Release $prev"
    # Only now, with the new release proven and active, is it safe to drop old ones.
    PruneReleases $hm @($id, $prev)
  } finally { ReleaseLock }
}

function Cmd-Rollback($hm, $target) {
  if ($DryRun) {
    $c = ReadCurrent $hm
    $t = $target
    if (-not $t) {
      $older = (ListReleases $hm) | Where-Object { $_ -ne $c }
      if (-not $older) { Fail3 "no other release to roll back to" }
      $t = $older | Select-Object -Last 1
    }
    Say "dry-run: would switch $c -> $t (no lock taken, nothing written)"
    return
  }
  AcquireLock $hm
  try {
    # Same reason as update: resolve the target against state read under the lock.
    $cur = ReadCurrent $hm
    $rels = ListReleases $hm
    if (-not $target) {
      $older = $rels | Where-Object { $_ -ne $cur }
      if (-not $older) { Fail3 "no other release to roll back to" }
      $target = $older | Select-Object -Last 1
    }
    if ($rels -notcontains $target) { Fail3 "unknown release: $target" }
    if (-not (VerifyRelease $hm $target)) { Fail2 "target release does not verify: $target" }
    SetCurrent $hm $target
    SetState $hm 'active' @{ release = $target; previous = $cur; note = 'rollback' }
    Say "rolled back: $cur -> $target"
  } finally { ReleaseLock }
}

function Cmd-Status($hm) {
  if (-not [System.IO.Directory]::Exists($hm)) { Say "not installed: $hm"; return }
  $cur = ReadCurrent $hm
  $st  = GetState $hm
  Say "home     : $hm"
  Say "active   : $(if ($cur) { $cur } else { '<none>' })"
  Say "releases : $((ListReleases $hm) -join ', ')"
  if ($st) { Say "state    : phase=$($st.phase) at=$($st.at) pid=$($st.pid) command=$($st.command)" }
  $lock = Join-Path $hm '.lock'
  if ([System.IO.File]::Exists($lock)) { Warn "LOCK HELD:`n$(ReadText $lock)" }
  if ($st -and $st.phase -notin @('active')) {
    Warn "last operation did not reach 'active'. Another session can clean up after it:"
    Warn "  install.ps1 -Command recover  -Home `"$hm`"    # sweep what never finished"
    Warn "  install.ps1 -Command rollback -Home `"$hm`"    # go back to a known release"
  }
}

function Cmd-Uninstall($hm) {
  # Ownership gate. Without it `-Home_ C:\` or a mistyped path would recursively
  # delete that directory's bin/ and releases/ - folders that are perfectly normal
  # names in an unrelated project. Refuse anything this installer did not create.
  $looksOwned = ([System.IO.File]::Exists((Join-Path $hm 'current')) -and
                 [System.IO.Directory]::Exists((Join-Path $hm 'releases')))
  if (-not $looksOwned) {
    Fail3 "$hm does not look like an ai-cowork home (needs both current and releases/). Refusing to delete anything."
  }
  $root = [System.IO.Path]::GetPathRoot($hm)
  if ($hm.TrimEnd('\','/') -ieq $root.TrimEnd('\','/')) { Fail3 "refusing to uninstall from a drive root: $hm" }
  if ((ListReleases $hm).Count -eq 0) { Fail3 "$hm has no valid releases; refusing to delete (nothing proves this is ours)." }
  if (-not $Yes -and -not $DryRun) {
    Fail3 "uninstall removes $hm\releases, $hm\engines and $hm\PROTOCOL.md. Re-run with -Yes to confirm."
  }
  if ($DryRun) {
    Say "dry-run: would remove releases/, engines/, current, state.json, PROTOCOL.md (user/ kept; no lock taken)"
    return
  }
  AcquireLock $hm
  try {
    $cur = ReadCurrent $hm
    # Remove what this installer creates. `bin/` is only here to clean up homes made
    # by the earlier layout; current installs put launchers under engines/.
    foreach ($d in @('releases','engines','bin')) {
      $p = Join-Path $hm $d
      if ([System.IO.Directory]::Exists($p)) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
    foreach ($f in @('current','state.json','PROTOCOL.md')) {
      $p = Join-Path $hm $f
      if ([System.IO.File]::Exists($p)) { Remove-Item -LiteralPath $p -Force }
    }
    Say "removed managed files (was: $cur). user/ kept at $hm\user"
    Say "the global instruction file still holds the marker block. Remove it with:"
    Say "  install.cmd unconfigure --brief <your global instruction file>"
  } finally { ReleaseLock }
}

# --------------------------------------------------------------- recover ----
# state.json records where a run stopped, but reading it was left to a human (or to
# an agent improvising), which is the non-determinism this script exists to remove.
#
# There is nothing to "finish": activation is a single pointer write, so `current`
# names either the old release or the new one, never something in between. Recovery
# is therefore always the same - throw away what did not finish being built, and
# confirm what is active still verifies.
function Cmd-Recover($hm) {
  if (-not [System.IO.Directory]::Exists($hm)) { Fail3 "not installed: $hm" }
  $st = GetState $hm

  # A lock held by a process that no longer exists blocks every future run. install.sh
  # has always reclaimed those; this side only ever told the user to delete the file.
  $lock = Join-Path $hm '.lock'
  if ([System.IO.File]::Exists($lock)) {
    $owner = ''
    try { $owner = (ReadText $lock).Trim() } catch {}
    $lpid = 0
    if ($owner -match 'pid=(\d+)') { $lpid = [int]$Matches[1] }
    $alive = $false
    if ($lpid -gt 0) { $alive = [bool](Get-Process -Id $lpid -ErrorAction SilentlyContinue) }
    if ($alive) {
      Fail3 "a live process (pid $lpid) still holds $lock. Wait for it, or stop it, then re-run recover."
    }
    if ($DryRun) { Say "dry-run: would reclaim the stale lock from dead pid $lpid" }
    else { Warn "stale lock from dead pid $lpid - reclaiming"; Remove-Item -LiteralPath $lock -Force }
  }

  if ($DryRun) {
    $cur = ReadCurrent $hm
    Say "dry-run: active=$(if ($cur) { $cur } else { '<none>' }); would sweep releases with no MANIFEST.json"
    return
  }

  AcquireLock $hm
  try {
    SweepOrphans $hm
    $cur = ReadCurrent $hm
    if (-not $cur) {
      SetState $hm 'failed' @{ reason = 'no active release after recovery' }
      Fail2 "no active release. Nothing was ever activated here - run install, or rollback -Release <id> if releases/ still holds one."
    }
    if (-not (VerifyRelease $hm $cur)) {
      SetState $hm 'failed' @{ release = $cur; reason = 'active release does not verify' }
      Fail2 "the ACTIVE release $cur does not verify. Roll back to a known-good one: -Command rollback -Release <id>"
    }
    WriteLaunchers $hm $true
    SetState $hm 'active' @{ release = $cur; note = 'recovered' }
    $was = if ($st) { $st.phase } else { '<no state>' }
    Say "recovered: $cur is active and verifies (previous phase: $was)"
  } finally { ReleaseLock }
}

Set-Variable -Name BEGIN_MARK -Value '<!-- BEGIN ai-cowork -->' -Option Constant
Set-Variable -Name END_MARK   -Value '<!-- END ai-cowork -->'   -Option Constant

function Cmd-Configure($hm, $briefTarget) {
  # This was blocked while the two layouts disagreed: the brief template names
  # {{AICOWORK_HOME}}/engines/agy/agy_run.sh, and the launchers used to be written
  # flat under bin/. Substituting would have written paths that do not exist into the
  # user's global instruction file. The launchers now live at <Home>/engines/..., so
  # the substitution below produces real paths and the block is gone.
  if (-not $briefTarget) { Fail3 "provide -Brief <global instruction file>" }
  $cur = ReadCurrent $hm
  if (-not $cur) { Fail3 "nothing active to point at; install first" }
  $src = Join-Path (ReleaseDir $hm $cur) 'global-brief.md'
  if (-not [System.IO.File]::Exists($src)) { Fail2 "release has no global-brief.md" }

  # The brief points at <Home>, never at a release path. That is what keeps switching
  # versions to a single write instead of "pointer AND instruction file, atomically".
  # String.Replace, not -replace: $hm is a path, and in a regex REPLACEMENT string `$`
  # introduces a group reference - a home under a folder named `$work` would be eaten.
  # The template's POSIX lines continue with `/` and its Windows lines with `\`. The home
  # is written in the matching style: an unquoted C:\dir in a bash line loses its backslashes.
  $h = $hm.TrimEnd('\','/')
  $block = (ReadText $src).Replace('{{AICOWORK_HOME}}\', $h + '\').Replace('{{AICOWORK_HOME}}', $h.Replace('\','/'))

  $existing = ''
  if ([System.IO.File]::Exists($briefTarget)) { $existing = ReadText $briefTarget }
  $b = ([regex]::Matches($existing, [regex]::Escape($BEGIN_MARK))).Count
  $e = ([regex]::Matches($existing, [regex]::Escape($END_MARK))).Count
  if ($b -ne $e) { Fail3 "marker pair is unbalanced in $briefTarget (begin=$b end=$e). Fix by hand; refusing to write." }
  if ($b -gt 1)  { Fail3 "marker block appears $b times in $briefTarget. Fix by hand; refusing to write." }

  # Match the target's line endings. The template may be checked out as CRLF while the
  # instruction file is LF (or the reverse); inserting it as-is leaves a mixed file.
  $nl = if ($existing.Contains("`r`n")) { "`r`n" } else { "`n" }
  $block = $block.Replace("`r`n", "`n").TrimEnd("`n").Replace("`n", $nl)

  $new = if ($b -eq 1) {
    [regex]::Replace($existing,
      [regex]::Escape($BEGIN_MARK) + '(?s).*?' + [regex]::Escape($END_MARK),
      { param($m) $block })
  } else {
    ($existing.TrimEnd() + $nl + $nl + $block + $nl)
  }
  if ($DryRun) { Say "dry-run: would write $([regex]::Matches($block,"`n").Count) lines into $briefTarget"; return }
  if ([System.IO.File]::Exists($briefTarget)) {
    # Milliseconds, not seconds: configure immediately followed by unconfigure lands in
  # the same second, and -Force then overwrote the only copy of the original.
  $bak = "$briefTarget.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
    Copy-Item -LiteralPath $briefTarget -Destination $bak -Force
    Say "backed up: $bak"
  }
  WriteAtomic $briefTarget $new
  Say "configured: $briefTarget -> $hm"
}

function Cmd-Unconfigure($briefTarget) {
  # The counterpart to configure. uninstall used to end by telling the user to remove
  # the marker block "by hand" - an instruction with no command behind it, in a script
  # written precisely so that no step depends on someone improvising it.
  if (-not $briefTarget) { Fail3 "provide -Brief <global instruction file>" }
  if (-not [System.IO.File]::Exists($briefTarget)) { Fail3 "no such file: $briefTarget" }
  $existing = ReadText $briefTarget
  $b = ([regex]::Matches($existing, [regex]::Escape($BEGIN_MARK))).Count
  $e = ([regex]::Matches($existing, [regex]::Escape($END_MARK))).Count
  if ($b -eq 0 -and $e -eq 0) { Say "no marker block in $briefTarget - nothing to remove"; return }
  if ($b -ne $e) { Fail3 "marker pair is unbalanced in $briefTarget (begin=$b end=$e). Fix by hand; refusing to write." }
  if ($b -gt 1)  { Fail3 "marker block appears $b times in $briefTarget. Fix by hand; refusing to write." }

  $new = [regex]::Replace($existing,
    [regex]::Escape($BEGIN_MARK) + '(?s).*?' + [regex]::Escape($END_MARK),
    { param($m) '' })
  $new = $new -replace '(\r?\n){3,}', "`n`n"      # don't leave a hole where it was
  if ($DryRun) { Say "dry-run: would remove the marker block from $briefTarget"; return }
  # Milliseconds, not seconds: configure immediately followed by unconfigure lands in
  # the same second, and -Force then overwrote the only copy of the original.
  $bak = "$briefTarget.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
  Copy-Item -LiteralPath $briefTarget -Destination $bak -Force
  Say "backed up: $bak"
  WriteAtomic $briefTarget ($new.TrimEnd() + "`n")
  Say "unconfigured: removed the ai-cowork block from $briefTarget"
}

# ------------------------------------------------------------------ main ----
if (-not $Home_) {
  if ($env:AICOWORK_HOME) { $Home_ = $env:AICOWORK_HOME }
  else { $Home_ = Join-Path $env:USERPROFILE '.ai-cowork' }
}
$Home_ = Full $Home_
# This script lives in <repo>/tools, so the package root is one level up.
if ($Source) { $Source = Full $Source }
else { $Source = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }

switch ($Command.ToLowerInvariant()) {
  'install'   { Cmd-Install   $Home_ $Source }
  'update'    { Cmd-Update    $Home_ $Source }
  'verify'    { $id = if ($Release) { $Release } else { ReadCurrent $Home_ }
                if (-not $id) { Fail3 "no release to verify" }
                if (VerifyRelease $Home_ $id) { exit 0 } else { exit 2 } }
  'rollback'  { Cmd-Rollback  $Home_ $Release }
  'status'    { Cmd-Status    $Home_ }
  'uninstall' { Cmd-Uninstall $Home_ }
  'recover'   { Cmd-Recover   $Home_ }
  'configure' { Cmd-Configure $Home_ $Brief }
  'unconfigure' { Cmd-Unconfigure $Brief }
  default     { Fail3 "unknown -Command: $Command (install|update|verify|rollback|status|uninstall|recover|configure|unconfigure)" }
}
exit 0
