<#
    UMT Script Bootstrap
    Downloads and executes the latest script from UMT-ScriptHub.
    This component should never need updating — all logic lives in Azure.

    Datto Global Variables Required:
      UMT_ScriptHub_Url  - https://umt-script-hub.azurewebsites.net
      UMT_ScriptHub_Key  - Function API key (masked)
#>
param(
    [string]$ScriptName,       # e.g., "pcmigrate/capture"
    [hashtable]$Parameters     # passed through to the downloaded script
)

$ErrorActionPreference = "Stop"
$workDir = "C:\UMT-Temp"
New-Item -ItemType Directory -Path $workDir -Force | Out-Null

$hubUrl = $env:UMT_ScriptHub_Url
$hubKey = $env:UMT_ScriptHub_Key

if (-not $hubUrl -or -not $hubKey) {
    Write-Host "[ERROR] UMT_ScriptHub_Url and UMT_ScriptHub_Key global variables must be set"
    exit 1
}

try {
    $endpoint = "$($hubUrl.TrimEnd('/'))/api/get-script?code=$hubKey&name=$ScriptName"
    $scriptPath = Join-Path $workDir "$($ScriptName -replace '/', '-').ps1"

    Write-Host "[INFO] Downloading script: $ScriptName"
    Invoke-RestMethod -Uri $endpoint -OutFile $scriptPath -TimeoutSec 60

    Write-Host "[INFO] Executing script: $ScriptName"
    & $scriptPath @Parameters
    $exitCode = $LASTEXITCODE

    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
    exit $exitCode

} catch {
    Write-Host "[ERROR] Bootstrap failed: $($_.Exception.Message)"
    exit 1
}
