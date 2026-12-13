@echo off
rem t-qwen4-windows: launch, connect, start, stop, status, update. connect.ps1 puts this folder on PATH.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\scripts\cli.ps1" %*
