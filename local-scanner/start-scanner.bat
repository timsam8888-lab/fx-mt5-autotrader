@echo off
title FX-analysis 10s Local Scanner (MT5)
cd /d "%~dp0"

set "NODE_EXE=node"
where node >nul 2>nul
if errorlevel 1 (
  if exist "C:\Program Files\nodejs\node.exe" (
    set "NODE_EXE=C:\Program Files\nodejs\node.exe"
  ) else (
    echo [ERROR] Node.js not found. Please install from https://nodejs.org/
    pause
    exit /b 1
  )
)

set PORT=8787
set SCAN_INTERVAL_SEC=10
"%NODE_EXE%" server.cjs
pause
