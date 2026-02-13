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
