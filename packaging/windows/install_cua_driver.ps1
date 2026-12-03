$ErrorActionPreference = "Stop"

Write-Host "=== Installing CUA Driver (cua-driver.exe) for Windows Desktop Automation ==="
Invoke-RestMethod https://raw.githubusercontent.com/trycua/cua/main/libs/cua-driver/scripts/install.ps1 | Invoke-Expression

$cuaDefault = Join-Path $env:USERPROFILE ".cua\bin\cua-driver.exe"
if (Test-Path $cuaDefault) {
    Write-Host "CUA Driver installed at $cuaDefault"
    & $cuaDefault --version
} elseif (Get-Command cua-driver.exe -ErrorAction SilentlyContinue) {
    Write-Host "CUA Driver installed on PATH"
    cua-driver.exe --version
}
