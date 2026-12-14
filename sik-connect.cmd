@echo off
rem Wrapper so "sik-connect <command>" works from cmd.exe and PowerShell
rem without changing the execution policy.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0sik-connect.ps1" %*
exit /b %ERRORLEVEL%
