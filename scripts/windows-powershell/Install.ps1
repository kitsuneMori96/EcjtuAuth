# ECJTU 校园网手动认证脚本 —— 安装到本机
#
# 把同一目录下的脚本复制到一个固定位置，并在桌面建「登录校园网」快捷方式。
# 默认装到 %LOCALAPPDATA%\EcjtuAuthScript（不需要管理员权限）。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1
#   powershell ... -File .\Install.ps1 -Dest "C:\Program Files\EcjtuAuthScript"   # 需管理员
#   powershell ... -File .\Install.ps1 -NoShortcut
#
#requires -version 5.0
[CmdletBinding()]
param(
    [string]$Dest,
    [switch]$NoShortcut
)

$ErrorActionPreference = 'Stop'

if (-not $Dest) { $Dest = Join-Path $env:LOCALAPPDATA 'EcjtuAuthScript' }

$files = @(
    'Login-ECJTU.ps1',
    'Eportal.Common.ps1',
    'Collect-Diagnostics.ps1',
    '登录校园网.bat',
    '设置账号.bat',
    '收集诊断数据.bat',
    '试探服务类型.bat'
)

Write-Host ''
Write-Host '── 安装 ECJTU 手动认证脚本 ────────────────' -ForegroundColor Cyan

foreach ($f in $files) {
    $p = Join-Path $PSScriptRoot $f
    if (-not (Test-Path -LiteralPath $p)) {
        throw ('缺少文件：{0}（请把整个 scripts\windows-powershell 目录一起复制）' -f $f)
    }
}

if (-not (Test-Path -LiteralPath $Dest)) {
    New-Item -ItemType Directory -Path $Dest -Force | Out-Null
}

foreach ($f in $files) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination (Join-Path $Dest $f) -Force
}
Write-Host ('  已复制 {0} 个文件到 {1}' -f $files.Count, $Dest) -ForegroundColor DarkGray

$launcher = Join-Path $Dest '登录校园网.bat'
if (-not $NoShortcut) {
    try {
        $desktop = [Environment]::GetFolderPath('Desktop')
        $lnk = Join-Path $desktop '登录校园网.lnk'
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($lnk)
        $sc.TargetPath = $launcher
        $sc.WorkingDirectory = $Dest
        $sc.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
        $sc.Description = 'ECJTU 校园网一键登录'
        $sc.Save()
        Write-Host ('  桌面快捷方式：{0}' -f $lnk) -ForegroundColor DarkGray
    } catch {
        Write-Host ('  桌面快捷方式创建失败（不影响使用）：{0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

Write-Host ''
Write-Host '下一步：' -ForegroundColor Green
Write-Host ('  1. 双击桌面的「登录校园网」，首次会自动进入账号配置（或双击 {0}）' -f (Join-Path $Dest '设置账号.bat'))
Write-Host '  2. 连接 ECJTU-Stu / EcjtuLib_Free，先在门户注销确认离线，再双击登录'
Write-Host ('  3. 失败时双击 {0} 采集现场' -f (Join-Path $Dest '收集诊断数据.bat'))
Write-Host ''
Write-Host '提示：密码用 Windows DPAPI 加密，只保存在本机；换机或换 Windows 用户后需重新配置。' -ForegroundColor DarkGray
Write-Host ''
