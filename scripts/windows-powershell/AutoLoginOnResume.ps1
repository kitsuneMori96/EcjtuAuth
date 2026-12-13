# 唤醒后自动认证：计划任务事件触发，立即发送登录 POST；
# 服务器偶发抽风时以 0.5~1.5 秒的退避快速重试；
# 短窗口内没成功就立刻通知用户手动登录——用户在场时手动更快，不拖延。
#requires -version 5.0
[CmdletBinding()]
param(
    [int]$TimeoutSec = 12,
    [switch]$TestNotify
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Eportal.Common.ps1')

$logPath = Join-Path $env:LOCALAPPDATA 'EcjtuAuthScript\autologin.log'

function Write-Log([string]$Text) {
    try {
        $dir = Split-Path -Parent $logPath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ((Test-Path -LiteralPath $logPath) -and ((Get-Item -LiteralPath $logPath).Length -gt 65536)) {
            Move-Item -LiteralPath $logPath -Destination ($logPath + '.1') -Force
        }
        ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Text) |
            Add-Content -LiteralPath $logPath -Encoding UTF8
    } catch { }
}

function Show-FailureNotification([string]$Body) {
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
        $esc = [System.Security.SecurityElement]::Escape($Body)
        $tpl = '<toast><visual><binding template="ToastGeneric"><text>校园网自动登录失败</text><text>' + $esc + '</text></binding></visual></toast>'
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml($tpl)
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
    } catch {
        Write-Log ('notify failed: ' + $_.Exception.Message)
    }
}

function Test-InternetQuick([int]$T = 2) {
    try {
        $r = Invoke-Http -Url 'http://connect.rom.miui.com/generate_204' -TimeoutSec $T
        return ($r.StatusCode -eq 204)
    } catch { return $false }
}

function Send-LoginAttempt {
    param($Cfg, [string]$Ip, [string]$Mac, [string]$Plain, [string]$Suffix)
    $url = Get-LoginUrl $Cfg $Ip $Mac
    $body = Get-LoginBody $Cfg $Cfg.username $Plain $false $Suffix
    $resp = Invoke-Http -Url $url -Method 'POST' -Body $body -TimeoutSec 2 -Referer ('http://{0}/' -f $Cfg.portalHost)
    $hop = $null
    $ret = Get-ReturnInfo $resp.Location
    if ($resp.StatusCode -ge 300 -and $resp.StatusCode -lt 400 -and $resp.Location) {
        try { $hop = Invoke-Http -Url (Resolve-LocationUrl $url $resp.Location) -TimeoutSec 2 -FollowRedirect } catch { }
        if (-not $ret -and $hop -and $hop.Location) { $ret = Get-ReturnInfo $hop.Location }
    }
    [pscustomobject]@{
        RetInfo    = $ret
        Hop        = $hop
        StatusCode = $resp.StatusCode
    }
}

if ($TestNotify) {
    Show-FailureNotification '通知通道测试：双击桌面「登录校园网」即可手动重试。'
    exit 0
}

$mutex = New-Object System.Threading.Mutex($false, 'Local\EcjtuResumeAutoLogin')
if (-not $mutex.WaitOne(0)) {
    Write-Log 'skip: another instance is running'
    exit 0
}

try {
    $cfg = Merge-Config (Read-Config)
    if (-not $cfg.username -or -not $cfg.passwordEnc) {
        Write-Log 'skip: no saved account'
        exit 2
    }
    $cfg.portalPort = [int]$cfg.portalPort
    $cfg.portalPagePort = [int]$cfg.portalPagePort
    if (-not $script:Operators.ContainsKey($cfg.operator)) { $cfg.operator = 'campus' }

    # 非校园网早退：明确连着他人的 Wi-Fi（热点等）时不空打 POST，也不弹通知
    $ssidStart = Get-Ssid
    if ($ssidStart -and ($ssidStart -notmatch '(?i)ecjtu|lib')) {
        Write-Log ('skip: non-campus network ssid=' + $ssidStart)
        exit 0
    }

    try {
        $plain = Get-PlainPassword $cfg.passwordEnc
    } catch {
        Write-Log ('credential error: ' + $_.Exception.Message)
        Show-FailureNotification '保存的密码无法解密，请双击「设置账号.bat」重新录入。'
        exit 2
    }
    $suffix = (Resolve-OperatorSuffix $cfg $null).Suffix

    $clock = [Diagnostics.Stopwatch]::StartNew()
    # 两段预算：先等 Wi-Fi/路由（TimeoutSec 秒），路由出现后再给 15 秒做重试
    $routeDeadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $workDeadline = $null
    $attempts = 0
    $last = 'start'
    $reachedServer = $false
    # 区分错误性质：传输失败最多 5 次；收到 RetCode（认证被拒）最多连续 3 次
    $transportRetries = 0
    $authFailStreak = 0
    $maxTransport = 5
    $maxAuthFail = 3
    $gaps = @(500, 1000, 1500, 2000, 2000, 2000, 2000)

    while ($true) {
        $now = [DateTime]::UtcNow
        if ($null -eq $workDeadline) {
            if ($now -ge $routeDeadline) { break }
        } elseif ($now -ge $workDeadline) {
            break
        }

        $ip = Get-RouteLocalIp $cfg.portalHost $cfg.portalPagePort
        if (-not $ip) {
            $last = 'no-route'
            Start-Sleep -Milliseconds 400
            continue
        }
        if ($null -eq $workDeadline) { $workDeadline = $now.AddSeconds(15) }

        $mac = ''
        if ($cfg.lastIp -eq $ip -and $cfg.lastMac) {
            $mac = $cfg.lastMac
        } else {
            $mac = Resolve-LocalMac $ip
            if ($mac) {
                $cfg.lastIp = $ip
                $cfg.lastMac = $mac
                try { Save-Config $cfg } catch { }
            }
        }

        $attempts++
        $result = $null
        try {
            $result = Send-LoginAttempt $cfg $ip $mac $plain $suffix
        } catch {
            $last = 'post-error'
        }

        if ($result) {
            $reachedServer = $true
            if (-not $result.RetInfo -and $result.Hop -and $result.Hop.Content.Contains('Dr.COMWebLoginID_3')) {
                Write-Log ('online by success page: attempts={0} suffix={1} ip={2} elapsed={3}ms' -f $attempts, $(if ($suffix) { $suffix } else { 'none' }), $ip, $clock.ElapsedMilliseconds)
                exit 0
            }
            if ($result.RetInfo) {
                $last = 'ret:' + $result.RetInfo.RetCode
                $authFailStreak++
                $transportRetries = 0
            } else {
                $last = 'no-retcode'
                $transportRetries++
                $authFailStreak = 0
            }
        } else {
            $transportRetries++
            $authFailStreak = 0
        }

        if (Test-InternetQuick 2) {
            Write-Log ('online by probe: attempts={0} last={1} ip={2} elapsed={3}ms' -f $attempts, $last, $ip, $clock.ElapsedMilliseconds)
            exit 0
        }

        if ($authFailStreak -ge $maxAuthFail) {
            Write-Log ('stop: auth rejected {0} times in a row, last={1} ip={2}' -f $authFailStreak, $last, $ip)
            break
        }
        if ($transportRetries -ge $maxTransport) {
            Write-Log ('stop: transport failed {0} times, last={1} ip={2}' -f $transportRetries, $last, $ip)
            break
        }
        if ($attempts -ge 8) { break }
        $gap = $gaps[[Math]::Min($attempts - 1, $gaps.Count - 1)]
        Start-Sleep -Milliseconds $gap
    }

    $ssid = Get-Ssid
    $onCampus = ($ssid -match '(?i)ecjtu|lib')
    Write-Log ('give up: attempts={0} last={1} ssid={2} reachedServer={3} authStreak={4} transport={5} elapsed={6}ms' -f $attempts, $last, $(if ($ssid) { $ssid } else { 'none' }), $reachedServer, $authFailStreak, $transportRetries, $clock.ElapsedMilliseconds)

    if ($onCampus -or $reachedServer) {
        if ($attempts -eq 0) {
            Show-FailureNotification ('{0:0.0} 秒内没等到 Wi-Fi 就绪。请确认已连接 ECJTU-Stu，再双击桌面「登录校园网.bat」。' -f ($clock.ElapsedMilliseconds / 1000.0))
        } else {
            $hint = Get-ReturnHint ($last -replace '^ret:', '')
            if ($authFailStreak -ge $maxAuthFail) {
                $detail = '连续 {0} 次认证被拒（{1}）' -f $authFailStreak, ($last -replace '^ret:', '')
                if ($hint) { $detail = $detail + '：' + $hint }
            } elseif ($last -match '^ret:') {
                $detail = '服务器返回 ' + ($last -replace '^ret:', '')
                if ($hint) { $detail = $detail + '（' + $hint + '）' }
            } elseif ($last -eq 'post-error' -or $last -eq 'no-retcode' -or $last -eq 'no-route') {
                $detail = '认证请求未送达服务器'
            } else {
                $detail = '网络尚未就绪'
            }
            Show-FailureNotification ('{0:0.0} 秒内已自动重试 {1} 次仍未成功：{2}。请双击桌面「登录校园网.bat」手动登录。' -f ($clock.ElapsedMilliseconds / 1000.0), $attempts, $detail)
        }
    }
    exit 1
} finally {
    $mutex.ReleaseMutex()
}
