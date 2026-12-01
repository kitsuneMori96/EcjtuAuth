@echo off
rem 采集离线现场（门户页、请求/响应、网络信息，密码自动打码），产物到桌面 ECJTU诊断_<时间>。
rem 会发起一次真实认证请求；请先在门户注销，确保处于离线（未认证）状态。
rem 防止从 PowerShell 7 / 其他环境继承 PSModulePath 导致 5.1 加载不到内置模块
set "PSModulePath="
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Collect-Diagnostics.ps1" -AttemptLogin
exit /b %errorlevel%
