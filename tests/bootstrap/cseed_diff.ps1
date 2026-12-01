#requires -version 5.1
<#
tests\bootstrap\cseed_diff.ps1 -- Windows differential harness for the C seed
compiler.  This is the PowerShell port of SwimUI's three POSIX harnesses
(tests/bootstrap/cseed_lexer_diff.sh, cseed_parser_diff.sh and
cseed_codegen_diff.sh), and it follows the shape of the upstream
tests\bootstrap\cseed_diff.ps1:

  1. tokens       `cseed lexdump FILE` vs `src\swim\lexer_dump.sw` built by
                  Stage 1, byte-identical over the repository corpus;
  2. AST dumps    `cseed astdump FILE` vs `src\swim\parser_dump.sw` built by
                  Stage 1, byte-identical over the same corpus;
  3. contract     `cseed emit` succeeds for every src\swim\*.sw (the seed can
                  compile the self-hosted compiler), Stage 1 and Stage 2 both
                  emit, and their C is byte-identical -- the bootstrap fixed
                  point.

The seed and the self-hosted stages emit *different* C for the same program:
the seed is a separate implementation carrying the multi-platform
(MSVC-compatible) generator, while src\swim\codegen.sw is the self-hosted
compiler with SwimUI's layer-facing semantics on top of that base.  Stage 3
therefore compares emit against emit (the fixed point), never seed against stage.

Corpus: examples\*.sw, examples\programs\*.sw, tests\cases\*.sw,
tests\projects\*\main.sw, src\swim\*.sw.  examples\ui and tests\extern are
deliberately excluded: they use the `@extern` attribute encoding, which the
hand-written C seed does not parse.

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File tests\bootstrap\cseed_diff.ps1
  powershell -File tests\bootstrap\cseed_diff.ps1 -Cseed build\cseed\cseed.exe -Swim build\cseed-stage1\swim.exe

Exit code 0 when every comparison matches, 1 on differences, 2 when a tool, the
corpus or a dump program is missing.  No scripting runtime.  Each run uses its own
temporary directory.
#>
param(
    [string]$Cseed = '',
    [string]$Swim = '',
    [string]$Stage2 = ''
)

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

if ($Cseed -eq '') { $Cseed = Join-Path $Root 'build\cseed\cseed.exe' }
if ($Swim -eq '') { $Swim = Join-Path $Root 'build\cseed-stage1\swim.exe' }
if ($Stage2 -eq '') { $Stage2 = Join-Path $Root 'build\cseed-stage2\swim.exe' }
if (-not [System.IO.Path]::IsPathRooted($Cseed)) { $Cseed = Join-Path $Root $Cseed }
if (-not [System.IO.Path]::IsPathRooted($Swim)) { $Swim = Join-Path $Root $Swim }
if (-not [System.IO.Path]::IsPathRooted($Stage2)) { $Stage2 = Join-Path $Root $Stage2 }

foreach ($tool in @($Cseed, $Swim, $Stage2)) {
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
        [Console]::Error.WriteLine("error: '" + $tool + "' is missing; run scripts\bootstrap-from-c.ps1 first")
        exit 2
    }
}

# Building the dump programs needs the runtime and a C compiler; keep the same
# defaults as the POSIX harness (tests/bootstrap/lib.sh).
if (-not $env:SWIM_RUNTIME -or $env:SWIM_RUNTIME -eq '') {
    $env:SWIM_RUNTIME = Join-Path $Root 'runtime'
}
if (-not $env:SWIM_CC -or $env:SWIM_CC -eq '') {
    $env:SWIM_CC = 'cl'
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
    foreach ($argument in $Arguments) { $line += ' ' + (Quote-Cmd $argument) }
    $line += ' > ' + (Quote-Cmd $OutPath) + ' 2> ' + (Quote-Cmd $ErrPath)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c ' + (Quote-Cmd $line)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    $code = $proc.ExitCode
    $proc.Dispose()
    return $code
}

function Read-Text([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-RelativePath([string]$Path) {
    if ($Path.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $Path.Substring($Root.Length).TrimStart([char[]]@('\', '/'))
    }
    return $Path
}

# First differing lines of two text files, like `diff ref candidate | head`.
function Get-DiffPreview([string]$ReferencePath, [string]$CandidatePath,
                         [string]$ReferenceLabel, [string]$CandidateLabel, [int]$Limit) {
    $reference = @((Read-Text $ReferencePath) -split "`r?`n")
    $candidate = @((Read-Text $CandidatePath) -split "`r?`n")
    $lines = New-Object System.Collections.Generic.List[string]
    $max = [Math]::Max($reference.Count, $candidate.Count)
    for ($index = 0; $index -lt $max -and $lines.Count -lt $Limit; $index++) {
        if ($index -lt $reference.Count) { $r = $reference[$index] } else { $r = '<missing line>' }
        if ($index -lt $candidate.Count) { $c = $candidate[$index] } else { $c = '<missing line>' }
        if ($r -cne $c) {
            $lines.Add('- ' + $ReferenceLabel + ': ' + $r)
            $lines.Add('+ ' + $CandidateLabel + ': ' + $c)
        }
    }
    return $lines
}

# Indented stderr tail for a failed tool run.
function Get-LogLines([string]$Path, [int]$Limit) {
    $lines = @((Read-Text $Path) -split "`r?`n")
    if ($lines.Count -gt $Limit) { $lines = @($lines[0..($Limit - 1)]) }
    return $lines
}

# ---------------------------------------------------------------------------
# Corpus
# ---------------------------------------------------------------------------
function Get-Corpus {
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($relative in @('examples', 'examples\programs', 'tests\cases')) {
        $directory = Join-Path $Root $relative
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.sw' -File | Sort-Object Name)) {
            $files.Add($file.FullName)
        }
    }
    $projects = Join-Path $Root 'tests\projects'
    if (Test-Path -LiteralPath $projects -PathType Container) {
        foreach ($directory in @(Get-ChildItem -LiteralPath $projects -Directory | Sort-Object Name)) {
            $main = Join-Path $directory.FullName 'main.sw'
            if (Test-Path -LiteralPath $main -PathType Leaf) { $files.Add($main) }
        }
    }
    $swim = Join-Path $Root 'src\swim'
    if (Test-Path -LiteralPath $swim -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $swim -Filter '*.sw' -File | Sort-Object Name)) {
            $files.Add($file.FullName)
        }
    }
    return $files
}

$script:Compared = 0
$script:Diffs = 0

function Write-SectionSummary([string]$Label, [int]$Compared, [int]$Diffs) {
    Write-Output ('Summary: ' + $Compared + ' file(s) compared, ' + $Diffs + ' with diffs')
    if ($Diffs -eq 0) {
        Write-Output ('RESULT: PASS (' + $Label + ')')
    } else {
        Write-Output ('RESULT: FAIL (' + $Label + ')')
    }
    $script:Compared = $script:Compared + $Compared
    $script:Diffs = $script:Diffs + $Diffs
}

# ---------------------------------------------------------------------------
# 1 + 2. Lexer / parser dumps
# ---------------------------------------------------------------------------
function Invoke-DumpSection {
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$DumpName,
        [Parameter(Mandatory = $true)][string]$SeedCommand,
        [Parameter(Mandatory = $true)][object[]]$Files,
        [Parameter(Mandatory = $true)][string]$WorkDir
    )
    Write-Output ('== ' + $Label)
    $sourceRel = 'src\swim\' + $DumpName + '.sw'
    $referenceExe = Join-Path $WorkDir ($DumpName + '.exe')
    $buildOut = Join-Path $WorkDir 'build.out'
    $buildErr = Join-Path $WorkDir 'build.err'

    $code = Invoke-Captured -Exe $Swim -Arguments @('build', (Join-Path $Root $sourceRel), '-o', $referenceExe) `
        -OutPath $buildOut -ErrPath $buildErr
    if ($code -ne 0 -or -not (Test-Path -LiteralPath $referenceExe -PathType Leaf)) {
        [Console]::Error.WriteLine('error: cannot build ' + $sourceRel + ' with ' + $Swim)
        foreach ($line in (Get-LogLines $buildErr 10)) { [Console]::Error.WriteLine('  ' + $line) }
        exit 2
    }

    $seedDump = Join-Path $WorkDir 'seed.dump'
    $refDump = Join-Path $WorkDir 'ref.dump'
    $errSeed = Join-Path $WorkDir 'seed.err'
    $errRef = Join-Path $WorkDir 'ref.err'

    $compared = 0
    $diffs = 0
    foreach ($file in $Files) {
        $compared = $compared + 1
        $relative = Get-RelativePath $file
        $null = Invoke-Captured -Exe $Cseed -Arguments @($SeedCommand, $file) -OutPath $seedDump -ErrPath $errSeed
        $null = Invoke-Captured -Exe $referenceExe -Arguments @($file) -OutPath $refDump -ErrPath $errRef

        $empty = $false
        if ((Get-Item -LiteralPath $seedDump).Length -eq 0 -and (Get-Item -LiteralPath $refDump).Length -eq 0) {
            $empty = $true
        }
        $hashSeed = (Get-FileHash -LiteralPath $seedDump -Algorithm SHA256).Hash
        $hashRef = (Get-FileHash -LiteralPath $refDump -Algorithm SHA256).Hash
        if ($hashSeed -ne $hashRef -or $empty) {
            $diffs = $diffs + 1
            Write-Output ('FAIL ' + $relative)
            foreach ($line in (Get-DiffPreview $refDump $seedDump 'ref' 'seed' 10)) {
                Write-Output ('  ' + $line)
            }
            if ($empty) { Write-Output '  both dumps were empty' }
        }
    }

    Write-SectionSummary $Label $compared $diffs
    Write-Output ''
}

# ---------------------------------------------------------------------------
# 3. Seed codegen contract + bootstrap fixed point
# ---------------------------------------------------------------------------
function Invoke-CodegenSection {
    param(
        [Parameter(Mandatory = $true)][object[]]$Files,
        [Parameter(Mandatory = $true)][string]$WorkDir
    )
    $label = 'seed contract + bootstrap fixed point'
    Write-Output '== seed codegen contract'
    $cseedC = Join-Path $WorkDir 'cseed.c'
    $stage1C = Join-Path $WorkDir 'stage1.c'
    $stage2C = Join-Path $WorkDir 'stage2.c'
    $errSeedC = Join-Path $WorkDir 'cseed.err'
    $errStage1 = Join-Path $WorkDir 'stage1.err'
    $errStage2 = Join-Path $WorkDir 'stage2.err'

    $compared = 0
    $diffs = 0
    foreach ($file in $Files) {
        $compared = $compared + 1
        $relative = Get-RelativePath $file
        $detail = New-Object System.Collections.Generic.List[string]

        $code = Invoke-Captured -Exe $Cseed -Arguments @('emit', $file) -OutPath $cseedC -ErrPath $errSeedC
        if ($code -ne 0) {
            $detail.Add('cseed emit failed')
            foreach ($line in (Get-LogLines $errSeedC 10)) { $detail.Add($line) }
        } elseif ((Get-Item -LiteralPath $cseedC).Length -eq 0) {
            $detail.Add('cseed emit wrote no C')
        }

        if ($detail.Count -eq 0) {
            $code = Invoke-Captured -Exe $Swim -Arguments @('emit', $file) -OutPath $stage1C -ErrPath $errStage1
            if ($code -ne 0) {
                $detail.Add('stage1 emit failed')
                foreach ($line in (Get-LogLines $errStage1 10)) { $detail.Add($line) }
            } elseif ((Get-Item -LiteralPath $stage1C).Length -eq 0) {
                $detail.Add('stage1 emit wrote no C')
            }
        }

        if ($detail.Count -eq 0) {
            $code = Invoke-Captured -Exe $Stage2 -Arguments @('emit', $file) -OutPath $stage2C -ErrPath $errStage2
            if ($code -ne 0) {
                $detail.Add('stage2 emit failed')
                foreach ($line in (Get-LogLines $errStage2 10)) { $detail.Add($line) }
            } elseif ((Get-Item -LiteralPath $stage2C).Length -eq 0) {
                $detail.Add('stage2 emit wrote no C')
            }
        }

        if ($detail.Count -eq 0) {
            $hash1 = (Get-FileHash -LiteralPath $stage1C -Algorithm SHA256).Hash
            $hash2 = (Get-FileHash -LiteralPath $stage2C -Algorithm SHA256).Hash
            if ($hash1 -ne $hash2) {
                $detail.Add('stage1 and stage2 emit different C')
                foreach ($line in (Get-DiffPreview $stage2C $stage1C 'stage2' 'stage1' 12)) {
                    $detail.Add($line)
                }
            }
        }

        if ($detail.Count -ne 0) {
            $diffs = $diffs + 1
            Write-Output ('FAIL ' + $relative)
            foreach ($line in $detail) { Write-Output ('  ' + $line) }
        }
    }

    Write-SectionSummary $label $compared $diffs
    Write-Output ''
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$corpus = @(Get-Corpus)
if ($corpus.Count -eq 0) {
    [Console]::Error.WriteLine('error: no corpus sources found')
    exit 2
}
$swimSources = @(Get-ChildItem -LiteralPath (Join-Path $Root 'src\swim') -Filter '*.sw' -File |
    Sort-Object Name | ForEach-Object { $_.FullName })
if ($swimSources.Count -eq 0) {
    [Console]::Error.WriteLine('error: no src\swim\*.sw sources found')
    exit 2
}

Write-Output 'C seed differential harness (Windows)'
Write-Output ('  cseed:   ' + $Cseed)
Write-Output ('  stage1:  ' + $Swim)
Write-Output ('  stage2:  ' + $Stage2)
Write-Output ('  corpus:  ' + $corpus.Count + ' file(s)')
Write-Output ''

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('swim-cseed-diff-' + [System.Guid]::NewGuid().ToString('N'))
$exitCode = 0
try {
    $lexerDir = Join-Path $tmp 'lexer'
    $parserDir = Join-Path $tmp 'parser'
    $codegenDir = Join-Path $tmp 'codegen'
    New-Item -ItemType Directory -Path $lexerDir -Force | Out-Null
    New-Item -ItemType Directory -Path $parserDir -Force | Out-Null
    New-Item -ItemType Directory -Path $codegenDir -Force | Out-Null

    Invoke-DumpSection -Label 'tokens' -DumpName 'lexer_dump' -SeedCommand 'lexdump' `
        -Files $corpus -WorkDir $lexerDir
    Invoke-DumpSection -Label 'AST dumps' -DumpName 'parser_dump' -SeedCommand 'astdump' `
        -Files $corpus -WorkDir $parserDir
    Invoke-CodegenSection -Files $swimSources -WorkDir $codegenDir

    Write-Output ('Overall: ' + $script:Compared + ' file(s) compared, ' + $script:Diffs + ' with diffs')
    if ($script:Diffs -eq 0) {
        Write-Output 'RESULT: PASS (lexer tokens, AST dumps, seed contract + bootstrap fixed point)'
    } else {
        Write-Output 'RESULT: FAIL (C seed differential harness)'
        $exitCode = 1
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
