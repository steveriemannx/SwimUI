#requires -version 5.1
<#
scripts\run-demo.ps1 -- build and run a SwimUI program on Windows: a `.sw` file
written against the SwiftUI-shaped view layer (`import SwimUI`), drawn by dui
through the native `Dui` module.  This is the Windows equivalent of
scripts/run-demo.sh.

  scripts\run-demo.ps1                              run examples\ui\LibraryApp.sw
  scripts\run-demo.ps1 -Program examples\ui\CounterApp.sw
  scripts\run-demo.ps1 -Snapshot build\shot.png      snapshot the window, then quit
  scripts\run-demo.ps1 -Smoke                        snapshot build\demo.png, quit
  scripts\run-demo.ps1 -NoRun                        build only (no window)
  scripts\run-demo.ps1 -Arguments a,b                pass arguments to the program
  scripts\run-demo.ps1 -TimeoutMs 4000               auto-quit after 4 seconds

The native binding is built on demand with scripts\build-native.ps1.  The script
points the compiler and the program at it:

  SWIMDUI_LIB_DIR       where swimdui.dll/.lib live   (build\native)
  SWIMDUI_RESOURCE_DIR  dui's theme resources         (build\native\resources)
  SWIM_PATH             where the view layer lives    (examples\ui)
  PATH                  build\native is prepended, because Windows has no rpath
                        and the linked program must find swimdui.dll

and, for snapshots, the two hooks the binding reads at run time:

  SWIM_BIN              the compiler to use (default: bin\Swim.cmd)
  SWIMDUI_IMAGE         write a PNG of the window there
  SWIMDUI_QUIT_MS       close the window after that many milliseconds

Never start a GUI program from a test without SWIMDUI_QUIT_MS: use -Smoke.
#>
param(
    [string]$Program = '',
    [string]$Snapshot = '',
    [switch]$Smoke,
    [switch]$NoRun,
    [int]$TimeoutMs = 0,
    [string[]]$Arguments = @(),
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot

function Usage {
    Write-Output 'usage: scripts\run-demo.ps1 [-Program <file.sw>] [-Snapshot <png>] [-Smoke] [-NoRun] [-TimeoutMs <ms>] [-Arguments <arg,...>]'
    Write-Output ''
    Write-Output '  -Program    the SwimUI program (default: examples\ui\LibraryApp.sw)'
    Write-Output '  -Snapshot   write a PNG of the window there and quit afterwards'
    Write-Output '  -Smoke      snapshot build\demo.png and quit (one-frame check)'
    Write-Output '  -NoRun      build the program only; no window is opened'
    Write-Output '  -TimeoutMs  SWIMDUI_QUIT_MS: close the window after that many ms'
    Write-Output '  -Arguments  arguments passed to the program'
}

if ($Help) {
    Usage
    exit 0
}

$Swim = $env:SWIM_BIN
if (-not $Swim -or $Swim -eq '') { $Swim = Join-Path $Root 'bin\Swim.cmd' }
if (-not [System.IO.Path]::IsPathRooted($Swim)) { $Swim = Join-Path $Root $Swim }
if (-not (Test-Path -LiteralPath $Swim -PathType Leaf)) {
    [Console]::Error.WriteLine('run-demo.ps1: no Swim launcher at ' + $Swim)
    exit 1
}

# ---------------------------------------------------------------------------
# The program: a path as given, or a name under examples\ui.
# ---------------------------------------------------------------------------
if ($Program -eq '') { $Program = Join-Path $Root 'examples\ui\LibraryApp.sw' }
if (-not [System.IO.Path]::IsPathRooted($Program)) {
    $Program = Join-Path (Get-Location).Path $Program
}
if (-not (Test-Path -LiteralPath $Program -PathType Leaf)) {
    $leaf = Split-Path -Leaf $Program
    $alternative = Join-Path $Root ('examples\ui\' + $leaf)
    if (Test-Path -LiteralPath $alternative -PathType Leaf) {
        $Program = $alternative
    } else {
        [Console]::Error.WriteLine('run-demo.ps1: no program at ' + $Program)
        [Console]::Error.WriteLine('  (the default is ' + (Join-Path $Root 'examples\ui\LibraryApp.sw') + ')')
        exit 1
    }
}

# ---------------------------------------------------------------------------
# The native binding, built on demand.
# ---------------------------------------------------------------------------
$LibDir = Join-Path $Root 'build\native'
$dll = $null
foreach ($dir in @($LibDir, (Join-Path $LibDir 'Release'), (Join-Path $LibDir 'Debug'))) {
    $candidate = Join-Path $dir 'swimdui.dll'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $dll = $candidate
        $LibDir = $dir
        break
    }
}
if (-not $dll) {
    Write-Output 'run-demo.ps1: the native binding is not built; building it'
    $builder = Join-Path $PSScriptRoot 'build-native.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $builder
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine('run-demo.ps1: scripts\build-native.ps1 failed')
        exit 1
    }
    foreach ($dir in @($LibDir, (Join-Path $LibDir 'Release'), (Join-Path $LibDir 'Debug'))) {
        $candidate = Join-Path $dir 'swimdui.dll'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $dll = $candidate
            $LibDir = $dir
            break
        }
    }
    if (-not $dll) {
        [Console]::Error.WriteLine('run-demo.ps1: the binding was built but swimdui.dll is missing')
        exit 1
    }
}

$env:SWIMDUI_LIB_DIR = $LibDir
# Windows has no rpath: the compiled program looks for swimdui.dll on PATH.
$env:PATH = $LibDir + ';' + $env:PATH

# dui's theme resources: the copy staged by the native build, else the one in
# the installed dui.
$Resources = Join-Path $Root 'build\native\resources'
if (-not (Test-Path -LiteralPath $Resources -PathType Container)) {
    $prefix = $env:DUI_PREFIX
    if (-not $prefix -or $prefix -eq '') { $prefix = Join-Path $Root '.dui-prefix' }
    $installed = Join-Path $prefix 'share\dui\resources'
    if (Test-Path -LiteralPath $installed -PathType Container) {
        $Resources = $installed
    } else {
        Write-Output 'run-demo.ps1: warning: dui''s theme resources were not found'
        [Console]::Error.WriteLine('  set SWIMDUI_RESOURCE_DIR or rebuild with scripts\build-native.ps1')
        $Resources = ''
    }
}
if ($Resources -ne '') { $env:SWIMDUI_RESOURCE_DIR = $Resources }

# The view layer (`import SwimUI`) is examples\ui\SwimUI.sw; keep any SWIM_PATH
# the caller already set (';' separates entries on Windows).
$examplesUi = Join-Path $Root 'examples\ui'
if ($env:SWIM_PATH -and $env:SWIM_PATH -ne '') {
    $env:SWIM_PATH = $examplesUi + ';' + $env:SWIM_PATH
} else {
    $env:SWIM_PATH = $examplesUi
}

# -Smoke is the one-frame documentation/test run: snapshot, then quit.
if ($Smoke -and $Snapshot -eq '') { $Snapshot = Join-Path $Root 'build\demo.png' }
if ($Snapshot -ne '') {
    if (-not [System.IO.Path]::IsPathRooted($Snapshot)) {
        $Snapshot = Join-Path (Get-Location).Path $Snapshot
    }
    $snapshotDir = Split-Path -Parent $Snapshot
    if ($snapshotDir -ne '') { New-Item -ItemType Directory -Path $snapshotDir -Force | Out-Null }
    $env:SWIMDUI_IMAGE = $Snapshot
    if ($TimeoutMs -le 0) { $TimeoutMs = 2600 }
}
if ($TimeoutMs -gt 0) { $env:SWIMDUI_QUIT_MS = [string]$TimeoutMs }

Write-Output ('run-demo.ps1: program   ' + $Program)
Write-Output ('run-demo.ps1: library   ' + $env:SWIMDUI_LIB_DIR)
if ($Resources -ne '') { Write-Output ('run-demo.ps1: resources ' + $Resources) }
if ($env:SWIMDUI_IMAGE) { Write-Output ('run-demo.ps1: snapshot  ' + $env:SWIMDUI_IMAGE) }
if ($env:SWIMDUI_QUIT_MS) { Write-Output ('run-demo.ps1: quit in   ' + $env:SWIMDUI_QUIT_MS + 'ms') }

if ($NoRun) {
    $exe = Join-Path $Root 'build\demo.exe'
    $buildDir = Join-Path $Root 'build'
    if (-not (Test-Path -LiteralPath $buildDir -PathType Container)) {
        New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
    }
    Write-Output 'run-demo.ps1: building only (-NoRun)'
    & $Swim build $Program -o $exe
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine('run-demo.ps1: the build failed')
        exit $LASTEXITCODE
    }
    Write-Output ('run-demo.ps1: built ' + $exe)
    Write-Output ('run-demo.ps1: run it with: ' + $exe)
    exit 0
}

Write-Output 'run-demo.ps1: running (close the window to exit)'
& $Swim run $Program @Arguments
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine('run-demo.ps1: the program failed (exit ' + $LASTEXITCODE + ')')
    exit $LASTEXITCODE
}

if ($Snapshot -ne '') {
    if (Test-Path -LiteralPath $Snapshot -PathType Leaf) {
        Write-Output ('run-demo.ps1: snapshot written to ' + $Snapshot)
    } else {
        [Console]::Error.WriteLine('run-demo.ps1: warning: no snapshot at ' + $Snapshot)
        exit 1
    }
}
exit 0
