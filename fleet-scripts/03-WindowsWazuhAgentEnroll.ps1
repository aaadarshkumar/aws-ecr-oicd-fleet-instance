# Installs the Wazuh agent on Windows and enrolls it through the Cloudflare Tunnel.
# Runs non-interactively as SYSTEM from Fleet. Exit 0 = agent connected, 1 = failed.
# Fleet replaces the FLEET_SECRET placeholders below with the stored secret values
# on the server before the script is sent to the host.

$ErrorActionPreference = "Stop"

# ====================== SETTINGS ======================
$WazuhVersion   = "4.14.6"
$AgentGroup     = "default"
$AgentName      = $env:COMPUTERNAME
$EventsHostname = "wazuh-agent.rubico.tech"    # tunnel hostname -> manager 1514
$EnrollHostname = "wazuh-enroll.rubico.tech"   # tunnel hostname -> manager 1515

$AccessClientId     = '$FLEET_SECRET_WAZUH_CF_CLIENT_ID'
$AccessClientSecret = '$FLEET_SECRET_WAZUH_CF_CLIENT_SECRET'
$RegPassword        = '$FLEET_SECRET_WAZUH_REGISTRATION_PASSWORD'
# ======================================================

function Write-Step($m) { Write-Output "[*] $m" }

try {
    # ---------- Skip if already installed ----------
    if (Get-Service -Name "WazuhSvc" -ErrorAction SilentlyContinue) {
        Write-Output "Wazuh agent is already installed. Nothing to do."
        exit 0
    }

    $work = Join-Path $env:TEMP "wazuh-enroll"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    # ---------- cloudflared ----------
    $cfDir = "$env:ProgramFiles\cloudflared"
    $cfExe = Join-Path $cfDir "cloudflared.exe"
    if (-not (Test-Path $cfExe)) {
        Write-Step "Downloading cloudflared"
        New-Item -ItemType Directory -Force -Path $cfDir | Out-Null
        Invoke-WebRequest -UseBasicParsing -OutFile $cfExe `
            -Uri "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
    }

    # ---------- Proxy tasks (wrapper scripts keep the token out of the task definition) ----------
    $proxyDir = "$env:ProgramData\WazuhProxy"
    New-Item -ItemType Directory -Force -Path $proxyDir | Out-Null
    & icacls.exe $proxyDir /inheritance:r /grant:r "SYSTEM:(OI)(CI)F" "Administrators:(OI)(CI)F" | Out-Null

    function Register-ProxyTask($taskName, $hostname, $port) {
        Write-Step "Registering $taskName ($hostname -> 127.0.0.1:$port)"
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

        $wrapper = Join-Path $proxyDir "proxy-$port.cmd"
        $lines = @("@echo off")
        if ($AccessClientId -and $AccessClientSecret) {
            $lines += "set TUNNEL_SERVICE_TOKEN_ID=$AccessClientId"
            $lines += "set TUNNEL_SERVICE_TOKEN_SECRET=$AccessClientSecret"
        }
        $lines += "`"$cfExe`" access tcp --hostname $hostname --url 127.0.0.1:$port"
        Set-Content -Path $wrapper -Value $lines -Encoding ASCII

        $action    = New-ScheduledTaskAction -Execute $wrapper
        $trigger   = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) `
                        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
                        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName $taskName
    }

    function Test-LocalPort([int]$Port) {
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $c.BeginConnect("127.0.0.1", $Port, $null, $null)
            return ($iar.AsyncWaitHandle.WaitOne(1000, $false) -and $c.Connected)
        } catch { return $false } finally { $c.Close() }
    }

    Register-ProxyTask "Wazuh-Cloudflared-1514" $EventsHostname 1514
    Register-ProxyTask "Wazuh-Cloudflared-1515" $EnrollHostname 1515

    # Wait up to 30s for both local proxies to listen
    $ready = $false
    for ($i = 0; $i -lt 15 -and -not $ready; $i++) {
        Start-Sleep -Seconds 2
        $ready = (Test-LocalPort 1514) -and (Test-LocalPort 1515)
    }
    if (-not $ready) { throw "Local proxies on 127.0.0.1:1514/1515 are not listening. Check the tunnel hostnames and the Cloudflare Access service token policy." }

    # ---------- Agent install ----------
    $msi = Join-Path $work "wazuh-agent-$WazuhVersion-1.msi"
    Write-Step "Downloading Wazuh agent $WazuhVersion"
    Invoke-WebRequest -UseBasicParsing -OutFile $msi `
        -Uri "https://packages.wazuh.com/4.x/windows/wazuh-agent-$WazuhVersion-1.msi"

    $msiArgs = @(
        "/i", "`"$msi`"", "/qn", "/norestart", "/l*v", "`"$work\install.log`"",
        "WAZUH_MANAGER=`"127.0.0.1`"",
        "WAZUH_REGISTRATION_SERVER=`"127.0.0.1`"",
        "WAZUH_AGENT_GROUP=`"$AgentGroup`"",
        "WAZUH_AGENT_NAME=`"$AgentName`""
    )
    if ($RegPassword) { $msiArgs += "WAZUH_REGISTRATION_PASSWORD=`"$RegPassword`"" }

    Write-Step "Installing agent as '$AgentName' in group '$AgentGroup'"
    $p = Start-Process -FilePath "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "msiexec failed with exit code $($p.ExitCode)" }

    Start-Service -Name "WazuhSvc"
    Set-Service  -Name "WazuhSvc" -StartupType Automatic

    # ---------- Verify: wait up to 60s for the agent to connect ----------
    $log = "${env:ProgramFiles(x86)}\ossec-agent\ossec.log"
    $connected = $false
    for ($i = 0; $i -lt 12 -and -not $connected; $i++) {
        Start-Sleep -Seconds 5
        if (Test-Path $log) {
            $connected = [bool](Select-String -Path $log -Pattern "Connected to the server" -Quiet)
        }
    }

    Remove-Item $msi -Force -ErrorAction SilentlyContinue

    if ($connected) {
        Write-Output "OK: Wazuh agent '$AgentName' connected to the manager."
        exit 0
    }

    Write-Output "FAILED: agent installed but did not connect within 60s. Last log lines:"
    if (Test-Path $log) { Get-Content $log -Tail 8 | ForEach-Object { Write-Output $_ } }
    exit 1
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
