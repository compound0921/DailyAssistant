@echo off
setlocal EnableExtensions
title Daily Assistant - Windows
cd /d "%~dp0" || exit /b 1

where flutter >nul 2>nul
if errorlevel 1 (
  echo [ERROR] flutter was not found in PATH.
  echo Install Flutter or add its bin directory to PATH, then retry.
  pause
  exit /b 1
)

if not "%~1"=="" if /i not "%~1"=="--build-only" if /i not "%~1"=="--hot-reload" if /i not "%~1"=="--build-and-run" (
  echo Usage: %~nx0 [--hot-reload ^| --build-only ^| --build-and-run]
  exit /b 2
)

tasklist /FI "IMAGENAME eq daily_assistant.exe" /NH | findstr /I /C:"daily_assistant.exe" >nul
if not errorlevel 1 (
  echo [ERROR] Daily Assistant is already running. Close it before building.
  goto failed
)

call :check_cmake_cache
if errorlevel 1 goto failed
if "%~1"=="" goto hot_reload
if /i "%~1"=="--hot-reload" goto hot_reload

echo Building Windows debug version ...
call flutter build windows --debug
if errorlevel 1 goto failed

set "APP_DIR=%~dp0build\windows\x64\runner\Debug"
set "APP_EXE=%APP_DIR%\daily_assistant.exe"
if not exist "%APP_EXE%" (
  echo [ERROR] Build output not found: "%APP_EXE%"
  goto failed
)

echo [OK] Build completed: "%APP_EXE%"
if /i "%~1"=="--build-only" exit /b 0
echo Launching Daily Assistant ...
start "Daily Assistant" /D "%APP_DIR%" "%APP_EXE%"
if errorlevel 1 goto failed
exit /b 0

:hot_reload
echo Opening Flutter dev console. Press r to reload, R to restart, q to quit.
start "Daily Assistant - Flutter Windows" cmd /k "flutter run -d windows"
if errorlevel 1 goto failed
exit /b 0

:check_cmake_cache
set "CMAKE_CACHE=build\windows\x64\CMakeCache.txt"
if not exist "%CMAKE_CACHE%" exit /b 0
set "PROJECT_PATH=%CD:\=/%"
findstr /I /X /L /C:"CMAKE_HOME_DIRECTORY:INTERNAL=%PROJECT_PATH%/windows" "%CMAKE_CACHE%" >nul
if errorlevel 1 goto stale_cache
findstr /I /X /L /C:"CMAKE_CACHEFILE_DIR:INTERNAL=%PROJECT_PATH%/build/windows/x64" "%CMAKE_CACHE%" >nul
if errorlevel 1 goto stale_cache
exit /b 0

:stale_cache
echo [INFO] CMake cache belongs to a different project location.
set "CACHE_BACKUP=x64.stale.%RANDOM%.%RANDOM%"
ren "build\windows\x64" "%CACHE_BACKUP%"
if errorlevel 1 exit /b 1
echo [INFO] Old build files moved to build\windows\%CACHE_BACKUP%.
exit /b 0

:failed
echo [ERROR] Windows build or launch failed. See the output above.
pause
exit /b 1
