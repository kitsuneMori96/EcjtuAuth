# ECJTU 校园网一键登录（Dr.COM eportal 协议）
# 协议提取自 https://github.com/kitsuneMori96/EcjtuAuth
# 配置: %APPDATA%\EcjtuAuthScript\config.json（密码为 Windows DPAPI 加密）
#requires -version 5.0
[CmdletBinding()]
param(
    [switch]$Setup,
    [switch]$Force,
    [switch]$NoPause,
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

function Stop-Script([int]$Code) {
    if (-not $NoPause) {
        Write-Host ''
        [void](Read-Host '按回车键关闭窗口')
    }
    exit $Code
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

function Invoke-LoginAttempt {
    param($Cfg, [string]$Ip, [string]$Mac, [string]$Plain, [string]$Suffix, [bool]$Free, [string]$Cookie)
    $loginUrl = Get-LoginUrl $Cfg $Ip $Mac
    $body = if ($Free) {
        Get-LoginBody $Cfg $Cfg.username $Plain $true
    } else {
        Get-LoginBody $Cfg $Cfg.username $Plain $false $Suffix
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = Invoke-Http -Url $loginUrl -Method 'POST' -Body $body -TimeoutSec 8 -Cookie $Cookie -Referer ('http://{0}/' -f $Cfg.portalHost)
    $hopPage = $null
    if ($resp.StatusCode -ge 300 -and $resp.StatusCode -lt 400 -and $resp.Location) {
        $nextUrl = Resolve-LocationUrl $loginUrl $resp.Location
        try {
            $hopPage = Invoke-Http -Url $nextUrl -TimeoutSec 8 -FollowRedirect -Cookie $Cookie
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

function Invoke-Setup($Cfg) {
    Write-Host ''
    Write-Host '── 配置校园网账号 ─────────────────────────' -ForegroundColor Cyan
    Write-Host '  密码使用 Windows 用户级加密保存在本机，仅当前用户可读取。'

    $det = Get-DetectedAccount $Cfg
    if ($det) {
        Write-Host ('  已从门户页面识别到当前账号：{0}（{1}）' -f $det.Username, $script:Operators[$det.Operator].Label) -ForegroundColor DarkGray
    }

    $defaultUser = if ($det) { $det.Username } else { '' }
    $username = ''
    while (-not $username) {
        $tip = if ($defaultUser) { '  学号 [' + $defaultUser + ']' } else { '  学号' }
        $username = (Read-Host $tip).Trim()
        if (-not $username -and $defaultUser) { $username = $defaultUser }
        if (-not $username) { Write-Host '  学号不能为空' -ForegroundColor Yellow }
    }

    Write-Host '  运营商: 0=校园网账号  1=中国移动(@cmcc)  2=中国电信(@telecom)  3=中国联通(@unicom)'
    $defaultOp = if ($det -and ($script:OperatorKeys -contains $det.Operator)) { $det.Operator } else { 'campus' }
    $defaultIdx = [Array]::IndexOf($script:OperatorKeys, $defaultOp)
    $op = $null
    while (-not $op) {
        $ans = (Read-Host ('  选择运营商 [回车=默认 {0} {1}]' -f $defaultIdx, $script:Operators[$defaultOp].Label)).Trim()
        if (-not $ans) { $op = $defaultOp }
        elseif ($ans -match '^[0-3]$') { $op = $script:OperatorKeys[[int]$ans] }
        else { Write-Host '  请输入 0-3' -ForegroundColor Yellow }
    }

    $sec = $null
    while ($null -eq $sec) {
        $s = Read-Host '  密码（输入时不回显）' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
        try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        if ([string]::IsNullOrEmpty($plain)) { Write-Host '  密码不能为空' -ForegroundColor Yellow }
        else { $sec = $s }
    }

    $Cfg.username = $username
    $Cfg.operator = $op
    $Cfg.passwordEnc = (ConvertFrom-SecureString -SecureString $sec)
    Save-Config $Cfg
    Write-Host '  账号已保存。' -ForegroundColor Green
}

function Invoke-Main {
    Write-Host ''
    Write-Host '=== ECJTU 校园网一键登录 ===' -ForegroundColor Cyan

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
        Invoke-Setup $cfg
    }

    $baseUrl = 'http://{0}:{1}' -f $cfg.portalHost, $cfg.portalPagePort
    $ssid = Get-Ssid
    $ssidText = if ($ssid) { $ssid } else { '未知（未连接 Wi-Fi）' }
    Write-Host ('Wi-Fi: {0} | 门户: {1}' -f $ssidText, $cfg.portalHost) -ForegroundColor DarkGray

    Write-Host '[1/3] 检测网络状态…' -ForegroundColor Cyan
    try {
        $page = Get-PortalPage -BaseUrl $baseUrl -TimeoutSec 5
    } catch {
        Write-Host ('      无法访问校园网门户：{0}' -f $_.Exception.Message) -ForegroundColor Red
        Write-Host '      请确认已连接 ECJTU-Stu / EcjtuLib_Free Wi-Fi 后重试。' -ForegroundColor Yellow
        Stop-Script 2
    }

    $title = Get-PortalTitle $page.Content
    $ip = Get-PortalIp $page.Content
    $carriers = $null
    try { $carriers = Get-PortalCarrierInfo -Bytes $page.BodyBytes -ContentType $page.ContentType } catch { }
    $titleText = if ($title) { $title } else { '未知' }
    $ipText = if ($ip) { $ip } else { '未解析' }
    Write-Host ('      页面 {0} 字节 | 标题: {1} | 本机 IP: {2}' -f $page.Length, $titleText, $ipText) -ForegroundColor DarkGray
    $uidNow = Get-PortalUid $page.Content
    if ($uidNow) { Write-Host ('      门户会话账号: ' + $uidNow + '（这就是当前 AC 认可的账号后缀）') -ForegroundColor DarkGray }
    $carrierText = Get-PortalCarrierSummary $carriers
    if ($carrierText) { Write-Host ('      门户运营商: ' + $carrierText) -ForegroundColor DarkGray }

    $online = Test-PortalOnline -Title $title -Length $page.Length -Baseline $cfg.offlinePageLength
    if ($online) {
        $netConfirmed = if ($SkipInternetCheck) { $true } else { Test-Internet }
        if ($netConfirmed) {
            if (-not $Force) {
                Write-Host '      当前已在线，无需重复登录。' -ForegroundColor Green
                Stop-Script 0
            }
            Write-Host '      页面显示已在线，按 -Force 强制重新认证。' -ForegroundColor Yellow
        } else {
            Write-Host '      页面显示已在线，但外网探测未通过，尝试重新认证…' -ForegroundColor Yellow
        }
    }

    if (-not $ip) {
        $ip = Get-LocalCampusIp
        if ($ip) { Write-Host ('      门户页面未包含 IP，使用本机地址 {0}' -f $ip) -ForegroundColor Yellow }
    }
    if (-not $ip) {
        Write-Host '      无法确定本机校园网 IP，认证中止。' -ForegroundColor Red
        Stop-Script 2
    }

    $mac = Get-PortalMac $page.Content
    $macSource = '门户页面'
    if (-not $mac) { $mac = Get-LocalMac; $macSource = '本机网卡' }
    if (-not $mac) { $mac = '00-00-00-00-00-00'; $macSource = '缺省' }
    Write-Host ('      本机 MAC: {0}（来源: {1}）' -f $mac, $macSource) -ForegroundColor DarkGray

    Write-Host '[2/3] 发起认证…' -ForegroundColor Cyan
    $plain = Get-PlainPassword $cfg.passwordEnc
    $free = Test-FreeAccess $cfg $ssid
    $suffixInfo = $null
    if ($free) {
        Write-Host '      图书馆免费网络模式（无运营商后缀）' -ForegroundColor DarkGray
    } else {
        $over = @{}
        if ($script:SuffixProvided) { $over['Override'] = $script:SuffixOverride }
        if ($script:UsePortalSuffix) { $over['UsePortal'] = $true }
        $suffixInfo = Resolve-OperatorSuffix $cfg $carriers @over
        $carrierText2 = Get-PortalCarrierSummary $carriers
        if ($carrierText2) { Write-Host ('      门户可选服务类型: ' + $carrierText2) -ForegroundColor DarkGray }
        Write-Host ('      使用后缀: {0}（来源: {1}）' -f $(if ($suffixInfo.Suffix) { $suffixInfo.Suffix } else { '无' }), $suffixInfo.Source) -ForegroundColor DarkGray
    }

    $cookie = ''
    try { $cookie = $page.Cookies } catch { }

    if ($ProbeSuffixes -and -not $free) {
        $cands = Get-SuffixCandidates $cfg $suffixInfo.Suffix
        Write-Host ('      试探模式：依次尝试 {0} 种后缀，每次间隔 3 秒（有锁号风险，需已离线）' -f $cands.Count) -ForegroundColor Yellow
        foreach ($cand in $cands) {
            $label = if ($cand) { $cand } else { '（无后缀）' }
            Write-Host ('      ── 试 {0}' -f $label) -ForegroundColor Cyan
            try {
                $at = Invoke-LoginAttempt $cfg $ip $mac $plain $cand $false $cookie
            } catch {
                Write-Host ('         POST 失败：{0}' -f $_.Exception.Message) -ForegroundColor Red
                continue
            }
            $rc = if ($at.RetInfo) { $at.RetInfo.RetCode } else { '（无 RetCode）' }
            Write-Host ('         HTTP {0} | {1} ms | RetCode: {2}' -f $at.StatusCode, $at.Ms, $rc)
            if ($at.Hop -and $at.Hop.Content.Contains('Dr.COMWebLoginID_3')) { $rc = 'SUCCESS' }
            if ($rc -eq 'SUCCESS' -or ($rc -eq '（无 RetCode）' -and $at.StatusCode -ge 200 -and $at.StatusCode -lt 400)) {
                Start-Sleep -Milliseconds 800
                try {
                    $chk = Get-PortalPage -BaseUrl $baseUrl -TimeoutSec 5
                    if (Test-PortalOnline -Title (Get-PortalTitle $chk.Content) -Length $chk.Length -Baseline $cfg.offlinePageLength) {
                        Write-Host ('         命中：后缀 {0} 认证成功。以后用 -Suffix {1} 即可（bat 里别加 @）。' -f $label, $cand.TrimStart('@')) -ForegroundColor Green
                        Stop-Script 0
                    }
                } catch { }
            }
            Start-Sleep -Seconds 3
        }
        Write-Host '      所有后缀都未成功，请运行「收集诊断数据.bat」并把结果发出来。' -ForegroundColor Red
        Stop-Script 1
    }

    try {
        $attempt = Invoke-LoginAttempt $cfg $ip $mac $plain $suffixInfo.Suffix $free $cookie
    } catch {
        Write-Host ('      POST 失败：{0}' -f $_.Exception.Message) -ForegroundColor Red
        Stop-Script 1
    }
    Write-Host ('      POST → HTTP {0}（{1} ms）' -f $attempt.StatusCode, $attempt.Ms) -ForegroundColor DarkGray
    if ($attempt.StatusCode -lt 200 -or $attempt.StatusCode -ge 400) {
        Write-Host ('      服务器返回 HTTP {0}：{1}' -f $attempt.StatusCode, (Get-Snippet $attempt.Hop.Content $plain)) -ForegroundColor Red
        Stop-Script 1
    }
    $hopPage = $attempt.Hop
    $retInfo = $attempt.RetInfo
    if ($retInfo) {
        Write-Host ('      服务器返回: ' + $retInfo.RetCode) -ForegroundColor Yellow
        if ($retInfo.ErrorMsg -and $retInfo.ErrorMsg -ne $retInfo.RetCode) {
            Write-Host ('      服务器消息: ' + $retInfo.ErrorMsg) -ForegroundColor DarkGray
        }
        $hint = Get-ReturnHint $retInfo.RetCode
        if ($hint) { Write-Host ('      ' + $hint) -ForegroundColor Yellow }
    } elseif ($hopPage -and $hopPage.Content.Contains('Dr.COMWebLoginID_3')) {
        Write-Host '      服务器返回成功页（Dr.COMWebLoginID_3）。' -ForegroundColor DarkGray
    }

    Write-Host '[3/3] 验证登录结果…' -ForegroundColor Cyan
    $verified = $false
    for ($i = 0; $i -lt 2; $i++) {
        Start-Sleep -Milliseconds $(if ($i -eq 0) { 400 } else { 600 })
        try {
            $p2 = Get-PortalPage -BaseUrl $baseUrl -TimeoutSec 5
        } catch {
            Write-Host '      验证请求失败，稍后重试…' -ForegroundColor DarkGray
            continue
        }
        $t2 = Get-PortalTitle $p2.Content
        $uid2 = Get-PortalUid $p2.Content
        Write-Host ('      复查页面 {0} 字节 | 标题: {1}{2}' -f $p2.Length, $(if ($t2) { $t2 } else { '未知' }), $(if ($uid2) { ' | uid: ' + $uid2 } else { '' })) -ForegroundColor DarkGray
        if (Test-PortalOnline -Title $t2 -Length $p2.Length -Baseline $cfg.offlinePageLength) {
            $verified = $true
            break
        }
    }
    if (-not $verified -and -not $SkipInternetCheck -and (Test-Internet)) {
        $verified = $true
    }

    if ($verified) {
        Write-Host '      登录成功，校园网已连接。' -ForegroundColor Green
        Stop-Script 0
    }
    Write-Host '      认证未生效。' -ForegroundColor Red
    Write-Host '      请检查学号、密码与运营商后缀；若密码已修改，请运行「设置账号.bat」重新配置。' -ForegroundColor Yellow
    Stop-Script 1
}

try {
    Invoke-Main
} catch {
    Write-Host ('发生未预期的错误：{0}' -f $_.Exception.Message) -ForegroundColor Red
    Stop-Script 2
}
