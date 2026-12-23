$ErrorActionPreference = "Stop"
. "$PSScriptRoot/../lib/marketplace-cache.ps1"
$updateScript = Join-Path $PSScriptRoot "../01-update-extension-cache.ps1"
$root = Join-Path ([IO.Path]::GetTempPath()) "marketplace-refresh-$([guid]::NewGuid())"
$previousSkipCommit = $env:SKIP_COMMIT
$previousUseCache = $env:USE_CACHE
$previousToken = $env:AZURE_DEVOPS_PAT
$refreshTestState = @{}

function Assert-True {
    param ([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function npm { $global:LASTEXITCODE = 0 }
function Start-Sleep {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
    param ($Seconds)
}
function Invoke-WebRequest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '')]
    param ()
    if ($refreshTestState.failQuery) {
        $body = $args[[array]::IndexOf($args, "-Body") + 1] | ConvertFrom-Json
        if ($body.filters[0].pageNumber -eq 1) { throw "NullReferenceException from Marketplace" }
    }
    $result = @{
        results = @(@{
            extensions = @($refreshTestState.updated)
            resultMetaData = @(@{ metadataItems = @(@{ count = 1 }) })
        })
    }
    return @{ Content = (ConvertTo-Json -InputObject $result -Depth 20 -Compress) }
}
function tfx {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq "login") { return }
    $id = $args[[array]::IndexOf($args, "--extension-id") + 1]
    $refreshTestState.attempts[$id] = 1 + $refreshTestState.attempts[$id]
    if ($id -eq "new" -and $refreshTestState.mode -eq "exit") {
        $global:LASTEXITCODE = 1
        return
    }
    if ($id -eq "new" -and $refreshTestState.mode -eq "empty") { return }
    if ($id -eq "new" -and $refreshTestState.mode -eq "malformed") { return "{invalid" }
    if ($id -eq "new" -and $refreshTestState.mode -eq "missing-versions") { return '{"lastUpdated":"2025-01-03T00:00:00Z"}' }
    if ($id -eq "new" -and $refreshTestState.mode -eq "stale") {
        return '{"publisher":{"publisherName":"publisher"},"extensionName":"new","lastUpdated":"2024-01-01T00:00:00Z","versions":[]}'
    }
    if ($id -eq "new" -and $refreshTestState.mode -eq "retry" -and $refreshTestState.attempts[$id] -eq 1) {
        $global:LASTEXITCODE = 1
        return
    }
    $date = if ($id -eq "new") { "2025-01-03T00:00:00Z" } else { "2025-01-01T00:00:00Z" }
    return (ConvertTo-Json -Compress -Depth 10 @{
        publisher = @{ publisherName = "publisher" }
        extensionName = $id
        lastUpdated = $date
        versions = @()
    })
}

try {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Write-CacheJson (Join-Path $root "cache-layout.json") @{ version = 1; sharding = "publisher-initial" }
    $old = @{ publisher = @{ publisherName = "publisher" }; extensionName = "old"; extensionId = "1"; lastUpdated = "2025-01-01T00:00:00Z" }
    $refreshTestState.updated = @{ publisher = @{ publisherName = "publisher" }; extensionName = "new"; extensionId = "2"; lastUpdated = "2025-01-03T00:00:00Z" }
    $oldPath = Join-Path $root "P/publisher/old/extension.json"
    $newPath = Join-Path $root "P/publisher/new/extension.json"
    $inventoryPath = Join-Path $root "extensions.json"
    $env:SKIP_COMMIT = "true"
    $env:USE_CACHE = "true"
    $env:AZURE_DEVOPS_PAT = "test"

    foreach ($mode in @("exit", "empty", "malformed", "missing-versions", "stale")) {
        Write-CacheJson $inventoryPath @($old)
        $before = [IO.File]::ReadAllText($inventoryPath)
        $refreshTestState.mode = $mode
        $refreshTestState.attempts = @{}
        $failed = $false
        try { & $updateScript -CachePath $root | Out-Null }
        catch {
            if ($_.Exception.Message -notlike "Failed to retrieve extension publisher/new after 3 attempts.*") { throw }
            $failed = $true
        }
        Assert-True $failed "$mode response did not fail"
        Assert-True ($refreshTestState.attempts["new"] -eq 3) "$mode response was not retried"
        Assert-True ([IO.File]::ReadAllText($inventoryPath) -ceq $before) "$mode response advanced the watermark"
        Assert-True (-not (Test-Path $newPath)) "$mode response created an extension file"
    }

    $refreshTestState.mode = "retry"
    $refreshTestState.attempts = @{}
    & $updateScript -CachePath $root | Out-Null
    Assert-True ($refreshTestState.attempts["new"] -eq 2) "Transient failure was not retried successfully"
    Assert-True ((Get-Content -Raw $inventoryPath | ConvertFrom-Json).Count -eq 2) "Successful refresh did not advance inventory"
    Assert-True (Test-Path $newPath) "Successful refresh did not save new extension"

    $staleNew = Get-Content -Raw $newPath | ConvertFrom-Json
    $staleNew.lastUpdated = "2024-01-01T00:00:00Z"
    Write-CacheJson $newPath $staleNew
    $before = [IO.File]::ReadAllText($newPath)
    $refreshTestState.mode = "exit"
    $refreshTestState.attempts = @{}
    $env:USE_CACHE = "false"
    $failed = $false
    try { & $updateScript -CachePath $root | Out-Null }
    catch {
        if ($_.Exception.Message -notlike "Failed to retrieve extension publisher/new after 3 attempts.*") { throw }
        $failed = $true
    }
    Assert-True $failed "A failed refresh of an existing extension did not fail"
    Assert-True ([IO.File]::ReadAllText($newPath) -ceq $before) "A failed refresh replaced existing data"
    $env:USE_CACHE = "true"
    $refreshTestState.mode = "success"
    $refreshTestState.attempts = @{}
    & $updateScript -CachePath $root | Out-Null

    # An extension behind the watermark must be repaired even if the current query does not return it.
    Remove-Item -LiteralPath $oldPath
    $refreshTestState.mode = "success"
    $refreshTestState.attempts = @{}
    & $updateScript -CachePath $root | Out-Null
    Assert-True ($refreshTestState.attempts["old"] -eq 1) "Missing older extension was not recovered"
    Assert-True (-not $refreshTestState.attempts.ContainsKey("new")) "Fresh extension was unnecessarily fetched"

    $stale = Get-Content -Raw $oldPath | ConvertFrom-Json
    $stale.lastUpdated = "2024-01-01T00:00:00Z"
    Write-CacheJson $oldPath $stale
    $refreshTestState.attempts = @{}
    & $updateScript -CachePath $root | Out-Null
    Assert-True ($refreshTestState.attempts["old"] -eq 1) "Stale older extension was not recovered"

    $refreshTestState.updated = @{ publisher = @{ publisherName = "publisher" }; extensionName = "recovered"; extensionId = "3"; lastUpdated = "2024-12-01T00:00:00Z" }
    $refreshTestState.attempts = @{}
    $env:USE_CACHE = "false"
    & $updateScript -CachePath $root -FullInventory | Out-Null
    Assert-True ($refreshTestState.attempts["recovered"] -eq 1) "Full inventory did not recover an extension behind the watermark"
    Assert-True ((Get-Content -Raw $inventoryPath | ConvertFrom-Json).Count -eq 3) "Full inventory did not retain existing extensions"

    $before = [IO.File]::ReadAllText($inventoryPath)
    $refreshTestState.failQuery = $true
    $failed = $false
    try { & $updateScript -CachePath $root -FullInventory | Out-Null }
    catch {
        if ($_.Exception.Message -notlike "Full inventory scan could not retrieve extension*") { throw }
        $failed = $true
    }
    Assert-True $failed "Full inventory accepted a skipped Marketplace record"
    Assert-True ([IO.File]::ReadAllText($inventoryPath) -ceq $before) "A skipped record advanced the inventory"
    Write-Output "Cache refresh tests passed."
}
finally {
    $env:SKIP_COMMIT = $previousSkipCommit
    $env:USE_CACHE = $previousUseCache
    $env:AZURE_DEVOPS_PAT = $previousToken
    Remove-Variable -Scope Global -Name refreshTestUpdated, refreshTestMode, refreshTestAttempts -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
