#requires -version 5.1
<#
SwimUI end-to-end test runner for Windows (PowerShell 5.1, no scripting runtime).

This is the Windows equivalent of tests/run_tests.sh: the same corpus, the same
per-case `.flags` sidecars, the same expected files, the same summary
("N/M tests passed") and the same exit code.

  tests\cases\*.sw            expected stdout: tests\expected\<name>.out
                              optional flags:   tests\cases\<name>.flags
  tests\projects\*\main.sw    expected stdout: tests\expected\<dir>.out
  tests\extern\*\main.sw      expected stdout: tests\expected\<dir>.out
                              (the module's `.link` sidecar pulls in its C file)
  tests\errors\*.sw           must fail to compile; the first line of
                              tests\errors\<name>.err must appear in the output
  tests\errors\*\main.sw      same, with tests\errors\<dir>.err

Stdout/stderr are redirected by cmd.exe (not by PowerShell) so the comparison is
byte-based and is not distorted by console encodings.  Tests run in a bounded
pool of child processes (`-Jobs`), results are reported in a deterministic order.

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
  powershell -File tests\run_tests.ps1 -Swim build\cseed-stage1\swim.exe
  powershell -File tests\run_tests.ps1 -Filter optional -Verbose
  powershell -File tests\run_tests.ps1 -Update -Filter 07
  powershell -File tests\run_tests.ps1 -Jobs 4

Both the sh style (-Filter/--filter/--filter=TEXT) and the PowerShell style are
accepted, so `Swim test --filter foo` (which forwards its arguments verbatim)
works on Windows too.

Environment:
  SWIM_BIN      compiler to test (default: <repo>\bin\Swim.cmd)
  SWIM_CACHE    build cache directory; defaults to a fresh temporary directory
                so the suite never reuses stale objects and never leaves one
                behind.  Set it explicitly to share a warm cache.
  SWIM_RUNTIME  C runtime directory (default: <repo>\runtime)
  SWIM_CC       C compiler for programs (default: cl)
#>

$ErrorActionPreference = 'Stop'

# A script without a param block receives every argument in $args; snapshot it
# before any function (where $args means the function's own arguments) is added.
$CliArgs = @($args)

$Root = Split-Path -Parent $PSScriptRoot

function Usage {
    Write-Output 'usage: tests\run_tests.ps1 [-Filter TEXT] [-Update] [-Jobs N] [-Verbose] [-Swim <compiler>]'
    Write-Output ''
    Write-Output '  -Filter TEXT   only run tests whose name contains TEXT'
    Write-Output '  -Update        rewrite tests\expected\<name>.out from the actual output'
    Write-Output '  -Jobs N        run up to N tests in parallel (default: the CPU count)'
    Write-Output '  -Verbose, -v   print a PASS line for every test'
    Write-Output '  -Swim PATH     the compiler to test (default: bin\Swim.cmd)'
    Write-Output '  -h, --help     show this help'
    Write-Output ''
    Write-Output 'Environment: SWIM_BIN (compiler to test; default: bin\Swim.cmd),'
    Write-Output '             SWIM_CACHE (build cache; default: a temporary directory),'
    Write-Output '             SWIM_RUNTIME (C runtime; default: runtime),'
    Write-Output '             SWIM_CC (C compiler; default: cl).'
}

function UsageError([string]$Message) {
    [Console]::Error.WriteLine('error: ' + $Message)
    Usage
    exit 2
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
$SwimOption = ''
$Filter = ''
$Update = $false
$Verbose = $false
$ShowHelp = $false
$Jobs = [Environment]::ProcessorCount
if ($Jobs -lt 1) { $Jobs = 2 }

$index = 0
while ($index -lt $CliArgs.Count) {
    $arg = [string]$CliArgs[$index]
    if ($arg -eq '-filter' -or $arg -eq '--filter') {
        if ($index + 1 -ge $CliArgs.Count) { UsageError '--filter needs a value' }
        $Filter = [string]$CliArgs[$index + 1]
        $index += 2
    } elseif ($arg -like '--filter=*') {
        $Filter = $arg.Substring(9)
        $index += 1
    } elseif ($arg -like '-filter=*') {
        $Filter = $arg.Substring(8)
        $index += 1
    } elseif ($arg -eq '-update' -or $arg -eq '--update') {
        $Update = $true
        $index += 1
    } elseif ($arg -eq '-jobs' -or $arg -eq '--jobs') {
        if ($index + 1 -ge $CliArgs.Count) { UsageError '--jobs needs a positive integer' }
        $number = 0
        $text = [string]$CliArgs[$index + 1]
        if (-not [int]::TryParse($text, [ref]$number) -or $number -lt 1) {
            UsageError ("--jobs needs a positive integer (got '" + $text + "')")
        }
        $Jobs = $number
        $index += 2
    } elseif ($arg -like '--jobs=*') {
        $number = 0
        $text = $arg.Substring(7)
        if (-not [int]::TryParse($text, [ref]$number) -or $number -lt 1) {
            UsageError ("--jobs needs a positive integer (got '" + $text + "')")
        }
        $Jobs = $number
        $index += 1
    } elseif ($arg -like '-jobs=*') {
        $number = 0
        $text = $arg.Substring(6)
        if (-not [int]::TryParse($text, [ref]$number) -or $number -lt 1) {
            UsageError ("--jobs needs a positive integer (got '" + $text + "')")
        }
        $Jobs = $number
        $index += 1
    } elseif ($arg -eq '-swim' -or $arg -eq '--swim') {
        if ($index + 1 -ge $CliArgs.Count) { UsageError '--swim needs a path' }
        $SwimOption = [string]$CliArgs[$index + 1]
        $index += 2
    } elseif ($arg -like '--swim=*') {
        $SwimOption = $arg.Substring(7)
        $index += 1
    } elseif ($arg -like '-swim=*') {
        $SwimOption = $arg.Substring(6)
        $index += 1
    } elseif ($arg -eq '-verbose' -or $arg -eq '--verbose' -or $arg -eq '-v' -or $arg -eq '-showpass') {
        $Verbose = $true
        $index += 1
    } elseif ($arg -eq '-h' -or $arg -eq '--help' -or $arg -eq '-help' -or $arg -eq '-?') {
        $ShowHelp = $true
        $index += 1
    } else {
        UsageError ("unknown argument '" + $arg + "'")
    }
}

if ($ShowHelp) {
    Usage
    exit 0
}

# ---------------------------------------------------------------------------
# The compiler under test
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

# Programs are linked against <root>\runtime; make discovery independent of the
# current directory, like the SWIM_RUNTIME contract used by the POSIX runner.
if (-not $env:SWIM_RUNTIME -or $env:SWIM_RUNTIME -eq '') {
    $env:SWIM_RUNTIME = Join-Path $Root 'runtime'
}
# MSVC is the supported Windows toolchain; the compiler honours SWIM_CC.
if (-not $env:SWIM_CC -or $env:SWIM_CC -eq '') {
    $env:SWIM_CC = 'cl'
}

$CasesDir = Join-Path $Root 'tests\cases'
$ProjectsDir = Join-Path $Root 'tests\projects'
$ExternDir = Join-Path $Root 'tests\extern'
$ErrorsDir = Join-Path $Root 'tests\errors'
$ExpectedDir = Join-Path $Root 'tests\expected'

$Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('swim-tests-' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Tmp -Force | Out-Null
if (-not $env:SWIM_CACHE -or $env:SWIM_CACHE -eq '') {
    $env:SWIM_CACHE = Join-Path $Tmp 'cache'
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Read-Text([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($Path)
}

function Head-Lines([string]$Text, [int]$Count) {
    $lines = @($Text -split "`r?`n")
    if ($lines.Count -gt $Count) {
        $lines = @($lines[0..($Count - 1)])
    }
    return ($lines -join [Environment]::NewLine)
}

function Read-Head([string]$Path, [int]$Count) {
    return (Head-Lines (Read-Text $Path) $Count)
}

function Read-FirstLine([string]$Path) {
    return @((Read-Text $Path) -split "`r?`n")[0]
}

function Test-Selected([string]$Name) {
    if ($Filter -eq '') { return $true }
    return $Name.Contains($Filter)
}

# Whitespace-separated compiler flags from a `.flags` sidecar ("-D FANCY").
function Read-Flags([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $text = [System.IO.File]::ReadAllText($Path)
    return @($text -split '\s+' | Where-Object { $_.Length -gt 0 })
}

# Byte-faithful comparison of expected vs actual stdout.  The Windows CRT may
# translate "\n" to "\r\n" when a program writes to a file in text mode (and a
# Windows checkout may store the expected files with CRLF), so line endings are
# normalised before the final comparison; nothing else is normalised.
function Test-OutputMatches([string]$ExpectedPath, [string]$ActualPath) {
    $expected = (Read-Text $ExpectedPath) -replace "`r`n", "`n"
    $actual = (Read-Text $ActualPath) -replace "`r`n", "`n"
    return ($expected -ceq $actual)
}

function Get-DiffText([string]$ExpectedPath, [string]$ActualPath) {
    $expected = @((Read-Text $ExpectedPath) -split "`r?`n")
    $actual = @((Read-Text $ActualPath) -split "`r?`n")
    $max = [Math]::Max($expected.Count, $actual.Count)
    $lines = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $max -and $lines.Count -lt 40; $i++) {
        if ($i -lt $expected.Count) { $e = $expected[$i] } else { $e = '<missing line>' }
        if ($i -lt $actual.Count) { $a = $actual[$i] } else { $a = '<missing line>' }
        if ($e -cne $a) {
            $lines.Add('- expected: ' + $e)
            $lines.Add('+ actual:   ' + $a)
        }
    }
    if ($lines.Count -eq 0) { $lines.Add('(outputs differ in trailing bytes)') }
    return ($lines -join [Environment]::NewLine)
}

function Quote-Cmd([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    return '"' + $Value + '"'
}

# Start a native command with stdout/stderr redirected to files by cmd.exe
# (byte-exact, via cmd.exe) and return the running Process object.  Callers reap
# it in order through Wait-Reap, which is what bounds the pool.
function Start-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [Parameter(Mandatory = $true)][string]$ErrPath
    )
    $line = (Quote-Cmd $Exe)
    foreach ($argument in $Arguments) { $line += ' ' + (Quote-Cmd $argument) }
    $line += ' > ' + (Quote-Cmd $OutPath) + ' 2> ' + (Quote-Cmd $ErrPath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c ' + (Quote-Cmd $line)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    return [System.Diagnostics.Process]::Start($psi)
}

function Wait-Reap([System.Diagnostics.Process]$Process) {
    $Process.WaitForExit()
    $code = $Process.ExitCode
    $Process.Dispose()
    return $code
}

# ---------------------------------------------------------------------------
# Build the test list (deterministic order, like the POSIX runner)
# ---------------------------------------------------------------------------
$records = New-Object System.Collections.ArrayList

function Add-TestRecord([string]$Kind, [string]$Path, [string]$Name) {
    $expected = ''
    if ($Kind -ne 'error') { $expected = Join-Path $ExpectedDir ($Name + '.out') }
    $flags = @(Read-Flags ([System.IO.Path]::ChangeExtension($Path, '.flags')))
    $dir = Join-Path $Tmp ('t' + $records.Count)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [void]$records.Add(@{
        Kind = $Kind
        Path = $Path
        Name = $Name
        Expected = $expected
        Flags = $flags
        Dir = $dir
        Out = (Join-Path $dir 'out')
        Err = (Join-Path $dir 'err')
        Process = $null
        Code = 0
    })
}

foreach ($file in @(Get-ChildItem -LiteralPath $CasesDir -Filter '*.sw' -File | Sort-Object Name)) {
    $name = $file.BaseName
    if (-not (Test-Selected $name)) { continue }
    Add-TestRecord 'case' $file.FullName $name
}
foreach ($dir in @(Get-ChildItem -LiteralPath $ProjectsDir -Directory | Sort-Object Name)) {
    $main = Join-Path $dir.FullName 'main.sw'
    if (-not (Test-Path -LiteralPath $main -PathType Leaf)) { continue }
    if (-not (Test-Selected $dir.Name)) { continue }
    Add-TestRecord 'project' $main $dir.Name
}
foreach ($dir in @(Get-ChildItem -LiteralPath $ExternDir -Directory | Sort-Object Name)) {
    $main = Join-Path $dir.FullName 'main.sw'
    if (-not (Test-Path -LiteralPath $main -PathType Leaf)) { continue }
    if (-not (Test-Selected $dir.Name)) { continue }
    Add-TestRecord 'extern' $main $dir.Name
}
foreach ($file in @(Get-ChildItem -LiteralPath $ErrorsDir -Filter '*.sw' -File | Sort-Object Name)) {
    $name = $file.BaseName
    if (-not (Test-Selected $name)) { continue }
    Add-TestRecord 'error' $file.FullName $name
}
foreach ($dir in @(Get-ChildItem -LiteralPath $ErrorsDir -Directory | Sort-Object Name)) {
    $main = Join-Path $dir.FullName 'main.sw'
    if (-not (Test-Path -LiteralPath $main -PathType Leaf)) { continue }
    if (-not (Test-Selected $dir.Name)) { continue }
    Add-TestRecord 'error' $main $dir.Name
}

# ---------------------------------------------------------------------------
# Run them in a bounded pool, then report in order
# ---------------------------------------------------------------------------
$exitCode = 0
try {
    $running = New-Object System.Collections.ArrayList
    foreach ($record in $records) {
        $arguments = @('run') + @($record.Flags) + @($record.Path)
        $record.Process = Start-Captured -Exe $Swim -Arguments $arguments `
            -OutPath $record.Out -ErrPath $record.Err
        [void]$running.Add($record)
        if ($running.Count -ge $Jobs) {
            $oldest = $running[0]
            $oldest.Code = Wait-Reap $oldest.Process
            $oldest.Process = $null
            $running.RemoveAt(0)
        }
    }
    foreach ($record in $running) {
        $record.Code = Wait-Reap $record.Process
        $record.Process = $null
    }

    $passed = 0
    $failed = 0
    $number = 0
    foreach ($record in $records) {
        $number += 1
        $message = ''
        $ok = $false
        $code = [int]$record.Code

        if ($record.Kind -eq 'error') {
            if ($code -eq 0) {
                $message = $record.Name + ': expected a compile error, but it compiled'
            } else {
                $ok = $true
                $errPath = Join-Path $ErrorsDir ($record.Name + '.err')
                if (Test-Path -LiteralPath $errPath -PathType Leaf) {
                    $needle = Read-FirstLine $errPath
                    if ($needle -ne '') {
                        $combined = (Read-Text $record.Out) + (Read-Text $record.Err)
                        if (-not $combined.Contains($needle)) {
                            $ok = $false
                            $detail = Head-Lines $combined 20
                            $message = ($record.Name + ": expected error containing '" + $needle + "'") + [Environment]::NewLine + $detail
                        }
                    }
                }
            }
        } elseif ($code -ne 0) {
            $detail = Read-Head $record.Err 20
            $message = ($record.Name + ': program exited with ' + $code) + [Environment]::NewLine + $detail
        } elseif ($Update) {
            $expectedDir = Split-Path -Parent $record.Expected
            if ($expectedDir -ne '' -and -not (Test-Path -LiteralPath $expectedDir -PathType Container)) {
                New-Item -ItemType Directory -Path $expectedDir -Force | Out-Null
            }
            Copy-Item -LiteralPath $record.Out -Destination $record.Expected -Force
            $ok = $true
            $message = $record.Name + ': updated'
        } elseif (-not (Test-Path -LiteralPath $record.Expected -PathType Leaf)) {
            $message = $record.Name + ': missing expected output (' + $record.Expected + ')'
        } elseif (Test-OutputMatches $record.Expected $record.Out) {
            $ok = $true
        } else {
            $diff = Get-DiffText $record.Expected $record.Out
            $message = ($record.Name + ': output mismatch') + [Environment]::NewLine + $diff
        }

        if ($ok) {
            $passed += 1
            if ($Verbose -and $message -ne '') { Write-Output $message }
        } else {
            $failed += 1
            if ($message -ne '') { Write-Output $message } else { Write-Output ('test ' + $number + ' failed') }
            Write-Output ('-' * 60)
        }
    }

    Write-Output (([string]$passed) + '/' + ([string]$records.Count) + ' tests passed')
    if ($failed -ne 0) { $exitCode = 1 }
} finally {
    Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
