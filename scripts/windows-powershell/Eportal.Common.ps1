# Dr.COM eportal 协议与配置公共函数（由 Login-ECJTU.ps1 / Collect-Diagnostics.ps1 点引入）
$script:UserAgent = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
$script:OperatorKeys = @('campus', 'cmcc', 'telecom', 'unicom')
# 注意：这里的内置后缀是「实际能通过 AC/RADIUS 的账号后缀」，不是门户页面当前展示的
# 服务类型（门户 2026-12-01 起展示 校园用户@xyw / 校园电信@dx / 校园联通@lt / 校园其他）。
# 实测本机账号 2025181005000114 用 @dx 会被 AC 直接拒（RetCode=Authentication fail），
# 而浏览器登录成功后门户会话 uid 仍是 <学号>@telecom。故默认沿用内置后缀，
# 门户推导只在显式 -UsePortal 时启用。
$script:Operators = @{
    campus  = @{ Label = '校园网账号（无后缀）'; Suffix = '' }
    cmcc    = @{ Label = '中国移动'; Suffix = '@cmcc' }
    telecom = @{ Label = '中国电信'; Suffix = '@telecom' }
    unicom  = @{ Label = '中国联通'; Suffix = '@unicom' }
}
$script:ConfigPath = if ($env:ECJTU_CONFIG) {
    $env:ECJTU_CONFIG
} else {
    Join-Path $env:APPDATA 'EcjtuAuthScript\config.json'
}

function New-DefaultConfig {
    [pscustomobject]@{
        username          = ''
        operator          = 'campus'
        passwordEnc       = ''
        portalHost        = '172.16.2.100'
        portalPort        = 801
        portalPagePort    = 80
        offlinePageLength = 3661
        freeAccess        = 'auto'
        lastIp            = ''
        lastMac           = ''
        noFastPost        = $false
        noFastPostIp      = ''
    }
}

function Read-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($script:ConfigPath, [System.Text.Encoding]::UTF8)
        if (-not $raw.Trim()) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Merge-Config($Loaded) {
    $cfg = New-DefaultConfig
    if ($null -eq $Loaded) { return $cfg }
    foreach ($p in $Loaded.PSObject.Properties) {
        if (($cfg.PSObject.Properties.Name -contains $p.Name) -and ($null -ne $p.Value)) {
            $cfg.($p.Name) = $p.Value
        }
    }
    return $cfg
}

function Save-Config($Cfg) {
    $dir = Split-Path -Parent $script:ConfigPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = $Cfg | ConvertTo-Json
    [System.IO.File]::WriteAllText($script:ConfigPath, $json, (New-Object System.Text.UTF8Encoding($true)))
}

function Get-PlainPassword([string]$Enc) {
    if (-not $Enc) { return '' }
    try {
        $ss = ConvertTo-SecureString -String $Enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch {
        throw '无法解密已保存的密码（配置可能来自其他 Windows 用户），请运行「设置账号.bat」重新配置。'
    }
}

function Convert-BytesToText {
    param([byte[]]$Bytes, [string]$ContentType)
    $charset = ''
    if ($ContentType -match 'charset\s*=\s*"?([\w\-]+)') { $charset = $Matches[1].ToLowerInvariant() }
    if (-not $charset -and $Bytes -and $Bytes.Length -gt 0) {
        $head = [System.Text.Encoding]::ASCII.GetString($Bytes, 0, [Math]::Min($Bytes.Length, 2048))
        $m = [regex]::Match($head, '(?i)charset\s*=\s*["'']?([\w\-]+)')
        if ($m.Success) { $charset = $m.Groups[1].Value.ToLowerInvariant() }
    }
    $codePage = 28591
    if ($charset -match '^(gb2312|gbk|gb18030|x-gbk|cp936)$') { $codePage = 936 }
    elseif ($charset -match '^(utf-?8)$') { $codePage = 65001 }
    [System.Text.Encoding]::GetEncoding($codePage).GetString($Bytes)
}

function Invoke-Http {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [string]$Method = 'GET',
        [string]$Body = $null,
        [int]$TimeoutSec = 5,
        [switch]$FollowRedirect,
        [string]$Cookie = '',
        [string]$Referer = ''
    )

    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.Proxy = $null
    $req.UserAgent = $script:UserAgent
    $req.Accept = '*/*'
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $req.AllowAutoRedirect = [bool]$FollowRedirect
    $req.KeepAlive = $false
    $req.ServicePoint.Expect100Continue = $false
    if ($Referer) { $req.Referer = $Referer }
    # 浏览器会带上门户页下发的 Cookie（PHPSESSID 等），这里尽量对齐，避免 AC 判「非本会话」
    $req.CookieContainer = New-Object System.Net.CookieContainer
    if ($Cookie) {
        $uri = [Uri]$Url
        foreach ($pair in ($Cookie -split ';\s*')) {
            if (-not $pair) { continue }
            $idx = $pair.IndexOf('=')
            if ($idx -le 0) { continue }
            try {
                $req.CookieContainer.Add((New-Object System.Net.Cookie($pair.Substring(0, $idx).Trim(), $pair.Substring($idx + 1).Trim(), '/', $uri.Host)))
            } catch { }
        }
    }

    if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $req.ContentType = 'application/x-www-form-urlencoded'
        $req.ContentLength = $bytes.Length
        $stream = $req.GetRequestStream()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    }

    try {
        $resp = $req.GetResponse()
    } catch [System.Net.WebException] {
        if ($null -ne $_.Exception.Response) {
            $resp = $_.Exception.Response
        } else {
            $detail = $_.Exception.Message
            if ($_.Exception.InnerException) { $detail = $_.Exception.InnerException.Message }
            throw ('无法连接 {0}（{1}：{2}）' -f $Url, $_.Exception.Status, $detail)
        }
    }

    try {
        $statusCode = [int]$resp.StatusCode
        $statusDescription = $resp.StatusDescription
        $contentType = $resp.ContentType
        $headerLines = New-Object System.Collections.Generic.List[string]
        foreach ($name in $resp.Headers.AllKeys) {
            $headerLines.Add(('{0}: {1}' -f $name, $resp.Headers[$name]))
        }
        $location = $resp.Headers['Location']
        $setCookie = @()
        foreach ($sc in $resp.Headers.GetValues('Set-Cookie')) {
            if (-not $sc) { continue }
            $first = ($sc -split ';')[0]
            if ($first) { $setCookie += $first.Trim() }
        }
        $ms = New-Object System.IO.MemoryStream
        try {
            $resp.GetResponseStream().CopyTo($ms)
            $raw = $ms.ToArray()
        } finally { $ms.Dispose() }
        $text = Convert-BytesToText -Bytes $raw -ContentType $contentType
        [pscustomobject]@{
            StatusCode        = $statusCode
            StatusDescription = $statusDescription
            HeadersText       = ($headerLines -join "`r`n")
            Location          = $location
            Cookies           = ($setCookie -join '; ')
            ContentType       = $contentType
            Content           = $text
            BodyBytes         = $raw
            Length            = $raw.Length
        }
    } finally {
        $resp.Dispose()
    }
}

function Get-PortalPage {
    param([string]$BaseUrl, [int]$TimeoutSec = 5, [switch]$NoFollow, [string]$Cookie = '')
    $url = $BaseUrl.TrimEnd('/') + '/'
    if ($NoFollow) {
        Invoke-Http -Url $url -TimeoutSec $TimeoutSec -Cookie $Cookie
    } else {
        Invoke-Http -Url $url -TimeoutSec $TimeoutSec -FollowRedirect -Cookie $Cookie
    }
}

function Get-PortalUid([string]$Html) {
    $m = [regex]::Match($Html, "uid\s*=\s*'([^']*)'")
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
}

function Get-PortalTitle([string]$Html) {
    $m = [regex]::Match($Html, '(?is)<title[^>]*>(.*?)</title>')
    if ($m.Success) { return ($m.Groups[1].Value -replace '\s+', ' ').Trim() }
    return ''
}

function Get-PortalIp([string]$Html) {
    $m = [regex]::Match($Html, 'v46ip\s*=\s*[''"]([^''"]*)')
    if ($m.Success) {
        $v = $m.Groups[1].Value.Trim()
        if ($v) { return $v }
    }
    $m = [regex]::Match($Html, 'v4ip\s*=\s*[''"]([^''"]*)')
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
}

function Test-PortalOnline {
    param([string]$Title, [int]$Length, [int]$Baseline)
    if ($Title -match '注销') { return $true }
    if ($Title -match '登录') { return $false }
    return ($Length -ne $Baseline)
}

function Get-PortalCarrierInfo {
    param([byte[]]$Bytes, [string]$ContentType)
    if (-not $Bytes -or $Bytes.Length -eq 0) { return $null }
    $text = Convert-BytesToText -Bytes $Bytes -ContentType $ContentType
    $m = [regex]::Match($text, "carrier\s*=\s*'(\{.*?\})'\s*;", [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $m.Success) { return $null }
    try { $obj = $m.Groups[1].Value | ConvertFrom-Json } catch { return $null }
    if (-not $obj.yys -or -not $obj.yys.data) { return $null }
    $items = @()
    foreach ($it in $obj.yys.data) {
        $items += [pscustomobject]@{
            Id     = [string]$it.id
            Name   = [string]$it.name
            Suffix = [string]$it.suffix
        }
    }
    if (-not $items.Count) { return $null }
    [pscustomobject]@{ Items = $items; DefaultId = [string]$obj.yys.defaultID }
}

function Normalize-Suffix([string]$Suffix) {
    $s = "$Suffix".Trim()
    if ($s -match '^(none|no|empty|无|无后缀|-|0)$') { return '' }
    if (-not $s) { return '' }
    if ($s.StartsWith('@')) { return $s }
    return ('@' + $s)
}

function Resolve-OperatorSuffix {
    param($Cfg, $CarrierInfo, [string]$Override, [switch]$UsePortal)
    $key = [string]$Cfg.operator
    if (-not $script:Operators.ContainsKey($key)) { $key = 'campus' }
    $builtin = $script:Operators[$key].Suffix

    # 1) 命令行 -Suffix 最高优先级（允许 '' = 无后缀）
    if ($PSBoundParameters.ContainsKey('Override')) {
        return [pscustomobject]@{
            Suffix      = (Normalize-Suffix $Override)
            Source      = '命令行 -Suffix'
            CarrierName = $script:Operators[$key].Label
        }
    }

    # 2) 显式要求按门户页面推导（关键词精确匹配，避免 '校园' 命中「校园用户」）
    if ($UsePortal -and $null -ne $CarrierInfo) {
        $exact = @{ campus = '校园其他'; telecom = '校园电信'; unicom = '校园联通'; cmcc = '校园移动' }
        if ($exact.ContainsKey($key)) {
            foreach ($it in $CarrierInfo.Items) {
                if ($it.Name -eq $exact[$key]) {
                    return [pscustomobject]@{ Suffix = [string]$it.Suffix; Source = '门户页面'; CarrierName = $it.Name }
                }
            }
        }
        return [pscustomobject]@{
            Suffix      = $builtin
            Source      = '内置（门户未列出对应项）'
            CarrierName = $script:Operators[$key].Label
        }
    }

    # 3) 默认：内置后缀
    return [pscustomobject]@{
        Suffix      = $builtin
        Source      = '内置规则'
        CarrierName = $script:Operators[$key].Label
    }
}

function Get-SuffixCandidates {
    param($Cfg, [string]$Current)
    $list = New-Object System.Collections.Generic.List[string]
    $preferred = @('@telecom', '', '@xyw', '@dx', '@lt')
    if ($Current) { $list.Add($Current) }
    foreach ($s in $preferred) {
        if (-not $list.Contains($s)) { $list.Add($s) }
    }
    foreach ($k in $script:OperatorKeys) {
        $s = $script:Operators[$k].Suffix
        if (-not $list.Contains($s)) { $list.Add($s) }
    }
    return $list
}

function Get-PortalCarrierSummary($CarrierInfo) {
    if ($null -eq $CarrierInfo) { return '' }
    $parts = foreach ($it in $CarrierInfo.Items) { '{0}{1}' -f $it.Name, $it.Suffix }
    return ($parts -join ' / ')
}

function Resolve-LocationUrl {
    param([string]$Base, [string]$Loc)
    if (-not $Loc) { return '' }
    if ($Loc -match '^[a-zA-Z][a-zA-Z0-9+.\-]*://') { return $Loc }
    $b = [Uri]$Base
    if ($Loc.StartsWith('/')) { return ($b.GetLeftPart([UriPartial]::Authority) + $Loc) }
    return ([Uri]::new([Uri]($b.AbsoluteUri.TrimEnd('/') + '/'), $Loc)).AbsoluteUri
}

function Get-ReturnInfo {
    param([string]$Location)
    if (-not $Location) { return $null }
    $m = [regex]::Match($Location, '[?&]RetCode=([^&]*)')
    if (-not $m.Success) { return $null }
    $ret = [Uri]::UnescapeDataString($m.Groups[1].Value)
    $msg = ''
    $m2 = [regex]::Match($Location, '[?&]ErrorMsg=([^&]*)')
    if ($m2.Success) {
        $b64 = [Uri]::UnescapeDataString($m2.Groups[1].Value)
        try { $msg = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) } catch { $msg = '' }
    }
    [pscustomobject]@{ RetCode = $ret; ErrorMsg = $msg }
}

function Get-ReturnHint([string]$RetCode) {
    if (-not $RetCode) { return '' }
    if ($RetCode -match '(?i)authentication\s*fail') { return '运营商拒绝了认证：账号的服务类型和这个账号的实际类型不一致' }
    if ($RetCode -match 'code\[0?02\]') { return '账号欠费或已停机' }
    if ($RetCode -match 'code\[0?03\]') { return '同时在线的设备数已达上限' }
    if ($RetCode -match 'code\[0?04\]') { return '密码不正确' }
    if ($RetCode -match 'code\[0?05\]|code\[0?06\]') { return '账号绑定了端口或客户端，需要先解绑' }
    if ($RetCode -match 'code\[041\]') { return '账号状态异常（常见于欠费或停机）' }
    if ($RetCode -match 'code\[052\]') { return '密码不正确，或服务类型选错了' }
    if ($RetCode -match '(?i)timeout') { return '运营商认证超时' }
    if ($RetCode -match 'code\[062\]') { return '账号已经在别的地方登录了' }
    if ($RetCode -match '(?i)ldap|passwd|password|密码') { return '学号或密码不正确' }
    return '服务器没有接受这次认证'
}

function Get-ReturnAdvice([string]$RetCode) {
    if (-not $RetCode) { return '运行「收集诊断数据.bat」，把生成的目录发给我们。' }
    if ($RetCode -match '(?i)authentication\s*fail|code\[052\]') { return '运行「试探服务类型.bat」，它会自动试出能通过的那一种。' }
    if ($RetCode -match 'code\[0?02\]|code\[041\]') { return '确认这个账号是否欠费或停机，处理后再试。' }
    if ($RetCode -match 'code\[0?03\]') { return '先在手机或其他电脑上退出登录，再试一次。' }
    if ($RetCode -match 'code\[0?04\]|(?i)ldap|passwd|password|密码') { return '运行「设置账号.bat」，重新输入学号和密码。' }
    if ($RetCode -match 'code\[0?05\]|code\[0?06\]') { return '到学校自助服务平台解除端口或客户端绑定后再试。' }
    if ($RetCode -match 'code\[062\]') { return '先在别的设备退出登录，或者等旧会话超时后再试。' }
    if ($RetCode -match '(?i)timeout') { return '稍等一会儿再试，同时确认账号没有欠费。' }
    return '运行「收集诊断数据.bat」，把生成的目录发给我们。'
}

function Test-Internet {
    try {
        $r = Invoke-Http -Url 'http://connect.rom.miui.com/generate_204' -TimeoutSec 4
        return ($r.StatusCode -eq 204)
    } catch {
        return $false
    }
}

function Get-Ssid {
    try {
        foreach ($line in (& netsh wlan show interfaces 2>$null)) {
            if ($line -match '^\s*SSID\s*:\s*(.+?)\s*$') { return $Matches[1] }
        }
    } catch { }
    return ''
}

function Get-PortalMac([string]$Html) {
    $m = [regex]::Match($Html, "olmac\s*=\s*'([0-9a-fA-F]{12})'")
    if (-not $m.Success) { return '' }
    return ($m.Groups[1].Value.ToLowerInvariant() -replace '^(.{2})(.{2})(.{2})(.{2})(.{2})(.{2})$', '$1-$2-$3-$4-$5-$6')
}

# 枚举网卡有 100 ms 以上的固定开销，所以只在确有必要时才做；
# 登录脚本会优先用「去门户的路由出口地址」拿到本机 IP，再把 MAC 结果缓存进配置。
function Test-CampusAdapter($Nic) {
    if ($Nic.OperationalStatus -ne 'Up') { return $false }
    if ($Nic.NetworkInterfaceType -notin @('Wireless80211', 'Ethernet')) { return $false }
    if ($Nic.Name -match '(?i)vEthernet|WSL|Hyper-V|VMware|VirtualBox|Loopback|Bluetooth|TAP|VPN|Tailscale|ZeroTier|Npcap|内核调试') { return $false }
    foreach ($gw in $Nic.GetIPProperties().GatewayAddresses) {
        if ($gw.Address -and $gw.Address.ToString() -ne '0.0.0.0') { return $true }
    }
    return $false
}

function Get-NicIpv4($Nic) {
    foreach ($ua in $Nic.GetIPProperties().UnicastAddresses) {
        if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
        $a = $ua.Address.ToString()
        if ($a -match '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)') { return $a }
    }
    return ''
}

function Format-MacHex([string]$Hex) {
    if (-not $Hex -or $Hex.Length -ne 12) { return '' }
    return ($Hex.ToLowerInvariant() -replace '^(.{2})(.{2})(.{2})(.{2})(.{2})(.{2})$', '$1-$2-$3-$4-$5-$6')
}

# 本机发往门户时实际使用的源地址（不需要抓页面，也不依赖网卡枚举）
function Get-RouteLocalIp {
    param([string]$HostName, [int]$Port = 80)
    if (-not $HostName) { return '' }
    $addr = $null
    if (-not [System.Net.IPAddress]::TryParse($HostName, [ref]$addr)) {
        try {
            $addr = @([System.Net.Dns]::GetHostAddresses($HostName)) |
                Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
                Select-Object -First 1
        } catch { return '' }
    }
    if (-not $addr) { return '' }
    $sock = $null
    try {
        $sock = New-Object System.Net.Sockets.Socket(
            [System.Net.Sockets.AddressFamily]::InterNetwork,
            [System.Net.Sockets.SocketType]::Dgram,
            [System.Net.Sockets.ProtocolType]::Udp)
        $sock.Connect((New-Object System.Net.IPEndPoint($addr, $Port)))
        $local = $sock.LocalEndPoint
        if ($local) { return ([System.Net.IPEndPoint]$local).Address.ToString() }
    } catch { } finally { if ($sock) { $sock.Dispose() } }
    return ''
}

# 一次枚举同时完成「按 IP 找 MAC」和「挑一块能上网的网卡」，避免重复枚举
function Resolve-LocalMac([string]$Ip) {
    $fallback = ''
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            $mac = Format-MacHex ($nic.GetPhysicalAddress().ToString())
            if (-not $mac) { continue }
            $nicIp = Get-NicIpv4 $nic
            if ($Ip -and $nicIp -and $nicIp -eq $Ip) { return $mac }
            if (-not $nicIp) { continue }
            if (-not (Test-CampusAdapter $nic)) { continue }
            if ($nic.NetworkInterfaceType -eq 'Wireless80211') { $fallback = $mac }
            elseif (-not $fallback) { $fallback = $mac }
        }
    } catch { }
    return $fallback
}

function Get-MacForIp([string]$Ip) {
    return (Resolve-LocalMac $Ip)
}

function Get-LocalMac {
    return (Resolve-LocalMac '')
}

function Get-LocalCampusIp {
    try {
        $eth = ''
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if (-not (Test-CampusAdapter $nic)) { continue }
            $a = Get-NicIpv4 $nic
            if (-not $a) { continue }
            if ($nic.NetworkInterfaceType -eq 'Wireless80211') { return $a }
            if (-not $eth) { $eth = $a }
        }
        return $eth
    } catch { }
    return ''
}

function Test-FreeAccess {
    param($Cfg, [string]$Ssid)
    $mode = "$($Cfg.freeAccess)".ToLowerInvariant()
    if ($mode -in @('always', 'true', '1')) { return $true }
    if ($mode -in @('never', 'false', '0')) { return $false }
    return ($Ssid -match '(?i)lib')
}

function Get-LoginUrl {
    param($Cfg, [string]$Ip, [string]$Mac = '00-00-00-00-00-00')
    $query = [ordered]@{
        c            = 'ACSetting'
        a            = 'Login'
        protocol     = 'http:'
        hostname     = $Cfg.portalHost
        port         = ''
        iTermType    = '1'
        wlanuserip   = $Ip
        wlanacip     = 'null'
        wlanacname   = 'null'
        mac          = $Mac
        ip           = $Ip
        redirect     = ''
        session      = ''
        enAdvert     = '0'
        queryACIP    = '0'
        loginMethod  = '1'
    }
    $parts = foreach ($k in $query.Keys) {
        '{0}={1}' -f [Uri]::EscapeDataString($k), [Uri]::EscapeDataString([string]$query[$k])
    }
    return ('http://{0}:{1}/eportal/?{2}' -f $Cfg.portalHost, $Cfg.portalPort, ($parts -join '&'))
}

function Get-LoginBody {
    param($Cfg, [string]$Username, [string]$Password, [bool]$FreeAccess, [string]$SuffixOverride)
    $suffix = ''
    if (-not $FreeAccess -and $Username -notmatch '@') {
        if ($PSBoundParameters.ContainsKey('SuffixOverride') -and $null -ne $SuffixOverride) {
            $suffix = $SuffixOverride
        } else {
            $suffix = $script:Operators[$Cfg.operator].Suffix
        }
    }
    $fields = [ordered]@{
        DDDDD         = (',0,' + $Username + $suffix)
        upass         = $Password
        R1            = '0'
        R2            = '0'
        R3            = '0'
        R6            = '0'
        para          = '00'
        '0MKKey'      = '123456'
        buttonClicked = ''
        redirect_url  = ''
        err_flag      = ''
        username      = ''
        password      = ''
        user          = ''
        cmd           = ''
        Login         = ''
    }
    $parts = foreach ($k in $fields.Keys) {
        '{0}={1}' -f [Uri]::EscapeDataString($k), [Uri]::EscapeDataString([string]$fields[$k])
    }
    return ($parts -join '&')
}

function Get-Snippet {
    param([string]$Text, [string]$Secret)
    $flat = ($Text -replace '\s+', ' ').Trim()
    if ($flat.Length -gt 120) { $flat = $flat.Substring(0, 120) }
    if ($Secret) { $flat = $flat.Replace($Secret, '***') }
    return $flat
}
