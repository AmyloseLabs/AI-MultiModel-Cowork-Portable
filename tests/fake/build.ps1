# Builds tests/fake/FakeEngine.cs into fake-engine.exe using the .NET Framework
# compiler that ships with Windows. No external toolchain, no network.
[CmdletBinding()]
param([switch]$Force)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src  = Join-Path $here 'FakeEngine.cs'
$exe  = Join-Path $here 'fake-engine.exe'

if ((Test-Path -LiteralPath $exe) -and -not $Force) {
  $srcTime = (Get-Item -LiteralPath $src).LastWriteTimeUtc
  $exeTime = (Get-Item -LiteralPath $exe).LastWriteTimeUtc
  if ($exeTime -ge $srcTime) { Write-Output "fake-engine.exe up to date"; exit 0 }
}

$csc = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { Write-Error "csc.exe not found at $csc"; exit 3 }

& $csc /nologo /target:exe /platform:anycpu /out:"$exe" "$src"
if ($LASTEXITCODE -ne 0) { Write-Error "compile failed"; exit 3 }
Write-Output "built $exe"
