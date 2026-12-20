<#
.SYNOPSIS
    MacKVM for Windows: use this PC as the screen, keyboard and mouse of your Mac.

.DESCRIPTION
    1. Finds the Mac on the USB-C / Thunderbolt / Ethernet cable by itself: it broadcasts a
       "MACKVM-DISCOVER" UDP packet and the Mac answers, so you never need its address.
    2. Relays the Mac through http://localhost:47878. Browsers trust localhost, which enables
       hardware video decoding (WebCodecs) and full keyboard capture without special flags,
       and the address never changes, so settings saved in the window are kept.
    3. Opens Microsoft Edge (or Chrome) as a separate app window on that address.

    Works with Windows PowerShell 5.1 (built into Windows 10/11) and PowerShell 7.

.PARAMETER Background
    Keep running (the installer starts it at login) and open the window by itself whenever
    the Mac appears on a cable.

.PARAMETER Mac
    Skip discovery and use this address, e.g. 169.254.10.20 or Mac-mini.local:7878.

.PARAMETER NoWindow
    Find the Mac and relay it, but do not open a browser window (for testing).

.PARAMETER DataDir
    Where the log, the remembered Mac address and the window's browser profile are kept.
    Default: %LOCALAPPDATA%\MacKVM.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File MacKVM.ps1
#>
param(
    [switch]$Background,
    [string]$Mac = '',
    [switch]$NoWindow,
    [int]$LocalPort = 47878,
    [int]$MacPort = 7878,
    [string]$DataDir = ''
)

$ErrorActionPreference = 'Stop'

if (-not $DataDir) { $DataDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'MacKVM' }
$ProfileDir = Join-Path $DataDir 'Edge'
$StateFile = Join-Path $DataDir 'last-mac.json'
$LogFile = Join-Path $DataDir 'launcher.log'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 1MB) {
    Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
}

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss.fff} {1}' -f (Get-Date), $Message
    try { Add-Content -LiteralPath $LogFile -Value $line } catch { }
    Write-Host $line
}

# ------------------------------------------------------------------ discovery

$script:Udp = New-Object System.Net.Sockets.UdpClient(0)
$script:Udp.EnableBroadcast = $true
$script:Probe = [Text.Encoding]::ASCII.GetBytes('MACKVM-DISCOVER 1')
$script:Target = $null

# 255.255.255.255 plus the directed broadcast of every IPv4 interface (a cable with
# self-assigned addresses is 169.254.255.255), and the last known addresses of the Mac.
function Get-ProbeAddresses {
    $list = New-Object System.Collections.Generic.List[string]
    $list.Add('255.255.255.255')
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne 'Up' -or $nic.NetworkInterfaceType -eq 'Loopback') { continue }
        foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
            if ($ua.Address.AddressFamily -ne 'InterNetwork') { continue }
            $mask = $null
            try { $mask = $ua.IPv4Mask } catch { }
            if ($null -eq $mask -or $mask.ToString() -eq '0.0.0.0') { continue }
            $a = $ua.Address.GetAddressBytes()
            $m = $mask.GetAddressBytes()
            $b = New-Object byte[] 4
            for ($i = 0; $i -lt 4; $i++) { $b[$i] = [byte]($a[$i] -bor (255 -bxor $m[$i])) }
            $list.Add((New-Object System.Net.IPAddress (, $b)).ToString())
        }
    }
    foreach ($hint in (Get-KnownAddresses)) { $list.Add($hint) }
    return @($list | Select-Object -Unique)
}

# The Mac's last address and Bonjour name, resolved quickly (a .local lookup can hang).
function Get-KnownAddresses {
    $names = @()
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $saved = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            if ($saved.Address) { $names += [string]$saved.Address }
            if ($saved.Host) { $names += [string]$saved.Host }
        } catch { }
    }
    $out = @()
    foreach ($name in $names) {
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($name, [ref]$ip)) { $out += $name; continue }
        try {
            $lookup = [System.Net.Dns]::GetHostAddressesAsync($name)
            if ($lookup.Wait(700)) {
                $out += @($lookup.Result | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.ToString() })
            }
        } catch { }
    }
    return $out
}

function Send-Probe {
    foreach ($address in (Get-ProbeAddresses)) {
        try { [void]$script:Udp.Send($script:Probe, $script:Probe.Length, $address, $MacPort) } catch { }
    }
}

function Read-Replies {
    $replies = @()
    while ($script:Udp.Available -gt 0) {
        try {
            $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any, 0)
            $bytes = $script:Udp.Receive([ref]$remote)
            $info = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
            if ($info.service -ne 'mackvm') { continue }
            $replies += [pscustomobject]@{
                Address = $remote.Address.ToString()
                Port = [int]$info.port
                Name = [string]$info.name
                Host = [string]$info.host
            }
        } catch { }
    }
    return $replies
}

# Prefer a direct cable (169.254.x.x) when the Mac answers on several networks.
function Select-Best($replies) {
    $direct = @($replies | Where-Object { $_.Address.StartsWith('169.254.') })
    if ($direct.Count -gt 0) { return $direct[0] }
    return $replies[0]
}

function Find-Mac([int]$TimeoutMs = 3000) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $nextSend = [DateTime]::MinValue
    while ([DateTime]::UtcNow -lt $deadline) {
        if ([DateTime]::UtcNow -ge $nextSend) {
            Send-Probe
            $nextSend = [DateTime]::UtcNow.AddMilliseconds(600)
        }
        $replies = @(Read-Replies)
        if ($replies.Count -gt 0) {
            Start-Sleep -Milliseconds 150  # let answers from other interfaces arrive
            $replies += @(Read-Replies)
            return (Select-Best $replies)
        }
        Start-Sleep -Milliseconds 40
    }
    return $null
}

function Set-Target($found) {
    $changed = ($null -eq $script:Target) -or ($script:Target.Address -ne $found.Address) -or ($script:Target.Port -ne $found.Port)
    $script:Target = $found
    if ($changed) {
        Write-Log ("Found {0} at {1}:{2}" -f $found.Name, $found.Address, $found.Port)
        try { $found | ConvertTo-Json | Set-Content -LiteralPath $StateFile } catch { }
    }
}

# ------------------------------------------------------------------ relay

$script:Pairs = New-Object System.Collections.ArrayList

function Connect-Mac($target) {
    if ($null -eq $target) { return $null }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connect = $client.ConnectAsync($target.Address, $target.Port)
        if ($connect.Wait(2000) -and $client.Connected) {
            $client.NoDelay = $true
            return $client
        }
    } catch { }
    $client.Close()
    return $null
}

# Shown in the window while the Mac cannot be reached; it reloads itself every 2 seconds.
$WaitingPage = @'
<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="refresh" content="2"><title>MacKVM</title></head>
<body style="margin:0;height:100vh;display:flex;align-items:center;justify-content:center;background:#0d0f12;color:#e8eaed;font:16px 'Segoe UI',system-ui,sans-serif">
<div style="text-align:center;max-width:32rem;line-height:1.5"><h1 style="font-weight:600;font-size:22px">Looking for your Mac&hellip;</h1>
<p style="color:#9aa1ab">Connect the USB-C cable and make sure MacKVM is running on the Mac. This window connects by itself as soon as the Mac answers.</p></div></body></html>
'@

function Send-WaitingPage($client) {
    try {
        $stream = $client.GetStream()
        $stream.ReadTimeout = 500
        $buffer = New-Object byte[] 4096
        try { [void]$stream.Read($buffer, 0, $buffer.Length) } catch { }
        $body = [Text.Encoding]::UTF8.GetBytes($WaitingPage)
        $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 503 Service Unavailable`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($body.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n")
        $stream.Write($head, 0, $head.Length)
        $stream.Write($body, 0, $body.Length)
        $stream.Flush()
    } catch { }
    $client.Close()
}

function Invoke-Relay($listener) {
    while ($listener.Pending()) {
        $client = $listener.AcceptTcpClient()
        $client.NoDelay = $true
        $mac = Connect-Mac $script:Target
        if ($null -eq $mac) {
            # The cable may have been re-plugged and the Mac got a new address.
            $found = Find-Mac 2500
            if ($found) { Set-Target $found; $mac = Connect-Mac $found }
        }
        if ($null -eq $mac) {
            Send-WaitingPage $client
            continue
        }
        $up = $client.GetStream()
        $down = $mac.GetStream()
        [void]$script:Pairs.Add([pscustomobject]@{
            Client = $client
            Mac = $mac
            Up = $up.CopyToAsync($down, 65536)
            Down = $down.CopyToAsync($up, 65536)
        })
    }
    for ($i = $script:Pairs.Count - 1; $i -ge 0; $i--) {
        $pair = $script:Pairs[$i]
        if ($pair.Up.IsCompleted -or $pair.Down.IsCompleted) {
            $pair.Client.Close()
            $pair.Mac.Close()
            $script:Pairs.RemoveAt($i)
        }
    }
}

# ------------------------------------------------------------------ window

function Find-Browser {
    $candidates = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    foreach ($path in $candidates) {
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
    }
    return $null
}

function Show-Message([string]$Text, [switch]$RetryCancel) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $buttons = 'OK'
        if ($RetryCancel) { $buttons = 'RetryCancel' }
        return [string][System.Windows.Forms.MessageBox]::Show($Text, 'MacKVM', $buttons, 'Information')
    } catch {
        Write-Log $Text
        return 'Cancel'
    }
}

# The window's browser processes carry our profile folder on their command line.
function Test-WindowOpen {
    try {
        foreach ($p in (Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'")) {
            if ($p.CommandLine -and $p.CommandLine.Contains($ProfileDir)) { return $true }
        }
    } catch { }
    return $false
}

function Open-Window {
    if ($NoWindow) { return }
    if (Test-WindowOpen) {
        try { [void](New-Object -ComObject WScript.Shell).AppActivate('MacKVM') } catch { }
        return
    }
    $browser = Find-Browser
    if (-not $browser) {
        [void](Show-Message 'MacKVM needs Microsoft Edge or Google Chrome.')
        return
    }
    $arguments = @(
        "--app=http://localhost:$LocalPort/",
        "--user-data-dir=`"$ProfileDir`"",
        '--autoplay-policy=no-user-gesture-required',
        '--no-first-run',
        '--no-default-browser-check',
        '--disable-extensions',
        '--disable-features=Translate'
    ) -join ' '
    Write-Log "Opening the MacKVM window"
    Start-Process -FilePath $browser -ArgumentList $arguments | Out-Null
}

# ------------------------------------------------------------------ main

if ($Mac) {
    $hostPart = $Mac -replace '^https?://', '' -replace '/.*$', ''
    $portPart = $MacPort
    if ($hostPart -match '^(.+):(\d+)$') { $hostPart = $Matches[1]; $portPart = [int]$Matches[2] }
    $script:Target = [pscustomobject]@{ Address = $hostPart.Trim('[', ']'); Port = $portPart; Name = $hostPart; Host = '' }
}

# One relay per user. If the port is taken, another MacKVM launcher is already running.
$listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, $LocalPort)
try {
    $listener.Start()
} catch {
    if ($Background) { Write-Log 'MacKVM is already running.'; exit 0 }
    Write-Log 'MacKVM is already running; showing its window.'
    Open-Window
    exit 0
}
Write-Log "MacKVM relay ready on http://localhost:$LocalPort/ ($(if ($Background) { 'background' } else { 'foreground' }))"

try {
    if ($Background) {
        # Probe every 3 s; open the window when the Mac appears (cable plugged in).
        $present = $false
        $lastSeen = [DateTime]::MinValue
        $nextProbe = [DateTime]::MinValue
        while ($true) {
            Invoke-Relay $listener
            $now = [DateTime]::UtcNow
            if ($now -ge $nextProbe) {
                Send-Probe
                $nextProbe = $now.AddSeconds(3)
            }
            $replies = @(Read-Replies)
            if ($replies.Count -gt 0) {
                Set-Target (Select-Best $replies)
                $lastSeen = $now
            }
            if ($script:Pairs.Count -gt 0) { $lastSeen = $now }
            $isPresent = ($now - $lastSeen).TotalSeconds -lt 8
            if ($isPresent -and -not $present) {
                $present = $true
                Write-Log 'Mac connected'
                Open-Window
            } elseif (-not $isPresent -and $present) {
                $present = $false
                Write-Log 'Mac disconnected'
            }
            Start-Sleep -Milliseconds 20
        }
    } else {
        while ($null -eq $script:Target) {
            $found = Find-Mac 4000
            if ($found) { Set-Target $found; break }
            $answer = Show-Message "MacKVM couldn't find your Mac.`n`nCheck that the USB-C cable is connected and that MacKVM is running on the Mac, then choose Retry." -RetryCancel
            if ($answer -ne 'Retry') { exit 1 }
        }
        Open-Window
        # Keep relaying until the window is closed (or forever with -NoWindow).
        $nextCheck = [DateTime]::UtcNow.AddSeconds(8)
        while ($true) {
            Invoke-Relay $listener
            if (-not $NoWindow -and [DateTime]::UtcNow -ge $nextCheck) {
                if ($script:Pairs.Count -eq 0 -and -not (Test-WindowOpen)) { Write-Log 'Window closed'; break }
                $nextCheck = [DateTime]::UtcNow.AddSeconds(2)
            }
            Start-Sleep -Milliseconds 20
        }
    }
} finally {
    foreach ($pair in $script:Pairs) { $pair.Client.Close(); $pair.Mac.Close() }
    $listener.Stop()
    $script:Udp.Close()
}
