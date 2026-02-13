# CLAUDE.md — UMT-ScriptHub

## PROJECT OVERVIEW

Build a centralized script delivery platform for Umetech's Datto RMM components. Every Datto component becomes a thin bootstrap (~20 lines) that downloads the real script from Azure Blob Storage via an Azure Function. Scripts are updated via CI/CD — no more re-uploading 2,000-line components to Datto when a fix is needed.

This is **shared Umetech infrastructure** used by UMT-PCMigrate and all future projects.

## ARCHITECTURE

```
GitHub (UMTJG00d3/UMT-ScriptHub)
  └── push to main triggers GitHub Actions
        └── builds scripts → uploads to Azure Blob Storage

Azure Function App: umt-script-hub
  └── GET /api/get-script?name=pcmigrate/capture
        └── reads from Blob Storage → returns script content

Azure Storage: umtscripthub001
  └── Container: scripts/
        ├── pcmigrate/capture.ps1
        ├── pcmigrate/deploy.ps1
        └── {future-project}/{script}.ps1

Datto RMM Endpoint:
  └── 20-line bootstrap component
        └── calls Function → gets script → executes it
```

## AZURE RESOURCES

All in **MCPP Subscription** (`2c0211d0-3fea-4c4d-830b-533a8a811c36`), **westus**.

### New Resource Group: `UMT-ScriptHub`

### Storage Account: `umtscripthub001`
- SKU: Standard_LRS
- Kind: StorageV2
- TLS 1.2
- No public blob access
- Container: `scripts`
- No lifecycle policy (scripts are permanent, not transient like migration data)

### Function App: `umt-script-hub`
- Runtime: PowerShell 7.4
- Plan: Consumption (Y1)
- OS: Windows
- System-assigned managed identity
- RBAC: Storage Blob Data Reader on `umtscripthub001`

### RBAC Summary
| Principal | Role | Scope |
|---|---|---|
| Function App MI | Storage Blob Data Reader | umtscripthub001 |

No Key Vault access needed — this function just reads blobs and returns content.

## AZURE FUNCTION

### `get-script/function.json`

```json
{
  "bindings": [
    {
      "authLevel": "function",
      "type": "httpTrigger",
      "direction": "in",
      "name": "Request",
      "methods": ["get"],
      "route": "get-script"
    },
    {
      "type": "http",
      "direction": "out",
      "name": "Response"
    }
  ]
}
```

### `get-script/run.ps1`

```powershell
using namespace System.Net

param($Request, $TriggerMetadata)

$scriptName = $Request.Query.name
if (-not $scriptName) {
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::BadRequest
        Body        = "Missing required query parameter: name (e.g., pcmigrate/capture)"
        ContentType = "text/plain"
    })
    return
}

# Sanitize - only allow alphanumeric, hyphens, underscores, forward slashes
if ($scriptName -notmatch '^[a-zA-Z0-9_\-/]+$') {
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::BadRequest
        Body        = "Invalid script name. Use alphanumeric characters, hyphens, underscores, and forward slashes only."
        ContentType = "text/plain"
    })
    return
}

# Prevent directory traversal
if ($scriptName -match '\.\.') {
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::BadRequest
        Body        = "Invalid script name."
        ContentType = "text/plain"
    })
    return
}

$storageAccountName = $env:StorageAccountName
$containerName = "scripts"
$blobName = "$scriptName.ps1"

try {
    $storageContext = New-AzStorageContext -StorageAccountName $storageAccountName -UseConnectedAccount

    # Check if blob exists
    $blob = Get-AzStorageBlob -Container $containerName -Blob $blobName -Context $storageContext -ErrorAction Stop

    # Download blob content
    $tempFile = [System.IO.Path]::GetTempFileName()
    Get-AzStorageBlobContent -Container $containerName -Blob $blobName -Destination $tempFile -Context $storageContext -Force | Out-Null
    $content = Get-Content $tempFile -Raw
    Remove-Item $tempFile -Force

    # Return script with metadata headers
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::OK
        Body        = $content
        ContentType = "text/plain"
        Headers     = @{
            'X-Script-Name'     = $blobName
            'X-Script-Modified' = $blob.LastModified.ToString("o")
            'X-Script-Size'     = $blob.Length.ToString()
        }
    })

    Write-Host "Served script: $blobName ($($blob.Length) bytes)"

} catch [Microsoft.WindowsAzure.Commands.Storage.Common.ResourceNotFoundException] {
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::NotFound
        Body        = "Script not found: $blobName"
        ContentType = "text/plain"
    })
} catch {
    Write-Error "Error serving script: $_"
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode  = [HttpStatusCode]::InternalServerError
        Body        = "Internal error retrieving script"
        ContentType = "text/plain"
    })
}
```

### `host.json`

```json
{
  "version": "2.0",
  "managedDependency": {
    "enabled": true
  },
  "extensionBundle": {
    "id": "Microsoft.Azure.Functions.ExtensionBundle",
    "version": "[4.*, 5.0.0)"
  }
}
```

### `requirements.psd1`

```powershell
@{
    'Az.Accounts' = '3.*'
    'Az.Storage'  = '6.*'
}
```

### `profile.ps1`

```powershell
if ($env:MSI_SECRET) {
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -Identity | Out-Null
}
```

## DATTO BOOTSTRAP TEMPLATE

This is the pattern every future Datto component will use. ~20 lines, never needs updating.

### Generic Bootstrap: `bootstraps/bootstrap-template.ps1`

```powershell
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
```

### PCMigrate Capture Bootstrap: `bootstraps/pcmigrate-capture.ps1`

```powershell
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
```

### PCMigrate Deploy Bootstrap: `bootstraps/pcmigrate-deploy.ps1`

Same structure, calls `pcmigrate/deploy` instead.

```powershell
<#
    UMT-PCMigrate: Deploy Component (Bootstrap)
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
    # Download latest deploy script
    $endpoint = "$($hubUrl.TrimEnd('/'))/api/get-script?code=$hubKey&name=pcmigrate/deploy"
    $scriptPath = Join-Path $workDir "pcmigrate-deploy.ps1"
    Write-Host "[INFO] Downloading deploy script..."
    Invoke-RestMethod -Uri $endpoint -OutFile $scriptPath -TimeoutSec 60

    # Execute with parameters
    Write-Host "[INFO] Starting deploy for user: $username"
    & $scriptPath -Username $username `
        -FunctionUrl $env:UMT_PCMigrate_FunctionUrl `
        -FunctionKey $env:UMT_PCMigrate_FunctionKey

    exit $LASTEXITCODE
} catch {
    Write-Host "[ERROR] $($_.Exception.Message)"
    exit 1
}
```

## GITHUB ACTIONS

### `.github/workflows/deploy.yml`

```yaml
name: Deploy ScriptHub

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  id-token: write
  contents: read

env:
  AZURE_SUBSCRIPTION_ID: '2c0211d0-3fea-4c4d-830b-533a8a811c36'
  AZURE_TENANT_ID: 'e0343d7b-d7c3-4cc3-96fd-711842fe4581'
  RESOURCE_GROUP: 'UMT-ScriptHub'
  FUNCTION_APP: 'umt-script-hub'
  STORAGE_ACCOUNT: 'umtscripthub001'

jobs:
  deploy-infra:
    runs-on: ubuntu-latest
    if: contains(github.event.head_commit.message, '[infra]') || github.event_name == 'workflow_dispatch'
    steps:
      - uses: actions/checkout@v4
      - uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ env.AZURE_TENANT_ID }}
          subscription-id: ${{ env.AZURE_SUBSCRIPTION_ID }}
      - name: Deploy Bicep
        run: |
          az group create --name ${{ env.RESOURCE_GROUP }} --location westus --tags project=UMT-ScriptHub
          az deployment group create \
            --resource-group ${{ env.RESOURCE_GROUP }} \
            --template-file infrastructure/main.bicep

  deploy-function:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ env.AZURE_TENANT_ID }}
          subscription-id: ${{ env.AZURE_SUBSCRIPTION_ID }}
      - name: Deploy Function Code
        run: |
          cd azure-functions
          zip -r ../function-app.zip .
          az functionapp deployment source config-zip \
            --resource-group ${{ env.RESOURCE_GROUP }} \
            --name ${{ env.FUNCTION_APP }} \
            --src ../function-app.zip

  upload-scripts:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ env.AZURE_TENANT_ID }}
          subscription-id: ${{ env.AZURE_SUBSCRIPTION_ID }}
      - name: Upload Scripts to Blob
        run: |
          for script in scripts/**/*.ps1; do
            blobName="${script#scripts/}"
            echo "Uploading $blobName..."
            az storage blob upload \
              --account-name ${{ env.STORAGE_ACCOUNT }} \
              --container-name scripts \
              --name "$blobName" \
              --file "$script" \
              --overwrite \
              --auth-mode login
          done
```

## REPO STRUCTURE

```
UMT-ScriptHub/
├── CLAUDE.md
├── README.md
├── .gitignore
├── infrastructure/
│   └── main.bicep
├── azure-functions/
│   ├── host.json
│   ├── requirements.psd1
│   ├── profile.ps1
│   └── get-script/
│       ├── function.json
│       └── run.ps1
├── scripts/                    ← These get uploaded to blob
│   └── pcmigrate/
│       ├── capture.ps1         ← Built single-file from UMT-PCMigrate
│       └── deploy.ps1          ← Built single-file from UMT-PCMigrate
├── bootstraps/                 ← Reference bootstraps for Datto
│   ├── bootstrap-template.ps1
│   ├── pcmigrate-capture.ps1
│   └── pcmigrate-deploy.ps1
└── .github/
    └── workflows/
        └── deploy.yml
```

## INTEGRATION WITH UMT-PCMIGRATE

The PCMigrate repo's GitHub Actions should be updated to:
1. Run `build/Build-DattoComponents.ps1` to create the built single-file scripts
2. Copy the built files to UMT-ScriptHub's `scripts/pcmigrate/` directory
3. OR — push directly to the blob container from PCMigrate's CI/CD

The simplest approach: PCMigrate CI/CD builds the scripts AND uploads them directly to blob. The ScriptHub repo holds the function app code and infrastructure. The `scripts/` folder in ScriptHub is for scripts that don't have their own repo.

## DATTO GLOBAL VARIABLES TO ADD

| Variable Name | Type | Value |
|---|---|---|
| `UMT_ScriptHub_Url` | Text | `https://umt-script-hub.azurewebsites.net` |
| `UMT_ScriptHub_Key` | Masked (Password) | `{function key from Azure}` |

Existing PCMigrate variables remain unchanged.

## CLI QUICK SETUP

```bash
RG="UMT-ScriptHub"
LOCATION="westus"
STORAGE="umtscripthub001"
FUNC="umt-script-hub"

az group create -n $RG -l $LOCATION --tags project=UMT-ScriptHub

az storage account create -n $STORAGE -g $RG -l $LOCATION \
  --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
  --allow-blob-public-access false

az storage container create -n scripts --account-name $STORAGE

az functionapp create -n $FUNC -g $RG -s $STORAGE \
  --consumption-plan-location $LOCATION --runtime powershell \
  --runtime-version 7.4 --functions-version 4 --os-type Windows \
  --assign-identity '[system]'

MI_ID=$(az functionapp identity show -n $FUNC -g $RG --query principalId -o tsv)
STORAGE_ID=$(az storage account show -n $STORAGE -g $RG --query id -o tsv)

az role assignment create --assignee-object-id $MI_ID \
  --role "Storage Blob Data Reader" --scope $STORAGE_ID \
  --assignee-principal-type ServicePrincipal

# Get Function Key for Datto
az functionapp keys list -n $FUNC -g $RG --query functionKeys.default -o tsv
```

## SECURITY MODEL

- **Datto endpoints** have: ScriptHub URL + API key (read-only script access)
- **Function App** has: Managed identity with Blob Reader (cannot write or delete scripts)
- **Scripts can only be updated** via blob upload (CLI, CI/CD, or portal) — not through the function
- **API key gates access** — without it you can't download scripts
- Path traversal and input sanitization prevent requesting files outside the scripts container
