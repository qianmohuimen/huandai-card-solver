@echo off
chcp 65001 >nul
start "" /b powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0huandai-helper.ps1"
