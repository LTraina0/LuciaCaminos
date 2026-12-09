@echo off
setlocal EnableExtensions
cd /d "%~dp0"
if errorlevel 1 exit /b 1
powershell.exe -NoProfile -Command "if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 1 }"
if not errorlevel 1 goto run
set "WS_TEST_ENTRY=%~f0"
powershell.exe -NoProfile -Command "try { Start-Process -FilePath $env:WS_TEST_ENTRY -WorkingDirectory (Split-Path -LiteralPath $env:WS_TEST_ENTRY) -Verb RunAs -ErrorAction Stop } catch { Write-Error $_; exit 1 }"
exit /b %errorlevel%

:run
title Larp - Medicao WS-04 e WS-05
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bin\launch-bench.ps1" -Benchmark -WorkstepsConjuntos
set "launchResult=%errorlevel%"
echo.
if "%launchResult%"=="0" (
    echo Coleta finalizada! Relatorio salvo em D:\Larp-Teste\perfilar\relatorios\ultimo-relatorio.md
) else (
    echo O launcher terminou com codigo %launchResult%. Confira as mensagens acima.
)
pause
exit /b %launchResult%
