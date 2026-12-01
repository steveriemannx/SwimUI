#requires -version 5.1
<#
scripts\build-native.ps1 -- build the native `Dui` binding of SwimUI on Windows:
`swimdui.dll`, the flat C ABI over dui/Skia, plus a staged copy of dui's theme
resources.  This is the Windows equivalent of scripts/build-native.sh.

dui must be installed as a CMake package first (native\CMakeLists.txt consumes it
through find_package(dui), which brings Skia and the platform libraries with it).
The installed package is expected at <prefix>\lib\cmake\dui\duiConfig.cmake:

  cmake -S <dui> -B <dui>\build -DDUI_BUILD_CEF_EXAMPLES=OFF -DDUI_BUILD_WEBVIEW2_EXAMPLES=OFF
  cmake --build <dui>\build --config Release
  cmake --install <dui>\build --prefix <repo>\.dui-prefix

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-native.ps1
  powershell -File scripts\build-native.ps1 -DuiPrefix D:\dui-install
  powershell -File scripts\build-native.ps1 -Configuration Debug
  powershell -File scripts\build-native.ps1 -Wayland

Notes:
  - Use the same CMake generator that built dui (the Visual Studio generator
    writes swimdui.dll into build\native\Release; this script copies the DLL,
    the import library and the PDB next to build\native so that the compiler,
    `scripts\run-demo.ps1` and `tests\binding_test.ps1` find them).
  - -Wayland only matters on Unix; it is accepted here for parity with
    scripts/build-native.sh.
  - The result is build\native\swimdui.dll, build\native\swimdui.lib and
    build\native\resources.
#>
param(
    [string]$Configuration = 'Release',
    [string]$DuiPrefix = '',
    [switch]$Wayland,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $Root

$BuildDir = Join-Path $Root 'build\native'

function Usage {
    Write-Output 'usage: scripts\build-native.ps1 [-Configuration Release|Debug] [-DuiPrefix <path>] [-Wayland]'
    Write-Output ''
    Write-Output '  -Configuration  CMake build type (default: Release)'
    Write-Output '  -DuiPrefix      the installed dui package (default: DUI_PREFIX, else <repo>\.dui-prefix)'
    Write-Output '  -Wayland        build against a dui that was built for Wayland (Unix only)'
}

if ($Help) {
    Usage
    exit 0
}

switch ($Configuration.ToLowerInvariant()) {
    'release' { $Configuration = 'Release' }
    'debug'   { $Configuration = 'Debug' }
    default {
        [Console]::Error.WriteLine("build-native.ps1: unknown configuration '$Configuration' (use Release or Debug)")
        exit 2
    }
}

# ---------------------------------------------------------------------------
# cmake
# ---------------------------------------------------------------------------
$cmake = Get-Command cmake -ErrorAction SilentlyContinue
if (-not $cmake) {
    [Console]::Error.WriteLine('build-native.ps1: cmake not found; install CMake 3.25+ and put it on PATH')
    exit 1
}
$Cmake = $cmake.Source

# ---------------------------------------------------------------------------
# dui
# ---------------------------------------------------------------------------
if ($DuiPrefix -eq '') { $DuiPrefix = $env:DUI_PREFIX }
if ($DuiPrefix -eq '') { $DuiPrefix = Join-Path $Root '.dui-prefix' }
if (-not [System.IO.Path]::IsPathRooted($DuiPrefix)) {
    # (Get-Location), not [IO.Path]::GetFullPath: PowerShell's location and the
    # process working directory are not always the same thing.
    $DuiPrefix = Join-Path (Get-Location).Path $DuiPrefix
}
$duiConfig = Join-Path $DuiPrefix 'lib\cmake\dui\duiConfig.cmake'
$duiConfigAlt = Join-Path $DuiPrefix 'cmake\dui\duiConfig.cmake'
if (-not (Test-Path -LiteralPath $duiConfig) -and -not (Test-Path -LiteralPath $duiConfigAlt)) {
    [Console]::Error.WriteLine('build-native.ps1: dui is not installed at the expected prefix.')
    [Console]::Error.WriteLine('  expected: <prefix>\lib\cmake\dui\duiConfig.cmake')
    [Console]::Error.WriteLine('  DUI_PREFIX=' + $DuiPrefix)
    [Console]::Error.WriteLine('')
    [Console]::Error.WriteLine('Build dui, then install it (from the dui checkout):')
    [Console]::Error.WriteLine('  cmake --install <dui>\build --prefix ' + (Join-Path $Root '.dui-prefix'))
    [Console]::Error.WriteLine('Or point the build at an existing install:')
    [Console]::Error.WriteLine('  powershell -File scripts\build-native.ps1 -DuiPrefix D:\dui-install')
    exit 1
}

Write-Output ('build-native.ps1: dui      ' + $DuiPrefix)
Write-Output ('build-native.ps1: build    ' + $BuildDir + ' (' + $Configuration + ')')
$cmakeVersion = (& $Cmake --version | Select-Object -First 1)
Write-Output ('build-native.ps1: cmake    ' + $cmakeVersion)
if ($Wayland -or $env:SWIMDUI_WAYLAND -eq 'ON') {
    Write-Output 'build-native.ps1: backend  Wayland (SWIMDUI_WAYLAND=ON)'
} else {
    Write-Output 'build-native.ps1: backend  the dui default (Win32 on Windows)'
}

# ---------------------------------------------------------------------------
# configure + build
# ---------------------------------------------------------------------------
$configureArgs = @(
    '-S', (Join-Path $Root 'native'),
    '-B', $BuildDir,
    ('-DCMAKE_BUILD_TYPE=' + $Configuration),
    ('-DDUI_PREFIX=' + $DuiPrefix)
)
if ($Wayland -or $env:SWIMDUI_WAYLAND -eq 'ON') {
    $configureArgs += '-DSWIMDUI_WAYLAND=ON'
}

& $Cmake @configureArgs
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine('build-native.ps1: cmake configure failed')
    exit 1
}

& $Cmake --build $BuildDir --config $Configuration
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine('build-native.ps1: cmake build failed')
    exit 1
}

# ---------------------------------------------------------------------------
# Find the DLL.  A single-config generator (Ninja, NMake) writes it straight
# into build\native; the Visual Studio generator uses build\native\<config>.
# ---------------------------------------------------------------------------
$dll = $null
$candidateDirs = @($BuildDir, (Join-Path $BuildDir $Configuration))
foreach ($dir in $candidateDirs) {
    $candidate = Join-Path $dir 'swimdui.dll'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $dll = $candidate
        break
    }
}
if (-not $dll) {
    $found = @(Get-ChildItem -LiteralPath $BuildDir -Filter 'swimdui.dll' -Recurse -File |
        Sort-Object FullName | Select-Object -First 1)
    if ($found.Count -gt 0) { $dll = $found[0].FullName }
}
if (-not $dll) {
    [Console]::Error.WriteLine('build-native.ps1: the build produced no swimdui.dll under ' + $BuildDir)
    exit 1
}

# Stage the DLL, the import library and the PDB next to build\native so that
# `-L build\native -l swimdui` resolves without knowing the generator, and so
# that the program finds the DLL at run time (Windows has no rpath).
$dllDir = Split-Path -Parent $dll
$staged = New-Object System.Collections.Generic.List[string]
if ($dllDir -ne $BuildDir) {
    foreach ($name in @('swimdui.dll', 'swimdui.lib', 'swimdui.pdb')) {
        $source = Join-Path $dllDir $name
        if (Test-Path -LiteralPath $source -PathType Leaf) {
            $destination = Join-Path $BuildDir $name
            Copy-Item -LiteralPath $source -Destination $destination -Force
            $staged.Add($destination)
        }
    }
} else {
    foreach ($name in @('swimdui.dll', 'swimdui.lib', 'swimdui.pdb')) {
        $candidate = Join-Path $BuildDir $name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $staged.Add($candidate) }
    }
}

# ---------------------------------------------------------------------------
# Resources: native\CMakeLists.txt stages dui's themes into build\native\resources.
# If a generator did not run that target, copy them from the dui install.
# ---------------------------------------------------------------------------
$resources = Join-Path $BuildDir 'resources'
if (-not (Test-Path -LiteralPath $resources -PathType Container)) {
    $duiResources = Join-Path $DuiPrefix 'share\dui\resources'
    if (Test-Path -LiteralPath $duiResources -PathType Container) {
        New-Item -ItemType Directory -Path $resources -Force | Out-Null
        Copy-Item -Path (Join-Path $duiResources '*') -Destination $resources -Recurse -Force
        Write-Output ('build-native.ps1: copied dui resources from ' + $duiResources)
    } else {
        Write-Output ('build-native.ps1: warning: no resources at {0} and none at {1}' -f $resources, $duiResources)
    }
}

# ---------------------------------------------------------------------------
Write-Output ''
Write-Output 'build-native.ps1: done'
foreach ($file in $staged) { Write-Output ('  ' + $file) }
Write-Output ('  resources: ' + $resources)
Write-Output ''
Write-Output 'The compiler finds the library through SWIMDUI_LIB_DIR (default'
Write-Output 'build\native) and the programs read dui''s themes through'
Write-Output 'SWIMDUI_RESOURCE_DIR; scripts\run-demo.ps1 sets both, and Windows'
Write-Output 'needs build\native on PATH (no rpath).  Next:'
Write-Output ''
Write-Output '  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\run-demo.ps1 -Smoke'
Write-Output '  powershell -NoProfile -ExecutionPolicy Bypass -File tests\binding_test.ps1'
exit 0
