$ErrorActionPreference = "Stop"
$script = Join-Path $PSScriptRoot "..\02-generate-renovate-data-marketplace.ps1"
$updateScript = Join-Path $PSScriptRoot "..\01-update-extension-cache.ps1"
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) "marketplace-cache-test-$([guid]::NewGuid())"
$previousSkipCommit = $env:SKIP_COMMIT
. "$PSScriptRoot/../lib/marketplace-cache.ps1"

try {
    $src = Join-Path $testRoot "src"
    $cache = Join-Path $testRoot "cache"
    $task = Join-Path $cache "P/publisher/extension/1.0.0/task/nested"
    New-Item -ItemType Directory -Path $src, $task -Force | Out-Null
    '[{"publisher":{"publisherName":"publisher"},"extensionName":"extension"}]' |
        Set-Content (Join-Path $cache "extensions.json")
    '{"versions":[{"version":"1.0.0","flags":1}]}' |
        Set-Content (Join-Path $cache "P/publisher/extension/extension.json")
    '{"contributions":[{"type":"ms.vss-distributed-task.task","id":"contribution","properties":{"name":"task"}}]}' |
        Set-Content (Join-Path $cache "P/publisher/extension/1.0.0/extension.vsomanifest")
    Write-CacheJson (Join-Path $cache "cache-layout.json") @{ version = 1; sharding = "publisher-initial" }
    '{"name":"example","id":"example-id","version":{"Major":1,"Minor":2,"Patch":3}}' |
        Set-Content (Join-Path $task "task.json")

    $env:SKIP_COMMIT = "true"
    Push-Location $src
    try {
        & $script -CachePath $cache | Out-Null
        $data = Get-Content -Raw "azure-pipelines-marketplace-tasks.json" | ConvertFrom-Json -AsHashtable
        if ($data.example -notcontains "1.2.3" -or
            $data."publisher.extension.contribution.example-id" -notcontains "1.2.3") {
            throw "Generated data does not contain the task from the supplied cache path"
        }

        Remove-Item "azure-pipelines-marketplace-tasks.json"
        try {
            & $script -CachePath (Join-Path $testRoot "missing") | Out-Null
            throw "Missing cache should have failed"
        }
        catch {
            if ($_.Exception.Message -eq "Missing cache should have failed") { throw }
        }
        if (Test-Path "azure-pipelines-marketplace-tasks.json") {
            throw "Missing cache produced an output file"
        }

        git init --quiet .
        if ($LASTEXITCODE -ne 0) { throw "Failed to initialize test repository" }
        New-Item -ItemType Directory -Path ".cache" | Out-Null
        $env:SKIP_COMMIT = "false"
        try {
            & $updateScript -CachePath ".cache" | Out-Null
            throw "A cache inside the source checkout should have failed"
        }
        catch {
            if ($_.Exception.Message -notlike "Cache path must be the root of its own Git checkout:*") { throw }
        }

        git init --quiet $cache
        if ($LASTEXITCODE -ne 0) { throw "Failed to initialize cache repository" }
        function npm { throw "Reached cache update" }
        try {
            & $updateScript -CachePath "../cache" | Out-Null
            throw "Expected the mocked cache update to stop"
        }
        catch {
            if ($_.Exception.Message -ne "Reached cache update") { throw }
        }
        finally {
            Remove-Item function:\npm
        }
    }
    finally {
        Pop-Location
    }
}
finally {
    $env:SKIP_COMMIT = $previousSkipCommit
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
