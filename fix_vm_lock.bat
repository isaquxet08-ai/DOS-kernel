@echo off
setlocal
title Fix VMware VM Lock

net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo ============================================
echo   Fix: release VMware VM lock
echo ============================================
echo.

echo Step 1: kill all VMware processes...
taskkill /F /IM vmware.exe /T >nul 2>&1
taskkill /F /IM vmware-vmx.exe /T >nul 2>&1
taskkill /F /IM vmware-authd.exe /T >nul 2>&1
taskkill /F /IM vmware-tray.exe /T >nul 2>&1
echo   done.

echo Step 2: remove stale lock folders...
if exist "E:\wwwe\Ubuntu 64-bit.vmx.lck" rd /s /q "E:\wwwe\Ubuntu 64-bit.vmx.lck"
if exist "E:\wwwe\Ubuntu 64-bit.vmdk.lck" rd /s /q "E:\wwwe\Ubuntu 64-bit.vmdk.lck"
if exist "E:\wwwe\564de8aa-5c63-7a59-65a2-a513b22d17ea.vmem.lck" rd /s /q "E:\wwwe\564de8aa-5c63-7a59-65a2-a513b22d17ea.vmem.lck"
echo   done.

echo.
echo ============================================
echo   DONE. Now reopen VMware and start the VM.
echo ============================================
echo.
pause
