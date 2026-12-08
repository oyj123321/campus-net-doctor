#Requires -Version 5.1
<#
.SYNOPSIS
    诊断校园网 / 公司网环境下代理（Clash、mihomo、v2ray 等）连不上的真实原因。

.DESCRIPTION
    把「节点能连、代理却 502」这类问题拆成 7 个可判定的检查项，逐项给出结论，
    最后输出一条可以直接执行的修复建议。

    检查项：
      1. 系统代理配置
      2. 代理端口监听状态
      3. 经代理访问目标站点的状态码（401 / 403 / 502 / 000）
      4. DoH（HTTPS 上的 DNS）端点可达性
      5. 普通 UDP DNS 对照
      6. 直连对照（判断是否只是地区封锁）
      7. 代理出口 IP 归属

.PARAMETER ProxyPort
    本地代理端口。不填则自动从系统代理设置读取，读不到再扫描常见端口。

.PARAMETER Target
    用来测试的目标域名，默认 api.openai.com。

.PARAMETER NodeDomain
    代理节点域名（可选）。填了会额外检查该域名能否被系统 DNS 解析。

.PARAMETER Timeout
    单项检查超时秒数，默认 8。

.PARAMETER Json
    以 JSON 输出结果，不打印彩色报告。便于在 CI 或其他脚本里调用。

.EXAMPLE
    .\campus-net-doctor.ps1

.EXAMPLE
    .\campus-net-doctor.ps1 -ProxyPort 7890 -Target chatgpt.com

.EXAMPLE
    .\campus-net-doctor.ps1 -NodeDomain hka.example.com

.EXAMPLE
    $r = .\campus-net-doctor.ps1 -Json | ConvertFrom-Json
    if ($r.verdict.code -ne 'ok') { Write-Warning $r.verdict.title }
#>
[CmdletBinding()]
param(
    [int]$ProxyPort = 0,
    [string]$Target = 'api.openai.com',
    [string]$NodeDomain = '',
    [int]$Timeout = 8,
    [switch]$Json
)

$ErrorActionPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$script:Quiet  = [bool]$Json
$script:Issues = New-Object System.Collections.ArrayList
$script:Notes  = New-Object System.Collections.ArrayList

# ------------------------------------------------------------------ 输出
function Write-Head([string]$t) {
    if ($script:Quiet) { return }
    Write-Host ''
    Write-Host "--- $t " -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * [Math]::Max(0, 56 - $t.Length)) -ForegroundColor DarkGray
}
function Write-Pass([string]$m) {
    if ($script:Quiet) { return }
    Write-Host '  [OK]   ' -ForegroundColor Green -NoNewline; Write-Host $m
}
function Write-Fail([string]$m) {
    if ($script:Quiet) { return }
    Write-Host '  [FAIL] ' -ForegroundColor Red -NoNewline; Write-Host $m
}
function Write-Warn([string]$m) {
    if ($script:Quiet) { return }
    Write-Host '  [WARN] ' -ForegroundColor Yellow -NoNewline; Write-Host $m
}
function Write-Row([string]$k, [string]$v) {
    if ($script:Quiet) { return }
    Write-Host ('  {0,-20}' -f $k) -ForegroundColor DarkGray -NoNewline
    Write-Host $v
}

# ------------------------------------------------------------------ 工具
function Resolve-CurlPath {
    $c = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $c = Get-Command curl -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

$script:Curl = Resolve-CurlPath
if (-not $script:Curl) {
    Write-Host '缺少 curl，无法继续。Windows 10 1803 及以上自带 curl.exe。' -ForegroundColor Red
    exit 2
}

function Invoke-Status {
    <# 返回状态码与耗时。不取响应体。 #>
    param([string[]]$CurlArgs, [int]$MaxTime = $Timeout)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $raw = & $script:Curl @CurlArgs '--ssl-no-revoke' '--max-time' $MaxTime '-s' '-o' 'NUL' '-w' '%{http_code}' 2>$null
    $sw.Stop()
    $code = ($raw | Out-String).Trim()
    if ($code -notmatch '^[0-9]{3}$') { $code = '000' }
    return [pscustomobject]@{ Code = $code; Time = $sw.Elapsed.TotalSeconds }
}

function Invoke-Text {
    <# 返回响应体文本。 #>
    param([string[]]$CurlArgs, [int]$MaxTime = $Timeout)
    $raw = & $script:Curl @CurlArgs '--ssl-no-revoke' '--max-time' $MaxTime '-s' 2>$null
    return (($raw | Out-String).Trim())
}

function Get-SystemProxy {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $null }
    return [pscustomobject]@{
        Enabled = [bool]$p.ProxyEnable
        Server  = [string]$p.ProxyServer
    }
}

function Get-PortFromProxyString([string]$s) {
    if (-not $s) { return 0 }
    if ($s -match '=([0-9.]+):([0-9]+)') { return [int]$Matches[2] }
    if ($s -match ':([0-9]+)$')            { return [int]$Matches[1] }
    return 0
}

function Test-PortListening([int]$Port) {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    return [bool]$c
}

# ------------------------------------------------------------------ 开始
if (-not $script:Quiet) {
    Write-Host ''
    Write-Host '  Campus Net Doctor' -ForegroundColor White
    Write-Host '  代理连不上？先分清是哪一环断的。' -ForegroundColor DarkGray
    Write-Host ('  ' + ('=' * 58)) -ForegroundColor DarkGray
}

$report = [ordered]@{
    tool       = 'campus-net-doctor'
    version    = '1.0.0'
    target     = $Target
    checkedAt  = (Get-Date).ToString('o')
    systemProxy = $null
    proxyPort  = $ProxyPort
    listening  = $false
    viaProxy   = $null
    doh        = @()
    udpDns     = @()
    direct     = $null
    exitIp     = $null
    nodeDomain = $null
    notes      = @()
    issues     = @()
    verdict    = $null
}

# ---- 1
Write-Head '1/7  系统代理配置'
$sys = Get-SystemProxy
if ($null -eq $sys) {
    Write-Warn '读不到系统代理设置'
} elseif (-not $sys.Enabled) {
    Write-Warn '系统代理未启用 —— 走系统代理的程序会直连'
    [void]$script:Notes.Add('系统代理关闭：Electron 类应用（VSCode / Codex Desktop 等）会走直连')
} else {
    Write-Pass "系统代理已启用：$($sys.Server)"
}
if ($ProxyPort -eq 0 -and $null -ne $sys) { $ProxyPort = Get-PortFromProxyString $sys.Server }

if ($ProxyPort -eq 0) {
    foreach ($p in 7890, 7891, 26800, 7990, 1080, 10808, 2080) {
        if (Test-PortListening $p) { $ProxyPort = $p; break }
    }
}
Write-Row '使用端口' "$ProxyPort"
$report.systemProxy = $sys
$report.proxyPort   = $ProxyPort

# ---- 2
Write-Head '2/7  代理端口监听'
$listening = $false
if ($ProxyPort -gt 0) { $listening = Test-PortListening $ProxyPort }
if ($listening) {
    $conn  = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen | Select-Object -First 1
    $pname = (Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue).ProcessName
    Write-Pass "端口 $ProxyPort 正在监听（进程：$pname）"
} else {
    Write-Fail "端口 $ProxyPort 没有监听 —— 客户端没真正启动，或服务 / 内核没起来"
    [void]$script:Issues.Add("端口 $ProxyPort 未监听")
}
$report.listening = $listening

# ---- 3
Write-Head "3/7  经代理访问 $Target"
$viaProxy = $null
if ($listening) {
    $viaProxy = Invoke-Status -CurlArgs @('-x', "http://127.0.0.1:$ProxyPort", "https://$Target/v1/models")
    Write-Row '状态码' $viaProxy.Code
    Write-Row '耗时'   ("{0:N2}s" -f $viaProxy.Time)
    if ($viaProxy.Code -eq '401') {
        Write-Pass '代理链路正常（401 只是没带 API key）'
    } elseif ($viaProxy.Code -eq '403') {
        Write-Warn '403：可能走了直连被地区封锁，或出口不被目标接受'
        [void]$script:Issues.Add('经代理仍返回 403')
    } elseif ($viaProxy.Code -eq '502') {
        Write-Fail '502 Bad Gateway —— 本地代理活着，但上游节点拒绝 / 不可达'
        [void]$script:Issues.Add('502：上游节点不可达')
    } elseif ($viaProxy.Code -eq '000') {
        Write-Fail '连不上代理端口（超时或被重置）'
        [void]$script:Issues.Add('代理端口无响应')
    } else {
        Write-Warn "返回 $($viaProxy.Code)"
    }
} else {
    Write-Fail '跳过（端口未监听）'
}
$report.viaProxy = $viaProxy

# ---- 4
Write-Head '4/7  DoH 端点可达性（HTTPS 上的 DNS）'
$dohTargets = @(
    @{ Name = 'doh.pub';        Url = 'https://doh.pub/dns-query?name=example.com&type=A' },
    @{ Name = 'dns.alidns.com'; Url = 'https://dns.alidns.com/resolve?name=example.com&type=1' },
    @{ Name = '1.1.1.1';        Url = 'https://1.1.1.1/dns-query?name=example.com&type=A' }
)
$dohOk = 0
$dohFail = 0
$dohResults = @()
foreach ($d in $dohTargets) {
    $r = Invoke-Status -CurlArgs @('-H', 'accept: application/dns-json', $d.Url) -MaxTime 5
    $dohResults += [pscustomobject]@{ name = $d.Name; code = $r.Code; time = [math]::Round($r.Time, 3) }
    if ($r.Code -eq '200') {
        Write-Pass ("{0,-16} {1}  {2:N2}s" -f $d.Name, $r.Code, $r.Time)
        $dohOk++
    } else {
        Write-Fail ("{0,-16} {1}  超时 / 失败" -f $d.Name, $r.Code)
        $dohFail++
    }
}
$report.doh = $dohResults

# ---- 5
Write-Head '5/7  普通 UDP DNS 对照'
$udpTargets = @('223.5.5.5', '119.29.29.29', '114.114.114.114')
$udpOk = 0
$udpBest = ''
$udpBestMs = 99999
$udpResults = @()
foreach ($s in $udpTargets) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    try {
        $null = Resolve-DnsName -Name 'example.com' -Server $s -Type A -QuickTimeout -ErrorAction Stop
        $ok = $true
    } catch {
        $ok = $false
    }
    $sw.Stop()
    $ms = [int]$sw.ElapsedMilliseconds
    $udpResults += [pscustomobject]@{ server = $s; ok = $ok; ms = $ms }
    if ($ok) {
        Write-Pass ("{0,-16} {1,5} ms" -f $s, $ms)
        $udpOk++
        if ($ms -lt $udpBestMs) { $udpBestMs = $ms; $udpBest = $s }
    } else {
        Write-Fail ("{0,-16} 无响应" -f $s)
    }
}
$report.udpDns = $udpResults

# ---- 6
Write-Head "6/7  直连对照（不走代理访问 $Target）"
$direct = Invoke-Status -CurlArgs @('--noproxy', '*', "https://$Target/v1/models")
Write-Row '状态码' $direct.Code
Write-Row '耗时'   ("{0:N2}s" -f $direct.Time)
$regionBlocked = $false
if ($direct.Code -eq '401') {
    Write-Pass '直连可用 —— 其实不需要代理'
} elseif ($direct.Code -eq '403') {
    Write-Warn '直连 403（地区封锁）—— 必须走代理'
    $regionBlocked = $true
} else {
    Write-Warn "直连返回 $($direct.Code)"
}
$report.direct = $direct

# ---- 7
Write-Head '7/7  代理出口 IP'
if ($listening) {
    $body = Invoke-Text -CurlArgs @('-x', "http://127.0.0.1:$ProxyPort", 'https://ipinfo.io/json')
    if ($body) {
        try {
            $j = $body | ConvertFrom-Json
            $report.exitIp = [pscustomobject]@{
                ip = $j.ip; country = $j.country; region = $j.region; org = $j.org
            }
            Write-Row '出口 IP' $j.ip
            Write-Row '归属'    ("{0} / {1} / {2}" -f $j.country, $j.region, $j.org)
            if ($j.country -eq 'CN') {
                Write-Warn '出口仍在中国大陆 —— 代理没生效，或节点是国内中转'
                [void]$script:Issues.Add('出口 IP 在中国大陆')
            }
        } catch {
            Write-Warn '返回内容无法解析'
        }
    } else {
        Write-Fail '取不到出口 IP'
    }
} else {
        Write-Fail '跳过（端口未监听）'
}

# ---- 可选
if ($NodeDomain) {
    Write-Head '附加  节点域名解析'
    $ip = ''
    try {
        $rec = Resolve-DnsName -Name $NodeDomain -Type A -QuickTimeout -ErrorAction Stop |
               Where-Object { $_.IPAddress } | Select-Object -First 1
        $ip = $rec.IPAddress
    } catch {}
    if ($ip) {
        Write-Pass "$NodeDomain -> $ip"
    } else {
        Write-Fail "系统 DNS 解析不出 $NodeDomain"
        [void]$script:Issues.Add('节点域名解析失败')
    }
    $report.nodeDomain = [pscustomobject]@{ domain = $NodeDomain; ip = $ip }
}

# ------------------------------------------------------------------ 结论
if (-not $script:Quiet) {
    Write-Host ''
    Write-Host ('  ' + ('=' * 58)) -ForegroundColor DarkGray
    Write-Host '  结论' -ForegroundColor White
    Write-Host ''
}

$title = ''
$why   = ''
$fix   = @()

if ($null -ne $viaProxy -and $viaProxy.Code -eq '401') {
    $title = '链路正常'
    $why   = '代理工作正常，目标站点可达（401 只是请求没带认证信息）。'
    $fix   = @('无需处理。若某个应用仍失败，重启该应用让它重新读取系统代理。')
    if ($dohFail -eq 3) {
        [void]$script:Notes.Add('DoH 目前仍被阻断。现在能通是因为客户端已改用 UDP DNS；若重置客户端配置或重新导入订阅，可能再次失败。')
    }
}
elseif (-not $listening) {
    $title = '代理客户端没有真正启动'
    $why   = "本地端口 $ProxyPort 没有监听，所有走系统代理的程序都会卡住或超时。"
    $fix   = @(
        '确认客户端已登录，并点了「连接」',
        'Windows 上以管理员身份运行（多数客户端要装服务 / 驱动）',
        '留意客户端是否提示「服务未安装」'
    )
}
elseif ($null -ne $viaProxy -and $viaProxy.Code -eq '000') {
    $title = '端口在监听，但隧道没建立'
    $why   = '本地端口能连上，请求却发不出去。客户端通常处于「程序开着、但没连接节点」的状态。'
    $fix   = @(
        '在客户端里点「连接」按钮（光打开程序不会自动连）',
        '确认顶部已选中一个节点',
        '若点了连接仍无反应，检查客户端是否提示服务未安装 / 需要管理员权限'
    )
}
elseif ($dohFail -eq 3 -and $udpOk -ge 1) {
    $title = 'DoH 被阻断 —— 这就是根因'
    $why   = "三个 DoH 端点全部不可达，但普通 UDP DNS（$udpBest）正常。`n" +
             "  如果客户端的 proxy-server-nameserver 用的是 DoH，它连节点域名都解析不出来。`n" +
             "  典型表现：节点能 ping 通、TLS 能握手，但每个请求卡满超时后返回 502。"
    $fix   = @(
        "把客户端的 proxy-server-nameserver 从 DoH 改成 UDP：$udpBest",
        "nameserver 也一并换成 $udpBest",
        'fallback 里若写了 tls://8.8.4.4（853 端口），一并删掉',
        'Clash 系客户端在「覆写 / Override → Override Dns」里改，订阅更新不会覆盖'
    )
}
elseif ($null -ne $viaProxy -and $viaProxy.Code -eq '502') {
    $title = '上游节点拒绝（502）'
    $why   = '本地代理在跑，但连不上节点。若 DNS 正常，多半是订阅到期 / 流量用完 / 节点失效。'
    $fix   = @(
        '登录机场面板确认订阅状态与剩余流量',
        '在客户端里做一次延迟测试，全部超时说明节点不可用',
        '换一个节点再试'
    )
}
elseif ($regionBlocked) {
    $title = '只是地区封锁'
    $why   = '直连返回 403，代理链路也不通。需要一条能出国的通道。'
    $fix   = @('先按上面的检查项修好代理，再回来复测')
}
else {
    $title = '未匹配到已知问题'
    $why   = '各项检查没有命中典型故障模式，请把完整输出贴到 issue 里。'
    $fix   = @('附上系统版本、客户端名称与版本、以及完整输出')
}

$verdictCode = 'unknown'
if ($title -eq '链路正常')                  { $verdictCode = 'ok' }
elseif ($title -eq '代理客户端没有真正启动') { $verdictCode = 'proxy_not_running' }
elseif ($title -like '端口在监听*')          { $verdictCode = 'tunnel_down' }
elseif ($title -like 'DoH*')                { $verdictCode = 'doh_blocked' }
elseif ($title -like '上游节点拒绝*')        { $verdictCode = 'upstream_502' }
elseif ($title -eq '只是地区封锁')           { $verdictCode = 'region_blocked' }

$report.notes   = @($script:Notes)
$report.issues  = @($script:Issues)
$report.verdict = [pscustomobject]@{
    code  = $verdictCode
    title = $title
    why   = $why
    fix   = @($fix)
}

if ($Json) {
    $report | ConvertTo-Json -Depth 6
    if ($verdictCode -eq 'ok') { exit 0 } else { exit 1 }
}

Write-Host "  >> $title" -ForegroundColor Yellow
Write-Host ''
Write-Host "  $why" -ForegroundColor Gray
Write-Host ''
Write-Host '  建议：' -ForegroundColor White
$i = 1
foreach ($f in $fix) {
    Write-Host "    $i. $f"
    $i++
}

if ($script:Notes.Count -gt 0) {
    Write-Host ''
    Write-Host '  其他观察：' -ForegroundColor DarkGray
    foreach ($n in $script:Notes) { Write-Host "    - $n" -ForegroundColor DarkGray }
}

Write-Host ''
if ($title -eq '链路正常') {
    Write-Host '  结果：正常' -ForegroundColor Green
    exit 0
} else {
    Write-Host "  结果：发现 $([Math]::Max(1, $script:Issues.Count)) 个问题" -ForegroundColor Red
    exit 1
}
