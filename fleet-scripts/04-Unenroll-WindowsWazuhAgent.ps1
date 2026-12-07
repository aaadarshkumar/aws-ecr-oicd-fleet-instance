<#
.SYNOPSIS
    Fleet-friendly uninstall: removes the Wazuh agent and everything
    enroll-wazuh-windows.ps1 set up (cloudflared proxy tasks, wrapper
    scripts with the Access token, cloudflared binary, temp files).

.NOTES
    Designed to run non-interactively as SYSTEM from Fleet (Run script).
    Exit code 0 = everything removed, 1 = something is still present.
    Output is captured by Fleet and shown in the script result.

    This only cleans the endpoint. The agent entry stays on the Wazuh manager
    until you delete it there.
#>

$ErrorActionPreference = "Continue"

# ====================== SETTINGS ======================
$RemoveCloudflaredBinary = $true   # $false keeps C:\Program Files\cloudflared
# ======================================================

function Write-Step($m) { Write-Output "[*] $m" }

function Test-LocalPort([int]$Port) {
    # Quick check, 1 second timeout (Test-NetConnection can take much longer)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok  = $iar.AsyncWaitHandle.WaitOne(1000, $false) -and $client.Connected
        return $ok
    } catch { return $false }
    finally { $client.Close() }
}

# ---------- 1. Wazuh agent ----------
Write-Step "Removing Wazuh agent"

if (Get-Service -Name "WazuhSvc" -ErrorAction SilentlyContinue) {
    Stop-Service -Name "WazuhSvc" -Force -ErrorAction SilentlyContinue
}

$uninstallKeys = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)
$agent = Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
         Where-Object { $_.DisplayName -like "Wazuh Agent*" } |
         Select-Object -First 1

if ($agent -and $agent.PSChildName -match '^\{.*\}$') {
    $proc = Start-Process -FilePath "msiexec.exe" `
        -ArgumentList "/x", $agent.PSChildName, "/qn", "/norestart" -Wait -PassThru
    if ($proc.ExitCode -notin 0, 3010) {
        Write-Output "WARNING: msiexec returned exit code $($proc.ExitCode)"
    }
} else {
    Write-Output "No Wazuh Agent MSI entry found. Falling back to manual cleanup."
}

if (Get-Service -Name "WazuhSvc" -ErrorAction SilentlyContinue) {
    & sc.exe delete WazuhSvc | Out-Null
}

$agentDir = "${env:ProgramFiles(x86)}\ossec-agent"
if (Test-Path $agentDir) {
    Write-Step "Deleting $agentDir"
    Remove-Item -Path $agentDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------- 2. Cloudflared proxy tasks ----------
Write-Step "Removing cloudflared proxy scheduled tasks"

foreach ($taskName in "Wazuh-Cloudflared-1514", "Wazuh-Cloudflared-1515") {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Output "    removed $taskName"
    }
}

# Stop only the access-tcp proxies the enroll script started
Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match "access\s+tcp" -and $_.CommandLine -match "127\.0\.0\.1:(1514|1515)" } |
    ForEach-Object {
        Write-Output "    stopping cloudflared PID $($_.ProcessId)"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }

# ---------- 3. Cloudflared binary ----------
if ($RemoveCloudflaredBinary) {
    $cfDir = "$env:ProgramFiles\cloudflared"
    $otherCloudflared = Get-Process -Name "cloudflared" -ErrorAction SilentlyContinue
    $cfService = Get-Service -Name "Cloudflared" -ErrorAction SilentlyContinue

    if ($cfService -or $otherCloudflared) {
        Write-Output "A cloudflared service or process is still running, so the binary was kept."
    } elseif (Test-Path $cfDir) {
        Write-Step "Deleting $cfDir"
        Remove-Item -Path $cfDir -Recurse -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Step "Keeping cloudflared binary (RemoveCloudflaredBinary = false)"
}

# ---------- 4. Wrapper scripts (contain the Access service token) ----------
$proxyDir = "$env:ProgramData\WazuhProxy"
if (Test-Path $proxyDir) {
    Write-Step "Deleting $proxyDir"
    Remove-Item -Path $proxyDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------- 5. Temp files (SYSTEM temp when run from Fleet, plus the system temp) ----------
foreach ($t in @($env:TEMP, "$env:SystemRoot\Temp") | Select-Object -Unique) {
    $work = Join-Path $t "wazuh-enroll"
    if (Test-Path $work) {
        Write-Step "Deleting $work"
        Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- Verify ----------
Write-Output ""
Write-Step "Verification"
$checks = [ordered]@{
    "WazuhSvc service gone"        = -not (Get-Service -Name "WazuhSvc" -ErrorAction SilentlyContinue)
    "ossec-agent folder gone"      = -not (Test-Path $agentDir)
    "Proxy tasks gone"             = -not (Get-ScheduledTask -TaskName "Wazuh-Cloudflared-*" -ErrorAction SilentlyContinue)
    "Proxy wrapper folder gone"    = -not (Test-Path $proxyDir)
    "Port 1514 proxy not running"  = -not (Test-LocalPort 1514)
    "Port 1515 proxy not running"  = -not (Test-LocalPort 1515)
}

$failed = 0
foreach ($k in $checks.Keys) {
    if ($checks[$k]) { Write-Output ("  [OK]   {0}" -f $k) }
    else             { Write-Output ("  [FAIL] {0}" -f $k); $failed++ }
}

Write-Output ""
if ($failed -eq 0) {
    Write-Output "Done. Remember to remove this agent from the Wazuh manager as well."
    exit 0
} else {
    Write-Output "$failed check(s) failed. A reboot may be needed to release locked files."
    exit 1
}
