#requires -version 5.1
<#
End-to-end tests of SwimUI's native `Dui` binding and SwiftUI-shaped layer on
Windows.  This is the Windows equivalent of tests/binding_test.sh: the same
checks, the same ok/FAIL lines and the same "N/M checks passed, K skipped"
summary.  Run it after the native binding is built:

    powershell -NoProfile -ExecutionPolicy Bypass -File tests\binding_test.ps1

The suite has four parts:

  compiler     `import Dui` resolves the module (examples\ui\Dui.sw), the
               emitted C declares the `@extern` symbols of Dui.link and calls
               them directly, a call without the import fails at run time, a
               retired Nimx name errors with the migration message, and the
               declarations type-check labels and argument types like any other
               Swim function;
  native       tests\binding\NativeTest.sw -- the whole raw ABI: window,
               controls, attributes, getters, events, timers, tree edits and two
               snapshots that must differ;
  layer        tests\binding\SwimUITest.sw -- state changes re-render and patch
               the mounted controls; snapshots before/after differ;
  demo         examples\ui\LibraryApp.sw -- the showcase runs, quits by itself
               and writes a real PNG.

Nothing here needs a person at the screen: every program takes its snapshot path
from SWIMDUI_IMAGE and closes itself through SWIMDUI_QUIT_MS (or its own timer).
PNG headers are read from the file bytes, image equality uses SHA256 hashes.

Usage: tests\binding_test.ps1 [-Filter TEXT] [-Swim <compiler>] [-h]
  --filter TEXT  only run the suite section whose name contains TEXT
                 (compiler, native, layer, demo)

Environment:
  SWIM_BIN              compiler under test (default: <repo>\bin\Swim.cmd)
  SWIMDUI_LIB_DIR       directory holding swimdui.dll (default: build\native,
                        or the CMake config subdirectory Release\ / Debug\)
  SWIMDUI_RESOURCE_DIR  dui resources (default: build\native\resources)
  SWIM_PATH             module search path (default: examples\ui)
  SWIM_CACHE            build cache (honoured when set; this script does not
                        force one so a warm cache can be reused)
  SWIM_CC               C compiler for programs (default: cl)
#>

$ErrorActionPreference = 'Stop'

$CliArgs = @($args)

$Root = Split-Path -Parent $PSScriptRoot
$NativeDir = Join-Path $Root 'build\native'
$ResourceDir = Join-Path $NativeDir 'resources'
$BuildTest = Join-Path $Root 'build\test'
$ExamplesUi = Join-Path $Root 'examples\ui'
$BindingDir = Join-Path $Root 'tests\binding'

function Usage {
    Write-Output 'usage: tests\binding_test.ps1 [-Filter TEXT] [-Swim <compiler>] [-h]'
    Write-Output ''
    Write-Output '  -Filter TEXT  only run the suite section whose name contains TEXT'
    Write-Output '                (compiler, native, layer, demo)'
    Write-Output '  -Swim PATH    the compiler to test (default: bin\Swim.cmd)'
    Write-Output ''
    Write-Output 'Environment: SWIM_BIN (compiler to test; default: bin\Swim.cmd),'
    Write-Output '             SWIMDUI_LIB_DIR / SWIMDUI_RESOURCE_DIR / SWIM_PATH.'
}

$SwimOption = ''
$Filter = ''
$i = 0
while ($i -lt $CliArgs.Count) {
    $argument = [string]$CliArgs[$i]
    if ($argument -eq '-filter' -or $argument -eq '--filter') {
        if ($i + 1 -ge $CliArgs.Count) {
            [Console]::Error.WriteLine('usage: tests\binding_test.ps1 [--filter TEXT]')
            exit 2
        }
        $Filter = [string]$CliArgs[$i + 1]
        $i += 2
    } elseif ($argument -like '--filter=*') {
        $Filter = $argument.Substring(9)
        $i += 1
    } elseif ($argument -like '-filter=*') {
        $Filter = $argument.Substring(8)
        $i += 1
    } elseif ($argument -eq '-swim' -or $argument -eq '--swim') {
        if ($i + 1 -ge $CliArgs.Count) {
            [Console]::Error.WriteLine('usage: tests\binding_test.ps1 [--filter TEXT]')
            exit 2
        }
        $SwimOption = [string]$CliArgs[$i + 1]
        $i += 2
    } elseif ($argument -like '--swim=*') {
        $SwimOption = $argument.Substring(7)
        $i += 1
    } elseif ($argument -like '-swim=*') {
        $SwimOption = $argument.Substring(6)
        $i += 1
    } elseif ($argument -eq '-h' -or $argument -eq '--help' -or $argument -eq '-help' -or $argument -eq '-?') {
        Usage
        exit 0
    } else {
        [Console]::Error.WriteLine("usage: tests\binding_test.ps1 [--filter TEXT] (unknown argument '" + $argument + "')")
        exit 2
    }
}

# ---------------------------------------------------------------------------
# The compiler and the environment the test programs run with
# ---------------------------------------------------------------------------
$Swim = $SwimOption
if ($Swim -eq '') {
    if ($env:SWIM_BIN -and $env:SWIM_BIN -ne '') { $Swim = $env:SWIM_BIN } else { $Swim = Join-Path $Root 'bin\Swim.cmd' }
}
if (-not [System.IO.Path]::IsPathRooted($Swim)) { $Swim = Join-Path $Root $Swim }
if (-not (Test-Path -LiteralPath $Swim -PathType Leaf)) {
    [Console]::Error.WriteLine("error: compiler '" + $Swim + "' not found (set SWIM_BIN or pass -Swim)")
    exit 2
}

if (-not $env:SWIM_RUNTIME -or $env:SWIM_RUNTIME -eq '') {
    $env:SWIM_RUNTIME = Join-Path $Root 'runtime'
}
if (-not $env:SWIM_CC -or $env:SWIM_CC -eq '') {
    $env:SWIM_CC = 'cl'
}

# Find the built binding: a single-config generator writes build\native, the
# Visual Studio generator build\native\<config>.  A caller-supplied
# SWIMDUI_LIB_DIR wins, exactly like the POSIX script.
$LibDir = $NativeDir
$LibraryPath = $null
if ($env:SWIMDUI_LIB_DIR -and $env:SWIMDUI_LIB_DIR -ne '') {
    $LibDir = $env:SWIMDUI_LIB_DIR
    if (-not [System.IO.Path]::IsPathRooted($LibDir)) { $LibDir = Join-Path $Root $LibDir }
    $candidate = Join-Path $LibDir 'swimdui.dll'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $LibraryPath = $candidate }
} else {
    $searchDirs = @($NativeDir, (Join-Path $NativeDir 'Release'), (Join-Path $NativeDir 'Debug'))
    foreach ($dir in $searchDirs) {
        $candidate = Join-Path $dir 'swimdui.dll'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $LibraryPath = $candidate
            $LibDir = $dir
            break
        }
    }
}

# Pinned: the programs read dui's themes from the staged copy, and `import Dui` /
# `import SwimUI` resolve through examples\ui.
$env:SWIMDUI_RESOURCE_DIR = $ResourceDir
$env:SWIM_PATH = $ExamplesUi
$env:SWIMDUI_LIB_DIR = $LibDir
# Windows has no rpath: the compiled program finds swimdui.dll on PATH.
$env:PATH = $LibDir + ';' + $env:PATH

$Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('swimui-binding-' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Tmp -Force | Out-Null

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------
$script:Passed = 0
$script:Failed = 0
$script:Skipped = 0
$script:FailedNames = ''

function Ok-Check([string]$Name, [string]$Detail = '') {
    $script:Passed = $script:Passed + 1
    if ($Detail -ne '') {
        Write-Output ('  ok   ' + $Name + ' -- ' + $Detail)
    } else {
        Write-Output ('  ok   ' + $Name)
    }
}

function Fail-Check([string]$Name, [string]$Detail) {
    $script:Failed = $script:Failed + 1
    if ($script:FailedNames -ne '') { $script:FailedNames = $script:FailedNames + ', ' }
    $script:FailedNames = $script:FailedNames + $Name
    Write-Output ('  FAIL ' + $Name)
    foreach ($line in ($Detail -split "`r?`n")) {
        Write-Output ('       ' + $line)
    }
}

function Skip-Check([string]$Name, [string]$Detail) {
    $script:Skipped = $script:Skipped + 1
    Write-Output ('  skip ' + $Name + ' -- ' + $Detail)
}

# ---------------------------------------------------------------------------
# Small helpers (none of these may print: their return value is used)
# ---------------------------------------------------------------------------
function Read-Text([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-CombinedText([string]$First, [string]$Second) {
    return (Read-Text $First) + (Read-Text $Second)
}

function Get-TextHead([string]$Text, [int]$Count) {
    if ($Text.Length -le $Count) { return $Text }
    return $Text.Substring(0, $Count)
}

function Get-TextTail([string]$Text, [int]$Count) {
    if ($Text.Length -le $Count) { return $Text }
    return $Text.Substring($Text.Length - $Count)
}

function Write-SwimSource([string]$Path, [string]$Text) {
    # Here-strings may contain CRLF depending on how the checkout stored this
    # file; Swim sources are byte-oriented, so always write LF.
    $normalized = $Text -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $normalized, [System.Text.Encoding]::ASCII)
}

function Quote-Cmd([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    return '"' + $Value + '"'
}

# Run a command with stdout/stderr redirected to files by cmd.exe, with an
# optional per-process environment and a hard timeout.  Returns the exit code,
# or 124 on timeout (like timeout(1), and like the watchdog in the POSIX script).
function Invoke-Limited {
    param(
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [Parameter(Mandatory = $true)][string]$ErrPath,
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [hashtable]$EnvVars = @{}
    )
    $line = (Quote-Cmd $Exe)
    foreach ($commandArgument in $Arguments) { $line += ' ' + (Quote-Cmd $commandArgument) }
    $line += ' > ' + (Quote-Cmd $OutPath) + ' 2> ' + (Quote-Cmd $ErrPath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c ' + (Quote-Cmd $line)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    foreach ($key in $EnvVars.Keys) {
        $psi.EnvironmentVariables[[string]$key] = [string]$EnvVars[$key]
    }
    $process = [System.Diagnostics.Process]::Start($psi)
    $exited = $process.WaitForExit($TimeoutSeconds * 1000)
    if (-not $exited) {
        try {
            $null = & taskkill.exe /T /F /PID $process.Id 2>&1
        } catch {
            try { $process.Kill() } catch { }
        }
        $process.WaitForExit(5000) | Out-Null
        $process.Dispose()
        return 124
    }
    $code = $process.ExitCode
    $process.Dispose()
    return $code
}

function Get-FileSize([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 0 }
    return (Get-Item -LiteralPath $Path).Length
}

function Get-Digest([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

# Identical contents (a hash comparison, like the cmp/sha256 helper in the sh
# script).  Missing files are never "the same".
function Test-SameFile([string]$First, [string]$Second) {
    if (-not (Test-Path -LiteralPath $First -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath $Second -PathType Leaf)) { return $false }
    return ((Get-Digest $First) -eq (Get-Digest $Second))
}

# "<width>x<height>" of a PNG, or $null when the file is not a valid PNG.
# The header is read straight from the bytes (big-endian IHDR fields).
function Get-PngSize([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $bytes = $null
    try { $bytes = [System.IO.File]::ReadAllBytes($Path) } catch { return $null }
    if ($bytes.Length -lt 24) { return $null }
    $signature = @(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    for ($index = 0; $index -lt 8; $index++) {
        if ($bytes[$index] -ne $signature[$index]) { return $null }
    }
    if ($bytes[12] -ne 0x49 -or $bytes[13] -ne 0x48 -or $bytes[14] -ne 0x44 -or $bytes[15] -ne 0x52) {
        return $null
    }
    $width = [uint64]$bytes[16] * 16777216 + [uint64]$bytes[17] * 65536 + [uint64]$bytes[18] * 256 + [uint64]$bytes[19]
    $height = [uint64]$bytes[20] * 16777216 + [uint64]$bytes[21] * 65536 + [uint64]$bytes[22] * 256 + [uint64]$bytes[23]
    return ([string]$width + 'x' + [string]$height)
}

# The program's own ok:/FAIL:/summary:/version: lines, indented four spaces.
function Show-ProgramOutput([string]$Text) {
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -cmatch '^(ok:|FAIL:|summary:|version:)') {
            Write-Output ('    ' + $line)
        }
    }
}

# ---------------------------------------------------------------------------
# Requiring the native binding
# ---------------------------------------------------------------------------
$script:NativeReady = $false

function Initialize-Native {
    if ($null -eq $LibraryPath) {
        $detail = 'libswimdui is not built: build it with scripts\build-native.ps1'
        $detail = $detail + ' (or: cmake -S native -B build\native -DCMAKE_BUILD_TYPE=Release -DDUI_PREFIX=<dui>; cmake --build build\native --config Release)'
        Fail-Check 'native binding' $detail
        return
    }
    if (-not (Test-Path -LiteralPath $ResourceDir -PathType Container)) {
        Fail-Check 'dui resources' ($ResourceDir + ' is missing; rebuild the binding with scripts\build-native.ps1')
        return
    }
    if (-not (Test-Path -LiteralPath $BuildTest -PathType Container)) {
        New-Item -ItemType Directory -Path $BuildTest -Force | Out-Null
    }
    $script:NativeReady = $true
}

# ---------------------------------------------------------------------------
# Snapshot verification shared by the native/layer/demo sections.
# ---------------------------------------------------------------------------
function Test-Snapshot([string]$Name, [string]$Before, [string]$After, [string]$Expected, [string]$Label) {
    $beforeSize = Get-PngSize $Before
    $afterSize = Get-PngSize $After
    if ($null -eq $beforeSize -or $null -eq $afterSize) {
        Fail-Check $Name 'no valid PNG was written'
        return
    }
    if ($beforeSize -ne $Expected -or $afterSize -ne $Expected) {
        Fail-Check $Name ('unexpected size ' + $beforeSize + '/' + $afterSize + ' (want ' + $Expected + ')')
        return
    }
    $beforeBytes = Get-FileSize $Before
    $afterBytes = Get-FileSize $After
    if ($beforeBytes -lt 20000 -or $afterBytes -lt 20000) {
        Fail-Check $Name ('the image looks blank (' + $beforeBytes + '/' + $afterBytes + ' bytes)')
        return
    }
    if (Test-SameFile $Before $After) {
        Fail-Check $Name ('the snapshot did not change after the UI did (sha256 ' + (Get-Digest $Before) + ')')
        return
    }
    Ok-Check $Label $beforeSize
}

# ---------------------------------------------------------------------------
# 1. The compiler side of the native module
# ---------------------------------------------------------------------------
function Test-Compiler {
    Write-Output 'compiler'
    $workdir = Join-Path $Tmp 'compiler'
    New-Item -ItemType Directory -Path $workdir -Force | Out-Null

    $checkOut = Join-Path $workdir 'check.out'
    $checkErr = Join-Path $workdir 'check.err'
    $emitOut = Join-Path $workdir 'emit.out'
    $emitErr = Join-Path $workdir 'emit.err'

    $goodSource = @'
import Dui

duiLog("version: " + duiVersion())
duiRun {
    let window = duiWindow(title: "compile", width: 200,
                           height: 120, background: 0xFFFFFF,
                           decorations: 2, onClosed: {})
    let root = duiCreate(parent: window, className: "VBox")
    duiSet(handle: root, name: "padding", value: "8")
    let label = duiCreate(parent: root, className: "Label")
    duiSet(handle: label, name: "text", value: "hi")
    duiOnReady {
        duiQuit()
    }
}
'@
    $goodPath = Join-Path $workdir 'Good.sw'
    Write-SwimSource $goodPath $goodSource

    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $checkOut -ErrPath $checkErr `
        -Exe $Swim -Arguments @('check', $goodPath)
    if ($code -eq 0) {
        Ok-Check 'import Dui type-checks'
    } else {
        $detail = Get-CombinedText $checkErr $checkOut
        Fail-Check 'import Dui type-checks' $detail
    }

    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $emitOut -ErrPath $emitErr `
        -Exe $Swim -Arguments @('emit', $goodPath)
    $declares = $false
    $callsRun = $false
    $callsCreate = $false
    $includesShim = $false
    if ($code -eq 0) {
        $emittedText = Read-Text $emitOut
        $declares = $emittedText.Contains('extern SwimValue swimdui_sw_run(SwimValue);')
        $callsRun = $emittedText.Contains('swimdui_sw_run(')
        $callsCreate = $emittedText.Contains('swimdui_sw_create(')
        $includesShim = $emittedText.Contains('swimdui_module.h')
    }
    if ($code -eq 0 -and $declares -and $callsRun -and $callsCreate -and -not $includesShim) {
        Ok-Check 'emitted C declares the extern symbols and calls them'
    } else {
        $detail = Get-CombinedText $emitErr $emitOut
        Fail-Check 'emitted C declares the extern symbols and calls them' (Get-TextHead $detail 4000)
    }

    # `import Dui` is what loads Dui.sw with its @extern declarations.  Without
    # it the call is an unresolved free function: Swim compiles those as dynamic
    # calls, so the failure is a run-time one.
    $missingSource = @'
duiLog("no import")
'@
    $missingPath = Join-Path $workdir 'MissingImport.sw'
    Write-SwimSource $missingPath $missingSource
    $missingOut = Join-Path $workdir 'missing.out'
    $missingErr = Join-Path $workdir 'missing.err'
    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $missingOut -ErrPath $missingErr `
        -Exe $Swim -Arguments @('run', $missingPath)
    $missingText = Get-CombinedText $missingErr $missingOut
    if ($code -ne 0 -and $missingText.Contains("unknown function 'duiLog'")) {
        Ok-Check 'a Dui call without the import fails at run time'
    } else {
        $detail = Get-TextHead $missingText 2000
        if ($detail -eq '') { $detail = 'unexpected success' }
        Fail-Check 'a Dui call without the import fails at run time' $detail
    }

    $retiredSource = @'
import Nimx
nimxRun {
}
'@
    $retiredPath = Join-Path $workdir 'Retired.sw'
    Write-SwimSource $retiredPath $retiredSource
    $retiredOut = Join-Path $workdir 'retired.out'
    $retiredErr = Join-Path $workdir 'retired.err'
    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $retiredOut -ErrPath $retiredErr `
        -Exe $Swim -Arguments @('check', $retiredPath)
    $retiredText = Get-CombinedText $retiredErr $retiredOut
    if ($code -ne 0 -and $retiredText.Contains('retired')) {
        Ok-Check 'import Nimx is rejected with the migration message'
    } else {
        $detail = Get-TextHead $retiredText 2000
        if ($detail -eq '') { $detail = 'unexpected success' }
        Fail-Check 'import Nimx is rejected with the migration message' $detail
    }

    $labelSource = @'
import Dui

duiLog("x")
let window = duiWindow(title: "x", width: 10, height: 10,
                       colour: 0xFFFFFF, decorations: 2,
                       onClosed: {})
'@
    $labelPath = Join-Path $workdir 'BadLabel.sw'
    Write-SwimSource $labelPath $labelSource
    $labelOut = Join-Path $workdir 'label.out'
    $labelErr = Join-Path $workdir 'label.err'
    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $labelOut -ErrPath $labelErr `
        -Exe $Swim -Arguments @('check', $labelPath)
    $labelText = Get-CombinedText $labelErr $labelOut
    if ($code -ne 0 -and $labelText.Contains('unknown argument label')) {
        Ok-Check 'an unknown argument label is a compile error'
    } else {
        $detail = Get-TextHead $labelText 2000
        if ($detail -eq '') { $detail = 'unexpected success' }
        Fail-Check 'an unknown argument label is a compile error' $detail
    }

    $typeSource = @'
import Dui

duiLog("x")
let window = duiWindow(title: 1, width: 10, height: 10,
                       background: 0xFFFFFF, decorations: 2,
                       onClosed: {})
'@
    $typePath = Join-Path $workdir 'BadType.sw'
    Write-SwimSource $typePath $typeSource
    $typeOut = Join-Path $workdir 'type.out'
    $typeErr = Join-Path $workdir 'type.err'
    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $typeOut -ErrPath $typeErr `
        -Exe $Swim -Arguments @('check', $typePath)
    $typeText = Get-CombinedText $typeErr $typeOut
    $mentionsWindow = $typeText.Contains('duiWindow')
    $mentionsConversion = $typeText.Contains('cannot implicitly convert')
    $mentionsString = $typeText.Contains("'String'")
    if ($code -ne 0 -and $mentionsWindow -and $mentionsConversion -and $mentionsString) {
        Ok-Check 'a wrong argument type is a compile error'
    } else {
        $detail = Get-TextHead $typeText 2000
        if ($detail -eq '') { $detail = 'unexpected success' }
        Fail-Check 'a wrong argument type is a compile error' $detail
    }

    $closureSource = @'
import Dui

duiLog("x")
duiAfter(ms: 10) {
}
'@
    $closurePath = Join-Path $workdir 'MissingArg.sw'
    Write-SwimSource $closurePath $closureSource
    $closureOut = Join-Path $workdir 'closure.out'
    $closureErr = Join-Path $workdir 'closure.err'
    $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $closureOut -ErrPath $closureErr `
        -Exe $Swim -Arguments @('check', $closurePath)
    if ($code -eq 0) {
        Ok-Check 'a trailing closure binds the closure parameter'
    } else {
        $detail = Get-CombinedText $closureErr $closureOut
        Fail-Check 'a trailing closure binds the closure parameter' (Get-TextHead $detail 2000)
    }

    $langOut = Join-Path $workdir 'lang.out'
    $langErr = Join-Path $workdir 'lang.err'
    $broken = ''
    foreach ($name in @('hello.sw', 'classes.sw')) {
        $path = Join-Path $Root ('examples\' + $name)
        $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $langOut -ErrPath $langErr `
            -Exe $Swim -Arguments @('check', $path)
        if ($code -ne 0) {
            if ($broken -ne '') { $broken = $broken + ', ' }
            $broken = $broken + $name
        }
    }
    if ($broken -ne '') {
        Fail-Check 'the language examples still check' $broken
    } else {
        Ok-Check 'the language examples still check'
    }

    $everyOut = Join-Path $workdir 'every.out'
    $everyErr = Join-Path $workdir 'every.err'
    $broken = ''
    $count = 0
    $sources = @()
    $sources += @(Get-ChildItem -LiteralPath $BindingDir -Filter '*.sw' -File | Sort-Object Name)
    $sources += @(Get-ChildItem -LiteralPath $ExamplesUi -Filter '*.sw' -File | Sort-Object Name)
    foreach ($source in $sources) {
        $count = $count + 1
        $code = Invoke-Limited -TimeoutSeconds 120 -OutPath $everyOut -ErrPath $everyErr `
            -Exe $Swim -Arguments @('check', $source.FullName)
        if ($code -ne 0) {
            if ($broken -ne '') { $broken = $broken + ', ' }
            $broken = $broken + $source.Name
        }
    }
    if ($broken -ne '') {
        Fail-Check 'every binding/layer program type-checks' $broken
    } else {
        Ok-Check 'every binding/layer program type-checks' ([string]$count + ' programs')
    }
}

# ---------------------------------------------------------------------------
# 2. The native module, end to end
# ---------------------------------------------------------------------------
function Test-Native {
    Write-Output 'native module'
    $program = Join-Path $BindingDir 'NativeTest.sw'
    if (-not (Test-Path -LiteralPath $program -PathType Leaf)) {
        Skip-Check 'NativeTest.sw' 'the program is missing'
        return
    }
    $snapshot = Join-Path $BuildTest 'native.png'
    Remove-Item -LiteralPath $snapshot, ($snapshot + '.after.png') -Force -ErrorAction SilentlyContinue

    $out = Join-Path $Tmp 'native.out'
    $err = Join-Path $Tmp 'native.err'
    $code = Invoke-Limited -TimeoutSeconds 150 -OutPath $out -ErrPath $err `
        -Exe $Swim -Arguments @('run', $program) `
        -EnvVars @{ SWIMDUI_IMAGE = $snapshot; SWIMDUI_QUIT_MS = '12000' }
    $text = Get-CombinedText $out $err
    Show-ProgramOutput $text

    if ($text.Contains('FAIL:')) {
        Fail-Check 'NativeTest.sw checks' 'the program reported a failure'
    } elseif ($code -ne 0) {
        Fail-Check 'NativeTest.sw runs' ('exit code ' + $code + [Environment]::NewLine + (Get-TextTail $text 3000))
    } elseif (-not $text.Contains('summary: failures=0')) {
        Fail-Check 'NativeTest.sw summary' 'no passing summary line'
    } else {
        Ok-Check 'NativeTest.sw runs' 'exit 0, failures=0'
    }

    Test-Snapshot 'native snapshots' $snapshot ($snapshot + '.after.png') '840x1120' 'native snapshots differ'
}

# ---------------------------------------------------------------------------
# 3. The SwiftUI-shaped layer
# ---------------------------------------------------------------------------
function Test-Layer {
    Write-Output 'view layer'
    $program = Join-Path $BindingDir 'SwimUITest.sw'
    $layer = Join-Path $ExamplesUi 'SwimUI.sw'
    $programExists = Test-Path -LiteralPath $program -PathType Leaf
    $layerExists = Test-Path -LiteralPath $layer -PathType Leaf
    if (-not $programExists -or -not $layerExists) {
        Skip-Check 'SwimUITest.sw' 'the layer or its test is not written yet'
        return
    }
    $base = Join-Path $BuildTest 'layer.png'
    $before = $base + '.before.png'
    $after = $base + '.after.png'
    Remove-Item -LiteralPath $base, $before, $after -Force -ErrorAction SilentlyContinue

    $out = Join-Path $Tmp 'layer.out'
    $err = Join-Path $Tmp 'layer.err'
    $envVars = @{ SWIMDUI_IMAGE = $base; SWIMDUI_QUIT_MS = '12000' }
    $code = Invoke-Limited -TimeoutSeconds 150 -OutPath $out -ErrPath $err `
        -Exe $Swim -Arguments @('run', $program) -EnvVars $envVars
    $text = Get-CombinedText $out $err
    Show-ProgramOutput $text

    if ($text.Contains('FAIL:')) {
        Fail-Check 'SwimUITest.sw checks' 'the program reported a failure'
    } elseif ($code -ne 0) {
        Fail-Check 'SwimUITest.sw runs' ('exit code ' + $code + [Environment]::NewLine + (Get-TextTail $text 4000))
    } elseif (-not $text.Contains('summary: failures=0')) {
        Fail-Check 'SwimUITest.sw summary' 'no passing summary line'
    } else {
        Ok-Check 'SwimUITest.sw runs' 'exit 0, failures=0'
    }

    # A heavily loaded machine can delay the paint that the after-snapshot needs;
    # retry the program once before reporting a repaint failure.
    $attempt = 0
    while ($attempt -lt 2) {
        $beforeSize = Get-PngSize $before
        $afterSize = Get-PngSize $after
        $goodSnapshot = $false
        if ($null -ne $beforeSize -and $null -ne $afterSize) {
            if (-not (Test-SameFile $before $after)) { $goodSnapshot = $true }
        }
        if ($goodSnapshot) { break }
        $attempt = $attempt + 1
        Remove-Item -LiteralPath $before, $after -Force -ErrorAction SilentlyContinue
        $code = Invoke-Limited -TimeoutSeconds 150 -OutPath $out -ErrPath $err `
            -Exe $Swim -Arguments @('run', $program) -EnvVars $envVars
        $text = Get-CombinedText $out $err
        if ($code -ne 0 -or $text.Contains('FAIL:') -or -not $text.Contains('summary: failures=0')) {
            break
        }
    }

    Test-Snapshot 'layer snapshots' $before $after '680x1240' 'layer snapshots differ'
}

# ---------------------------------------------------------------------------
# 4. The demo
# ---------------------------------------------------------------------------
function Test-Demo {
    Write-Output 'demo'
    $demo = Join-Path $ExamplesUi 'LibraryApp.sw'
    if (-not (Test-Path -LiteralPath $demo -PathType Leaf)) {
        Skip-Check 'LibraryApp.sw' 'the demo is not written yet'
        return
    }
    $snapshot = Join-Path $BuildTest 'demo.png'
    Remove-Item -LiteralPath $snapshot -Force -ErrorAction SilentlyContinue

    $out = Join-Path $Tmp 'demo.out'
    $err = Join-Path $Tmp 'demo.err'
    $started = Get-Date
    $code = Invoke-Limited -TimeoutSeconds 180 -OutPath $out -ErrPath $err `
        -Exe $Swim -Arguments @('run', $demo) `
        -EnvVars @{ SWIMDUI_IMAGE = $snapshot; SWIMDUI_QUIT_MS = '3000' }
    $elapsed = [int](((Get-Date) - $started).TotalSeconds)
    if ($code -ne 0) {
        $text = Get-CombinedText $out $err
        Fail-Check 'LibraryApp.sw runs' ('exit code ' + $code + [Environment]::NewLine + (Get-TextTail $text 4000))
        return
    }
    $size = Get-PngSize $snapshot
    if ($null -eq $size) {
        Fail-Check 'demo snapshot' 'no valid PNG was written'
        return
    }
    if ($size -ne '780x1688') {
        Fail-Check 'demo snapshot' ('unexpected size ' + $size + ' (want 780x1688)')
        return
    }
    $bytes = Get-FileSize $snapshot
    if ($bytes -lt 20000) {
        Fail-Check 'demo snapshot' ('the image is suspiciously small (' + $bytes + ' bytes)')
        return
    }
    Ok-Check 'LibraryApp.sw runs and snapshots' ($size + ' in ' + $elapsed + 's')
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
function Show-Summary {
    Write-Output ''
    $total = $script:Passed + $script:Failed
    Write-Output (('{0}/{1} checks passed, {2} skipped') -f $script:Passed, $total, $script:Skipped)
    if ($script:Failed -ne 0) {
        Write-Output ('failed: ' + $script:FailedNames)
    }
}

function Test-Selected([string]$Section) {
    if ($Filter -eq '') { return $true }
    return $Section.Contains($Filter)
}

Write-Output 'SwimUI binding tests'
Write-Output ('  repository: ' + $Root)
Write-Output ('  native:     ' + $NativeDir)
Write-Output ''

$exitCode = 0
try {
    Initialize-Native
    if (-not $script:NativeReady) {
        Show-Summary
        exit 1
    }

    if (Test-Selected 'compiler') {
        Test-Compiler
        Write-Output ''
    }
    if (Test-Selected 'native') {
        Test-Native
        Write-Output ''
    }
    if (Test-Selected 'layer') {
        Test-Layer
        Write-Output ''
    }
    if (Test-Selected 'demo') {
        Test-Demo
        Write-Output ''
    }

    Show-Summary
    if ($script:Failed -ne 0) { $exitCode = 1 }
} finally {
    Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
