# scripts/windows/pc-control.ps1
# Forced command for the PC's Windows OpenSSH (port 2222). Every key in
# administrators_authorized_keys runs this script and nothing else; the
# requested action arrives in SSH_ORIGINAL_COMMAND and must be on the
# allow-list for the key's scope. Installed to C:\HomeLab by
# Install-PcControl.ps1 (re-run it to update); see docs/REMOTE_ACCESS.md
# "From the home LAN" and "Over the tailnet".
#
# -Scope is fixed per key in authorized_keys (command="... -Scope tailnet"),
# so the client can't pick it. lan: all six actions. tailnet: WSL only, no
# power actions.
# -DryRun prints what would run instead of running it (for local testing).

param(
    [ValidateSet('lan', 'tailnet')]
    [string]$Scope = 'lan',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
# wsl.exe prints UTF-16 unless told otherwise.
$env:WSL_UTF8 = '1'

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Distro = (Get-Content (Join-Path $Root 'pc-control.json') -Raw | ConvertFrom-Json).distro
$WslTask = 'HomeLab WSL'
$SleepTask = 'HomeLab Sleep'
$Action = "$env:SSH_ORIGINAL_COMMAND".Trim()
$Allowed = @{
    lan     = @('status', 'wsl-open', 'wsl-close', 'sleep', 'restart', 'shutdown')
    tailnet = @('status', 'wsl-open', 'wsl-close')
}[$Scope]

function Write-Log([string]$Message) {
    $line = "$(Get-Date -Format s) [$Scope $env:SSH_CLIENT] $Message"
    if ($DryRun) { Write-Host "log: $line"; return }
    Add-Content -Path (Join-Path $Root 'pc-control.log') -Value $line
}

# One Discord post per action, refusals included. The webhook file is readable
# by Administrators and SYSTEM only. A failed post is logged and never blocks
# the action.
function Send-Alert([string]$Message) {
    $hook = Join-Path $Root 'pc-control.webhook'
    if (-not (Test-Path $hook)) { return }
    $from = ("$env:SSH_CLIENT" -split ' ')[0]
    # Code point, not a literal emoji: Windows PowerShell 5.1 reads BOM-less files as ANSI.
    $icon = [char]::ConvertFromUtf32(0x1F5A5)
    # A refused action is client text: cut it short, drop backticks, and allow no @mentions.
    $Message = ($Message -replace '`', "'")
    if ($Message.Length -gt 80) { $Message = $Message.Substring(0, 80) + '...' }
    $body = @{
        content          = "$icon [dev-pc] $Scope ``$Message`` from $from"
        allowed_mentions = @{ parse = @() }
    } | ConvertTo-Json -Compress
    if ($DryRun) { Write-Host "alert: $body"; return }
    try {
        $url = (Get-Content $hook -Raw).Trim()
        Invoke-RestMethod -Method Post -Uri $url -ContentType 'application/json; charset=utf-8' `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10 | Out-Null
    } catch {
        Write-Log "alert failed: $($_.Exception.Message)"
    }
}

function Invoke-Step([scriptblock]$Step) {
    if ($DryRun) { Write-Host "would run: $Step"; return }
    & $Step
}

# The task holds WSL open; wsl.exe answers only while some Windows process does.
function Get-WslState {
    $running = @(& wsl.exe --list --running --quiet 2>$null) | ForEach-Object { "$_".Trim() }
    if ($running -contains $Distro) { 'running' } else { 'stopped' }
}

# Exact, case-sensitive match against this scope's list; no arguments are parsed.
if ($Allowed -cnotcontains $Action) {
    Write-Log "refused: '$Action'"
    Send-Alert "refused: $Action"
    Write-Output "refused: '$Action'. Allowed ($Scope): $($Allowed -join ', ')"
    exit 2
}

Write-Log $Action
Send-Alert $Action

switch -CaseSensitive ($Action) {
    'status' {
        Write-Output "pc: up ($env:COMPUTERNAME)"
        $task = Get-ScheduledTask -TaskName $WslTask -ErrorAction SilentlyContinue
        $taskState = if ($task) { $task.State } else { 'not installed' }
        Write-Output "wsl ${Distro}: $(Get-WslState) (task: $taskState)"
    }
    'wsl-open' {
        Invoke-Step { Start-ScheduledTask -TaskName $WslTask }
        if ($DryRun) { break }
        # Wait for the services ssh dev-wsl needs, up to about 90 seconds.
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 3
            $states = @(& wsl.exe -d $Distro --exec systemctl is-active tailscaled ssh 2>$null)
            if ($LASTEXITCODE -eq 0 -and ($states | Where-Object { "$_".Trim() -eq 'active' }).Count -eq 2) {
                Write-Output "wsl ${Distro}: ready (tailscaled and ssh active)"
                exit 0
            }
        }
        Write-Output "wsl ${Distro}: task started, but tailscaled/ssh not confirmed active. Try ssh dev-wsl in a minute."
        exit 1
    }
    'wsl-close' {
        Invoke-Step { Stop-ScheduledTask -TaskName $WslTask }
        # Only this distro: wsl --shutdown would also stop docker-desktop.
        Invoke-Step { & wsl.exe --terminate $Distro | Out-Null }
        Write-Output "wsl ${Distro}: stopped"
    }
    'sleep' {
        # From a task, so it outlives this SSH session and the reply gets out first.
        Invoke-Step { Start-ScheduledTask -TaskName $SleepTask }
        Write-Output 'pc: sleeping in about 5 seconds'
    }
    'restart' {
        Invoke-Step { & shutdown.exe /r /t 60 /c 'HomeLab pc-control: restart' }
        Write-Output 'pc: restarting in 60 seconds (WSL is not started afterwards; run wsl-open)'
    }
    'shutdown' {
        Invoke-Step { & shutdown.exe /s /t 60 /c 'HomeLab pc-control: shutdown' }
        Write-Output 'pc: shutting down in 60 seconds'
    }
}
