# ECJTU 校园网一键登录（Dr.COM eportal 协议）
# 流程：读配置 → 立刻发送认证请求 → 判定结果 → 只有在失败时才抓门户页做诊断
# 配置：%APPDATA%\EcjtuAuthScript\config.json（密码为 Windows DPAPI 加密）
#requires -version 5.0
[CmdletBinding()]
param(
    [switch]$Setup,
    [switch]$NoPause,
    [switch]$Diagnose,
    [switch]$Force,
    [switch]$SkipInternetCheck,
    [ValidateSet('campus', 'cmcc', 'telecom', 'unicom')][string]$Operator,
    [string]$Suffix,
    [switch]$UsePortal,
    [switch]$ProbeSuffixes,
    [string]$PortalHost,
    [int]$PortalPort,
    [int]$OfflineLength
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Eportal.Common.ps1')

# 脚本作用域记录「后缀」相关开关：-Suffix 允许显式传空串（= 无后缀）
$script:SuffixProvided = $PSBoundParameters.ContainsKey('Suffix')
$script:SuffixOverride = $Suffix
$script:UsePortalSuffix = [bool]$UsePortal
$script:ShowDetails = ($PSBoundParameters.ContainsKey('Verbose') -and [bool]$VerbosePreference) -or [bool]$Diagnose

function Write-Note([string]$Text, [string]$Color = 'DarkGray') {
    Write-Host ('  ' + $Text) -ForegroundColor $Color
}

function Write-Detail([string]$Text) {
    if ($script:ShowDetails) {
        $ms = if ($script:Clock) { $script:Clock.ElapsedMilliseconds } else { 0 }
        Write-Host ('    [{0,5} ms] {1}' -f $ms, $Text) -ForegroundColor DarkGray
    }
}

function Stop-Script([int]$Code) {
    if (-not $NoPause) {
        Write-Host ''
        [void](Read-Host '按回车键关闭窗口')
    }
    exit $Code
}

function Complete-Success($Clock, [string]$Note) {
    Write-Host ''
    Write-Host ('  已连接（{0:0.0} 秒）' -f $Clock.Elapsed.TotalSeconds) -ForegroundColor Green
    if ($Note) { Write-Note $Note }
    Stop-Script 0
}

function Complete-Failure([string]$Reason, [string]$Advice, [int]$Code = 1) {
    Write-Host ''
    Write-Host ('  连接失败：' + $Reason) -ForegroundColor Red
    if ($Advice) { Write-Host ('  ' + $Advice) -ForegroundColor Yellow }
    Stop-Script $Code
}

function Get-DetectedAccount($Cfg) {
    try {
        $page = Get-PortalPage -BaseUrl ('http://{0}:{1}' -f $Cfg.portalHost, $Cfg.portalPagePort) -TimeoutSec 2
        $m = [regex]::Match($page.Content, "uid\s*=\s*'([^']+)'")
        if ($m.Success) {
            $uid = $m.Groups[1].Value.Trim()
            $user = $uid
            $op = 'campus'
            if ($uid -match '^(.*)@(cmcc|telecom|unicom)$') { $user = $Matches[1]; $op = $Matches[2] }
            if ($user) { return [pscustomobject]@{ Username = $user; Operator = $op } }
        }
    } catch { }
    return $null
}

# 一次认证请求：POST 登录接口，必要时跟一次跳转页以便读取结果页
function Send-LoginAttempt {
    param($Cfg, [string]$Ip, [string]$Mac, [string]$Plain, [string]$Suffix, [bool]$Free, [string]$Cookie, [int]$TimeoutSec = 8)
    $loginUrl = Get-LoginUrl $Cfg $Ip $Mac
    $body = if ($Free) {
        Get-LoginBody $Cfg $Cfg.username $Plain $true
    } else {
        Get-LoginBody $Cfg $Cfg.username $Plain $false $Suffix
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = Invoke-Http -Url $loginUrl -Method 'POST' -Body $body -TimeoutSec $TimeoutSec -Cookie $Cookie -Referer ('http://{0}/' -f $Cfg.portalHost)
    $hopPage = $null
    if ($resp.StatusCode -ge 300 -and $resp.StatusCode -lt 400 -and $resp.Location) {
        $nextUrl = Resolve-LocationUrl $loginUrl $resp.Location
        try {
            $hopPage = Invoke-Http -Url $nextUrl -TimeoutSec $TimeoutSec -FollowRedirect -Cookie $Cookie
        } catch { }
    }
    $retInfo = Get-ReturnInfo $resp.Location
    if (-not $retInfo -and $hopPage -and $hopPage.Location) { $retInfo = Get-ReturnInfo $hopPage.Location }
    [pscustomobject]@{
        Url        = $loginUrl
        Body       = $body
        StatusCode = $resp.StatusCode
        Ms         = $sw.ElapsedMilliseconds
        Location   = $resp.Location
        RetInfo    = $retInfo
        Hop        = $hopPage
    }
}

function Test-LoginSuccess($Attempt) {
    if ($null -eq $Attempt) { return $false }
    if ($Attempt.RetInfo) { return $false }
    if ($Attempt.Hop -and $Attempt.Hop.Content -and $Attempt.Hop.Content.Contains('Dr.COMWebLoginID_3')) { return $true }
    return ($null -ne $Attempt.Hop)
}

function Get-PortalSnapshot {
    param($Cfg, [string]$BaseUrl, [int]$TimeoutSec = 5)
    $page = Get-PortalPage -BaseUrl $BaseUrl -TimeoutSec $TimeoutSec
    $title = Get-PortalTitle $page.Content
    [pscustomobject]@{
        Page   = $page
        Title  = $title
        Ip     = (Get-PortalIp $page.Content)
        Mac    = (Get-PortalMac $page.Content)
        Uid    = (Get-PortalUid $page.Content)
        Online = (Test-PortalOnline -Title $title -Length $page.Length -Baseline $Cfg.offlinePageLength)
    }
}

function Test-NowOnline($Cfg, [string]$BaseUrl) {
    try {
        return (Get-PortalSnapshot $Cfg $BaseUrl 5).Online
    } catch { return $false }
}

function Set-FastPostSkip($Cfg, [string]$Ip) {
    $Cfg.noFastPost = $true
    $Cfg.noFastPostIp = $Ip
    try { Save-Config $Cfg } catch { }
}

function Clear-FastPostSkip($Cfg) {
    if (-not $Cfg.noFastPost) { return }
    $Cfg.noFastPost = $false
    $Cfg.noFastPostIp = ''
    try { Save-Config $Cfg } catch { }
}

function Invoke-Setup($Cfg) {
    Write-Host ''
    Write-Host '  设置账号' -ForegroundColor Cyan
    Write-Host '  密码只保存在这台电脑上，用当前 Windows 用户的密钥加密。'

    $det = Get-DetectedAccount $Cfg
    if ($det) {
        Write-Note ('检测到当前在线账号 {0}（{1}）' -f $det.Username, $script:Operators[$det.Operator].Label)
    }

    $defaultUser = if ($det) { $det.Username } else { '' }
    $username = ''
    while (-not $username) {
        $tip = if ($defaultUser) { '  学号（回车沿用 ' + $defaultUser + '）' } else { '  学号' }
        $username = (Read-Host $tip).Trim()
        if (-not $username -and $defaultUser) { $username = $defaultUser }
        if (-not $username) { Write-Note '学号不能为空' 'Yellow' }
    }

    Write-Host '  运营商：'
    Write-Host '    0  校园网账号（不加后缀）'
    Write-Host '    1  中国移动'
    Write-Host '    2  中国电信'
    Write-Host '    3  中国联通'
    $defaultOp = if ($det -and ($script:OperatorKeys -contains $det.Operator)) { $det.Operator } else { 'campus' }
    $defaultIdx = [Array]::IndexOf($script:OperatorKeys, $defaultOp)
    $op = $null
    while (-not $op) {
        $ans = (Read-Host ('  选择 [回车 = {0} {1}]' -f $defaultIdx, $script:Operators[$defaultOp].Label)).Trim()
        if (-not $ans) { $op = $defaultOp }
        elseif ($ans -match '^[0-3]$') { $op = $script:OperatorKeys[[int]$ans] }
        else { Write-Note '请输入 0-3' 'Yellow' }
    }

    $sec = $null
    while ($null -eq $sec) {
        $s = Read-Host '  密码（输入时不显示）' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
        try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        if ([string]::IsNullOrEmpty($plain)) { Write-Note '密码不能为空' 'Yellow' }
        else { $sec = $s }
    }

    $Cfg.username = $username
    $Cfg.operator = $op
    $Cfg.passwordEnc = (ConvertFrom-SecureString -SecureString $sec)
    $Cfg.noFastPost = $false
    $Cfg.noFastPostIp = ''
    Save-Config $Cfg
    Write-Note '账号已保存' 'Green'
}

function Invoke-Main {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $script:Clock = $clock

    $cfg = Merge-Config (Read-Config)
    if ($Operator) { $cfg.operator = $Operator }
    if ($PortalHost) { $cfg.portalHost = $PortalHost }
    if ($PortalPort -gt 0) { $cfg.portalPort = $PortalPort }
    if ($OfflineLength -gt 0) { $cfg.offlinePageLength = $OfflineLength }
    $cfg.portalPort = [int]$cfg.portalPort
    $cfg.portalPagePort = [int]$cfg.portalPagePort
    $cfg.offlinePageLength = [int]$cfg.offlinePageLength
    if ($cfg.offlinePageLength -le 0) { $cfg.offlinePageLength = 3661 }
    if (-not $script:Operators.ContainsKey($cfg.operator)) { $cfg.operator = 'campus' }

    if ($Setup) {
        Invoke-Setup $cfg
        Stop-Script 0
    }
    if (-not $cfg.username -or -not $cfg.passwordEnc) {
        Write-Host ''
        Write-Host '  还没有保存账号，先设置一次。' -ForegroundColor Yellow
        Invoke-Setup $cfg
    }

    Write-Host ''
    Write-Host ('  校园网 · ' + $script:Operators[$cfg.operator].Label) -ForegroundColor Cyan
    Write-Host '  正在连接…' -ForegroundColor Gray

    $baseUrl = 'http://{0}:{1}' -f $cfg.portalHost, $cfg.portalPagePort
    $plain = Get-PlainPassword $cfg.passwordEnc

    $over = @{}
    if ($script:SuffixProvided) { $over['Override'] = $script:SuffixOverride }
    if ($script:UsePortalSuffix) { $over['UsePortal'] = $true }

    # —— 第一步：只做本地准备工作，然后立刻发认证请求
    # 本机地址走路由出口（1 ms 级）；MAC 只从缓存取，不在这里枚举网卡（省 200~900 ms）
    $ip = Get-RouteLocalIp $cfg.portalHost $cfg.portalPagePort
    if (-not $ip) { $ip = Get-LocalCampusIp }
    $mac = ''
    if ($ip -and $cfg.lastIp -eq $ip -and $cfg.lastMac) { $mac = $cfg.lastMac }
    $suffixInfo = Resolve-OperatorSuffix $cfg $null @over
    Write-Detail ('本机地址 {0}，MAC {1}' -f $(if ($ip) { $ip } else { '未知' }), $(if ($mac) { $mac } else { '缓存未命中' }))

    $attempt = $null
    $sendError = $null
    $skipFast = $cfg.noFastPost -and ($cfg.noFastPostIp -eq $ip)
    if ($skipFast) {
        if ($ip) { Write-Detail '这台机器上直接认证不通过，这次先取门户页再认证' }
    } elseif ($ip) {
        try {
            $attempt = Send-LoginAttempt $cfg $ip $mac $plain $suffixInfo.Suffix $false '' 1.5
            Write-Detail ('第一次认证：{0} ms → HTTP {1}' -f $attempt.Ms, $attempt.StatusCode)
        } catch {
            $sendError = $_.Exception.Message
            Write-Detail ('第一次认证未送达：' + $sendError)
        }
    }

    if (Test-LoginSuccess $attempt) {
        Write-Detail ('服务类型 ' + (Get-SuffixLabel $suffixInfo.Suffix))
        Clear-FastPostSkip $cfg
        Complete-Success $clock
    }

    # —— 第二步：看门户页确认结果（成功页没拿到时才需要）
    $snap = $null
    $snapSw = [Diagnostics.Stopwatch]::StartNew()
    try { $snap = Get-PortalSnapshot $cfg $baseUrl 5 } catch { $snap = $null }
    if ($snap) { Write-Detail ('取门户页 {0} ms' -f $snapSw.ElapsedMilliseconds) }

    if ($snap -and $snap.Online) {
        Complete-Success $clock '原本就在线，无需重复认证'
    }

    if ($null -eq $snap) {
        if (-not $SkipInternetCheck -and (Test-Internet)) {
            Complete-Success $clock '当前网络已经能上网，不需要校园网认证'
        }
        $ssid = Get-Ssid
        if ($ssid) {
            Complete-Failure ('已经连上「' + $ssid + '」，但打不开校园网门户') '请确认连的是 ECJTU-Stu 或 EcjtuLib_Free，并关闭代理、VPN 后重试。' 2
        }
        Complete-Failure '当前没有连上校园网' '请先连接 ECJTU-Stu 或 EcjtuLib_Free 无线网络。' 2
    }

    # —— 第三步：仍未通过，才开始收集现场信息并换一组更准的参数重试
    $ssid = Get-Ssid
    $free = Test-FreeAccess $cfg $ssid
    $carriers = $null
    try { $carriers = Get-PortalCarrierInfo -Bytes $snap.Page.BodyBytes -ContentType $snap.Page.ContentType } catch { }

    $retrySuffix = $suffixInfo
    if (-not $free) { $retrySuffix = Resolve-OperatorSuffix $cfg $carriers @over }

    # 门户页给出的 IP / MAC 是 AC 视角的值，优先用它
    $retryIp = if ($snap.Ip) { $snap.Ip } else { $ip }
    # 本机 MAC 到这一步才枚举（首次运行），算出来就缓存，之后的快路径直接用
    if (-not $mac -and $ip) {
        $mac = Resolve-LocalMac $ip
        if ($mac) {
            $cfg.lastIp = $ip
            $cfg.lastMac = $mac
            try { Save-Config $cfg } catch { }
        }
    }
    $retryMac = if ($snap.Mac) { $snap.Mac } elseif ($mac) { $mac } else { '00-00-00-00-00-00' }
    $cookie = ''
    try { $cookie = $snap.Page.Cookies } catch { }

    Write-Detail ('门户页面 {0} 字节，标题「{1}」' -f $snap.Page.Length, $(if ($snap.Title) { $snap.Title } else { '空' }))
    if ($snap.Uid) { Write-Detail ('门户会话账号 ' + $snap.Uid) }
    if ($carriers) { Write-Detail ('门户可选服务类型 ' + (Get-PortalCarrierSummary $carriers)) }
    Write-Detail ('本机 {0} / {1}' -f $(if ($retryIp) { $retryIp } else { '无 IP' }), $retryMac)
    Write-Detail ('尝试的服务类型 ' + $(if ($free) { '免费网络（不加后缀）' } else { Get-SuffixLabel $retrySuffix.Suffix }))

    if (-not $retryIp) {
        Complete-Failure '拿不到本机在校园网里的地址' '请先在浏览器打开门户首页确认能正常显示，再重试。'
    }

    if ($ProbeSuffixes -and -not $free) {
        $cands = Get-SuffixCandidates $cfg $retrySuffix.Suffix
        $index = 0
        Write-Note ('正在逐个试探服务类型，共 {0} 种，每次间隔 3 秒' -f $cands.Count)
        foreach ($cand in $cands) {
            $index++
            Write-Note ('  {0}/{1}  {2}' -f $index, $cands.Count, (Get-SuffixLabel $cand))
            try {
                $probe = Send-LoginAttempt $cfg $retryIp $retryMac $plain $cand $false $cookie
            } catch {
                Write-Note '        请求失败' 'Yellow'
                continue
            }
            if (Test-LoginSuccess $probe) {
                Start-Sleep -Milliseconds 800
                if (Test-NowOnline $cfg $baseUrl) {
                    $opLabel = Get-OperatorLabelForSuffix $cand
                    $note = if ($opLabel) { '这个账号对应「' + $opLabel + '」，可在「设置账号.bat」里改成它' } else { '' }
                    Complete-Success $clock $note
                }
            }
            Start-Sleep -Seconds 3
        }
        Complete-Failure '这几种服务类型都没有通过' '请运行「收集诊断数据.bat」，把生成的目录发给我们。'
    }

    # 参数没变、也没有新拿到的门户 Cookie 时，重复发同一个请求没有意义
    $sameAsFirst = ($null -eq $sendError) -and (-not $cookie) -and ($retryIp -eq $ip) -and ($retryMac -eq $mac) -and (-not $free) -and ($retrySuffix.Suffix -eq $suffixInfo.Suffix)
    $failure = $attempt

    if (-not $sameAsFirst) {
        if (-not $cfg.noFastPost) { Write-Detail '换一组参数再认证一次' }
        $attempt2 = $null
        try {
            $attempt2 = Send-LoginAttempt $cfg $retryIp $retryMac $plain $retrySuffix.Suffix $free $cookie
            Write-Detail ('第二次认证：{0} ms → HTTP {1}' -f $attempt2.Ms, $attempt2.StatusCode)
        } catch {
            Complete-Failure ('再试一次仍然连不上认证服务器（' + $_.Exception.Message + '）') '请稍后再试，或运行「收集诊断数据.bat」反馈。'
        }
        $failure = $attempt2
        if (Test-LoginSuccess $attempt2) {
            Write-Detail ('服务类型 ' + (Get-SuffixLabel $(if ($free) { '' } else { $retrySuffix.Suffix })))
            if (-not $skipFast) { Set-FastPostSkip $cfg $ip }
            Complete-Success $clock
        }
        if (Test-NowOnline $cfg $baseUrl) {
            if (-not $skipFast) { Set-FastPostSkip $cfg $ip }
            Complete-Success $clock
        }
    }

    $retCode = if ($failure -and $failure.RetInfo) { $failure.RetInfo.RetCode } else { '' }
    $reason = Get-ReturnHint $retCode
    $advice = Get-ReturnAdvice $retCode
    if (-not $reason) { $reason = '认证没有通过' }
    if ($script:ShowDetails -and $failure -and $failure.RetInfo -and $failure.RetInfo.ErrorMsg) {
        Write-Detail ('服务器消息：' + $failure.RetInfo.ErrorMsg)
    }
    Complete-Failure $reason $advice
}

function Get-SuffixLabel([string]$Suffix) {
    if (-not $Suffix) { return '无后缀' }
    return $Suffix
}

function Get-OperatorLabelForSuffix([string]$Suffix) {
    foreach ($k in $script:OperatorKeys) {
        if ($script:Operators[$k].Suffix -eq $Suffix) { return $script:Operators[$k].Label }
    }
    return ''
}

try {
    Invoke-Main
} catch {
    Write-Host ''
    Write-Host ('  出现意外错误：' + $_.Exception.Message) -ForegroundColor Red
    Stop-Script 2
}
