<#
    UMT-PCMigrate: Capture Component (Bootstrap)
    Script Variables: MigrateUsername (string, required)
    Global Variables: UMT_ScriptHub_Url, UMT_ScriptHub_Key,
                      UMT_PCMigrate_FunctionUrl, UMT_PCMigrate_FunctionKey
#>
$ErrorActionPreference = "Stop"
$workDir = "C:\UMT-PCMigrate"
New-Item -ItemType Directory -Path $workDir -Force | Out-Null

$username   = $env:MigrateUsername
$hubUrl     = $env:UMT_ScriptHub_Url
$hubKey     = $env:UMT_ScriptHub_Key

if (-not $username) { Write-Host "[ERROR] MigrateUsername is required"; exit 1 }
if (-not $hubUrl -or -not $hubKey) { Write-Host "[ERROR] ScriptHub globals not set"; exit 1 }

try {
    # Download latest capture script
    $endpoint = "$($hubUrl.TrimEnd('/'))/api/get-script?code=$hubKey&name=pcmigrate/capture"
    $scriptPath = Join-Path $workDir "pcmigrate-capture.ps1"
    Write-Host "[INFO] Downloading capture script..."
    Invoke-RestMethod -Uri $endpoint -OutFile $scriptPath -TimeoutSec 60

    # Execute with parameters
    Write-Host "[INFO] Starting capture for user: $username"
    & $scriptPath -Username $username `
        -FunctionUrl $env:UMT_PCMigrate_FunctionUrl `
        -FunctionKey $env:UMT_PCMigrate_FunctionKey

    exit $LASTEXITCODE
} catch {
    Write-Host "[ERROR] $($_.Exception.Message)"
    exit 1
}
