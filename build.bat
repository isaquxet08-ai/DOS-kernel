@echo off
setlocal
cd /D %~dp0

set ZIG=toolchain\zig-windows-x86_64-0.12.0\zig.exe
if not exist "%ZIG%" (
    echo ERROR: Zig compiler not found at %ZIG%
    pause
    exit /b 1
)

echo ============================================
echo   MiniOS v2 - Build kernel + all apps
echo ============================================
echo.

if not exist build mkdir build

echo [1/3] Compiling kernel.zig ...
"%ZIG%" build-exe src\kernel.zig -target x86_64-uefi -O ReleaseSmall -femit-bin=build\BOOTX64.EFI
if errorlevel 1 ( echo BUILD KERNEL FAILED & pause & exit /b 1 )

echo [2/3] Compiling applications in apps\ ...
for %%A in (apps\*.zig) do (
    if /I not "%%~nxA"=="syscalls.zig" (
        echo   - %%~nxA -^> %%~nA.COM
        "%ZIG%" build-exe "%%A" -target x86_64-uefi -O ReleaseSmall -femit-bin="apps\%%~nA.COM"
        if errorlevel 1 ( echo APP BUILD FAILED & pause & exit /b 1 )
    )
)

echo [3/3] Building MiniOS.flp (FAT12 floppy) ...
python build_floppy.py
if errorlevel 1 ( echo FLOPPY BUILD FAILED & pause & exit /b 1 )

echo.
echo ============================================
echo   DONE - MiniOS.flp ready
echo ============================================
echo.
pause
