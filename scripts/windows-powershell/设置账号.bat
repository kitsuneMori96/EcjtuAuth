@echo off
rem 配置学号 / 密码 / 运营商。密码用 Windows DPAPI 加密，仅当前 Windows 用户可解密。
rem 防止从 PowerShell 7 / 其他环境继承 PSModulePath 导致 5.1 加载不到内置模块
set "PSModulePath="
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Login-ECJTU.ps1" -Setup
exit /b %errorlevel%
