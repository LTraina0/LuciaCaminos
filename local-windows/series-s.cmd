@echo off
setlocal EnableExtensions
cd /d "%~dp0"
title Larp - Xbox Series S [Jogo Limpo]
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\Larp-Teste\bin\launch-bench.ps1"
if not "%errorlevel%"=="0" pause
