# Vps Panel —— Windows 采集端
# 只做一件事：每隔 N 秒把本机指标 POST 给面板。不监听任何端口，不接受任何指令。
# 配置在同目录的 agent-config.json（panel_url / token / interval）

$ErrorActionPreference = "SilentlyContinue"
$cfgPath = Join-Path $PSScriptRoot "agent-config.json"
$cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$panelUrl = ([string]$cfg.panel_url).TrimEnd("/")
$token = [string]$cfg.token
$interval = 60
if ($cfg.interval) { $interval = [int]$cfg.interval }

$pingTargets = @(
    @{ label = "电信"; ip = "202.102.134.68" },
    @{ label = "联通"; ip = "210.21.196.6" },
    @{ label = "移动"; ip = "211.136.192.6" }
)

function Get-FirstValue($scriptBlock) {
    $v = & $scriptBlock
    if ($null -eq $v) { return 0 }
    return $v
}

function Get-PingMs($ip) {
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $times = @()
        for ($i = 0; $i -lt 3; $i++) {
            $r = $ping.Send($ip, 2000)
            if ($r.Status -eq "Success") { $times += [double]$r.RoundtripTime }
        }
        if ($times.Count -gt 0) {
            return [math]::Round(($times | Measure-Object -Average).Average, 1)
        }
    } catch { }
    return $null
}

while ($true) {
    try {
        $cpuName  = [string](Get-FirstValue { Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty Name })
        $cores    = [int](Get-FirstValue { Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty NumberOfCores })
        $loadPct  = [double](Get-FirstValue { Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty LoadPercentage })
        $memTotalKB = [long](Get-FirstValue { Get-CimInstance Win32_OperatingSystem | Select-Object -ExpandProperty TotalVisibleMemorySize })
        $memFreeKB  = [long](Get-FirstValue { Get-CimInstance Win32_OperatingSystem | Select-Object -ExpandProperty FreePhysicalMemory })
        $bootTime   = Get-FirstValue { Get-CimInstance Win32_OperatingSystem | Select-Object -ExpandProperty LastBootUpTime }
        $diskSize   = [long](Get-FirstValue { Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" | Select-Object -ExpandProperty Size })
        $diskFree   = [long](Get-FirstValue { Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" | Select-Object -ExpandProperty FreeSpace })
        $rxBytes    = [long](Get-FirstValue { Get-NetAdapterStatistics | Sort-Object ReceivedBytes -Descending | Select-Object -First 1 -ExpandProperty ReceivedBytes })
        $txBytes    = [long](Get-FirstValue { Get-NetAdapterStatistics | Sort-Object SentBytes -Descending | Select-Object -First 1 -ExpandProperty SentBytes })

        $uptimeSec = 0
        if ($bootTime -is [datetime]) { $uptimeSec = [int]((Get-Date) - $bootTime).TotalSeconds }

        $tcpCount = 0
        try { $tcpCount = (Get-NetTCPConnection).Count } catch { $tcpCount = 0 }

        $queue = 0.0
        try {
            $sample = Get-Counter '\System\Processor Queue Length' -ErrorAction Stop
            $queue = [double]$sample.CounterSamples[0].CookedValue
        } catch { $queue = 0.0 }

        $pingArr = @()
        foreach ($t in $pingTargets) {
            $pingArr += @{ label = $t.label; ms = (Get-PingMs $t.ip) }
        }

        $osName = ""
        try {
            $cv = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
            $osName = ($cv.ProductName + " " + $cv.DisplayVersion).Trim()
        } catch { $osName = "" }

        $archName = ""
        switch ($env:PROCESSOR_ARCHITECTURE) {
            "AMD64" { $archName = "x86_64" }
            "ARM64" { $archName = "arm64" }
            "x86"   { $archName = "x86" }
            default { if ($env:PROCESSOR_ARCHITECTURE) { $archName = $env:PROCESSOR_ARCHITECTURE.ToLower() } }
        }

        $createdDate = ""
        try {
            if ($cv -and $cv.InstallDate) {
                $createdDate = [DateTimeOffset]::FromUnixTimeSeconds([long]$cv.InstallDate).UtcDateTime.ToString("yyyy-MM-dd")
            }
        } catch { $createdDate = "" }

        $body = @{
            cpu_model  = $cpuName.Trim()
            cores      = $cores
            cpu_pct    = $loadPct
            mem_used   = ($memTotalKB - $memFreeKB) * 1024
            mem_total  = $memTotalKB * 1024
            disk_used  = $diskSize - $diskFree
            disk_total = $diskSize
            rx_total   = $rxBytes
            tx_total   = $txBytes
            load1      = [math]::Round($queue, 2)
            tcp        = $tcpCount
            uptime_sec = $uptimeSec
            pings      = $pingArr
            os         = $osName
            arch       = $archName
            created    = $createdDate
        } | ConvertTo-Json -Depth 5 -Compress

        $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
        Invoke-RestMethod -Uri "$panelUrl/api/report" -Method Post `
            -Headers @{ "X-Token" = $token } `
            -ContentType "application/json; charset=utf-8" `
            -Body $bytes -TimeoutSec 10 | Out-Null
    } catch { }
    Start-Sleep -Seconds $interval
}
