# ECJTU 离线诊断数据采集
# 必须在“已连接校园网 WiFi 且尚未认证（离线）”的状态下运行。
# 产物目录: 桌面\ECJTU诊断_<时间>\（含门户页原文、请求/响应、网络信息；密码不落盘）
#requires -version 5.0
[CmdletBinding()]
param(
    [switch]$AttemptLogin,
    [switch]$NoPause,
    [string]$Suffix,
    [switch]$UsePortal,
    [string]$PortalHost,
    [int]$PortalPort
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Eportal.Common.ps1')
$script:SuffixProvided = $PSBoundParameters.ContainsKey('Suffix')
$script:SuffixOverride = $Suffix
$script:UsePortalSuffix = [bool]$UsePortal

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$diagRoot = Join-Path ([Environment]::GetFolderPath('Desktop')) ('ECJTU诊断_' + $stamp)
New-Item -ItemType Directory -Path $diagRoot -Force | Out-Null

$summary = New-Object System.Collections.Generic.List[string]

function Add-Summary([string]$Text) {
    $summary.Add($Text)
    Write-Host $Text
}

function Save-TextFile([string]$Name, [string]$Text) {
    [System.IO.File]::WriteAllText((Join-Path $diagRoot $Name), $Text, (New-Object System.Text.UTF8Encoding($true)))
}

function Save-BinFile([string]$Name, [byte[]]$Bytes) {
    if ($null -eq $Bytes) { $Bytes = [byte[]]@() }
    [System.IO.File]::WriteAllBytes((Join-Path $diagRoot $Name), $Bytes)
}

function Save-Response([string]$Prefix, $Resp) {
    Save-TextFile ($Prefix + '.headers.txt') ("HTTP {0} {1}`r`n{2}" -f $Resp.StatusCode, $Resp.StatusDescription, $Resp.HeadersText)
    Save-BinFile ($Prefix + '.body.bin') $Resp.BodyBytes
    Save-TextFile ($Prefix + '.body.gbk.txt') ([Text.Encoding]::GetEncoding(936).GetString($Resp.BodyBytes))
    Save-TextFile ($Prefix + '.body.utf8.txt') ([Text.Encoding]::UTF8.GetString($Resp.BodyBytes))
}

function Test-Tcp {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 1500)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Stop-Diag([int]$Code) {
    Save-TextFile '00_summary.txt' ($summary -join "`r`n")
    Write-Host ''
    Write-Host ('诊断数据目录: ' + $diagRoot) -ForegroundColor Cyan
    if (-not $NoPause) { [void](Read-Host '按回车键关闭窗口') }
    exit $Code
}

function Invoke-Container {
    Add-Summary ''
    Add-Summary '=== ECJTU 离线诊断数据采集 ==='
    Add-Summary ('时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    Add-Summary ('输出目录: ' + $diagRoot)

    foreach ($f in @('Login-ECJTU.ps1', 'Eportal.Common.ps1', 'Collect-Diagnostics.ps1')) {
        $p = Join-Path $PSScriptRoot $f
        if (Test-Path -LiteralPath $p) {
            Add-Summary ('脚本 hash: {0} {1}' -f $f, (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash)
        }
    }

    $cfg = Merge-Config (Read-Config)
    if ($PortalHost) { $cfg.portalHost = $PortalHost }
    if ($PortalPort -gt 0) { $cfg.portalPort = $PortalPort }
    $cfg.portalPort = [int]$cfg.portalPort
    $cfg.portalPagePort = [int]$cfg.portalPagePort
    $cfg.offlinePageLength = [int]$cfg.offlinePageLength
    if ($cfg.offlinePageLength -le 0) { $cfg.offlinePageLength = 3661 }

    Add-Summary ('账号: {0} | 运营商: {1} | 免费模式: {2}' -f $cfg.username, $cfg.operator, $cfg.freeAccess)
    Add-Summary ('密码已保存: {0} | 离线基准长度: {1}' -f ([bool]$cfg.passwordEnc), $cfg.offlinePageLength)
    Add-Summary ('门户: {0} | 登录端口: {1} | 页面端口: {2}' -f $cfg.portalHost, $cfg.portalPort, $cfg.portalPagePort)

    Add-Summary '[1/5] 采集网络环境…'
    $ssid = Get-Ssid
    Add-Summary ('      SSID: ' + $(if ($ssid) { $ssid } else { '未知（未连接 Wi-Fi）' }))
    $nicLines = @()
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up') { continue }
        $addrs = @($nic.GetIPProperties().UnicastAddresses |
            Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
            ForEach-Object { $_.Address.ToString() })
        if ($addrs.Count -gt 0) {
            $nicLines += ('{0} | {1} | {2}' -f $nic.Name, $nic.NetworkInterfaceType, ($addrs -join ','))
        }
    }
    $tcp80 = Test-Tcp -HostName $cfg.portalHost -Port $cfg.portalPagePort
    $tcp801 = Test-Tcp -HostName $cfg.portalHost -Port $cfg.portalPort
    Add-Summary ('      本机 IPv4: ' + $nicLines.Count + ' 个可用接口')
    Add-Summary ('      TCP {0}:{1} = {2} | TCP {0}:{3} = {4}' -f $cfg.portalHost, $cfg.portalPagePort, $tcp80, $cfg.portalPort, $tcp801)

    $netText = @()
    $netText += '## 时间'
    $netText += (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $netText += ''
    $netText += '## 接口 IPv4'
    $netText += $nicLines
    $netText += ''
    $netText += ('## TCP 探测 {0}:{1} = {2}' -f $cfg.portalHost, $cfg.portalPagePort, $tcp80)
    $netText += ('## TCP 探测 {0}:{1} = {2}' -f $cfg.portalHost, $cfg.portalPort, $tcp801)
    $netText += ''
    $netText += '## netsh wlan show interfaces'
    $netText += (& netsh wlan show interfaces 2>&1 | Out-String)
    $netText += '## ipconfig /all'
    $netText += (& ipconfig /all 2>&1 | Out-String)
    Save-TextFile 'network.txt' ($netText -join "`r`n")

    Add-Summary '[2/5] 获取门户页面…'
    $baseUrl = 'http://{0}:{1}' -f $cfg.portalHost, $cfg.portalPagePort
    $url = $baseUrl.TrimEnd('/') + '/'
    try {
        $resp = Invoke-Http -Url $url -TimeoutSec 6
        Save-Response 'portal_hop0' $resp
        $hop = 0
        while ($resp.StatusCode -ge 300 -and $resp.StatusCode -lt 400 -and $resp.Location -and $hop -lt 3) {
            $next = Resolve-LocationUrl $url $resp.Location
            Add-Summary ('      跳转: ' + $next)
            $url = $next
            $hop++
            $resp = Invoke-Http -Url $next -TimeoutSec 6
            Save-Response ('portal_hop' + $hop) $resp
        }
        $final = $resp
    } catch {
        Add-Summary ('      门户不可达：' + $_.Exception.Message)
        Save-TextFile 'portal_error.txt' $_.Exception.Message
        Add-Summary '      请确认已连接 ECJTU-Stu，且当前不在手机热点/其他网络。'
        Stop-Diag 2
    }

    $title = Get-PortalTitle $final.Content
    $ip = Get-PortalIp $final.Content
    $carriers = $null
    try { $carriers = Get-PortalCarrierInfo -Bytes $final.BodyBytes -ContentType $final.ContentType } catch { }
    $carrierText = Get-PortalCarrierSummary $carriers
    $jsFields = @('uid', 'authloginIP', 'authloginport', 'authloginpath', 'authsuccess', 'authfail', 'charset')
    $jsLines = @()
    foreach ($k in $jsFields) {
        $m = [regex]::Match($final.Content, "$k\s*=\s*'([^']*)'")
        if ($m.Success) { $jsLines += ('{0}={1}' -f $k, $m.Groups[1].Value) }
    }
    $markers = @()
    foreach ($k in @('v46ip', 'v4ip', 'DDDDD', 'upass', 'Logout', '注销', '登录')) {
        $markers += ('{0}={1}' -f $k, $final.Content.Contains($k))
    }

    Add-Summary ('      最终页面: HTTP {0} | {1} 字节 | 标题: {2}' -f $final.StatusCode, $final.Length, $(if ($title) { $title } else { '未知' }))
    Add-Summary ('      v4ip/v46ip: ' + $(if ($ip) { $ip } else { '未找到' }))
    $uid = Get-PortalUid $final.Content
    if ($uid) { Add-Summary ('      门户会话账号: ' + $uid) }
    if ($carrierText) { Add-Summary ('      门户运营商: ' + $carrierText) }
    Add-Summary ('      页面标记: ' + ($markers -join ' '))
    Save-TextFile 'portal_final.summary.txt' ((@(
        ('URL: ' + $url),
        ('HTTP: ' + $final.StatusCode),
        ('长度: ' + $final.Length),
        ('标题: ' + $title),
        ('IP: ' + $ip),
        ('Content-Type: ' + $final.ContentType),
        ('运营商: ' + $carrierText)
    ) + $jsLines + $markers) -join "`r`n")

    $onlineByPage = Test-PortalOnline -Title $title -Length $final.Length -Baseline $cfg.offlinePageLength
    Add-Summary ('      页面判定: ' + $(if ($onlineByPage) { '在线（已认证）' } else { '离线（未认证）' }))

    Add-Summary '[2.5] 采集门户登录脚本（只读，不发起认证）…'
    foreach ($asset in @('a41.js', 'config.js')) {
        $assetUrl = if ($asset -eq 'config.js') {
            'http://{0}:{1}/eportal/extern/test/config.js' -f $cfg.portalHost, $cfg.portalPort
        } else {
            $baseUrl + '/' + $asset
        }
        try {
            $ar = Invoke-Http -Url $assetUrl -TimeoutSec 5
            if ($ar.StatusCode -eq 200 -and $ar.Length -gt 0) {
                Save-BinFile ('asset_' + $asset + '.bin') $ar.BodyBytes
                Add-Summary ('      {0}: HTTP {1} | {2} 字节（{3}）' -f $asset, $ar.StatusCode, $ar.Length, $assetUrl)
            } else {
                Add-Summary ('      {0}: HTTP {1}（{2}）' -f $asset, $ar.StatusCode, $assetUrl)
            }
        } catch {
            Add-Summary ('      {0}: 失败 {1}（{2}）' -f $asset, $_.Exception.Message, $assetUrl)
        }
    }

    Add-Summary '[3/5] 检查外网（离线时应失败或被门户劫持）…'
    $probeLines = @()
    foreach ($pu in @('http://connect.rom.miui.com/generate_204', 'http://www.baidu.com/')) {
        try {
            $pr = Invoke-Http -Url $pu -TimeoutSec 4
            $probeLines += ('{0} -> HTTP {1} | 长度 {2} | 标题 {3}' -f $pu, $pr.StatusCode, $pr.Length, (Get-PortalTitle $pr.Content))
        } catch {
            $probeLines += ('{0} -> 失败: {1}' -f $pu, $_.Exception.Message)
        }
    }
    foreach ($l in $probeLines) { Add-Summary ('      ' + $l) }
    Save-TextFile 'probes_before.txt' ($probeLines -join "`r`n")

    if ($onlineByPage) {
        Add-Summary '当前门户显示已在线，离线数据无效。'
        Add-Summary ('请先在 http://{0}/ 注销（或等待会话过期）后重新运行。' -f $cfg.portalHost)
        Stop-Diag 3
    }

    if (-not $AttemptLogin) {
        Add-Summary '未指定 -AttemptLogin，仅采集离线状态数据，不发起登录。'
        Stop-Diag 0
    }
    if (-not $cfg.username -or -not $cfg.passwordEnc) {
        Add-Summary '未找到已保存的账号，跳过登录请求。请先运行「设置账号.bat」。'
        Stop-Diag 4
    }

    Add-Summary '[4/5] 构造登录请求（与登录脚本同一套协议代码）…'
    $plain = Get-PlainPassword $cfg.passwordEnc
    $free = Test-FreeAccess $cfg $ssid
    $loginIp = if ($ip) { $ip } else { Get-LocalCampusIp }
    $ipSource = if ($ip) { '门户页面' } else { '本机网卡' }
    if (-not $loginIp) {
        Add-Summary '      无法确定本机 IP，跳过登录请求。'
        Stop-Diag 5
    }
    $loginMac = Get-PortalMac $final.Content
    $macSource = '门户页面'
    if (-not $loginMac) { $loginMac = Get-LocalMac; $macSource = '本机网卡' }
    if (-not $loginMac) { $loginMac = '00-00-00-00-00-00'; $macSource = '缺省' }
    Add-Summary ('      本机 MAC: {0}（来源: {1}）' -f $loginMac, $macSource)
    $loginUrl = Get-LoginUrl $cfg $loginIp $loginMac
    $suffixInfo = $null
    if ($free) {
        $loginBody = Get-LoginBody $cfg $cfg.username $plain $true
        $suffixText = '无（免费网络）'
    } else {
        $over = @{}
        if ($script:SuffixProvided) { $over['Override'] = $script:SuffixOverride }
        if ($script:UsePortalSuffix) { $over['UsePortal'] = $true }
        $suffixInfo = Resolve-OperatorSuffix $cfg $carriers @over
        $loginBody = Get-LoginBody $cfg $cfg.username $plain $false $suffixInfo.Suffix
        $suffixText = '{0}（来源: {1}）' -f $(if ($suffixInfo.Suffix) { $suffixInfo.Suffix } else { '无' }), $suffixInfo.Source
    }
    $maskedBody = $loginBody.Replace([Uri]::EscapeDataString($plain), '***')
    Save-TextFile 'login_request.txt' (@(
        ('时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')),
        '方法: POST',
        ('URL: ' + $loginUrl),
        ('User-Agent: ' + $script:UserAgent),
        'Content-Type: application/x-www-form-urlencoded',
        ('使用 IP: {0}（来源: {1}）' -f $loginIp, $ipSource),
        ('使用 MAC: {0}（来源: {1}）' -f $loginMac, $macSource),
        ('门户运营商: ' + $carrierText),
        ('运营商后缀: ' + $suffixText),
        '',
        'Body（密码已打码）:',
        $maskedBody
    ) -join "`r`n")
    Add-Summary ('      URL: ' + $loginUrl)
    Add-Summary ('      运营商后缀: ' + $suffixText)
    Add-Summary ('      Body: ' + $maskedBody)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $loginResp = Invoke-Http -Url $loginUrl -Method 'POST' -Body $loginBody -TimeoutSec 8 -Cookie $final.Cookies -Referer ($baseUrl + '/')
    } catch {
        Add-Summary ('      POST 失败：' + $_.Exception.Message)
        Save-TextFile 'login_error.txt' $_.Exception.Message
        Stop-Diag 6
    }
    Add-Summary ('      POST → HTTP {0}（{1} ms）' -f $loginResp.StatusCode, $sw.ElapsedMilliseconds)
    Save-Response 'login_response_hop0' $loginResp

    $respUrl = $loginUrl
    $loginFinal = $loginResp
    $hop = 0
    while ($loginFinal.StatusCode -ge 300 -and $loginFinal.StatusCode -lt 400 -and $loginFinal.Location -and $hop -lt 2) {
        $next = Resolve-LocationUrl $respUrl $loginFinal.Location
        Add-Summary ('      登录跳转: ' + $next)
        $respUrl = $next
        $hop++
        $loginFinal = Invoke-Http -Url $next -TimeoutSec 6
        Save-Response ('login_response_hop' + $hop) $loginFinal
    }
    $markerHits = @()
    foreach ($k in @('Dr.COMWebLoginID_3', 'Dr.COMWebLoginID_2', 'success', '失败', '密码')) {
        if ($loginFinal.Content.Contains($k)) { $markerHits += $k }
    }
    $retInfo = Get-ReturnInfo $loginResp.Location
    if (-not $retInfo) { $retInfo = Get-ReturnInfo $loginFinal.Location }
    if ($retInfo) {
        Add-Summary ('      服务器返回: ' + $retInfo.RetCode)
        $retHint = Get-ReturnHint $retInfo.RetCode
        if ($retHint) { Add-Summary ('      解读: ' + $retHint) }
    }
    Add-Summary ('      响应标记: ' + $(if ($markerHits.Count) { $markerHits -join ',' } else { '无' }))
    Add-Summary ('      响应片段: ' + (Get-Snippet $loginFinal.Content $plain))

    Add-Summary '[5/5] 登录后复验…'
    Start-Sleep -Milliseconds 600
    try {
        $after = Get-PortalPage -BaseUrl $baseUrl -TimeoutSec 6
        Save-Response 'portal_after' $after
        $afterTitle = Get-PortalTitle $after.Content
        Add-Summary ('      门户: HTTP {0} | {1} 字节 | 标题: {2}' -f $after.StatusCode, $after.Length, $(if ($afterTitle) { $afterTitle } else { '未知' }))
    } catch {
        Add-Summary ('      门户复验失败：' + $_.Exception.Message)
    }

    $probeAfter = @()
    foreach ($pu in @('http://connect.rom.miui.com/generate_204', 'http://www.baidu.com/')) {
        try {
            $pr = Invoke-Http -Url $pu -TimeoutSec 4
            $probeAfter += ('{0} -> HTTP {1} | 长度 {2} | 标题 {3}' -f $pu, $pr.StatusCode, $pr.Length, (Get-PortalTitle $pr.Content))
        } catch {
            $probeAfter += ('{0} -> 失败: {1}' -f $pu, $_.Exception.Message)
        }
    }
    foreach ($l in $probeAfter) { Add-Summary ('      ' + $l) }
    Save-TextFile 'probes_after.txt' ($probeAfter -join "`r`n")

    $verified = $false
    if ($null -ne $after) {
        $verified = Test-PortalOnline -Title $afterTitle -Length $after.Length -Baseline $cfg.offlinePageLength
    }
    if (-not $verified -and ($probeAfter[0] -match 'generate_204 -> HTTP 204')) { $verified = $true }
    Add-Summary ('结论: ' + $(if ($verified) { '认证成功（与登录脚本判定一致）' } else { '认证未成功，数据已保留供分析' }))

    Stop-Diag 0
}

try {
    Invoke-Container
} catch {
    Add-Summary ''
    Add-Summary ('采集过程出现异常：' + $_.Exception.Message)
    Stop-Diag 1
}
