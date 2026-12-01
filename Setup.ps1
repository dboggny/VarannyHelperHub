#Requires -Version 7.0
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    One-time setup for Varanny Helper Hub.

.DESCRIPTION
    Does TWO things only:
      1. Grants the current user Modify on varanny.json so the helper
         hub can save edits without admin.
      2. Creates a Windows Firewall rule allowing inbound TCP 5000
         so your phone can reach the web UI.

    Does NOT touch http.sys, urlacl, netsh http, or any registry.
    Safe to re-run.
#>

$VarannyJson = 'C:\Program Files\varanny-windows-amd64\varanny.json'
$Port = 5000
$FirewallRuleName = 'Varanny Helper Hub'

Write-Host ''
Write-Host '===========================================' -ForegroundColor Cyan
Write-Host ' Varanny Helper Hub - Setup' -ForegroundColor Cyan
Write-Host '===========================================' -ForegroundColor Cyan
Write-Host " User:   $env:USERDOMAIN\$env:USERNAME"
Write-Host " Config: $VarannyJson"
Write-Host " Port:   $Port"
Write-Host ''

# ---- 1. Grant Modify on varanny.json -----------------------
Write-Host '[1/2] Granting Modify on varanny.json...'
if (-not (Test-Path -LiteralPath $VarannyJson)) {
    Write-Host "      WARNING: $VarannyJson not found." -ForegroundColor Yellow
    Write-Host '      Install varanny first, then re-run Setup.' -ForegroundColor Yellow
} else {
    try {
        $user = "$env:USERDOMAIN\$env:USERNAME"
        & icacls $VarannyJson /grant "${user}:(M)" | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host '      OK' -ForegroundColor Green
        } else {
            Write-Host "      icacls returned exit code $LASTEXITCODE" -ForegroundColor Red
        }
    } catch {
        Write-Host "      FAILED: $($_.Exception.Message)" -ForegroundColor Red
    }
}

# ---- 2. Firewall rule for inbound TCP 5000 -----------------
Write-Host "[2/2] Creating firewall rule for inbound TCP $Port..."
try {
    $existing = Get-NetFirewallRule -DisplayName $FirewallRuleName -ErrorAction SilentlyContinue
    if ($existing) {
        Remove-NetFirewallRule -DisplayName $FirewallRuleName -ErrorAction SilentlyContinue
    }
    New-NetFirewallRule -DisplayName $FirewallRuleName `
                        -Direction Inbound `
                        -Action Allow `
                        -Protocol TCP `
                        -LocalPort $Port `
                        -Profile Any `
                        -Description 'Varanny Helper Hub web UI' | Out-Null
    Write-Host '      OK' -ForegroundColor Green
} catch {
    Write-Host "      FAILED: $($_.Exception.Message)" -ForegroundColor Red
}

Write-Host ''
Write-Host '===========================================' -ForegroundColor Green
Write-Host ' Setup complete.' -ForegroundColor Green
Write-Host '===========================================' -ForegroundColor Green
Write-Host ''
Write-Host ' Daily use: double-click LaunchVarannyHelperHub.bat'
Write-Host ' No UAC, no prompts.'
Write-Host ''
Read-Host 'Press Enter to close'
