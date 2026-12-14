# sik-connect.ps1 - Windows version of sik-connect.
# Expose a local T3 Code server through your own Cloudflare tunnel.
#
# Same commands as the bash script. Differences on Windows:
#   - config lives in %APPDATA%\sik-connect (override with SIK_CONNECT_HOME)
#   - "service install" registers a Scheduled Task that starts at logon (no systemd)
#   - no jq or curl needed; PowerShell parses JSON and does HTTP itself
#
# Works with Windows PowerShell 5.1 and PowerShell 7+.
# Run it through sik-connect.cmd, or:
#   powershell -ExecutionPolicy Bypass -File sik-connect.ps1 <command>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$ScriptPath = $MyInvocation.MyCommand.Path
$ConfDir    = if ($env:SIK_CONNECT_HOME) { $env:SIK_CONNECT_HOME } else { Join-Path $env:APPDATA 'sik-connect' }
$ConfFile   = Join-Path $ConfDir 'config.json'
$CfConfig   = Join-Path $ConfDir 'cloudflared.yml'
$CfLog      = Join-Path $ConfDir 'cloudflared.log'
$CfHome     = Join-Path $HOME '.cloudflared'
$TaskName   = 'Sik Connect'
$T3Home     = if ($env:T3CODE_HOME) { $env:T3CODE_HOME } else { Join-Path $HOME '.t3' }
$T3Runtime  = Join-Path $T3Home 'userdata\server-runtime.json'

$Config = [ordered]@{ HostnameFqdn = ''; TunnelName = 'sik-connect'; Port = '' }
if (Test-Path $ConfFile) {
    $saved = Get-Content -Raw $ConfFile | ConvertFrom-Json
    foreach ($k in @('HostnameFqdn', 'TunnelName', 'Port')) {
        if ($saved.PSObject.Properties[$k] -and $null -ne $saved.$k) { $Config[$k] = [string]$saved.$k }
    }
}

function Die([string]$msg) {
    [Console]::Error.WriteLine("sik-connect: $msg")
    exit 1
}

function Need([string]$cmd, [string]$hint) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Die "missing '$cmd' - $hint" }
}

# Write UTF-8 without a BOM (Windows PowerShell 5.1 adds one with -Encoding UTF8).
function Write-Text([string]$path, [string]$text) {
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false))
}

function Get-T3Bin {
    if ($env:T3_BIN) { return $env:T3_BIN }
    $cmd = Get-Command t3 -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($name in @('t3.exe', 't3.cmd', 't3.bat', 't3.ps1', 't3')) {
        $p = Join-Path $T3Home "bin\$name"
        if (Test-Path $p) { return $p }
    }
    Die "cannot find the 't3' CLI - add it to PATH or set T3_BIN"
}

function Get-LocalPort {
    if ($Config.Port) { return $Config.Port }
    if (Test-Path $T3Runtime) {
        $rt = Get-Content -Raw $T3Runtime | ConvertFrom-Json
        if ($rt.PSObject.Properties['port'] -and $rt.port) { return [string]$rt.port }
    }
    return '3773'
}

function Get-TunnelId {
    # Windows PowerShell 5.1 turns redirected native stderr into errors; don't stop on them.
    $ErrorActionPreference = 'Continue'
    $json = & cloudflared tunnel list --name $Config.TunnelName --output json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return '' }
    $list = @(($json -join "`n") | ConvertFrom-Json)
    if ($list.Count -gt 0 -and $list[0].id) { return [string]$list[0].id }
    return ''
}

# Returns the HTTP status code, or 0 if nothing answered.
function Get-HttpStatus([string]$url, [int]$timeoutSec) {
    try {
        $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec $timeoutSec -Method Get
        return [int]$r.StatusCode
    } catch {
        $resp = $null
        if ($_.Exception.PSObject.Properties['Response']) { $resp = $_.Exception.Response }
        if ($resp) { return [int]$resp.StatusCode }
        return 0
    }
}

function Save-Config {
    New-Item -ItemType Directory -Force -Path $ConfDir | Out-Null
    Write-Text $ConfFile ($Config | ConvertTo-Json)
}

function Show-Usage {
    @'
Usage: sik-connect <command>

  init <hostname> [tunnel-name]   one-time setup (e.g. t3.example.com)
  up                              run the tunnel in the foreground
  service install|uninstall       keep the tunnel running (Scheduled Task at logon)
  pair [--ttl 5m] [--label name] [--scope s ...]
                                  mint a one-time pairing link for a new device
  status                          check T3 server, tunnel and public URL
  quick                           throwaway *.trycloudflare.com tunnel (no domain)
  down                            remove the tunnel's DNS route and delete it
'@ | Write-Host
}

function Write-CfConfig([string]$id, [string]$hostName) {
    $cred = (Join-Path $CfHome "$id.json") -replace '\\', '/'
    # Point at 127.0.0.1 explicitly: T3 may bind a single address via T3CODE_HOST.
    $yaml = @"
tunnel: $id
credentials-file: '$cred'
ingress:
  - hostname: $hostName
    service: http://127.0.0.1:$(Get-LocalPort)
  - service: http_status:404
"@
    Write-Text $CfConfig $yaml
}

function Assert-Init {
    if (-not (Test-Path $CfConfig) -or -not $Config.HostnameFqdn) {
        Die 'not set up - run: sik-connect init <hostname>'
    }
}

function Assert-T3 {
    $port = Get-LocalPort
    $code = Get-HttpStatus "http://127.0.0.1:$port/" 3
    if ($code -lt 200 -or $code -ge 400) {
        Die "no T3 Code server answering on 127.0.0.1:$port - start the desktop app or 't3 serve'"
    }
}

function Invoke-Native {
    param([string]$exe, [string[]]$argList)
    & $exe @argList
    if ($LASTEXITCODE -ne 0) { Die "'$exe $($argList -join ' ')' failed (exit $LASTEXITCODE)" }
}

function Cmd-Init([string[]]$a) {
    if ($a.Count -lt 1 -or -not $a[0]) { Die 'usage: init <hostname> [tunnel-name]' }
    $hostName = $a[0]
    if ($a.Count -ge 2 -and $a[1]) { $Config.TunnelName = $a[1] }
    Need cloudflared 'install with: winget install --id Cloudflare.cloudflared'
    New-Item -ItemType Directory -Force -Path $ConfDir | Out-Null

    if (-not (Test-Path (Join-Path $CfHome 'cert.pem'))) {
        Write-Host "-> Cloudflare login (pick the zone for $hostName)"
        Invoke-Native cloudflared @('tunnel', 'login')
    }

    $id = Get-TunnelId
    if (-not $id) {
        Write-Host "-> creating tunnel '$($Config.TunnelName)'"
        Invoke-Native cloudflared @('tunnel', 'create', $Config.TunnelName)
        $id = Get-TunnelId
    }
    if (-not $id) { Die 'could not determine tunnel id' }

    Write-Host "-> routing $hostName -> tunnel $id"
    Invoke-Native cloudflared @('tunnel', 'route', 'dns', '--overwrite-dns', $Config.TunnelName, $hostName)

    $Config.HostnameFqdn = $hostName
    Save-Config
    Write-CfConfig $id $hostName
    Write-Host 'OK configured. Next: sik-connect up   (or: sik-connect service install)'
}

function Cmd-Up {
    Assert-Init
    Need cloudflared "see 'init'"
    Assert-T3
    # Refresh the port in case T3 restarted on a different one.
    $id = Get-TunnelId
    if (-not $id) { Die "tunnel '$($Config.TunnelName)' not found - run init again" }
    Write-CfConfig $id $Config.HostnameFqdn
    Write-Host "-> https://$($Config.HostnameFqdn) -> 127.0.0.1:$(Get-LocalPort)"
    & cloudflared tunnel --no-autoupdate --logfile $CfLog --config $CfConfig run $Config.TunnelName
    exit $LASTEXITCODE
}

# Used by the Scheduled Task. Task Scheduler does not restart a task that exits
# with an error code, so this loop does what systemd's Restart=always does.
function Cmd-RunService {
    Assert-Init
    Need cloudflared "see 'init'"
    while ($true) {
        $port = Get-LocalPort
        $code = Get-HttpStatus "http://127.0.0.1:$port/" 3
        $id = if ($code -ge 200 -and $code -lt 400) { Get-TunnelId } else { '' }
        if ($id) {
            Write-CfConfig $id $Config.HostnameFqdn
            & cloudflared tunnel --no-autoupdate --logfile $CfLog --config $CfConfig run $Config.TunnelName
        }
        Start-Sleep -Seconds 5
    }
}

function Cmd-Service([string[]]$a) {
    Assert-Init
    $sub = if ($a.Count -ge 1) { $a[0] } else { '' }
    switch ($sub) {
        'install' {
            $psExe = (Get-Process -Id $PID).Path
            $action = New-ScheduledTaskAction -Execute $psExe `
                -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" run-service"
            $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
                -Description 'Sik Connect (Cloudflare tunnel for T3 Code)' -Force | Out-Null
            Start-ScheduledTask -TaskName $TaskName
            Write-Host "OK service installed as Scheduled Task '$TaskName' (starts at logon)."
            Write-Host "   Logs: Get-Content -Wait '$CfLog'"
        }
        'uninstall' {
            if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            }
            Stop-TunnelProcess
            Write-Host 'OK service removed'
        }
        default { Die 'usage: service install|uninstall' }
    }
}

function Get-TunnelProcess {
    Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($CfConfig) }
}

function Stop-TunnelProcess {
    Get-TunnelProcess | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Cmd-Pair([string[]]$a) {
    Assert-Init
    Assert-T3
    $ttl = '5m'; $label = 'sik-connect'; $scopes = @()
    $i = 0
    while ($i -lt $a.Count) {
        $opt = $a[$i]
        if ($opt -notin @('--ttl', '--label', '--scope')) { Die "unknown option: $opt" }
        if ($i + 1 -ge $a.Count) { Die "$opt needs a value" }
        $val = $a[$i + 1]
        switch ($opt) {
            '--ttl'   { $ttl = $val }
            '--label' { $label = $val }
            '--scope' { $scopes += @('--scope', $val) }
        }
        $i += 2
    }
    $t3 = Get-T3Bin
    $t3Args = @('auth', 'pairing', 'create', '--ttl', $ttl, '--label', $label,
                '--base-url', "https://$($Config.HostnameFqdn)") + $scopes + @('--json')
    $out = & $t3 @t3Args
    if ($LASTEXITCODE -ne 0) { Die "t3 auth pairing create failed (exit $LASTEXITCODE)" }
    $res = ($out -join "`n") | ConvertFrom-Json

    $url = ''
    foreach ($k in @('url', 'pairUrl', 'link')) {
        if (-not $url -and $res.PSObject.Properties[$k] -and $res.$k) { $url = [string]$res.$k }
    }
    if (-not $url) {   # fall back to building the link ourselves
        if (-not ($res.PSObject.Properties['credential'] -and $res.credential)) { Die 'no pairing link or credential in t3 output' }
        $url = "https://$($Config.HostnameFqdn)/pair#token=$($res.credential)"
    }
    Write-Host "Pairing link (valid $ttl, single use - treat like a password):"
    Write-Host "  $url"
    if (Get-Command qrencode -ErrorAction SilentlyContinue) { & qrencode -t ANSIUTF8 $url }
    Write-Host 'On the other device: Add environment -> paste the link.'
}

function Cmd-Status {
    $port = Get-LocalPort
    $code = Get-HttpStatus "http://127.0.0.1:$port/" 3
    if ($code -ge 200 -and $code -lt 400) { Write-Host "OK  T3 server   127.0.0.1:$port" }
    else { Write-Host "XX  T3 server   nothing on 127.0.0.1:$port" }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $proc = @(Get-TunnelProcess)
    if ($task -and $task.State -eq 'Running') { Write-Host "OK  service     task '$TaskName' running" }
    elseif ($proc.Count -gt 0) { Write-Host 'OK  tunnel      running (foreground)' }
    elseif ($task) { Write-Host "XX  tunnel      task '$TaskName' is $($task.State)" }
    else { Write-Host 'XX  tunnel      not running' }

    if ($Config.HostnameFqdn) {
        $code = Get-HttpStatus "https://$($Config.HostnameFqdn)/" 8
        if ($code -ge 200 -and $code -lt 400) { Write-Host "OK  public URL  https://$($Config.HostnameFqdn) ($code)" }
        else {
            $shown = if ($code -eq 0) { 'none' } else { $code }
            Write-Host "XX  public URL  https://$($Config.HostnameFqdn) (HTTP $shown)"
        }
    } else { Write-Host '--  public URL  not configured (run init)' }
}

function Cmd-Quick {
    Need cloudflared "see 'init'"
    Assert-T3
    $port = Get-LocalPort
    Write-Host "-> quick tunnel to 127.0.0.1:$port - URL appears below (random, temporary)"
    Write-Host '   then run: t3 auth pairing create --base-url <that url>'
    & cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:$port"
    exit $LASTEXITCODE
}

function Cmd-Down {
    Assert-Init
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    Stop-TunnelProcess
    $ErrorActionPreference = 'Continue'
    & cloudflared tunnel cleanup $Config.TunnelName 2>$null
    $ErrorActionPreference = 'Stop'
    Invoke-Native cloudflared @('tunnel', 'delete', $Config.TunnelName)
    Write-Host "OK tunnel deleted. Remove the CNAME for $($Config.HostnameFqdn) in the Cloudflare dashboard."
    Remove-Item -Force -ErrorAction SilentlyContinue $ConfFile, $CfConfig
}

$cmd  = if ($args.Count -ge 1) { [string]$args[0] } else { '' }
$rest = if ($args.Count -ge 2) { [string[]]$args[1..($args.Count - 1)] } else { [string[]]@() }

switch ($cmd) {
    'init'    { Cmd-Init $rest }
    'up'      { Cmd-Up }
    'run-service' { Cmd-RunService }
    'service' { Cmd-Service $rest }
    'pair'    { Cmd-Pair $rest }
    'status'  { Cmd-Status }
    'quick'   { Cmd-Quick }
    'down'    { Cmd-Down }
    { $_ -in @('', '-h', '--help', 'help') } { Show-Usage }
    default   { Show-Usage; exit 1 }
}
