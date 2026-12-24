@echo off
setlocal EnableExtensions EnableDelayedExpansion
rem install.cmd - Windows entry point for ai-cowork.
rem
rem WHY THIS EXISTS: a .ps1 cannot be launched directly on Windows. Double-clicking
rem opens it in an editor, and running it from cmd hits the machine execution policy.
rem Requiring the user to change that policy for one install is the wrong trade, so
rem the policy is relaxed for THIS invocation only.
rem
rem ABOUT THE DOWNLOAD MARK ("mark of the web"). This file used to recursively strip
rem that mark from every .ps1 and .psm1 under its own folder, silently, before doing
rem anything else. The stated reason was that PowerShell refuses marked scripts even
rem under -ExecutionPolicy Bypass. That is NOT TRUE - measured on Windows PowerShell
rem 5.1: `-ExecutionPolicy Bypass -File <marked script>` runs it and exits 0, while
rem the same file under RemoteSigned is refused. So the mark only matters when group
rem policy (MachinePolicy/UserPolicy) pins the effective policy and overrides the
rem command line.
rem
rem What is left is therefore the narrowest thing that still works there: clear the
rem mark on the ONE file this script actually loads, only if that file carries it,
rem and say so on screen. The recursive sweep hit unrelated files whenever the
rem package was run from a shared folder such as Downloads - permanently deleting
rem provenance metadata the user never offered up. Nothing else needs it: the
rem launchers under <Home>\engines and everything in <Home>\releases are written by
rem the installer on this machine, and locally created files carry no mark.
rem
rem Usage:  install.cmd install     --home <dir> [--dry-run]
rem         install.cmd update      --home <dir>
rem         install.cmd status      --home <dir>
rem         install.cmd rollback    --home <dir> [--release <id>]
rem         install.cmd recover     --home <dir>
rem         install.cmd uninstall   --home <dir> --yes
rem         install.cmd configure   --home <dir> --brief <file>
rem         install.cmd unconfigure --brief <file>

set "HERE=%~dp0"
set "PS1=%HERE%tools\install.ps1"

if not exist "%PS1%" (
  echo [install.cmd] missing %PS1% 1>&2
  exit /b 3
)

where powershell.exe >nul 2>&1
if errorlevel 1 (
  echo [install.cmd] Windows PowerShell not found on PATH. 1>&2
  exit /b 3
)

rem --- POSIX-style flags -> PowerShell parameter names -------------------------
rem The documented syntax on every platform is --home/--dry-run. PowerShell happens
rem to accept --home (it prefix-matches -Home_), which hid the fact that --dry-run
rem does not resolve at all: the token becomes a parameter named "-dry-run" and the
rem call fails. Translating here keeps one documented syntax for both entry points.
set "ARGS="
:parse
if "%~1"=="" goto ready
set "A=%~1"
if /i "!A!"=="--home"     set "A=-Home_"
if /i "!A!"=="--source"   set "A=-Source"
if /i "!A!"=="--release"  set "A=-Release"
if /i "!A!"=="--brief"    set "A=-Brief"
if /i "!A!"=="--dry-run"  set "A=-DryRun"
if /i "!A!"=="--yes"      set "A=-Yes"
if "!A:~0,1!"=="-" (
  set "ARGS=!ARGS! !A!"
) else (
  rem A value ending in a backslash would escape the closing quote and swallow it,
  rem so C:\dir\ arrives as C:\dir" - drop that trailing separator (never from a
  rem drive root such as C:\, where it changes the meaning of the path).
  if "!A:~-1!"=="\" if not "!A:~-2!"==":\" set "A=!A:~0,-1!"
  set "ARGS=!ARGS! "!A!""
)
shift
goto parse
:ready

rem --- clear the download mark on the one file we load, if it has one -----------
rem The path goes through the environment, not into the command string: a folder
rem name containing a quote would otherwise break the quoting.
set "AICW_PS1=%PS1%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p=$env:AICW_PS1; if (Get-Item -LiteralPath $p -Stream Zone.Identifier -ErrorAction SilentlyContinue) { Unblock-File -LiteralPath $p; Write-Host ('[install.cmd] cleared the download mark on ' + $p) }"
set "AICW_PS1="

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%"%ARGS%
exit /b !ERRORLEVEL!
