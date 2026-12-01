@echo off
rem 双击即可认证。可带参数（bat / 快捷方式里别写 @，脚本会自动补）：
rem   登录校园网.bat -Suffix telecom
rem   登录校园网.bat -Suffix none        (无后缀)
rem   登录校园网.bat -ProbeSuffixes      (依次试探各后缀)
rem 防止从 PowerShell 7 / 其他环境继承 PSModulePath 导致 5.1 加载不到内置模块
set "PSModulePath="
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Login-ECJTU.ps1" %*
exit /b %errorlevel%
