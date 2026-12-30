# Installs Check-EDrive for the current user. Run it again to update.
param([string]$Destination = (Join-Path $env:LOCALAPPDATA 'Check-EDrive'))
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[void](New-Item -ItemType Directory -Force -Path $Destination)
$script = Join-Path $Destination 'Check-EDrive.ps1'
Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/Michaelunkai/Check-EDrive/releases/latest/download/Check-EDrive.ps1' -OutFile $script
Write-Host "Installed. Run it with:" -ForegroundColor Green
Write-Host "powershell -NoProfile -ExecutionPolicy Bypass -File `"$script`" -Drive E"
