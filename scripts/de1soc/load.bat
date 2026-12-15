@echo off
rem load.bat - load DOOM firmware and a WAD into the DE1-SoC over JTAG.
rem
rem   load.bat <firmware.bin> [<file.wad>] [-norun] [-noverify] [-chunk KiB] [-list]
rem
rem Example (from the repository folder):
rem   scripts\de1soc\load.bat build\doom\doom.bin build\wad\freedoom1.wad
rem
rem Uses quartus_stp from Quartus Prime (Lite): %QUARTUS_ROOTDIR%\bin64,
rem then PATH, then C:\intelFPGA_lite\<version>\quartus\bin64.
setlocal

if "%~1"=="" (
    echo usage: %~nx0 ^<firmware.bin^> [^<file.wad^>] [-norun] [-noverify] [-chunk KiB] [-list]
    exit /b 2
)

set "STP="
if defined QUARTUS_ROOTDIR if exist "%QUARTUS_ROOTDIR%\bin64\quartus_stp.exe" set "STP=%QUARTUS_ROOTDIR%\bin64\quartus_stp.exe"
if not defined STP (
    for %%P in (quartus_stp.exe) do if not "%%~$PATH:P"=="" set "STP=%%~$PATH:P"
)
if not defined STP (
    for /d %%D in (C:\intelFPGA_lite\* C:\intelFPGA\* C:\altera_lite\*) do (
        if exist "%%D\quartus\bin64\quartus_stp.exe" set "STP=%%D\quartus\bin64\quartus_stp.exe"
    )
)
if not defined STP (
    echo ERROR: quartus_stp.exe not found. Install Quartus Prime Lite or set QUARTUS_ROOTDIR.
    exit /b 1
)

echo Using %STP%
"%STP%" -t "%~dp0load.tcl" %*
exit /b %ERRORLEVEL%
