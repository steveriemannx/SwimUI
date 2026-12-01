#requires -version 5.1
<#
scripts\bootstrap-from-c.ps1 -- build SwimUI's compiler from source on Windows
with only a C toolchain and the hand-written C seed compiler (no scripting runtime, no
scripting-language runtime in the build chain).

  1. locate a C compiler: cl.exe (MSVC) first, else clang/cc/gcc
  2. the C compiler builds the seed:     build\cseed\cseed.exe
  3. cseed compiles src\swim\main.sw:    build\cseed-stage1\swim.exe
  4. run tests\run_tests.ps1 against Stage 1, unless -SkipTests
  5. Stage 1 compiles itself:            build\cseed-stage2\swim.exe
  6. fixed point: SHA256-identical `emit` output for every src\swim\*.sw,
     unless -SkipFixedPoint

This is the Windows equivalent of scripts/bootstrap-from-c.sh (same stages, same
summary, same exit codes).

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootstrap-from-c.ps1
  powershell -File scripts\bootstrap-from-c.ps1 -SkipTests -SkipFixedPoint
  powershell -File scripts\bootstrap-from-c.ps1 -CC C:\LLVM\bin\clang.exe

Run this from a "Developer PowerShell for VS" (x64) so cl.exe, INCLUDE and LIB
are already configured.  When cl.exe is not on PATH the script looks for the
Visual Studio installation with vswhere.exe and imports vcvars64.bat itself.
Without MSVC it falls back to clang/cc/gcc, which must be able to link a Windows
console program (an LLVM clang started from a Developer PowerShell works).

Environment:
  SWIM_CC       C compiler for generated programs (default: the compiler found)
  SWIM_RUNTIME  C runtime directory (default: <root>\runtime)
  SWIM_CACHE    optional compiler cache (left alone when set)
#>
param(
    [switch]$SkipTests,
    [switch]$SkipFixedPoint,
    [string]$CC = ""
)

$ErrorActionPreference = 'Continue'

$Root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $Root

$Build = Join-Path $Root 'build'
$CseedExe = Join-Path $Build 'cseed\cseed.exe'
$Stage1Rel = 'build\cseed-stage1\swim.exe'
$Stage2Rel = 'build\cseed-stage2\swim.exe'
$Stage1 = Join-Path $Root $Stage1Rel
$Stage2 = Join-Path $Root $Stage2Rel
$Entry = 'src\swim\main.sw'

function Say([string]$Message) {
    Write-Host ''
    Write-Host ('== ' + $Message)
}

function Fail([string]$Message) {
    [Console]::Error.WriteLine('FAIL: ' + $Message)
    exit 1
}

# Show the tail of a captured stderr file, indented, before a failure.
function Show-Tail([string]$Path, [int]$Lines = 20) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $text = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)
    if ($text.Count -eq 0) { return }
    $start = $text.Count - $Lines
    if ($start -lt 0) { $start = 0 }
    for ($i = $start; $i -lt $text.Count; $i++) {
        [Console]::Error.WriteLine('  ' + $text[$i])
    }
}

function Quote-Cmd([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    return '"' + $Value + '"'
}

# Run a native command with stdout/stderr redirected to files by cmd.exe
# (byte-exact; no PowerShell text re-encoding).  Returns the exit code.
function Invoke-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [Parameter(Mandatory = $true)][string]$ErrPath
    )
    $line = (Quote-Cmd $Exe)
    foreach ($arg in $Arguments) { $line += ' ' + (Quote-Cmd $arg) }
    $line += ' > ' + (Quote-Cmd $OutPath) + ' 2> ' + (Quote-Cmd $ErrPath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c ' + (Quote-Cmd $line)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    return $proc.ExitCode
}

function Get-VsWhereExe {
    $roots = @()
    if ($env:ProgramFiles) { $roots += $env:ProgramFiles }
    if (${env:ProgramFiles(x86)}) { $roots += ${env:ProgramFiles(x86)} }
    foreach ($root in $roots) {
        $candidate = Join-Path $root 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

# Import the environment that vcvars64.bat sets (PATH/INCLUDE/LIB) into this
# PowerShell process, so cl.exe can be used directly.
function Import-VcVars([string]$VcVars) {
    Write-Host ('importing MSVC environment from ' + $VcVars)
    $inner = '"' + $VcVars + '" >nul 2>&1 && set'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c "' + $inner + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $text = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    foreach ($line in ($text -split "`r?`n")) {
        $idx = $line.IndexOf('=')
        if ($idx -gt 0) {
            $name = $line.Substring(0, $idx)
            $value = $line.Substring($idx + 1)
            Set-Item -Path ('Env:' + $name) -Value $value
        }
    }
}

# Find one executable: a path is used as given, a bare name is looked up on
# PATH.  Returns the full path or $null.
function Find-Executable([string]$Name) {
    if ($Name.IndexOf('\') -ge 0 -or $Name.IndexOf('/') -ge 0) {
        if (Test-Path -LiteralPath $Name -PathType Leaf) {
            return (Get-Item -LiteralPath $Name).FullName
        }
        return $null
    }
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command -and $command.Source) { return $command.Source }
    return $null
}

# 'msvc' for cl.exe / clang-cl.exe (slash options, /Fe: output), 'gnu' for
# everything else (dash options, -o output).
function Get-CompilerKind([string]$Name) {
    $base = [System.IO.Path]::GetFileName($Name).ToLowerInvariant()
    if ($base.EndsWith('.exe')) { $base = $base.Substring(0, $base.Length - 4) }
    if ($base -eq 'cl' -or $base -eq 'clang-cl') { return 'msvc' }
    return 'gnu'
}

# ---------------------------------------------------------------------------
# Locate the C compiler
# ---------------------------------------------------------------------------
$compilerPath = ''
$compilerKind = ''

if ($CC -ne '') {
    $compilerPath = Find-Executable $CC
    if (-not $compilerPath) {
        [Console]::Error.WriteLine("error: the C compiler '$CC' was not found.")
        exit 2
    }
    $compilerKind = Get-CompilerKind $compilerPath
} else {
    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    if (-not $cl) {
        $vswhere = Get-VsWhereExe
        if ($vswhere) {
            $installation = @(& $vswhere -latest -products * `
                -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
                -property installationPath) | Select-Object -First 1
            if ($installation) {
                $vcvars = Join-Path $installation.Trim() 'VC\Auxiliary\Build\vcvars64.bat'
                if (Test-Path -LiteralPath $vcvars) {
                    Import-VcVars $vcvars
                    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
                }
            }
        }
    }
    if ($cl) {
        $compilerPath = $cl.Source
        $compilerKind = 'msvc'
    } else {
        foreach ($name in @('clang.exe', 'cc.exe', 'gcc.exe')) {
            $found = Find-Executable $name
            if ($found) {
                $compilerPath = $found
                $compilerKind = 'gnu'
                break
            }
        }
    }
}

if ($compilerPath -eq '') {
    [Console]::Error.WriteLine('error: no C compiler was found (cl.exe, clang.exe, cc.exe, gcc.exe).')
    [Console]::Error.WriteLine('       MSVC is the supported Windows toolchain: open a')
    [Console]::Error.WriteLine('       "Developer PowerShell for VS 2019/2022" (x64) and re-run this')
    [Console]::Error.WriteLine('       script, or run vcvars64.bat first.  An LLVM clang started from')
    [Console]::Error.WriteLine('       the same shell also works (pass it with -CC).')
    exit 2
}
$compilerName = [System.IO.Path]::GetFileName($compilerPath)
Write-Host ('cc:  ' + $compilerPath + ' (' + $compilerKind + ')')

$env:SWIM_RUNTIME = Join-Path $Root 'runtime'
if ($CC -ne '') {
    $env:SWIM_CC = $CC
} elseif ($compilerKind -eq 'msvc') {
    $env:SWIM_CC = 'cl'
} else {
    # A bare name keeps SWIM_CC free of spaces; it is on PATH (just found).
    $env:SWIM_CC = $compilerName
}

# ---------------------------------------------------------------------------
Say 'Seed: the C compiler builds the C seed compiler'
# ---------------------------------------------------------------------------
$cseedDir = Join-Path $Build 'cseed'
New-Item -ItemType Directory -Path $cseedDir -Force | Out-Null
$seedFiles = @(Get-ChildItem -LiteralPath (Join-Path $Root 'cseed\src') -Filter '*.c' -File |
    Sort-Object Name)
if ($seedFiles.Count -eq 0) { Fail 'no cseed\src\*.c sources found' }
$seedSources = @($seedFiles | ForEach-Object { 'cseed\src\' + $_.Name })

if ($compilerKind -eq 'msvc') {
    $seedArgs = @('/nologo', '/std:c11', '/O2', '/D_CRT_SECURE_NO_WARNINGS',
                  '/I', 'cseed\src', '/Fobuild\cseed\\',
                  '/Fdbuild\cseed\cseed.pdb')
    $seedArgs += $seedSources
    $seedArgs += ('/Fe:' + $CseedExe)
} else {
    $seedArgs = @('-std=c11', '-O2', '-Wall', '-Wextra', '-Wno-unused-parameter')
    $seedArgs += $seedSources
    $seedArgs += @('-o', $CseedExe)
}
Write-Host ('  ' + $compilerName + ' ' + ($seedArgs -join ' '))
& $compilerPath @seedArgs
if ($LASTEXITCODE -ne 0) { Fail 'the C compiler failed to build the C seed compiler' }
if (-not (Test-Path -LiteralPath $CseedExe -PathType Leaf)) {
    Fail ('the seed compiler was not built at ' + $CseedExe)
}
Write-Host ('seed: ' + $CseedExe)

# ---------------------------------------------------------------------------
Say 'C seed compiles src\swim\main.sw into Stage 1'
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Path (Split-Path -Parent $Stage1) -Force | Out-Null
& $CseedExe build $Entry -o $Stage1Rel
if ($LASTEXITCODE -ne 0) { Fail 'cseed could not build Stage 1' }
if (-not (Test-Path -LiteralPath $Stage1 -PathType Leaf)) {
    Fail ('cseed reported success but Stage 1 is not at ' + $Stage1)
}
& $Stage1 version | Tee-Object -FilePath (Join-Path $Build 'cseed-stage1.version')
if ($LASTEXITCODE -ne 0) { Fail 'Stage 1 was built but does not run' }

# ---------------------------------------------------------------------------
if (-not $SkipTests) {
    Say 'Stage 1 test suite (tests\run_tests.ps1)'
    $runner = Join-Path $Root 'tests\run_tests.ps1'
    if (-not (Test-Path -LiteralPath $runner -PathType Leaf)) {
        Fail 'tests\run_tests.ps1 is missing from the checkout; re-run with -SkipTests'
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -Swim $Stage1
    if ($LASTEXITCODE -ne 0) { Fail 'the Stage 1 test suite failed' }
}

# ---------------------------------------------------------------------------
$fixedPointSources = 0
if (-not $SkipFixedPoint) {
    Say 'Stage 1 compiles itself into Stage 2'
    New-Item -ItemType Directory -Path (Split-Path -Parent $Stage2) -Force | Out-Null
    & $Stage1 build $Entry -o $Stage2Rel
    if ($LASTEXITCODE -ne 0) { Fail 'Stage 1 could not build Stage 2' }
    if (-not (Test-Path -LiteralPath $Stage2 -PathType Leaf)) {
        Fail ('Stage 1 reported success but Stage 2 is not at ' + $Stage2)
    }
    & $Stage2 version | Tee-Object -FilePath (Join-Path $Build 'cseed-stage2.version')
    if ($LASTEXITCODE -ne 0) { Fail 'Stage 2 was built but does not run' }

    Say 'Fixed point: Stage 1 vs Stage 2 emitted C for every self-host source'
    $fp1Dir = Join-Path $Build 'cseed-fp\stage1'
    $fp2Dir = Join-Path $Build 'cseed-fp\stage2'
    New-Item -ItemType Directory -Path $fp1Dir -Force | Out-Null
    New-Item -ItemType Directory -Path $fp2Dir -Force | Out-Null
    $emitErr1 = Join-Path $fp1Dir 'emit.err'
    $emitErr2 = Join-Path $fp2Dir 'emit.err'

    $sources = @(Get-ChildItem -LiteralPath (Join-Path $Root 'src\swim') -Filter '*.sw' -File |
        Sort-Object Name)
    if ($sources.Count -eq 0) { Fail 'no src\swim\*.sw sources found' }

    foreach ($file in $sources) {
        $fixedPointSources = $fixedPointSources + 1
        $base = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $a = Join-Path $fp1Dir ($base + '.c')
        $b = Join-Path $fp2Dir ($base + '.c')

        $code = Invoke-Captured -Exe $Stage1 -Arguments @('emit', $file.FullName) -OutPath $a -ErrPath $emitErr1
        if ($code -ne 0) {
            Show-Tail $emitErr1
            Fail ('stage 1 emit failed for ' + $file.Name)
        }
        $code = Invoke-Captured -Exe $Stage2 -Arguments @('emit', $file.FullName) -OutPath $b -ErrPath $emitErr2
        if ($code -ne 0) {
            Show-Tail $emitErr2
            Fail ('stage 2 emit failed for ' + $file.Name)
        }

        $hash1 = (Get-FileHash -LiteralPath $a -Algorithm SHA256).Hash
        $hash2 = (Get-FileHash -LiteralPath $b -Algorithm SHA256).Hash
        if ($hash1 -ne $hash2) {
            Fail ('fixed point not reached: ' + $file.Name + ' (stage 1 and stage 2 emit differ)')
        }
        Write-Output ('  ok   stage1 == stage2  ' + $base)
    }
}

if ($SkipFixedPoint) {
    Say ('C bootstrap OK: ' + $compilerName + ' -> cseed -> Stage 1 (fixed point skipped)')
} else {
    $summary = 'C bootstrap OK: ' + $compilerName + ' -> cseed -> Stage 1 -> Stage 2 fixed point'
    $summary = $summary + ' (' + $fixedPointSources + ' sources)'
    Say $summary
}
exit 0
