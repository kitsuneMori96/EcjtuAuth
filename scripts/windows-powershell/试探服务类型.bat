@echo off
rem 仅在「已离线（未认证）」时使用：依次用 @telecom / 无后缀 / @xyw / @dx / @lt 认证，
rem 每次间隔 3 秒，命中即停。频繁失败有锁号风险，不要连续多跑。
rem 防止从 PowerShell 7 / 其他环境继承 PSModulePath 导致 5.1 加载不到内置模块
set "PSModulePath="
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Login-ECJTU.ps1" -ProbeSuffixes
exit /b %errorlevel%
