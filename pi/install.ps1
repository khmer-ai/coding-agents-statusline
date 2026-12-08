# Installs the custom pi statusline: copies statusline.ts into
# ~/.pi/agent/extensions/ as claude-statusline.ts (a pi extension).
# Works in Windows PowerShell (5.1+) and PowerShell 7 (pwsh) — run from either
# a PowerShell prompt or the classic `cmd.exe` via:
#   powershell -ExecutionPolicy Bypass -File install.ps1

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PiExtensionsDir = Join-Path $HOME ".pi\agent\extensions"
$StatuslineDest = Join-Path $PiExtensionsDir "claude-statusline.ts"

New-Item -ItemType Directory -Force -Path $PiExtensionsDir | Out-Null

if (Test-Path $StatuslineDest) {
    $backup = "$StatuslineDest.bak.$(Get-Date -Format 'yyyyMMddHHmmss')"
    Copy-Item $StatuslineDest $backup
    Write-Host "Backed up existing extension to $backup."
}

Copy-Item -Path (Join-Path $ScriptDir "statusline.ts") -Destination $StatuslineDest -Force

Write-Host "Installed $StatuslineDest"
Write-Host "Run /reload in pi (or restart pi) to see the new statusline."