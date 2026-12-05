@echo off
chcp 65001 >nul
title FX-analysis 10s Local Scanner (MT5)
cd /d "%~dp0"

where node >nul 2>nul
if errorlevel 1 (
  echo [錯誤] 找不到 Node.js！
  echo 請先安裝 Node.js LTS（20 或 22 版）：https://nodejs.org/
  echo 安裝完成後重新雙擊本檔案即可啟動。
  pause
  exit /b 1
)

set PORT=8787
set SCAN_INTERVAL_SEC=10
node server.cjs
pause
