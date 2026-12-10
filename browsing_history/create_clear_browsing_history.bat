@echo off
setlocal EnableExtensions DisableDelayedExpansion

set "TASK_NAME=ClearBrowsingHistory"
set "TARGET_DIR=%SystemRoot%\Temp\SystemInfoCollect"
set "TARGET_FILE=%TARGET_DIR%\browsing_history.json"
set "SCHTASKS=%SystemRoot%\System32\schtasks.exe"
set "NET=%SystemRoot%\System32\net.exe"

rem --- 0. elevation check ---
"%NET%" session >nul 2>&1
if errorlevel 1 (
    echo [ERROR] Administrator rights required. Right-click -^> Run as administrator.
    exit /b 1
)

rem --- 1. sanity check on the collector output directory ---
if not exist "%TARGET_DIR%\" (
    echo [WARN] Directory not found: %TARGET_DIR%
    echo [WARN] The task is created anyway; it no-ops until the folder appears.
)

rem --- 2. create / overwrite the task ---
"%SCHTASKS%" /create ^
    /tn "%TASK_NAME%" ^
    /tr "%SystemRoot%\System32\cmd.exe /c if exist \"%TARGET_FILE%\" del /f /q \"%TARGET_FILE%\"" ^
    /sc onstart ^
    /ru SYSTEM ^
    /rl HIGHEST ^
    /f

if errorlevel 1 (
    echo [ERROR] Failed to create task "%TASK_NAME%".
    exit /b 1
)

rem --- 3. verification ---
"%SCHTASKS%" /query /tn "%TASK_NAME%" /fo LIST /v > "%TEMP%\%TASK_NAME%_verify.txt" 2>&1
if errorlevel 1 (
    echo [ERROR] Task "%TASK_NAME%" not found after creation.
    exit /b 1
)

echo.
echo [OK] Task "%TASK_NAME%" created.
echo      Trigger : at system startup
echo      Account : NT AUTHORITY\SYSTEM, highest privileges
echo      Action  : if exist "%TARGET_FILE%" del /f /q "%TARGET_FILE%"
echo      State file untouched: %ProgramData%\WazuhAgent\history_state.json
exit /b 0
