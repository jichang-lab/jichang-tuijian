<#
.SYNOPSIS
    本地代理节点晚高峰延迟、丢包率、出口 IP 归属与 AI/流媒体连通性一键体检脚本 (Windows PowerShell)

.DESCRIPTION
    由「千兆三网科学上网测速实验室」(https://jichang.ac/) 开源维护。
    支持自动探测本机 Clash Verge Rev / Mihomo Party / V2RayN / Sing-box 本地混合代理端口 (7897 / 7890 / 10808)，
    对 Google 204、Cloudflare Trace、GitHub API、ChatGPT、Claude、Netflix 与 YouTube 进行多轮真实 HTTP+TLS 握手延迟采样，
    辅助判断当前节点在晚高峰 (20:00-23:00) 是否存在隐性限流、高抖动或机房脏 IP 风控。

.PARAMETER ProxyUrl
    自定义本地 HTTP 代理地址，例如 "http://127.0.0.1:7897"。留空则自动探测常见客户端端口。

.PARAMETER Rounds
    每个目标端点的连续采样轮数，默认 3 轮取平均 RTT。

.EXAMPLE
    .\scripts\latency-check.ps1
    .\scripts\latency-check.ps1 -ProxyUrl "http://127.0.0.1:7897" -Rounds 5
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ProxyUrl = "",

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 10)]
    [int]$Rounds = 3,

    [Parameter(Mandatory = $false)]
    [ValidateRange(2, 20)]
    [int]$TimeoutSec = 6
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Find-LocalProxy {
    $candidatePorts = @(
        @{ Port = 7897; Client = "Clash Verge Rev / Mihomo Party" },
        @{ Port = 7890; Client = "Clash Classic / Mihomo" },
        @{ Port = 10809; Client = "V2RayN HTTP" },
        @{ Port = 10808; Client = "V2RayN Mixed" },
        @{ Port = 2080; Client = "Sing-box / NekoRay" }
    )
    foreach ($item in $candidatePorts) {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $tcp.BeginConnect("127.0.0.1", $item.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(250, $false) -and $tcp.Connected) {
                $tcp.Close()
                Write-Host "[+] 自动识别本地代理端口: 127.0.0.1:$($item.Port) ($($item.Client))" -ForegroundColor Green
                return "http://127.0.0.1:$($item.Port)"
            }
        } catch {
            # Ignore closed port
        } finally {
            $tcp.Close()
        }
    }
    return $null
}

Write-Host "========================================================================" -ForegroundColor Cyan
Write-Host "  千兆三网测速实验室 · 本地代理节点晚高峰连通性与 RTT 体检工具 v2026.12" -ForegroundColor Cyan
Write-Host "  实测榜单与排障手册: https://jichang.ac/" -ForegroundColor DarkCyan
Write-Host "========================================================================" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($ProxyUrl)) {
    $ProxyUrl = Find-LocalProxy
    if (-not $ProxyUrl) {
        Write-Host "[!] 未检测到常见本地代理端口 (7897/7890/10809/2080)，将按系统直连/TUN 模式进行探测。" -ForegroundColor Yellow
    }
} else {
    Write-Host "[+] 使用指定代理端点: $ProxyUrl" -ForegroundColor Green
}

# 1. 获取 Cloudflare Trace 出口 IP 与数据中心信息
Write-Host "`n[1/2] 正在检测当前出口 IP 与边缘 POP 节点..." -ForegroundColor White
try {
    $cfParams = @{
        Uri             = "https://cloudflare.com/cdn-cgi/trace"
        TimeoutSec      = $TimeoutSec
        UseBasicParsing = $true
        Headers         = @{ "User-Agent" = "JichangLab-LatencyCheck/2026.12" }
    }
    if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) {
        $cfParams["Proxy"] = $ProxyUrl
    }
    $traceResp = Invoke-WebRequest @cfParams
    $traceMap = @{}
    foreach ($line in ($traceResp.Content -split "`n")) {
        if ($line -match "^([^=]+)=(.*)$") {
            $traceMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
    Write-Host ("    出口地区 (loc) : {0} | 接入机房 (colo) : {1} | TLS 协议 : {2}" -f $traceMap["loc"], $traceMap["colo"], $traceMap["tls"]) -ForegroundColor Green
} catch {
    Write-Host ("    [警告] 无法连接 Cloudflare Trace: {0}" -f $_.Exception.Message) -ForegroundColor Red
}

# 2. 多目标真实 HTTPS 握手采样
$targets = @(
    @{ Name = "Google 204 基准连通";   Category = "核心基准"; Url = "https://www.gstatic.com/generate_204" },
    @{ Name = "GitHub API 开发加速";   Category = "开发工具"; Url = "https://api.github.com/zen" },
    @{ Name = "YouTube 4K/8K 首页";    Category = "流媒体  "; Url = "https://www.youtube.com/generate_204" },
    @{ Name = "Netflix 区域解锁探测";  Category = "流媒体  "; Url = "https://www.netflix.com/title/81280792" },
    @{ Name = "OpenAI ChatGPT 入口";   Category = "AI 科研 "; Url = "https://chatgpt.com/cdn-cgi/trace" },
    @{ Name = "Anthropic Claude 入口"; Category = "AI 科研 "; Url = "https://claude.ai/cdn-cgi/trace" }
)

Write-Host "`n[2/2] 正在执行 $Rounds 轮 HTTPS 真实握手延迟与状态码采样..." -ForegroundColor White
$report = @()

foreach ($t in $targets) {
    $samples = New-Object System.Collections.Generic.List[double]
    $lastCode = "TIMEOUT"
    $failCount = 0

    for ($i = 1; $i -le $Rounds; $i++) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $reqParams = @{
                Uri             = $t.Url
                Method          = "GET"
                TimeoutSec      = $TimeoutSec
                UseBasicParsing = $true
                Headers         = @{ "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/131.0.0.0" }
            }
            if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) {
                $reqParams["Proxy"] = $ProxyUrl
            }
            $resp = Invoke-WebRequest @reqParams
            $sw.Stop()
            $samples.Add([Math]::Round($sw.Elapsed.TotalMilliseconds, 1))
            $lastCode = [string]$resp.StatusCode
        } catch {
            $sw.Stop()
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $codeInt = [int]$_.Exception.Response.StatusCode
                $samples.Add([Math]::Round($sw.Elapsed.TotalMilliseconds, 1))
                $lastCode = "HTTP $codeInt"
            } else {
                $failCount++
            }
        }
    }

    if ($samples.Count -gt 0) {
        $avgMs = [Math]::Round(($samples | Measure-Object -Average).Average, 1)
        $maxMs = [Math]::Round(($samples | Measure-Object -Maximum).Maximum, 1)
        $minMs = [Math]::Round(($samples | Measure-Object -Minimum).Minimum, 1)
        $jitter = [Math]::Round(($maxMs - $minMs), 1)
        $lossPct = [Math]::Round(($failCount / $Rounds) * 100, 0)
        $grade = if ($lossPct -gt 0) { "波动丢包" } elseif ($avgMs -le 260) { "极速专线级" } elseif ($avgMs -le 550) { "良好可用" } else { "高延迟拥堵" }
    } else {
        $avgMs = -1
        $jitter = -1
        $lossPct = 100
        $grade = "连接超时/被阻断"
    }

    $report += [PSCustomObject]@{
        场景分类 = $t.Category
        测试目标 = $t.Name
        状态响应 = $lastCode
        平均延迟 = if ($avgMs -ge 0) { "$avgMs ms" } else { "N/A" }
        抖动差值 = if ($jitter -ge 0) { "$jitter ms" } else { "N/A" }
        丢包比例 = "$lossPct %"
        质量评级 = $grade
    }
}

$report | Format-Table -AutoSize

Write-Host "------------------------------------------------------------------------" -ForegroundColor DarkGray
Write-Host "诊断建议:" -ForegroundColor Yellow
Write-Host "  1. 若晚高峰丢包比例 > 0% 或 Google 204 平均延迟 > 500ms，说明公网中转超售限速，建议切换 IEPL 专线 (https://jichang.ac/go/fly?utm_source=github) 或大带宽中转 (https://jichang.ac/go/jdy?utm_source=github)。"
Write-Host "  2. 若 ChatGPT / Claude 返回 HTTP 403，说明当前节点为万人共享机房脏 IP，极易封号，请改用原生 ISP 洁净落地节点 (https://jichang.ac/go/hyy?utm_source=github)。"
Write-Host "  3. 2026 最新 62 家机场晚高峰实测红黑榜与严选 Top 3 指南: https://jichang.ac/jichang-tuijian/" -ForegroundColor Cyan
