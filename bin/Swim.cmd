@echo off
rem Swim -- CMD launcher for the self-hosted Swim compiler (Windows).
rem
rem The compiler is written in Swim (src\swim\) and bootstrapped by the
rem hand-written C seed compiler (cseed\).  This wrapper executes the native
rem compiler at build\cseed-stage1\swim.exe and bootstraps it on first use with
rem scripts\bootstrap-from-c.ps1 (which needs a Developer PowerShell / MSVC).
rem
rem Usage:  bin\Swim.cmd run examples\hello.sw
rem         bin\Swim.cmd version
rem         bin\Swim.cmd test
rem
rem POSIX users run bin/Swim instead; both launchers pass every argument through
rem unchanged.

setlocal
set "ROOT=%~dp0.."
set "BIN=%ROOT%\build\cseed-stage1\swim.exe"

rem The launcher lives in the checkout that contains the runtime, so pin it:
rem without this, Swim could only compile programs from the repository root.
if not defined SWIM_RUNTIME set "SWIM_RUNTIME=%ROOT%\runtime"

rem MSVC is the supported Windows toolchain; the compiler honours SWIM_CC, and
rem cseed defaults to cl.exe on Windows.  Set it explicitly so programs built
rem through the launcher match the compiler's own build.
if not defined SWIM_CC set "SWIM_CC=cl"

if not exist "%BIN%" (
    echo Swim: compiler not built yet; bootstrapping it from source with the C seed compiler... 1>&2
    powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\scripts\bootstrap-from-c.ps1" -SkipTests 1>&2
    if errorlevel 1 (
        echo Swim: bootstrap failed. 1>&2
        exit /b 1
    )
)

rem A bootstrap that "succeeded" without producing the binary is still a failure.
if not exist "%BIN%" (
    echo Swim: the compiler was not built at "%BIN%" 1>&2
    echo Swim: run scripts\bootstrap-from-c.ps1 from a Developer PowerShell for VS 1>&2
    exit /b 1
)

rem Pass every argument through verbatim, then return the compiler's exit code.
rem `endlocal & exit /b %CODE%` on one line: the expansion happens before
rem endlocal drops the variable.
"%BIN%" %*
set "CODE=%ERRORLEVEL%"
endlocal & exit /b %CODE%
